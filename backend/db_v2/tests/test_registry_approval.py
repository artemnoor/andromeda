"""Source and schema versions for owner-specific extension governance."""

from contextlib import ExitStack
from types import SimpleNamespace
from uuid import UUID, uuid4

import psycopg
import pytest
from psycopg.rows import dict_row
from remediation_helpers import make_org
from test_0512_legacy import _upgrade
from test_0512_legacy import legacy as legacy  # noqa: PLC0414
from test_0513_extensions import ASSET, _install, _roles

from andromeda_db2.extensions import put_revision
from andromeda_db2.extensions.registry import Registry

VALUES = [{"code": "code1", "label": "Primary", "ordinal": 1}]


@pytest.fixture
def registry(db):
    org = make_org(db, "registry")
    oid = org["org_id"]
    et, _, rt, rd = _roles(org)
    _install(db, ASSET)
    with ExitStack() as stack:

        def conn(role):
            return stack.enter_context(db.connect(role, autocommit=True))

        editor = conn("editor")
        reviewer = Registry(conn("reviewer"), rt, UUID(str(oid)))
        reader = Registry(conn("reader"), rd, UUID(str(oid)))

        def publish(
            entries=VALUES, expected=0, cmd=None, family="custom", key="objects"
        ):
            return reviewer.publish(
                key,
                family,
                "Object types",
                "Approved categories",
                expected,
                entries,
                "Review",
                cmd or uuid4(),
            )

        def write(key, value="code1", connection=editor):
            return put_revision(
                connection,
                et,
                oid,
                ASSET.kind,
                {"name": value},
                observation_id=org["prov"]["observation_id"],
                decision_id=org["prov"]["decision_id"],
                schema_version=1,
                key=key,
                valid_from_open=True,
                valid_to_open=True,
            )

        def approve(book, event=0, state="approved", cmd=None):
            return reviewer.review(
                ASSET.kind,
                1,
                event,
                "entity_type",
                "Equipment",
                state,
                {"name": book["vocabulary_id"]} if book else {},
                "Scope",
                cmd or uuid4(),
            )

        yield SimpleNamespace(
            org=org,
            editor=editor,
            reviewer=reviewer,
            reader=reader,
            publish=publish,
            write=write,
            approve=approve,
        )


def test_scopes_and_exact_history(registry, db):
    r = registry
    r.reader.connection.row_factory = dict_row
    assert r.reader.read("unit_type") is None
    builtin = r.reader.read("unit_type", global_scope=True)
    assert {v["label"] for v in builtin["values"]} >= {"Кафедра", "Факультет"}
    cmd = uuid4()
    one = r.publish(cmd=cmd)
    assert r.publish(cmd=cmd) == one
    before = r.reader.read("objects")
    assert before["version"] == 1 and before["values"][0]["label"] == "Primary"
    r.publish([dict(VALUES[0], label="Revised")], 1)
    assert r.reader.read("objects")["values"][0]["label"] == "Revised"
    assert r.reader.read("objects", version=1) == before
    assert r.reader.read("objects", global_scope=True) is None
    assert r.publish(None, 2)["status"] == "archived"
    assert r.reader.read("objects")["values"] == []
    with pytest.raises(psycopg.Error, match="stale_vocabulary"):
        r.publish()
    with pytest.raises(psycopg.Error):
        r.approve(one)
    with pytest.raises(psycopg.errors.InsufficientPrivilege):
        Registry(r.reader.connection, r.reader.token, uuid4()).read("objects")
    with pytest.raises(psycopg.Error), db.admin() as c:
        c.execute(
            "UPDATE ext.vocabulary_value SET label='Changed' WHERE vocabulary_id=%s",
            (one["vocabulary_id"],),
        )


@pytest.mark.parametrize(
    "family,extra",
    [
        ("category", {"sensitive": False}),
        ("basis", {"basis_kind": "general_competition"}),
        ("quota", {"scope_kind": "federal"}),
        ("assessment", {"assessment_kind": "graded_pass"}),
        ("funding", {}),
    ],
)
def test_conditional_fields_and_duplicate_codes(registry, family, extra):
    r = registry
    if extra:
        with pytest.raises(psycopg.Error):
            r.publish(family=family)
    for wrong in (
        {"sensitive": "false"},
        {"ordinal": True},
        {"label": " "},
        {"ordinal": "1"},
        {"unknown": 1},
        {"scope_kind": "planet"},
    ):
        with pytest.raises(psycopg.Error):
            r.publish([VALUES[0] | extra | wrong], family=family)
    row = VALUES[0] | extra
    with pytest.raises(psycopg.Error):
        r.publish([row, dict(row, ordinal=2)], family=family)
    r.publish([row], family=family)
    assert r.reader.read("objects")["values"][0].items() >= row.items()


def test_definition_pins_actual_revision_and_stays_immutable(registry, db):
    r = registry
    one = r.publish()
    cmd = uuid4()
    ed = r.approve(one, cmd=cmd)
    assert ed == r.approve(one, cmd=cmd)
    assert r.reader.history(ASSET.kind)[0]["applies_to"] == ["organization"]
    old = r.write("a")
    with pytest.raises(psycopg.Error, match="stale_or_unknown_vocabulary_code"):
        r.write("b", "unknown")
    new = r.publish([dict(VALUES[0], label="Revised")], 1)
    with pytest.raises(psycopg.Error, match="stale_or_unknown_vocabulary_code"):
        r.write("b")
    with pytest.raises(psycopg.Error, match="stale_definition"):
        r.approve(new)
    r.approve(new, 1)
    assert r.write("b")["entity_id"] != old["entity_id"]
    assert r.write("a") == old
    r.approve(None, 2, "archived")
    with pytest.raises(psycopg.Error, match="definition_not_approved"):
        r.write("c")
    assert len(r.reader.history(ASSET.kind, through_event=2)) == 2
    with db.admin() as c:
        assert (
            c.execute(
                """SELECT f.vocabulary_id::text FROM ext.definition_binding x
            JOIN ext.field_vocabulary f USING(definition_id) WHERE x.version_id=%s""",
                (old["version_id"],),
            ).fetchone()[0]
            == one["vocabulary_id"]
        )
        assert (
            c.execute("SELECT count(*) FROM ext.definition_binding").fetchone()[0] == 2
        )
        assert c.execute("SELECT count(*) FROM ext.revision").fetchone()[0] == 2


def test_stale_snapshot_before_enrollment_must_retry(registry):
    r = registry
    one = r.publish()
    with pytest.raises(psycopg.errors.SerializationFailure), r.editor.transaction():
        r.editor.execute("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ")
        r.editor.execute("SELECT pg_current_snapshot()")
        r.approve(one)
        r.write("old", "unapproved")


def test_foreign_vocabulary_and_invalid_field_are_rejected(registry, db):
    r = registry
    other = make_org(db, "other")
    with db.connect("reviewer", autocommit=True) as conn:
        foreign = Registry(conn, tuple(_roles(other))[2], UUID(str(other["org_id"])))
        book = foreign.publish(
            "objects", "custom", "Name", "Test", 0, VALUES, "Source", uuid4()
        )
    with pytest.raises(psycopg.Error, match="unavailable_vocabulary"):
        r.approve(book)
    with pytest.raises(psycopg.Error, match="wrong_vocabulary_field"):
        r.reviewer.review(
            ASSET.kind,
            1,
            0,
            "entity_type",
            "Equipment",
            "approved",
            {"absent": uuid4()},
            "Binding",
            uuid4(),
        )
    assert r.reader.history(ASSET.kind) == []


def test_new_contract_requires_the_first_decision_for_every_owner(registry, db):
    r = registry
    assert r.reader.history(ASSET.kind) == []
    with pytest.raises(psycopg.Error, match="definition_not_approved"):
        r.write("first")
    r.approve(None)
    recorded = r.write("first")
    other = make_org(db, "no-schema-approval")
    with (
        db.connect("editor", autocommit=True) as conn,
        pytest.raises(psycopg.Error, match="definition_not_approved"),
    ):
        put_revision(
            conn,
            next(iter(_roles(other))),
            other["org_id"],
            ASSET.kind,
            {"name": "other"},
            observation_id=other["prov"]["observation_id"],
            decision_id=other["prov"]["decision_id"],
            schema_version=1,
            key="other",
            valid_from_open=True,
            valid_to_open=True,
        )
    assert r.write("first") == recorded
    with db.admin() as c:
        assert c.execute("SELECT count(*) FROM ext.definition_binding").fetchone() == (
            1,
        )
        assert c.execute("SELECT count(*) FROM ext.revision").fetchone() == (1,)


def test_archive_requires_an_active_version_and_cannot_reopen_it(registry):
    r = registry
    with pytest.raises(psycopg.Error, match="invalid_definition_transition"):
        r.approve(None, state="archived")
    r.approve(None, state="rejected")
    with pytest.raises(psycopg.Error, match="invalid_definition_transition"):
        r.approve(None, 1, "archived")
    r.approve(None, 1)
    old = r.write("a")
    command = uuid4()
    receipt = r.approve(None, 2, "archived", command)
    assert r.approve(None, 2, "archived", command) == receipt
    with pytest.raises(psycopg.Error, match="invalid_definition_transition"):
        r.approve(None, 3)
    with pytest.raises(psycopg.Error, match="definition_not_approved"):
        r.write("new")
    assert r.write("a") == old
    assert [row["status"] for row in r.reader.history(ASSET.kind)] == [
        "rejected",
        "approved",
        "archived",
    ]


def test_pre_registry_use_is_limited_to_the_previous_owner_and_contract(legacy):
    _upgrade(legacy.migrator_dsn, legacy.database, "0029_catalog_coherence")
    org = make_org(legacy, "prior-owner")
    other = make_org(legacy, "new-owner")
    _install(legacy, ASSET)

    def save(owner, key):
        with legacy.connect("editor", autocommit=True) as conn:
            return put_revision(
                conn,
                owner["roles"]["editor"]["token"],
                owner["org_id"],
                ASSET.kind,
                {"name": key},
                observation_id=owner["prov"]["observation_id"],
                decision_id=owner["prov"]["decision_id"],
                schema_version=1,
                key=key,
                valid_from_open=True,
                valid_to_open=True,
            )

    original = save(org, "historic")
    save(org, "historic-2")
    _upgrade(legacy.migrator_dsn, legacy.database, "head")
    _upgrade(legacy.migrator_dsn, legacy.database, "head")
    with legacy.admin() as conn:
        assert conn.execute(
            "SELECT kind, schema_version FROM ext.pre_registry_usage"
        ).fetchall() == [(ASSET.kind, 1)]
    assert save(org, "historic") == original
    assert save(org, "compatible") != original
    with pytest.raises(psycopg.Error, match="definition_not_approved"):
        save(other, "unreviewed")
    with legacy.connect("reviewer", autocommit=True) as conn:
        registry = Registry(
            conn, org["roles"]["reviewer"]["token"], UUID(str(org["org_id"]))
        )
        registry.review(
            ASSET.kind,
            1,
            0,
            "entity_type",
            "Equipment",
            "rejected",
            {},
            "Owner review",
            uuid4(),
        )
    with pytest.raises(psycopg.Error, match="definition_not_approved"):
        save(org, "after-decision")
    assert save(org, "historic") == original
