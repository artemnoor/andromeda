"""One immutable result per attempt. All writes use the granted API."""

import psycopg
import pytest
from auth_helpers import seed_provenance
from psycopg.types.json import Jsonb
from remediation_helpers import make_org
from test_0512_legacy import _upgrade
from test_0512_legacy import legacy as legacy  # noqa: PLC0414 - re-export the fixture


class Intake:
    def __init__(self, db):
        self.org = make_org(db, "queue")
        self.oid = self.org["org_id"]
        self.it, self.et = [
            self.org["roles"][k]["token"] for k in ("importer", "editor")
        ]

    def begin(self, conn, key="run", revision="r1"):
        return conn.execute(
            "select ing.begin_ingestion_run(%s,%s,%s,%s,%s)",
            (self.it, self.oid, key, revision, "e" * 64),
        ).fetchone()[0]

    def put(self, conn, rid, line, obs=None):
        return conn.execute(
            """select ing.quarantine_row(%s,%s,%s,'data',%s,'key',
                              'ambiguous','{}',%s)""",
            (self.it, self.oid, rid, line, obs),
        ).fetchone()[0]

    def finish(self, conn, rid, counts, status="partial"):
        return conn.execute(
            "select ing.finish_ingestion_run(%s,%s,%s,%s,%s)",
            (self.et, self.oid, rid, status, Jsonb(counts)),
        ).fetchone()[0]


@pytest.mark.parametrize("status", ["succeeded", "partial", "failed", "conflict"])
def test_terminal_replay(db, status):
    job = Intake(db)
    with (
        db.connect("importer", autocommit=True) as i,
        db.connect("editor", autocommit=True) as e,
    ):
        rid = job.begin(i)["run_id"]
        same = job.put(i, rid, 1)
        for bad in [
            {"quarantine": 0},
            {"quarantined_total": 2},
            {"quarantine_by_family": {}},
            {"quarantine_by_reason": {"ambiguous": 2}},
            {"families": {}},
            {"source_revision": "r2"},
        ]:
            with pytest.raises(psycopg.errors.CheckViolation):
                job.finish(e, rid, bad, status)
        result = job.finish(e, rid, {"quarantine": 1}, status)
        assert result["receipt"]["items"] == 1
        assert same == job.put(i, rid, 1)
        assert result == job.finish(e, rid, {"quarantine": 1}, status)
        with pytest.raises(psycopg.errors.ObjectNotInPrerequisiteState):
            job.put(i, rid, 2)
        with pytest.raises(psycopg.errors.CheckViolation, match="idempotency_conflict"):
            job.finish(e, rid, {"quarantine": 2}, status)
        with pytest.raises(psycopg.errors.CheckViolation, match="idempotency_conflict"):
            job.begin(i, revision="r2")
        assert job.begin(i) == dict(result, replayed=True)
        assert job.begin(i, key="correction", revision="r2")["run_id"] != rid


def test_artifact_scope(db):
    job = Intake(db)
    other = seed_provenance(db, job.oid, job.org["roles"], label="outside")
    foreign = make_org(db, "foreign")["prov"]
    with db.connect("importer", autocommit=True) as i:
        rid = job.begin(i)["run_id"]

        def bind(obj):
            i.execute(
                "select ing.bind_run_artifacts(%s,%s,%s,%s::uuid[])",
                (job.it, job.oid, rid, [obj["artifact_id"]]),
            )

        with pytest.raises(psycopg.errors.CheckViolation):
            bind(foreign)
        bind(job.org["prov"])
        with pytest.raises(psycopg.errors.CheckViolation):
            job.put(i, rid, 1, other["observation_id"])
        with pytest.raises(psycopg.errors.CheckViolation):
            job.put(i, rid, 1)
        job.put(i, rid, 1, job.org["prov"]["observation_id"])
        with pytest.raises(psycopg.errors.ObjectNotInPrerequisiteState):
            bind(other)


def test_finish_lock_and_retry(db):
    job = Intake(db)
    with (
        db.connect("importer", autocommit=True) as i,
        db.connect("editor") as e,
        db.connect("editor", autocommit=True) as rival,
    ):
        rid = job.begin(i)["run_id"]
        i.execute("set lock_timeout='200ms'")
        rival.execute("set lock_timeout='200ms'")
        result = job.finish(e, rid, {"quarantine": 0})
        with pytest.raises(psycopg.errors.LockNotAvailable):
            job.put(i, rid, 1)
        with pytest.raises(psycopg.errors.LockNotAvailable):
            job.finish(rival, rid, {"quarantine": 0})
        e.commit()
        assert result == job.finish(rival, rid, {"quarantine": 0})
        with pytest.raises(psycopg.errors.ObjectNotInPrerequisiteState):
            job.put(i, rid, 1)

        # Reverse the lock order. A committed last row invalidates a stale
        # report. A rolled-back finish must leave the reservation reusable.
        rid = job.begin(i, "inverse")["run_id"]
        with i.transaction():
            job.put(i, rid, 1)
            with pytest.raises(psycopg.errors.LockNotAvailable):
                job.finish(rival, rid, {"quarantine": 0})
        with pytest.raises(
            psycopg.errors.CheckViolation, match="ingestion_count_mismatch"
        ):
            job.finish(rival, rid, {"quarantine": 0})
        initial = job.finish(e, rid, {"quarantine": 1})
        e.rollback()
        assert initial == job.finish(rival, rid, {"quarantine": 1})


def test_repeatable_read_cannot_seal_stale_queue(db):
    job = Intake(db)
    with db.connect("importer", autocommit=True) as i, db.connect("editor") as e:
        rid = job.begin(i)["run_id"]
        e.execute("set transaction isolation level repeatable read")
        e.execute("select pg_current_snapshot()")
        job.put(i, rid, 1)
        with pytest.raises(psycopg.errors.SerializationFailure):
            job.finish(e, rid, {"quarantine": 0})
        e.rollback()
        result = job.finish(e, rid, {"quarantine": 1})
        assert result["receipt"]["items"] == 1


def test_legacy_receipt_drift(legacy):
    _upgrade(legacy.migrator_dsn, legacy.database, "0008_quarantine")
    job = Intake(legacy)
    with (
        legacy.connect("importer", autocommit=True) as i,
        legacy.connect("editor", autocommit=True) as e,
    ):
        clean = job.begin(i, "clean")["run_id"]
        old = job.finish(e, clean, {"quarantine": 0})
        rid = job.begin(i)["run_id"]
        job.put(i, rid, 1)
        original = job.finish(e, rid, {"quarantine": 1})
        job.put(i, rid, 2)  # IA-02 on 0008
    _upgrade(legacy.migrator_dsn, legacy.database, "head")
    with legacy.connect("importer", autocommit=True) as i, legacy.admin() as c:
        assert job.begin(i, "clean") == dict(old, replayed=True)
        with pytest.raises(
            psycopg.errors.CheckViolation, match="ingestion_count_mismatch"
        ):
            job.begin(i)
        assert (
            c.execute(
                "select result from ing.ingestion_run where id=%s", (rid,)
            ).fetchone()[0]
            == original
        )
        assert (
            c.execute(
                "select count(*) from ing.quarantine_item where run_id=%s", (rid,)
            ).fetchone()[0]
            == 2
        )
