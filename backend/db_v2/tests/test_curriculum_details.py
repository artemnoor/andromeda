"""Synthetic negative controls against the disposable imported template."""

from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
from dataclasses import replace
from uuid import uuid4

import psycopg
import pytest
from auth_helpers import seed_provenance
from test_curriculum_career import ControlAdapter, source
from test_m3_academic import create_category, create_taxonomy, create_taxonomy_version

from andromeda_db2.curriculum.details import DetailsClient


class TwoBlocks(ControlAdapter):
    def parse(self, material):
        editions = super().parse(material)
        editions[0]["elements"][-1]["block"] = "B2"
        return editions


@pytest.fixture
def observed(imported_db, imported_base):
    db = imported_db
    org = imported_base["organization_id"]
    tokens = imported_base["roles"]
    with db.admin() as admin:
        academic, cohort = admin.execute(
            "SELECT version_id, admission_year FROM prg.implementation_version WHERE organization_id=%s LIMIT 1",
            (org,),
        ).fetchone()
    with ExitStack() as stack:
        clients = {
            k: DetailsClient(
                stack.enter_context(db.connect(k, autocommit=True)),
                tokens[k]["token"],
                org,
            )
            for k in ("importer", "reader", "reviewer", "editor")
        }
        receipt = clients["importer"].deliver(
            "plan", source("plan"), TwoBlocks(academic, cohort)
        )
        target = {
            "edition": receipt["editions"][0]["id"],
            "document": receipt["document"],
            "sha256": receipt["sha256"],
            "observation_id": str(uuid4()),
        }
        first = clients["editor"].publish(1)["release"]
        yield clients, target, first


def snapshot():
    return {
        "kind": "snapshot",
        "review": "independent fixture",
        "choice_groups": [
            {"group_key": "first", "source_locator": "first", "name": "Electives I"}
        ],
        "title": "Plan",
        "title_locator": "A1",
        "blocks": [
            {
                "block_key": "B2",
                "block_kind": "practice",
                "name": "Practice",
                "parent_key": "B1",
                "ordinal": 1,
                "source_locator": "A3",
            },
            {
                "block_key": "B1",
                "block_kind": "other",
                "name": "Block",
                "ordinal": 1,
                "source_locator": "A2",
            },
        ],
        "components": [
            {
                "locator": "63",
                "ordinal": 1,
                "component_kind": "discipline",
                "identity_status": "unique",
                "discipline_id": str(uuid4()),
                "canonical_name": "Course",
                "discipline_kind": "discipline",
                "identity_basis": "review",
                "basis_ref": "decision:12",
            },
            {
                "locator": "64",
                "ordinal": 2,
                "component_kind": "discipline",
                "identity_status": "ambiguous",
            },
        ],
    }


def test_append_only_details(observed):
    clients, target, first = observed
    writer, reader = clients["reviewer"], clients["reader"]
    edition = target["edition"]
    empty = reader.details(edition)
    assert empty["snapshot"] is None
    original = reader.answer(plan="control-plan")["editions"][0]["choice_groups"]
    assert all("name" not in g for g in original)
    data = snapshot()
    receipt = writer.observe(1, **target, evidence=data)
    assert receipt["revision"] == 2 and not receipt["replayed"]
    assert writer.observe(1, **target, evidence=data) == dict(receipt, replayed=True)
    assert reader.details(edition)["status"] == "stale"
    assert writer.details(edition, release=first) == empty
    second = clients["editor"].publish(2)["release"]
    current = reader.details(edition)
    assert current["release"] == second
    s = current["snapshot"]
    assert s["observation_id"] == target["observation_id"]
    assert s["blocks"][1]["parent_key"] == "B1"
    assert s["choice_groups"] == data["choice_groups"]
    assert s["components"][0]["identity"]["canonical_name"] == "Course"
    assert s["components"][1]["identity"] is None
    groups = reader.answer(plan="control-plan")["editions"][0]["choice_groups"]
    assert sorted(x for g in groups for x in g["options"]) == ["63", "64", "66", "67"]
    assert groups == [
        dict(original[0], name="Electives I", source_locator="first"),
        original[1],
    ]
    assert reader.answer(role="control-role")["editions"][0]["choice_groups"] == groups
    assert (
        reader.answer(plan="control-plan", release=second)["editions"][0][
            "choice_groups"
        ]
        == original
    )
    with pytest.raises(psycopg.Error, match="immutable_detail_conflict"):
        writer.observe(2, **target, evidence=dict(data, title="tamper"))
    newer = dict(target, observation_id=uuid4())
    data["components"][0]["canonical_name"] = "tamper"
    with pytest.raises(psycopg.Error, match="discipline_identity_conflict"):
        writer.observe(2, **newer, evidence=data)
    writer.observe(
        2,
        **newer,
        evidence={
            "kind": "snapshot",
            "review": "withdraw",
            "blocks": [],
            "components": [],
        },
    )
    clients["editor"].publish(3)
    assert reader.details(edition)["snapshot"]["components"] == []
    assert reader.details(edition)["snapshot"]["choice_groups"] == []
    assert (
        reader.answer(plan="control-plan")["editions"][0]["choice_groups"] == original
    )
    assert writer.details(edition, release=second) == current
    assert writer.details(edition, release=first) == empty
    assert writer.details(edition, release=uuid4())["status"] == "unavailable"


def test_invalid_observations_and_authorization(observed, imported_db, imported_base):
    clients, target, first = observed
    writer, reader = clients["reviewer"], clients["reader"]
    data = snapshot()
    for change in (
        {"edition": uuid4()},
        {"document": uuid4()},
        {"sha256": "0" * 64},
    ):
        with pytest.raises(psycopg.Error, match="invalid_detail_edition"):
            writer.observe(1, **dict(target, **change), evidence=data)
    with pytest.raises(psycopg.errors.InsufficientPrivilege):
        reader.observe(1, **target, evidence=data)
    with pytest.raises(psycopg.errors.InsufficientPrivilege):
        reader.details(target["edition"], release=first)
    with imported_db.connect("reviewer", autocommit=True) as conn:
        with pytest.raises(psycopg.errors.InsufficientPrivilege):
            conn.execute("SELECT * FROM cur.edition_detail")
        bad_token = DetailsClient(
            conn,
            imported_base["roles"]["reader"]["token"],
            imported_base["organization_id"],
        )
        with pytest.raises(psycopg.Error):
            bad_token.observe(1, **target, evidence=data)
        with pytest.raises(psycopg.Error):
            bad_token.details(target["edition"], release=first)
        with pytest.raises(psycopg.errors.InsufficientPrivilege):
            conn.execute("SELECT cur.record_snapshot(NULL,NULL,NULL,'{}'::jsonb)")
        foreign = DetailsClient(
            conn, imported_base["roles"]["reviewer"]["token"], uuid4()
        )
        with pytest.raises(psycopg.Error):
            foreign.observe(1, **target, evidence=data)
    with pytest.raises(psycopg.errors.InsufficientPrivilege):
        writer.answer(plan="control-plan")
    with imported_db.connect("reader", autocommit=True) as conn:
        with pytest.raises(psycopg.errors.InsufficientPrivilege):
            conn.execute("SELECT cur.choice_details(NULL,NULL,NULL)")
        with pytest.raises(psycopg.errors.InsufficientPrivilege):
            conn.execute("SELECT * FROM cur.choice_group_detail")
    b, top = data["blocks"]
    g = data["choice_groups"][0]
    c = data["components"][0]
    for invalid in (
        {"title": False},
        {"choice_groups": [dict(g, group_key="other")]},
        {"choice_groups": [dict(g, source_locator="second")]},
        {"choice_groups": [dict(g, source_locator="")]},
        {"choice_groups": [dict(g, name="\u200b\u00a0")]},
        {"choice_groups": [dict(g, name=12)]},
        {"choice_groups": [dict(g, minimum=1)]},
        {"choice_groups": [g, g]},
        {"title": " "},
        {"blocks": [dict(top, parent_key="B2"), b]},
        {"blocks": [dict(b, parent_key="absent")]},
        {"blocks": [dict(top, ordinal=True)]},
        {"blocks": [dict(top, block_kind="invented")]},
        {"blocks": [dict(top, block_key="absent")]},
        {"components": [dict(c, identity_status="ambiguous")]},
        {"components": [dict(c, locator="missing")]},
        {"components": [dict(c, basis_ref=c["canonical_name"])]},
        {"components": [dict(c, identity_basis="name")]},
        {"components": [dict(c, ordinal="1")]},
        {"components": [c, c]},
        {"components": [dict(c, review_status="approved")]},
    ):
        with pytest.raises(psycopg.Error):
            writer.observe(1, **target, evidence=dict(data, **invalid))
    assert reader.details(target["edition"])["release"] == first
    assert not writer.observe(1, **target, evidence=data)["replayed"]


def test_concurrent_details(observed, imported_db, imported_base):
    clients, target, _ = observed

    def write(i):
        with imported_db.connect("reviewer", autocommit=True) as conn:
            writer = DetailsClient(
                conn,
                imported_base["roles"]["reviewer"]["token"],
                imported_base["organization_id"],
            )
            return writer.observe(
                1,
                **dict(target, observation_id=uuid4()),
                evidence=dict(snapshot(), title=str(i)),
            )

    with ThreadPoolExecutor(max_workers=2) as pool:
        results = list(pool.map(write, [0, 1]))
    assert sorted(r["status"] for r in results) == ["recorded", "stale"]
    clients["editor"].publish(2)
    assert clients["reader"].details(target["edition"])["snapshot"]["title"] == str(
        next(i for i, r in enumerate(results) if r["status"] == "recorded")
    )


def test_run_is_not_approval(observed, imported_db, imported_base):
    org, roles = imported_base["organization_id"], imported_base["roles"]
    prov = seed_provenance(imported_db, org, roles, payload=source("plan").payload)
    tax = create_taxonomy(imported_db, org, roles, prov, key="academic-test")
    with imported_db.connect("editor", autocommit=False) as conn:
        version = str(
            create_taxonomy_version(
                imported_db, org, roles, prov, connection=conn, taxonomy_id=tax, digest=source("plan").sha256
            )
        )
        cat = str(
            create_category(imported_db, org, roles, prov, connection=conn, version_id=version, code="A")
        )
    clients, target, first = observed
    writer, reader = clients["reviewer"], clients["reader"]
    edition = target["edition"]
    event = {
        "kind": "classification",
        "action": "accept",
        "sequence": 1,
        "key": f"{edition}:63:{version}:{cat}",
        "edition": edition,
        "plan_locator": "63",
        "taxonomy_version": version,
        "category": cat,
        "algorithm": "rule-1",
        "input_sha256": target["sha256"],
        "review_status": "needs_review",
        "document": target["document"],
        "locator": "63",
        "review": "synthetic control",
    }
    assert writer.edit_catalog(1, [event])["revision"] == 2
    run = {
        "kind": "run",
        "review": "synthetic control",
        "taxonomy_version_id": version,
        "method_kind": "rule",
        "algorithm": "rule-1",
        "input_sha256": target["sha256"],
        "started_at": "2025-01-01T10:00:00Z",
        "completed_at": "2025-01-01T11:00:00Z",
        "status": "completed",
        "results": [{"sequence": 1, "confidence": "0.00000"}],
        "cost_amount": "0",
        "cost_currency": "RUB",
    }
    for invalid in (
        {"results": [{"sequence": 99}]},
        {"results": [{"sequence": 1}, {"sequence": 1}]},
        {"results": [{"sequence": "1"}]},
        {"results": [{"sequence": 1, "input_sha256": "0" * 64}]},
        {"results": [{"sequence": 1, "confidence": "NaN"}]},
        {"results": [{"sequence": 1, "confidence": "1.00001"}]},
        {"results": []},
        {"cost_currency": "rub"},
        {"cost_amount": "Infinity"},
        {"cost_amount": "-1"},
        {"cost_amount": "0.000000001"},
        {"status": "failed"},
        {"status": "cancelled"},
        {"algorithm": "different"},
        {"input_sha256": "0" * 64},
        {"taxonomy_version_id": str(uuid4())},
        {"method_kind": "other"},
        {"started_at": "2025-01-01"},
        {"completed_at": "2025-01-01T09:00:00Z"},
        {"started_at": "infinity"},
        {"review_status": "approved"},
    ):
        with pytest.raises(psycopg.Error):
            writer.observe(2, **target, evidence=dict(run, **invalid))
    receipt = writer.observe(2, **target, evidence=run)
    assert receipt["revision"] == 3
    assert writer.observe(2, **target, evidence=run) == dict(receipt, replayed=True)
    with pytest.raises(psycopg.errors.UniqueViolation):
        writer.observe(3, **dict(target, observation_id=uuid4()), evidence=run)
    second = clients["editor"].publish(3)["release"]
    current = reader.details(edition)
    assert current["runs"][0]["cost_amount"] == "0.00000000"
    assert current["runs"][0]["results"] == [
        {
            "sequence": 1,
            "run_ref": target["observation_id"],
            "plan_locator": "63",
            "category_id": cat,
            "input_sha256": target["sha256"],
            "confidence": "0.00000",
            "review_status": "needs_review",
        }
    ]
    assert writer.details(edition, release=first)["runs"] == []
    journal = [
        event,
        {
            "sequence": 2,
            "kind": "classification",
            "action": "revoke",
            "key": event["key"],
            "review": "withdraw",
        },
    ]
    writer.edit_catalog(3, journal)
    assert reader.details(edition)["status"] == "stale"
    newer = dict(target, observation_id=uuid4())
    with pytest.raises(psycopg.Error, match="classification_run_mismatch"):
        writer.observe(4, **newer, evidence=run)
    failed = dict(run, status="failed", results=[])
    del failed["cost_amount"]
    with pytest.raises(psycopg.errors.CheckViolation):
        writer.observe(4, **newer, evidence=failed)
    del failed["cost_currency"]
    writer.observe(4, **newer, evidence=failed)
    third = clients["editor"].publish(5)["release"]
    assert reader.details(edition)["runs"] == []
    assert writer.details(edition, release=second) == current
    failed_run = writer.details(edition, release=third)["runs"][0]
    assert failed_run["status"] == "failed" and failed_run["cost_amount"] is None


def test_replacement_does_not_inherit_details(observed):
    clients, target, _ = observed
    writer, reader = clients["reviewer"], clients["reader"]
    body = snapshot()
    receipt = writer.observe(1, **target, evidence=body)
    approved = clients["editor"].publish(2)["release"]
    current = reader.details(target["edition"])
    replacement = replace(
        source("revision"),
        source_key="plan",
        edition="2",
        supersedes=target["document"],
    )
    newer = clients["importer"].deliver("revision", replacement)
    assert newer["status"] == "accepted" and not newer["editions"]
    assert reader.details(target["edition"])["status"] == "stale"
    assert reader.answer(plan="control-plan")["status"] == "stale"
    clients["editor"].publish(3)
    assert reader.details(target["edition"])["status"] == "unavailable"
    assert reader.answer(plan="control-plan")["editions"] == []
    assert writer.details(target["edition"], release=approved) == current
    assert writer.observe(1, **target, evidence=body) == dict(receipt, replayed=True)
    for overrides in ({}, {"document": newer["document"], "sha256": newer["sha256"]}):
        with pytest.raises(psycopg.Error, match="invalid_detail_edition"):
            writer.observe(
                3, **dict(target, observation_id=uuid4(), **overrides), evidence=body
            )
    assert reader.details(target["edition"])["status"] == "unavailable"
