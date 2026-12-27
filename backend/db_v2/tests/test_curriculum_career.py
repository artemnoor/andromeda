from concurrent.futures import ThreadPoolExecutor
from copy import deepcopy
from dataclasses import replace
from datetime import UTC, datetime
from hashlib import sha256
from itertools import permutations

import pytest
from helpers import EXPECTED_HEAD
from psycopg.errors import CheckViolation

from andromeda_db2.curriculum import XLSX, BinarySource, CurriculumClient


class ControlAdapter:
    version = "independent-control-v1"

    def __init__(self, academic, cohort):
        self.academic = str(academic)
        self.cohort = cohort

    def parse(self, source):
        def item(locator, group):
            return {
                "locator": locator,
                "kind": "item",
                "scope": "choice",
                "title": locator,
                "block": "B1",
                "choice": group,
                "selectable": True,
                "observation": {"code": "shared"},
                "terms": [
                    {
                        "semester": 6,
                        "control_state": "observed",
                        "controls": [{"kind": "credit", "locator": f"E{locator}"}],
                        "quantities": [
                            {
                                "measure": "practice",
                                "unit": "academic_hour",
                                "state": "known",
                                "value": 0,
                            },
                            {
                                "measure": "credits",
                                "unit": "ECTS",
                                "state": "unavailable",
                                "value": None,
                            },
                        ],
                    }
                ],
            }

        return [
            {
                "plan": "control-plan",
                "cohort": self.cohort,
                "implementation_version": self.academic,
                "coverage": "parsed",
                "groups": [
                    {"key": group, "minimum": 1, "maximum": 1, "locator": group}
                    for group in ("first", "second")
                ],
                "elements": [
                    item("63", "first"),
                    item("64", "first"),
                    item("66", "second"),
                    item("67", "second"),
                ],
            }
        ]


def source(key):
    payload = key.encode()
    return BinarySource(
        source_key=key,
        edition="1",
        publisher="synthetic control",
        media_type=XLSX,
        origin=f"https://example.test/{key}",
        observed_at=datetime(2026, 1, 1, tzinfo=UTC),
        expected_sha256=sha256(payload).hexdigest(),
        payload=payload,
    )


@pytest.mark.usefixtures("imported_db")
def test_choice_career_and_compatibility_history(imported_db, imported_base):
    db = imported_db
    org = imported_base["organization_id"]
    tokens = imported_base["roles"]
    with db.admin() as admin:
        academic, cohort = admin.execute(
            "SELECT version_id,admission_year FROM prg.implementation_version WHERE organization_id=%s LIMIT 1",
            (org,),
        ).fetchone()

    with db.connect("importer", autocommit=True) as conn:
        client = CurriculumClient(conn, tokens["importer"]["token"], org)
        adapter = ControlAdapter(academic, cohort)
        envelope = client.deliver("evidence-before-parse", source("plan"))
        assert envelope["editions"] == []
        delivery = client.deliver("plan", source("plan"), adapter)
        assert client.deliver("evidence-before-parse", source("plan")) == dict(
            envelope, replayed=True
        )
        replay = client.deliver("plan", source("plan"), adapter)
        assert replay == dict(delivery, replayed=True)
        assert (
            client.deliver("plan", source("other"), adapter)["issue"]
            == "delivery_key_conflict"
        )
        evidence = client.deliver(
            "evidence",
            replace(source("evidence"), scope_plan="control-plan", scope_cohort=cohort),
        )
        edition = delivery["editions"][0]["id"]
        assert evidence["status"] == "accepted"

    events = [
        {
            "sequence": 1,
            "key": "requirement",
            "kind": "requirement",
            "action": "accept",
            "review": "independent control",
            "role": "system-analyst",
            "function": "B/01.5",
            "statement": "Requirements elicitation",
            "document": evidence["document"],
            "locator": "standard:3.2.1",
        },
        {
            "sequence": 2,
            "key": "claim",
            "kind": "claim",
            "action": "accept",
            "review": "independent control",
            "requirement_sequence": 1,
            "edition": edition,
            "plan_locator": "66",
            "document": evidence["document"],
            "locator": "p2",
            "extent": "partial",
            "outcome": "Formulate a requirements list",
        },
        {
            "sequence": 3,
            "key": "block",
            "kind": "compatibility",
            "action": "accept",
            "review": "synthetic rule",
            "edition": edition,
            "left_group": "first",
            "left_option": "63",
            "right_group": "second",
            "right_option": "66",
            "verdict": "exclude",
            "document": evidence["document"],
            "locator": "rule:1",
            "synthetic": True,
        },
        {
            "sequence": 4,
            "key": "allow",
            "kind": "compatibility",
            "action": "accept",
            "review": "synthetic rule",
            "edition": edition,
            "left_group": "first",
            "left_option": "64",
            "right_group": "second",
            "right_option": "66",
            "verdict": "allow",
            "document": evidence["document"],
            "locator": "rule:2",
            "synthetic": True,
        },
    ]
    with (
        db.connect("reviewer", autocommit=True) as editorial,
        db.connect("reader", autocommit=True) as reading,
        db.connect("editor", autocommit=True) as publishing,
    ):
        review = CurriculumClient(editorial, tokens["reviewer"]["token"], org)
        reader = CurriculumClient(reading, tokens["reader"]["token"], org)
        publisher = CurriculumClient(publishing, tokens["editor"]["token"], org)
        baseline_revision = reader.answer(plan="control-plan")["revision"]
        active_revision = baseline_revision + 1
        assert review.edit_catalog(baseline_revision, events) == {
            "status": "accepted",
            "revision": active_revision,
            "replayed": False,
        }
        first = publisher.publish(active_revision)["release"]

        def request(first, *second):
            return {
                "document": delivery["document"],
                "cohort": cohort,
                "selection": {"first": [first], "second": list(second)},
            }

        def answer(q, **kwargs):
            direct = reader.answer(plan="control-plan", request=q, **kwargs)
            reverse = reader.answer(role="system-analyst", request=q, **kwargs)
            assert direct == reverse
            return direct["editions"][0] if direct["status"] == "ready" else direct

        for key in ("edition", "organization", "program", "source_sha256"):
            assert (
                answer(request("64", "66") | {key: "outside"})["status"]
                == "invalid_scope"
            )
        assert answer(request("63", "66"))["global_compatibility"] == "known_conflict"
        assert (
            answer(request("63", "66", "67"))["global_compatibility"]
            == "known_conflict"
        )
        allowed = answer(request("64", "66"))
        assert allowed["career"][0]["grounds"][0]["state"] == "reasoned"
        assert allowed["compatibility"][0]["synthetic"] is True
        assert answer(request("64", "67"))["career"][0]["state"] == "no_verified_basis"
        assert answer(request("64", "66", "67"))["career"] == []
        for fields in permutations([("first", []), ("second", ["unknown"])]):
            assert (
                answer(dict(request("64", "66"), selection=dict(fields)))["status"]
                == "invalid"
            )

        for invalid in [True, False, 2.0, "2", None, -1, 2**63]:
            with pytest.raises(ValueError):
                review.edit_catalog(invalid, events)
            damaged = deepcopy(events)
            damaged[0]["sequence"] = invalid
            with pytest.raises(ValueError):
                review.edit_catalog(active_revision, damaged)
        assert review.edit_catalog(active_revision, events)["replayed"]
        withdrawn = {
            "sequence": 5,
            "key": "block",
            "kind": "compatibility",
            "action": "revoke",
            "review": "withdraw fixture",
        }
        assert (
            review.edit_catalog(active_revision, [*events, withdrawn])["revision"]
            == active_revision + 1
        )
        assert answer(request("63", "66"))["status"] == "stale"
        assert publisher.publish(active_revision)["status"] == "stale"
        old = answer(request("63", "66"), release=first)
        assert old["global_compatibility"] == "known_conflict"
        updated = publisher.publish(active_revision + 1)["release"]
        assert updated != first
        after = answer(request("63", "66"))
        assert after["global_compatibility"] == "unverified"
        assert after["career"][0]["grounds"][0]["state"] == "reasoned"
        assert answer(request("63", "66"), release=first) == old

        def update(reason):
            event = {
                "sequence": 6,
                "key": "claim",
                "kind": "claim",
                "action": "revoke",
                "review": reason,
            }
            with db.connect("reviewer", autocommit=True) as conn:
                return CurriculumClient(
                    conn, tokens["reviewer"]["token"], org
                ).edit_catalog(active_revision + 1, [*events, withdrawn, event])

        with ThreadPoolExecutor(max_workers=2) as pool:
            outcomes = list(pool.map(update, ["editor A", "editor B"]))
        assert sorted(item["status"] for item in outcomes) == ["accepted", "stale"]
        assert answer(request("63", "66"))["status"] == "stale"
        assert answer(request("63", "66"), release=first) == old

        new_source = replace(
            source("plan"), edition="2", supersedes=delivery["document"]
        )
        with db.connect("importer", autocommit=True) as conn:
            importer = CurriculumClient(conn, tokens["importer"]["token"], org)
            damaged = replace(new_source, expected_sha256="0" * 64)
            assert (
                importer.deliver("wrong-hash", damaged, adapter)["issue"]
                == "hash_mismatch"
            )
            late = replace(new_source, supersedes=None)
            assert (
                importer.deliver("wrong-predecessor", late, adapter)["issue"]
                == "document_predecessor_mismatch"
            )

            class Correction(ControlAdapter):
                def parse(self, document):
                    return [super().parse(document)[0] | {"supersedes": edition}]

            corrected = importer.deliver(
                "corrected", new_source, Correction(academic, cohort)
            )
            assert corrected["status"] == "accepted"
            assert corrected["editions"][0]["id"] != edition
        last_revision = active_revision + 3
        assert publisher.publish(last_revision)["status"] == "published"
        assert answer(request("63", "66"))["status"] == "invalid_scope"
        assert answer(request("63", "66"), release=first) == old

        with db.connect("importer", autocommit=True) as conn:
            importer = CurriculumClient(conn, tokens["importer"]["token"], org)
            legacy = source("pre-registered")
            old = importer.deliver("old-as-evidence", legacy)
            current = replace(legacy, edition="2", supersedes=old["document"])

            class CurrentAdapter(ControlAdapter):
                predecessor = corrected["editions"][0]["id"]

                def parse(self, document):
                    return [
                        super().parse(document)[0] | {"supersedes": self.predecessor}
                    ]

            current_adapter = CurrentAdapter(academic, cohort)
            current_edition = importer.deliver(
                "current-plan", current, current_adapter
            )["editions"][0]["id"]
            current_adapter.predecessor = current_edition
            with pytest.raises(
                CheckViolation, match="edition_requires_current_document"
            ):
                importer.deliver("late-parse", legacy, current_adapter)
            assert importer.deliver("old-as-evidence", legacy) == dict(
                old, replayed=True
            )


def test_populated_0023_upgrade_preserves_existing_rows(template_cluster):
    import secrets

    import psycopg
    from auth_helpers import create_org_with_provenance
    from conftest import _make_test_database
    from test_remediation_migration_upgrade import _upgrade

    cluster = template_cluster["cluster"]
    name = f"andromeda_db2_test_curriculum_upgrade_{secrets.token_hex(4)}"
    migrated = cluster.bootstrap(name)
    db = _make_test_database(template_cluster, name)
    try:
        _upgrade(migrated["migrator_dsn"], name, "0023_adm_disclosure")
        organization = create_org_with_provenance(db, label="curriculum-upgrade")

        def state():
            with db.admin() as connection:
                return connection.execute(
                    """
                    SELECT (SELECT to_jsonb(o) FROM core.organization o WHERE id=%s),
                           (SELECT to_jsonb(o) FROM prv.observation o WHERE id=%s),
                           (SELECT to_jsonb(o) FROM gov.editorial_decision o WHERE id=%s)
                """,
                    (
                        organization["org_id"],
                        organization["prov"]["observation_id"],
                        organization["prov"]["decision_id"],
                    ),
                ).fetchone()

        before = state()
        assert all(before)
        _upgrade(migrated["migrator_dsn"], name, "head")
        assert state() == before
        with db.admin() as connection:
            assert (
                connection.execute(
                    "SELECT version_num FROM db2_meta.alembic_version_db2"
                ).fetchone()[0]
                == EXPECTED_HEAD
            )
            assert (
                connection.execute("SELECT count(*) FROM cur.edition").fetchone()[0]
                == 0
            )
    finally:
        with psycopg.connect(
            cluster.admin_dsn("postgres"), autocommit=True
        ) as connection:
            from psycopg import sql

            connection.execute(
                sql.SQL("DROP DATABASE {} WITH (FORCE)").format(sql.Identifier(name))
            )
