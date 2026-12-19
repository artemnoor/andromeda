"""Cross-run isolation, receipts on upgrade and logical business counts."""

import psycopg
import pytest
from auth_helpers import seed_provenance
from test_0512_legacy import legacy as legacy  # noqa: PLC0414
from test_0513_identity import _program, _write
from test_0513_ingest import Intake
from test_0513_intake import campus
from test_m1_foundation import insert_grant
from test_remediation_migration_upgrade import _upgrade

from andromeda_db2.intake import RunWriter, claim_run


def test_command_cannot_target_another_attempt_or_relabel_role(db):
    job = Intake(db)
    with db.admin() as c:
        insert_grant(
            c,
            organization_id=job.oid,
            actor_id=job.org["roles"]["editor"]["actor_id"],
            permission="ingest",
            module_scope="unrestricted",
        )
    with (
        db.connect("importer", autocommit=True) as i,
        db.connect("editor", autocommit=True) as e,
    ):
        a, b = [job.begin_bound(i, k) for k in ("a", "b")]
        writer = RunWriter(i, job.it, job.oid, a, "ingest")
        with pytest.raises(
            psycopg.errors.CheckViolation, match="attachment_run_mismatch"
        ):
            job.put(writer, b, 1)
        job.put(i, b, 1)
        with pytest.raises(
            psycopg.errors.CheckViolation, match="attachment_run_mismatch"
        ):
            job.put(writer, b, 1)
        job.put(writer, a, 1)
        with pytest.raises(psycopg.errors.CheckViolation, match="nested_run_lifecycle"):
            job.finish(RunWriter(e, job.et, job.oid, a, "edit"), b, {})
        with pytest.raises(
            psycopg.errors.InsufficientPrivilege, match="attachment_operation_mismatch"
        ):
            campus(RunWriter(e, job.et, job.oid, a, "ingest"), job)
        job.finish(e, b, {"quarantine": 1})
        result = job.finish(e, a, {"quarantine": 1})
        assert result["receipt"]["effects"]["transactions"] == 1


def test_replay_claim_that_only_added_a_link(db):
    job = Intake(db)
    with (
        db.connect("importer", autocommit=True) as i,
        db.connect("editor", autocommit=True) as e,
    ):
        args = (job.it, job.oid, job.oid, job.org["prov"]["observation_id"])
        cid = i.execute(
            """SELECT prv.record_claim(%s,%s,'organization',%s,'organization.official_name',
               'candidate',NULL,NULL,NULL,NULL,'known',%s,'v1')""",
            args,
        ).fetchone()[0]
        sql = """SELECT prv.ensure_primary_claim(%s,%s,'organization',%s,
                 'organization.official_name','candidate',NULL,NULL,NULL,NULL,%s,'v1',
                 'receipt-without-link')"""
        assert i.execute(sql, args).fetchone()[0] == cid
        rid = job.begin_bound(i)
        writer = RunWriter(i, job.it, job.oid, rid, "ingest")
        assert writer.execute(sql, args).fetchone()[0] == cid
        result = job.finish(
            e,
            rid,
            {"provenance": {"claims": 1, "evidence_links": 1, "accepted_facts": 0}},
        )
        proof = result["receipt"]["effects"]
        assert proof["mutations"] == 0 and proof["reuses"] == 2


def test_receipts_do_not_bleed_across_sibling_calls(db):
    job = Intake(db)
    other = seed_provenance(db, job.oid, job.org["roles"], label="outside")
    with (
        db.connect("importer", autocommit=True) as i,
        db.connect("editor", autocommit=True) as e,
    ):
        with e.transaction():
            first = campus(e, job, "one")
            campus(e, job, "two", other)
        rid = job.begin_bound(i)
        writer = RunWriter(e, job.et, job.oid, rid, "edit")
        assert campus(writer, job, "one") == first
        with pytest.raises(psycopg.errors.CheckViolation, match="effect_artifact"):
            campus(writer, job, "two", other)
        for key in [
            "external_identifiers",
            "relations",
            "implementation_units",
            "implementation_campus_links",
            "site_relations",
            "unknown_admin_relations",
        ]:
            with pytest.raises(psycopg.errors.CheckViolation, match="effect_mismatch"):
                job.finish(e, rid, {key: 1})
        proof = job.finish(e, rid, {"canonical_total": 1, "parser_notes": 7})[
            "receipt"
        ]["effects"]
        assert proof["adapter_assertion_keys"] == ["parser_notes"]
        assert proof["by_table"] == {"core.campus_version": {"REUSE": 1}}


def test_pre_upgrade_split_receipt_rechecks_the_input(legacy):
    _upgrade(legacy.migrator_dsn, legacy.database, "0011_hardening")
    args, _, org = _program(legacy)
    with legacy.connect("editor", autocommit=True) as e:
        initial = _write(e, args)
    with legacy.admin() as c:
        art = c.execute(
            "SELECT artifact_id FROM prv.observation WHERE id=%s", (args["obs"],)
        ).fetchone()[0]
    _upgrade(legacy.migrator_dsn, legacy.database, "head")
    with (
        legacy.connect("importer", autocommit=True) as i,
        legacy.connect("editor", autocommit=True) as e,
    ):

        def acquire(key, artifact):
            return claim_run(
                i,
                org["roles"]["importer"]["token"],
                args["oid"],
                key,
                "r1",
                "e" * 64,
                [artifact],
            )

        with (
            acquire("wrong", org["prov"]["artifact_id"]) as run,
            pytest.raises(psycopg.errors.CheckViolation, match="effect_artifact"),
            run.writer(e, args["token"], "edit").transaction() as bound,
        ):
            _write(bound, args)
        with acquire("right", art) as run:
            with run.writer(e, args["token"], "edit").transaction() as bound:
                assert _write(bound, args) == initial
            proof = run.finish(e, args["token"], "succeeded", {"canonical_total": 1})[
                "receipt"
            ]["effects"]
            assert proof["mutations"] == 0 and proof["by_table"][
                "prg.program_version"
            ] == {"REUSE": 1}
