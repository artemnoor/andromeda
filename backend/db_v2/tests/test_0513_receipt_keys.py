"""One primary claim has one selected primary link per command."""

from uuid import UUID

import psycopg
import pytest
from test_0512_legacy import legacy as legacy  # noqa: PLC0414
from test_0513_ingest import Intake
from test_remediation_migration_upgrade import _upgrade

from andromeda_db2.intake import RunWriter

# Fix the order of the UUIDs only. Application roles still call the real writers.
FIRST = UUID("f0000000-0000-4000-8000-000000000001")
SECOND = UUID("10000000-0000-4000-8000-000000000002")


def _link_id(db, key):
    from psycopg import sql

    with db.admin() as c:
        c.execute(
            sql.SQL(
                "ALTER TABLE prv.evidence_link ALTER COLUMN id SET DEFAULT {}"
            ).format(sql.Literal(key))
        )


def _claim(job, conn):
    return conn.execute(
        """SELECT prv.record_claim(%s,%s,'organization',%s,'organization.official_name',
           'candidate',NULL,NULL,NULL,NULL,'known',%s,'v1')""",
        (job.it, job.oid, job.oid, job.org["prov"]["observation_id"]),
    ).fetchone()[0]


def _issue(job, conn, key):
    return conn.execute(
        """SELECT prv.ensure_primary_claim(%s,%s,'organization',%s,
           'organization.official_name','candidate',NULL,NULL,NULL,NULL,%s,'v1',%s)""",
        (job.it, job.oid, job.oid, job.org["prov"]["observation_id"], key),
    ).fetchone()[0]


def _link(job, conn, cid):
    return conn.execute(
        """SELECT prv.link_evidence(%s,%s,%s,%s,NULL,'supports','primary',NULL,'available')""",
        (job.it, job.oid, cid, job.org["prov"]["observation_id"]),
    ).fetchone()[0]


def _verify(job, db, e, rid, *, created_claim=False, link=FIRST):
    counts = {"provenance": {"claims": 1, "evidence_links": 1, "accepted_facts": 0}}
    result = job.finish(e, rid, counts)
    assert job.finish(e, rid, counts) == result
    proof = result["receipt"]["effects"]
    assert proof["mutations"] == 0 and proof["reuses"] == 2 + int(created_claim)
    with db.admin() as c:
        assert c.execute(
            """SELECT (row_key->>'id')::uuid FROM ing.run_effect
               JOIN ing.run_command USING(transaction_id)
               WHERE run_id=%s AND relation_name='prv.evidence_link'""",
            (rid,),
        ).fetchall() == [(link,)]


@pytest.mark.parametrize("existing", ["claim", "both", "none"])
def test_primary_evidence_replay_keeps_the_selected_link(db, existing):
    job = Intake(db)
    with (
        db.connect("importer", autocommit=True) as i,
        db.connect("editor", autocommit=True) as e,
    ):
        _link_id(db, FIRST)
        if existing != "none":
            prior = _claim(job, i)
            if existing == "both":
                assert _link(job, i, prior) == FIRST
        cid = _issue(job, i, "original")
        if existing != "none":
            assert cid == prior
        _link_id(db, SECOND)
        assert _link(job, i, cid) == SECOND
        rid = job.begin_bound(i)
        writer = RunWriter(i, job.it, job.oid, rid, "ingest")
        assert _issue(job, writer, "original") == cid
        _verify(job, db, e, rid, created_claim=existing == "none")


def test_previous_primary_receipts_are_not_rewritten_or_guessed(legacy):
    _upgrade(legacy.migrator_dsn, legacy.database, "0014_manifest")
    job = Intake(legacy)
    with legacy.connect("importer", autocommit=True) as i:
        _link_id(legacy, FIRST)
        cid = _claim(job, i)
        assert _issue(job, i, "picked") == cid
        assert _issue(job, i, "unrecorded") == cid
        _link_id(legacy, SECOND)
        assert _link(job, i, cid) == SECOND

    def snapshot():
        with legacy.admin() as c:
            return c.execute(
                """SELECT idempotency_key, result_json, effect_refs FROM ing.idempotency_record
                   WHERE scope LIKE 'primary_claim:%' ORDER BY idempotency_key"""
            ).fetchall()

    initial = snapshot()
    assert initial[-1][-1] == [] and len(initial[0][-1]) == 1
    _upgrade(legacy.migrator_dsn, legacy.database, "head")
    with (
        legacy.connect("importer", autocommit=True) as i,
        legacy.connect("editor", autocommit=True) as e,
    ):
        assert _issue(job, i, "unrecorded") == cid
        rid = job.begin_bound(i)
        writer = RunWriter(i, job.it, job.oid, rid, "ingest")
        with pytest.raises(
            psycopg.errors.CheckViolation, match="ambiguous_primary_evidence"
        ):
            _issue(job, writer, "unrecorded")
        assert _issue(job, writer, "picked") == cid
        _verify(job, legacy, e, rid)
        assert snapshot() == initial
