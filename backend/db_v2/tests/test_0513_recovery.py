"""Artifact binding, legacy retirement and cooperative crash recovery."""

import psycopg
import pytest
from auth_helpers import seed_provenance, setup_org_roles
from psycopg.pq import TransactionStatus
from test_0512_legacy import _upgrade
from test_0512_legacy import legacy as legacy  # noqa: PLC0414
from test_0513_ingest import Intake

from andromeda_db2.adapters.bmstu import BMSTU_ORGANIZATION_ID, import_academic_slice


def claim(c, job, ids, revision="r1", digest="e" * 64):
    return c.execute(
        "select ing.claim_bound_run(%s,%s,'run',%s,%s,%s::uuid[])",
        (job.it, job.oid, revision, digest, ids),
    ).fetchone()[0]


def test_empty_is_not_an_input(db):
    job = Intake(db)
    with (
        db.connect("importer", autocommit=True) as i,
        db.connect("editor", autocommit=True) as e,
    ):
        rid = job.begin(i)["run_id"]
        for obs in (None, job.org["prov"]["observation_id"]):
            with pytest.raises(
                psycopg.errors.CheckViolation, match="input_artifacts_required"
            ):
                job.put(i, rid, 1, obs)
        for report in ({"rows": 1}, {"source_rows_total": 2}, {"canonical_total": 3}):
            with pytest.raises(
                psycopg.errors.CheckViolation, match="input_artifacts_required"
            ):
                job.finish(e, rid, report)
        with pytest.raises(
            psycopg.errors.CheckViolation, match="incompatible_recovery"
        ):
            claim(i, job, [job.org["prov"]["artifact_id"]])
        empty = job.finish(e, rid, {"quarantine": 0, "rows": 0}, "succeeded")
        assert empty["receipt"]["input_artifacts"] is None
        assert job.begin(i) == dict(empty, replayed=True)


def test_claim_recovery_and_exclusion(db):
    job = Intake(db)
    other = seed_provenance(db, job.oid, job.org["roles"], label="outside")
    ids = [job.org["prov"]["artifact_id"], other["artifact_id"]]
    with (
        db.connect("importer", autocommit=True) as rival,
        db.connect("editor", autocommit=True) as e,
    ):
        with db.connect("importer", autocommit=True) as owner:
            first = claim(owner, job, ids)
            rid = first["run_id"]
            before = job.put(owner, rid, 1)
            with pytest.raises(psycopg.errors.LockNotAvailable, match="worker_active"):
                claim(owner, job, ids)
            with pytest.raises(psycopg.errors.LockNotAvailable, match="worker_active"):
                job.finish(e, rid, {"quarantine": 1})
            with pytest.raises(psycopg.errors.ObjectNotInPrerequisiteState):
                claim(rival, job, ids[:1])
            with pytest.raises(psycopg.errors.LockNotAvailable, match="worker_active"):
                claim(rival, job, ids)
            with pytest.raises(psycopg.errors.LockNotAvailable, match="worker_active"):
                job.put(rival, rid, 2)
            with pytest.raises(psycopg.errors.SerializationFailure):
                job.begin(rival)
        # No unlock. The database releases ownership on disconnect.
        for change in ({"revision": "r2"}, {"digest": "d" * 64}):
            with pytest.raises(
                psycopg.errors.CheckViolation, match="incompatible_recovery"
            ):
                claim(rival, job, ids, **change)
        with pytest.raises(
            psycopg.errors.ObjectNotInPrerequisiteState, match="artifact_set_closed"
        ):
            claim(rival, job, ids[:1])
        resumed = claim(rival, job, ids[::-1])
        assert resumed["resumed"] and resumed["run_id"] == rid
        assert job.put(rival, rid, 1) == before
        job.put(rival, rid, 2)
        with e.transaction(), db.connect("importer", autocommit=True) as third:
            e.execute("select ing.prepare_finish(%s,%s,%s)", (job.et, job.oid, rid))
            assert rival.execute(
                "select pg_advisory_unlock(%s::bigint)", (resumed["lock_key"],)
            ).fetchone()[0]
            third.execute("set lock_timeout='200ms'")
            with pytest.raises(psycopg.errors.LockNotAvailable):
                claim(third, job, ids)
            final = job.finish(e, rid, {"quarantine": 2})
        assert claim(rival, job, ids) == dict(final, replayed=True)
        assert sorted(ids) == final["receipt"]["input_artifacts"]


def test_pre_0011_unbound_history(legacy):
    _upgrade(legacy.migrator_dsn, legacy.database, "0010_snapshot")
    job = Intake(legacy)
    with (
        legacy.connect("importer", autocommit=True) as i,
        legacy.connect("editor", autocommit=True) as e,
    ):
        rid = job.begin(i)["run_id"]
        original = job.put(i, rid, 1, None)
        terminal = job.begin(i, "old")["run_id"]
        job.put(i, terminal, 1, None)
        result = job.finish(e, terminal, {"quarantine": 1})
    _upgrade(legacy.migrator_dsn, legacy.database, "head")
    with (
        legacy.connect("importer", autocommit=True) as i,
        legacy.connect("editor", autocommit=True) as e,
    ):
        assert job.begin(i, "old") == dict(result, replayed=True)
        assert job.put(i, rid, 1, None) == original
        with pytest.raises(
            psycopg.errors.CheckViolation, match="input_artifacts_required"
        ):
            job.put(i, rid, 2, None)
        with pytest.raises(
            psycopg.errors.CheckViolation, match="input_artifacts_required"
        ):
            job.finish(e, rid, {"quarantine": 1})
        failed = job.finish(e, rid, {"quarantine": 1}, "failed")
        assert failed["receipt"]["input_artifacts"] is None
        assert job.begin(i) == dict(failed, replayed=True)


def test_pinned_resume_after_committed_quarantine(db):
    roles = setup_org_roles(db, BMSTU_ORGANIZATION_ID)
    with (
        db.connect("importer", autocommit=True) as i,
        db.connect("editor", autocommit=True) as e,
        db.connect("reviewer", autocommit=True) as r,
    ):

        class Interrupted:
            autocommit = True
            closed = False
            info = i.info
            transaction = i.transaction

            def __init__(self, *, break_window=False):
                self.break_window = break_window
                self.window_observations = 0

            def execute(self, sql, params):
                cursor = i.execute(sql, params)
                if (
                    self.break_window
                    and "prv.record_observation" in sql
                    and self.info.transaction_status == TransactionStatus.INTRANS
                ):
                    self.window_observations += 1
                    if self.window_observations == 65:
                        raise RuntimeError("interrupted inside window")
                if "ing.quarantine_row" in sql:
                    raise RuntimeError("interrupted after commit")
                return cursor

        def run(conn):
            return import_academic_slice(
                product_root=None,
                importer_conn=conn,
                importer_token=roles["importer"]["token"],
                editor_conn=e,
                editor_token=roles["editor"]["token"],
                reviewer_conn=r,
                reviewer_token=roles["reviewer"]["token"],
            )

        for conn in (i, e, r):
            with conn.transaction(), pytest.raises(ValueError, match="idle autocommit"):
                run(i)
        r.autocommit = False
        with pytest.raises(ValueError, match="idle autocommit"):
            run(i)
        r.autocommit = True
        with pytest.raises(ValueError, match="dedicated"):
            run(e)
        with pytest.raises(RuntimeError, match="interrupted inside window"):
            run(Interrupted(break_window=True))
        assert i.info.transaction_status == TransactionStatus.IDLE
        with db.admin() as c:
            # One university line and 64 later rows committed. Row 65 was
            # executed but neither its value nor its capture may survive.
            assert c.execute(
                """SELECT count(*), count(*) FILTER (WHERE locator_type='line')
                     FROM prv.observation o JOIN prv.document_fragment f ON f.id=o.fragment_id"""
            ).fetchone() == (67, 65)
            assert c.execute(
                """SELECT count(*) FROM ing.run_effect
                    WHERE relation_name='prv.observation' AND action='INSERT'"""
            ).fetchone() == (67,)
            assert c.execute("SELECT status FROM ing.ingestion_run").fetchall() == [
                ("running",)
            ]
        with pytest.raises(RuntimeError, match="interrupted after commit"):
            run(Interrupted())
        assert not i.execute(
            "select 1 from pg_locks where pid=pg_backend_pid() and locktype='advisory'"
        ).fetchall()
        with db.admin() as c:
            rid, qid = c.execute("select run_id,id from ing.quarantine_item").fetchone()
        result = run(i)
        assert result["resumed"] and result["run_id"] == str(rid)
        assert (
            len(result["quarantine_ids"]) == 21 and str(qid) in result["quarantine_ids"]
        )
        assert result["counts"]["canonical_total"] == 389
        assert len(result["finish_result"]["receipt"]["input_artifacts"]) == 7
        assert run(i)["finish_result"] == result["finish_result"]
        with db.admin() as c:
            assert c.execute("select count(*) from ing.ingestion_run").fetchone() == (
                1,
            )
            assert c.execute("select count(*) from prv.observation").fetchone() == (
                412,
            )
            assert c.execute("select count(*) from prv.claim").fetchone() == (1459,)
            assert c.execute("select count(*) from prv.evidence_link").fetchone() == (
                1459,
            )
            assert c.execute("select count(*) from prv.accepted_fact").fetchone() == (
                1459,
            )


def test_resume_claim_checks_value_shape_and_prior_receipt(db):
    job = Intake(db)
    with db.admin() as c:
        accepted = c.execute(
            """SELECT ac.claim_id FROM prv.accepted_fact f
               JOIN prv.accepted_fact_claim ac ON ac.accepted_fact_id=f.id
               WHERE f.organization_id=%s AND f.predicate='organization.official_name'""",
            (job.oid,),
        ).fetchone()[0]
    with db.connect("importer", autocommit=True) as i:

        def ensure(json_value):
            return i.execute(
                """SELECT prv.ensure_primary_claim(%s,%s,'organization',%s,'organization.official_name',
                   'Audit Organization queue',NULL,NULL,NULL,%s::jsonb,%s,'v1',
                   'queue:organization:organization.official_name')""",
                (
                    job.it,
                    job.oid,
                    job.oid,
                    json_value,
                    job.org["prov"]["observation_id"],
                ),
            ).fetchone()[0]

        assert ensure(None) == accepted
        assert ensure(None) == accepted
        with pytest.raises(psycopg.errors.CheckViolation, match="idempotency_conflict"):
            ensure("null")
