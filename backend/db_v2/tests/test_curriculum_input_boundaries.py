"""Synthetic import boundaries on disposable PostgreSQL (INV-CUR-005, INV-CLS-003).

A second form must survive intact or invalidate the entire edition. A model
run needs evidence of the input and model independently of its algorithm.
Exercise real SDK writes both before and after the upgrade. In 0036 only
the projected control text survives, so an old label cannot prove JSON type.
"""

from uuid import uuid4

import psycopg
import pytest
from auth_helpers import seed_provenance
from helpers import run_migrations
from remediation_helpers import make_org
from test_0512_legacy import _upgrade
from test_0512_legacy import legacy as legacy  # noqa: PLC0414
from test_curriculum_career import ControlAdapter, source
from test_curriculum_details import (
    observed as observed,  # noqa: PLC0414 - pytest fixture
)
from test_m3_academic import (
    create_category,
    create_direction,
    create_implementation,
    create_program,
    create_taxonomy,
    create_taxonomy_version,
)

from andromeda_db2.curriculum import CurriculumClient
from andromeda_db2.curriculum.details import DetailsClient


@pytest.mark.parametrize(
    "bad",
    [
        {},
        {"kind": "  "},
        {"kind": "\t"},
        {"kind": {"text": "exam"}},
        {"kind": "\u200b\u00a0\ufeff"},
        {"kind": None},
        {"kind": False},
        {"kind": 0},
        {"kind": ["exam"]},
        {"kind": "exam", "locator": {}},
        {"kind": "exam", "locator": "\t"},
    ],
    ids=[
        "missing",
        "spaces",
        "tab",
        "object",
        "unicode",
        "null",
        "boolean",
        "integer",
        "array",
        "label-location",
        "empty-location",
    ],
)
def test_second_control_is_atomic(imported_db, imported_base, bad):
    org = imported_base["organization_id"]
    token = imported_base["roles"]["importer"]["token"]
    with imported_db.admin() as admin:
        version, cohort = admin.execute(
            "SELECT version_id, admission_year FROM prg.implementation_version "
            "WHERE organization_id=%s LIMIT 1",
            (org,),
        ).fetchone()

    class Forms(ControlAdapter):
        second = bad

        def parse(self, document):
            plans = super().parse(document)
            plans[0]["elements"][0]["terms"][0]["controls"].append(
                {"locator": "W63", **self.second}
            )
            return plans

    adapter = Forms(version, cohort)
    with imported_db.connect("importer", autocommit=True) as conn:
        client = CurriculumClient(conn, token, org)
        with pytest.raises(
            psycopg.errors.InvalidParameterValue, match="invalid_control_form"
        ):
            client.deliver("forms", source("forms"), adapter)
        with imported_db.admin() as admin:
            for table in ("document", "edition", "occurrence", "control"):
                assert not admin.execute(
                    f"SELECT 1 FROM cur.{table} WHERE organization_id=%s", (org,)
                ).fetchone()
        adapter.second = {"kind": "coursework"}
        receipt = client.deliver("forms", source("forms"), adapter)
        assert receipt["status"] == "accepted"
    with imported_db.admin() as admin:
        assert admin.execute(
            "SELECT kind,source_locator FROM cur.control "
            "WHERE edition_id=%s AND locator='63' ORDER BY position",
            (receipt["editions"][0]["id"],),
        ).fetchall() == [("credit", "E63"), ("coursework", "W63")]


def _model_run(imported_db, org, roles, target, writer):
    prov = seed_provenance(imported_db, org, roles, payload=source("plan").payload)
    tax = create_taxonomy(imported_db, org, roles, prov, key="academic-test")
    with imported_db.connect("editor", autocommit=False) as conn:
        version = str(
            create_taxonomy_version(
                imported_db,
                org,
                roles,
                prov,
                connection=conn,
                taxonomy_id=tax,
                digest=target["sha256"],
            )
        )
        cat = str(
            create_category(
                imported_db,
                org,
                roles,
                prov,
                connection=conn,
                version_id=version,
                code="A",
            )
        )

    edition = target["edition"]
    common = {
        "algorithm": "classifier",
        "input_sha256": target["sha256"],
        "review": "synthetic model control",
    }
    event = {
        **common,
        "kind": "classification",
        "action": "accept",
        "sequence": 1,
        "key": f"{edition}:63:{version}:{cat}",
        "edition": edition,
        "plan_locator": "63",
        "taxonomy_version": version,
        "category": cat,
        "review_status": "needs_review",
        "document": target["document"],
        "locator": "63",
    }
    assert writer.edit_catalog(1, [event])["revision"] == 2
    return {
        **common,
        "kind": "run",
        "taxonomy_version_id": version,
        "method_kind": "model",
        "provider_and_model": "synthetic/test-v2/prompt-v1",
        "started_at": "2025-01-01T10:00:00Z",
        "completed_at": "2025-01-01T11:00:00Z",
        "status": "completed",
        "results": [{"sequence": 1}],
    }


@pytest.mark.parametrize("missing", ["input_sha256", "provider_and_model"])
def test_model_run_provenance(observed, imported_db, imported_base, missing):
    clients, target, first = observed
    org, roles = imported_base["organization_id"], imported_base["roles"]
    writer, reader = clients["reviewer"], clients["reader"]
    edition = target["edition"]
    run = _model_run(imported_db, org, roles, target, writer)
    for malformed in (None, {}, False, 0, [], "\ufeff\u200b", " "):
        with pytest.raises(
            (psycopg.IntegrityError, psycopg.errors.InvalidParameterValue)
        ):
            writer.observe(2, **target, evidence={**run, missing: malformed})
    incomplete = run.copy()
    del incomplete[missing]
    with pytest.raises((psycopg.IntegrityError, psycopg.errors.InvalidParameterValue)):
        writer.observe(2, **target, evidence=incomplete)
    assert writer.observe(2, **target, evidence=run)["revision"] == 3
    clients["editor"].publish(3)
    (saved,) = reader.details(edition)["runs"]
    for key in (
        "provider_and_model",
        "method_kind",
        "algorithm",
        "input_sha256",
        "taxonomy_version_id",
    ):
        assert saved[key] == run[key]
    assert saved["results"][0]["run_ref"] == target["observation_id"]
    assert writer.details(edition, release=first)["runs"] == []


def _history(db):
    with db.admin() as root:
        return root.execute("""
            SELECT (SELECT jsonb_agg(to_jsonb(c) ORDER BY locator, position) FROM cur.control c),
                   (SELECT jsonb_agg(to_jsonb(r)) FROM cur.classification_run r),
                   (SELECT jsonb_agg(to_jsonb(s)) FROM cur.classification_run_result s)
        """).fetchone()


@pytest.mark.parametrize(
    "issue",
    [None, "legacy_invalid_control_form", "legacy_missing_classification_model"],
)
def test_populated_curriculum_upgrade(legacy, issue):
    _upgrade(legacy.migrator_dsn, legacy.database, "0036_receipt_contract")
    org = make_org(legacy, "upgrade-control")
    oid, roles = org["org_id"], org["roles"]
    args = legacy, oid, roles, org["prov"]
    direction = create_direction(*args)
    program = create_program(*args, direction_id=direction["entity_id"])
    implementation = create_implementation(*args, program_id=program["entity_id"])

    class HistoricalPlan(ControlAdapter):
        def parse(self, document):
            plans = super().parse(document)
            controls = plans[0]["elements"][0]["terms"][0]["controls"]
            controls.append(
                {
                    "kind": "\t"
                    if issue == "legacy_invalid_control_form"
                    else "экзамен",
                    "locator": None,
                }
            )
            return plans

    with legacy.connect("importer", autocommit=True) as conn:
        importer = CurriculumClient(conn, roles["importer"]["token"], oid)
        receipt = importer.deliver(
            "plan", source("plan"), HistoricalPlan(implementation["version_id"], 2026)
        )
        assert receipt["status"] == "accepted"
    target = {
        "edition": receipt["editions"][0]["id"],
        "document": receipt["document"],
        "sha256": receipt["sha256"],
        "observation_id": str(uuid4()),
    }
    with legacy.connect("reviewer", autocommit=True) as conn:
        writer = DetailsClient(conn, roles["reviewer"]["token"], oid)
        run = _model_run(legacy, oid, roles, target, writer)
        if issue == "legacy_missing_classification_model":
            del run["provider_and_model"]
        assert writer.observe(2, **target, evidence=run)["revision"] == 3
    before = _history(legacy)
    assert all(before)
    outcome = run_migrations(legacy.migrator_dsn, legacy.database, "test")
    if issue is None:
        assert outcome.returncode == 0
    else:
        assert outcome.returncode != 0
        assert issue in outcome.stderr
        with legacy.admin() as root:
            assert root.execute(
                "SELECT version_num FROM db2_meta.alembic_version_db2"
            ).fetchone() == ("0036_receipt_contract",)
    assert _history(legacy) == before


def test_new_delivery_must_recheck_existing_legacy_edition(legacy):
    _upgrade(legacy.migrator_dsn, legacy.database, "0036_receipt_contract")
    org = make_org(legacy, "historical-form")
    oid, roles = org["org_id"], org["roles"]
    args = legacy, oid, roles, org["prov"]
    direction = create_direction(*args)
    program = create_program(*args, direction_id=direction["entity_id"])
    implementation = create_implementation(*args, program_id=program["entity_id"])

    class HistoricalPlan(ControlAdapter):
        def parse(self, document):
            plans = super().parse(document)
            plans[0]["elements"][0]["terms"][0]["controls"].append(
                {"kind": {"label": "exam"}, "locator": "W63"}
            )
            return plans

    def send(key):
        with legacy.connect("importer", autocommit=True) as conn:
            importer = CurriculumClient(conn, roles["importer"]["token"], oid)
            return importer.deliver(
                key, source("plan"), HistoricalPlan(implementation["version_id"], 2026)
            )

    receipt = send("original")
    assert receipt["status"] == "accepted"
    before = _history(legacy)
    _upgrade(legacy.migrator_dsn, legacy.database, "head")
    assert send("original") == dict(receipt, replayed=True)
    with pytest.raises(
        psycopg.errors.InvalidParameterValue, match="invalid_control_form"
    ):
        send("new-delivery")
    assert _history(legacy) == before
    with legacy.admin() as root:
        assert root.execute("SELECT count(*) FROM cur.delivery").fetchone() == (1,)
