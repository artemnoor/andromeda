"""Offline contract tests. Real locks, SQL hashes and grants need the separate sandbox run."""

import json
from contextlib import contextmanager
from types import SimpleNamespace
from unittest.mock import Mock, call
from uuid import uuid4

import pytest
from andromeda_ingestion_cli import catalog_workflow as workflow
from andromeda_ingestion_cli.cli import main
from psycopg.conninfo import make_conninfo


@pytest.fixture
def lab(tmp_path, monkeypatch, capsys):
    for name in ("PGSERVICE", "PGHOSTADDR", "PGOPTIONS"):
        monkeypatch.delenv(name, raising=False)
    monkeypatch.setenv("ANDROMEDA_DATA_MODE", "db2")
    org, delivery, release, command, decision = (uuid4() for _ in range(5))
    digest = "f" * 64
    cards = [{"id": "one", "name": "План", "cohort": 2026}]
    packet = tmp_path / "packet.json"
    payload = {
        "organization_id": str(org),
        "delivery_id": str(delivery),
        "cards": cards,
    }
    packet.write_text(json.dumps(payload, ensure_ascii=False), encoding="utf-8")
    portals, connections, credentials, events = {}, {}, {}, []
    for role, dsn_name, token_name in [
        (workflow.ROLE_IMPORTER, "IMPORTER_DSN", "IMPORTER_TOKEN"),
        (workflow.ROLE_READER, "DSN", "PUBLIC_TOKEN"),
        (workflow.ROLE_REVIEWER, "REVIEWER_DSN", "REVIEWER_TOKEN"),
        (workflow.ROLE_EDITOR, "EDITOR_DSN", "EDITOR_TOKEN"),
    ]:
        dsn = make_conninfo(
            host="127.0.0.1", port=5433, dbname="andromeda_db2_test_offline", user=role
        )
        token = str(uuid4())
        monkeypatch.setenv("ANDROMEDA_DB2_" + dsn_name, dsn)
        monkeypatch.setenv("ANDROMEDA_DB2_" + token_name, token)
        credentials[role] = (dsn, token)
        portals[role] = Mock()
        db = connections[role] = Mock()
        db.role = role
        db.identity = ("127.0.0.1", 5433, "andromeda_db2_test_offline", role)
        db.digest = digest

    @contextmanager
    def transaction(dsn, role):
        assert credentials[role][0] == dsn
        db = connections[role]

        def execute(query, params=None):
            if "sha256" in query:
                assert "jsonb" in query and "cards" in query
                assert params == (packet.read_text(encoding="utf-8"),)
                value = (db.digest,)
            else:
                assert all(
                    k in query
                    for k in (
                        "inet_server_addr",
                        "inet_server_port",
                        "current_database",
                        "session_user",
                    )
                )
                value = db.identity
            result = Mock()
            result.fetchone.return_value = value
            return result

        db.execute.side_effect = execute
        events.append(("open", role))
        try:
            yield db
        except BaseException:
            events.append(("rollback", role))
            raise
        events.append(("commit", role))

    def portal(db, token):
        assert credentials[db.role][1] == token
        return portals[db.role]

    monkeypatch.setattr(workflow, "transaction", transaction)
    monkeypatch.setattr(workflow, "Portal", portal)
    reader = portals[workflow.ROLE_READER]
    reader.publication_base.return_value = {"release_id": str(release)}
    reviewer = portals[workflow.ROLE_REVIEWER]
    reviewer.review.return_value = str(decision)

    def invoke(action, *extra, code=0):
        args = ["db2-catalog", action]
        if action == "commit":
            args += [
                "--organization",
                str(org),
                "--delivery",
                str(delivery),
                "--command",
                str(command),
            ]
        elif action != "head":
            args += ["--packet", str(packet)]
        if action not in ("stage", "head"):
            args += ["--expected", str(release)]
        if action in ("diff", "review"):
            args += ["--sha256", digest]
        if action == "review":
            args += ["--rationale", "Checked source"]
        assert main([*args, *extra]) == code
        captured = capsys.readouterr()
        assert not captured.err
        return json.loads(captured.out)

    return SimpleNamespace(
        invoke=invoke,
        packet=packet,
        org=org,
        delivery=delivery,
        release=release,
        command=command,
        decision=decision,
        digest=digest,
        cards=cards,
        events=events,
        connections=connections,
        reader=reader,
        reviewer=reviewer,
        importer=portals[workflow.ROLE_IMPORTER],
        editor=portals[workflow.ROLE_EDITOR],
    )


@pytest.mark.parametrize("issue", [None, "identity_conflict"])
def test_stage_preserves_receipt_and_commits_quarantine(lab, issue):
    receipt = {
        "id": str(lab.delivery),
        "sha256": lab.digest,
        "issue": issue,
        "replayed": True,
    }
    lab.importer.stage.return_value = receipt
    assert lab.invoke("stage", code=int(issue is not None)) == receipt
    lab.importer.stage.assert_called_once_with(lab.org, lab.delivery, lab.cards)
    assert lab.events == [
        ("open", workflow.ROLE_IMPORTER),
        ("commit", workflow.ROLE_IMPORTER),
    ]


def test_commit_uses_exact_precondition_and_command(lab):
    receipt = {"action": "install", "release_id": str(uuid4()), "replayed": False}
    lab.editor.install.return_value = receipt
    assert lab.invoke("commit") == receipt
    lab.editor.install.assert_called_once_with(
        lab.org, lab.delivery, lab.release, lab.command
    )
    assert lab.events == [
        ("open", workflow.ROLE_EDITOR),
        ("commit", workflow.ROLE_EDITOR),
    ]


def test_head_only_returns_an_id_and_does_not_read_an_incoherent_catalog(lab):
    assert lab.invoke("head") == {"release_id": str(lab.release)}
    lab.reader.publication_base.assert_called_once_with()
    lab.reader.program.assert_not_called()
    lab.reader.catalog.assert_not_called()


def test_stale_plan_is_not_comparable_and_never_reported_as_absent(lab):
    lab.reader.program.side_effect = workflow.PortalError(409, "stale_release")
    assert lab.invoke("diff")["items"] == [
        {"id": "one", "status": "stale_curriculum", "changed_fields": None}
    ]
    lab.reader.program.side_effect = workflow.PortalError(403, "permission_denied")
    assert lab.invoke("diff", code=1) == {"error": "permission_denied"}


def test_reader_remains_open_through_independent_review(lab):
    assert lab.invoke("review") == {
        "release_id": str(lab.release),
        "sha256": lab.digest,
        "decision_id": str(lab.decision),
    }
    lab.reader.publication_base.assert_called_once_with(expected_release_id=lab.release)
    lab.reviewer.review.assert_called_once_with(
        lab.org, lab.delivery, lab.digest, "Checked source"
    )
    assert lab.events == [
        ("open", workflow.ROLE_READER),
        ("open", workflow.ROLE_REVIEWER),
        ("commit", workflow.ROLE_REVIEWER),
        ("commit", workflow.ROLE_READER),
    ]


@pytest.mark.parametrize("index", [0, 1, 2, 3])
def test_review_requires_one_database_and_two_logins(lab, index):
    reviewer = lab.connections[workflow.ROLE_REVIEWER]
    identity = list(reviewer.identity)
    identity[index] = workflow.ROLE_READER if index == 3 else "different"
    reviewer.identity = tuple(identity)
    assert lab.invoke("review", code=2) == {
        "error": "role_mismatch" if index == 3 else "database_mismatch"
    }
    lab.reviewer.review.assert_not_called()


def test_diff_normalizes_time_and_checks_source_plan_and_exams(lab):
    source = {"observed_at": "2026-01-03T00:00:00Z", "locator": "1"}
    proposed = dict(
        lab.cards[0],
        source=source,
        admission=[{"source": source, "exams": [{"minimum": 60}]}],
    )
    current = dict(
        proposed,
        source=dict(source, observed_at="2026-01-03T03:00:00+03:00"),
        release_id=str(lab.release),
    )
    updated = dict(
        current,
        id="two",
        source=dict(source, locator="2"),
        plan={"id": str(uuid4())},
        admission=[],
    )
    payload = json.loads(lab.packet.read_text(encoding="utf-8"))
    payload["cards"] = [proposed, dict(proposed, id="two"), dict(proposed, id="three")]
    lab.packet.write_text(json.dumps(payload), encoding="utf-8")
    lab.reader.program.side_effect = [
        current,
        updated,
        workflow.PortalError(404, "program_not_found"),
    ]
    result = lab.invoke("diff")
    assert lab.reader.program.call_args_list == [
        call("one"),
        call("two"),
        call("three"),
    ]
    assert result == {
        "release_id": str(lab.release),
        "sha256": lab.digest,
        "items": [
            {"id": "one", "status": "unchanged", "changed_fields": []},
            {
                "id": "two",
                "status": "changed",
                "changed_fields": ["admission", "source", "edition_id"],
            },
            {"id": "three", "status": "not_visible", "changed_fields": None},
        ],
    }


@pytest.mark.parametrize("action", ["stage", "review", "diff"])
def test_wrong_digest_aborts_transaction(lab, action):
    lab.importer.stage.return_value = {"sha256": "a" * 64}
    lab.connections[workflow.ROLE_READER].digest = "a" * 64
    assert lab.invoke(action, code=2) == {"error": "digest_mismatch"}
    assert lab.events[-1][0] == "rollback"
    lab.reader.publication_base.assert_not_called()
    lab.reviewer.review.assert_not_called()


@pytest.mark.parametrize("action", ["review", "diff"])
def test_head_change_rejected_before_review(lab, action):
    lab.reader.publication_base.side_effect = workflow.PortalError(409, "stale_release")
    assert lab.invoke(action, code=1) == {"error": "stale_release"}
    lab.reviewer.review.assert_not_called()


@pytest.mark.parametrize("name", ["DSN", "REVIEWER_DSN"])
def test_both_targets_checked_before_connect(lab, monkeypatch, name):
    monkeypatch.setenv("ANDROMEDA_DB2_" + name, "host=unsupported.invalid")
    assert lab.invoke("review", code=1) == {"error": "unsafe_target"}
    assert lab.events == []


@pytest.mark.parametrize(
    ("op", "name"),
    [
        ("stage", "IMPORTER_TOKEN"),
        ("commit", "EDITOR_TOKEN"),
        ("review", "REVIEWER_TOKEN"),
        ("diff", "PUBLIC_TOKEN"),
    ],
)
def test_no_fallback_to_another_credential(lab, monkeypatch, op, name):
    monkeypatch.delenv("ANDROMEDA_DB2_" + name)
    assert lab.invoke(op, code=2) == {"error": "credentials_required"}
    assert not lab.events


@pytest.mark.parametrize("mode", ["db1", "unknown"])
def test_db2_only(lab, monkeypatch, mode):
    monkeypatch.setenv("ANDROMEDA_DATA_MODE", mode)
    assert lab.invoke("stage", code=2) == {"error": "invalid_data_mode"}
    assert not lab.events


def test_rejections_do_not_echo_arguments_or_driver_details(lab):
    assert lab.invoke("stage", "--unexpected", str(uuid4()), code=2) == {
        "error": "invalid_arguments"
    }
    assert not lab.events
    lab.editor.install.side_effect = RuntimeError(str(uuid4()))
    assert lab.invoke("commit", code=1) == {"error": "catalog_command_failed"}


@pytest.mark.parametrize("change", ["duplicate", "extra", "type", "uuid", "nan"])
def test_invalid_packet_fails_before_connect(lab, change):
    raw = lab.packet.read_text(encoding="utf-8")
    invalid = {
        "duplicate": raw.replace('"id":', '"id":"other","id":'),
        "extra": '{"extra":true,' + raw[1:],
        "type": raw.replace('"cards":', '"cards":null,"x":'),
        "uuid": raw.replace(str(lab.org), "bad"),
        "nan": raw.replace("2026", "NaN"),
    }[change]
    lab.packet.write_text(invalid, encoding="utf-8")
    assert lab.invoke("stage", code=2) == {"error": "invalid_packet"}
    assert not lab.events
