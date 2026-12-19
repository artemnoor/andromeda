"""Attached import transactions, replay, immutable effects, and recovery."""

import uuid

import psycopg
import pytest
from auth_helpers import seed_provenance, setup_org_roles
from test_0512_legacy import _upgrade
from test_0512_legacy import legacy as legacy  # noqa: PLC0414
from test_0513_ingest import Intake
from test_0513_recovery import claim

from andromeda_db2.intake import RunWriter, claim_run


def campus(conn, job, key="case", prov=None):
    prov = prov or job.org["prov"]
    return conn.execute(
        """SELECT core.create_campus(%s,%s,'A','known','A','A',
           NULL,NULL,'active',NULL,NULL,false,false,%s,%s,%s)""",
        (job.et, job.oid, prov["observation_id"], prov["decision_id"], key),
    ).fetchone()[0]


def attach(conn, job, rid):
    conn.execute("select ing.attach_run(%s,%s,%s,'edit',null)", (job.et, job.oid, rid))


def test_physical_effects_and_distinct_input_count(db):
    job = Intake(db)
    with (
        db.connect("importer", autocommit=True) as i,
        db.connect("editor", autocommit=True) as e,
        db.admin() as c,
    ):
        rid = job.begin_bound(i)
        for lie in (
            {"canonical_total": 999},
            {"provenance": {"claims": 123}},
            {"effects": {}},
            {"source_rows_total": 999},
            {"observations_total": 1},
            {"families": {"test": {"quarantined": 0, "canonical": 1}}},
        ):
            with pytest.raises(psycopg.errors.CheckViolation, match="effect_mismatch"):
                job.finish(e, rid, lie, "succeeded")

        # A manual edit, even with the same input and a spoofed GUC, is not
        # an effect of this run. An empty attached command proves no write.
        e.execute("select set_config('ing.run_id',%s,false)", (rid,))
        campus(e, job, "manual")
        empty = RunWriter(e, job.et, job.oid, rid, "edit")
        empty.execute("SELECT 1", ())
        done = job.finish(e, rid, {"canonical_total": 0}, "succeeded")
        proof = done["receipt"]["effects"]
        assert proof["mutations"] == 0 and proof["unchanged"] == 1
        assert proof["by_table"] == {}
        assert job.begin(i) == dict(done, replayed=True)
        with pytest.raises(psycopg.errors.ObjectNotInPrerequisiteState):
            campus(empty, job)

        rid = job.begin_bound(i, "bound")
        writer = RunWriter(e, job.et, job.oid, rid, "edit")
        result = campus(writer, job)
        assert campus(writer, job) == result
        campus(writer, job, "two")
        with pytest.raises(psycopg.errors.CheckViolation, match="effect_mismatch"):
            job.finish(e, rid, {"canonical_total": 0})
        done = job.finish(e, rid, {"canonical_total": 1})
        proof = done["receipt"]["effects"]
        assert proof["mutations"] == 6 and proof["unchanged"] == 1
        assert proof["by_table"]["core.campus_version"] == {"INSERT": 2, "REUSE": 1}
        assert done == job.finish(e, rid, {"canonical_total": 1})
        assert c.execute(
            """select count(*) from ing.run_command rc join ing.run_effect re using(transaction_id)
                join core.campus_version cv on cv.version_id=(re.row_key->>'version_id')::uuid
                    and cv.observation_id=re.observation_id
                join prv.observation o on o.id=cv.observation_id and o.artifact_id=re.artifact_id
                where rc.run_id=%s and re.relation_name='core.campus_version'
                  and rc.actor_id=%s and re.row_digest=prv.json_digest(ing._snapshot(cv))""",
            (rid, job.org["roles"]["editor"]["actor_id"]),
        ).fetchone() == (3,)
        for table in ("ing.run_command", "ing.run_effect"):
            with pytest.raises(psycopg.errors.InsufficientPrivilege):
                e.execute("delete from " + table)
            with pytest.raises(psycopg.Error), c.transaction():
                c.execute("delete from " + table)


def test_no_cross_run_artifact_or_ticket(db):
    job = Intake(db)
    other = seed_provenance(db, job.oid, job.org["roles"], label="outside")
    ids = [job.org["prov"]["artifact_id"]]
    with (
        db.connect("importer", autocommit=True) as i,
        db.connect("editor", autocommit=True) as e,
    ):
        info = claim(i, job, ids)
        rid = info["run_id"]

        def writer(ticket):
            return RunWriter(e, job.et, job.oid, rid, "edit", ticket)

        for bad in (None, str(uuid.uuid4())):
            with pytest.raises(psycopg.errors.InsufficientPrivilege):
                campus(writer(bad), job)
        second = setup_org_roles(db, job.oid)
        forged = RunWriter(
            e, second["editor"]["token"], job.oid, rid, "edit", info["ticket"]
        )
        with pytest.raises(
            psycopg.errors.InsufficientPrivilege, match="actor_mismatch"
        ):
            campus(forged, job)
        old = writer(info["ticket"])
        assert info["ticket"] not in repr(old) and job.et not in repr(old)
        with pytest.raises(psycopg.errors.CheckViolation, match="effect_artifact"):
            campus(old, job, "outside", other)
        campus(e, job, "outside", other)
        with pytest.raises(psycopg.errors.CheckViolation, match="effect_artifact"):
            campus(old, job, "outside", other)
        i.execute("select pg_advisory_unlock(%s::bigint)", (info["lock_key"],))
        with pytest.raises(psycopg.errors.InsufficientPrivilege):
            campus(old, job)
        resumed = claim(i, job, ids)
        with pytest.raises(psycopg.errors.InsufficientPrivilege):
            campus(old, job)
        campus(writer(resumed["ticket"]), job)
        i.execute("select pg_advisory_unlock(%s::bigint)", (resumed["lock_key"],))
        result = job.finish(e, rid, {"canonical_total": 1})
        assert result["receipt"]["effects"]["transactions"] == 1
        assert "ticket" not in repr(result)


def test_effect_transaction_and_finish_serialization(db):
    job = Intake(db)
    with (
        db.connect("importer", autocommit=True) as i,
        db.connect("editor", autocommit=True) as e,
        db.connect("editor", autocommit=True) as rival,
    ):
        unbound = job.begin(i, "empty")["run_id"]
        with pytest.raises(
            psycopg.errors.CheckViolation, match="input_artifacts_required"
        ):
            attach(e, job, unbound)
        rid = job.begin_bound(i)
        rival.execute("set lock_timeout='250ms'")
        with e.transaction(force_rollback=True):
            attach(e, job, rid)
            campus(e, job)
            with pytest.raises(psycopg.errors.LockNotAvailable):
                job.finish(rival, rid, {})
        with pytest.raises(psycopg.errors.SerializationFailure), rival.transaction():
            rival.execute("set transaction isolation level repeatable read")
            rival.execute("select pg_current_snapshot()")
            with e.transaction():
                attach(e, job, rid)
                campus(e, job)
            job.finish(rival, rid, {})
        with e.transaction():
            attach(e, job, rid)
            result = job.finish(e, rid, {"canonical_total": 1})
            assert result["receipt"]["effects"]["transactions"] == 2
            with (
                pytest.raises(psycopg.errors.ObjectNotInPrerequisiteState),
                e.transaction(),
            ):
                campus(e, job, "late")
        assert job.begin(i) == dict(result, replayed=True)


def test_bundle_transaction_coverage(imported_db, imported_base):
    report = imported_base["report"]
    receipt = report["finish_result"]["receipt"]
    proof = receipt["effects"]
    assert proof["distinct_inputs"] == {
        "canonical_total": 389,
        "provenance": {"claims": 1459, "evidence_links": 1459, "accepted_facts": 1459},
    }
    assert proof["by_table"]["prv.observation"] == {"INSERT": 412}
    assert proof["by_table"]["gov.editorial_decision"] == {"INSERT": 1}
    with imported_db.admin() as c:
        assert c.execute(
            """select count(distinct rc.operation), count(distinct rc.actor_id),
                      count(*) filter(where re.artifact_id is not null and
                          not re.artifact_id=any(r.input_artifacts))
                 from ing.run_command rc join ing.run_effect re using(transaction_id)
                 join ing.ingestion_run r on r.id=rc.run_id where r.id=%s""",
            (report["run_id"],),
        ).fetchone() == (3, 3, 0)
        assert c.execute(
            """select count(*) from ing.run_effect e
              join ing.run_command c using(transaction_id)
              join prv.accepted_fact_claim f on f.accepted_fact_id=(e.row_key->>'accepted_fact_id')::uuid
                  and f.claim_id=(e.row_key->>'claim_id')::uuid
              join prv.claim v on v.id=f.claim_id and v.observation_id=e.observation_id
              where c.run_id=%s and e.relation_name='prv.accepted_fact_claim' and e.action='INSERT'""",
            (report["run_id"],),
        ).fetchone() == (1459,)


def test_legacy_replay_and_partial_history(legacy):
    _upgrade(legacy.migrator_dsn, legacy.database, "0011_hardening")
    job = Intake(legacy)
    with (
        legacy.connect("importer", autocommit=True) as i,
        legacy.connect("editor", autocommit=True) as e,
    ):
        old = job.begin_bound(i)
        receipt = job.finish(e, old, {"canonical_total": 999})
        pending = job.begin_bound(i, "pending")
        existing = campus(e, job)
    _upgrade(legacy.migrator_dsn, legacy.database, "head")
    with (
        legacy.connect("importer", autocommit=True) as i,
        legacy.connect("editor", autocommit=True) as e,
    ):
        assert job.begin(i) == dict(receipt, replayed=True)
        assert "effects" not in receipt["receipt"]
        writer = RunWriter(e, job.et, job.oid, pending, "edit")
        assert existing == campus(writer, job)
        replay = job.finish(e, pending, {"canonical_total": 1})
        proof = replay["receipt"]["effects"]
        assert proof["coverage"] == "since_upgrade"
        assert proof["mutations"] == 0 and proof["reuses"] == 1
        assert job.begin(i, "pending") == dict(replay, replayed=True)


def test_adapter_session_reclaims_and_reuses_without_mutations(db):
    job = Intake(db)
    with (
        db.connect("importer", autocommit=True) as i,
        db.connect("editor", autocommit=True) as e,
    ):

        def acquire(key):
            return claim_run(
                i,
                job.it,
                job.oid,
                key,
                "r1",
                "f" * 64,
                [job.org["prov"]["artifact_id"]],
            )

        with acquire("first") as run:
            writer = run.writer(e, job.et, "edit")
            with (
                pytest.raises(RuntimeError, match="abort"),
                writer.transaction() as conn,
            ):
                campus(conn, job)
                raise RuntimeError("abort")
            with writer.transaction() as conn:
                original = campus(conn, job)
                campus(conn, job, "also")
            with pytest.raises(psycopg.errors.CheckViolation, match="effect_mismatch"):
                run.finish(e, job.et, "succeeded", {"canonical_total": 3})
        with acquire("first") as run:
            assert run.resumed and run.result is None
            receipt = run.finish(e, job.et, "succeeded", {"canonical_total": 1})
            assert receipt["receipt"]["effects"]["transactions"] == 1
        with acquire("first") as run:
            assert run.result == receipt
            with pytest.raises(RuntimeError, match="no active worker"):
                run.writer(e, job.et, "edit")
        with acquire("second") as run:
            assert campus(run.writer(e, job.et, "edit"), job) == original
            result = run.finish(e, job.et, "succeeded", {"canonical_total": 1})
            proof = result["receipt"]["effects"]
            assert proof["mutations"] == 0 and proof["reuses"] == 1


def test_first_receipt_can_reuse_old_claim_without_fabricated_inserts(db):
    job = Intake(db)
    with (
        db.connect("importer", autocommit=True) as i,
        db.connect("editor", autocommit=True) as e,
    ):
        rid = job.begin_bound(i)
        writer = RunWriter(i, job.it, job.oid, rid, "ingest")
        writer.execute(
            """SELECT prv.ensure_primary_claim(%s,%s,'organization',%s,'organization.official_name',
               'Audit Organization queue',NULL,NULL,NULL,NULL,%s,'v1',
               'queue:organization:organization.official_name')""",
            (job.it, job.oid, job.oid, job.org["prov"]["observation_id"]),
        )
        receipt = job.finish(
            e,
            rid,
            {"provenance": {"claims": 1, "evidence_links": 1, "accepted_facts": 0}},
        )
        proof = receipt["receipt"]["effects"]
        assert proof["mutations"] == 0 and proof["reuses"] == 2


def test_sealed_result_recomputes_effects_on_replay(db):
    job = Intake(db)
    with (
        db.connect("importer", autocommit=True) as i,
        db.connect("editor", autocommit=True) as e,
        db.admin() as c,
    ):
        rid = job.begin_bound(i)
        campus(RunWriter(e, job.et, job.oid, rid, "edit"), job)
        job.finish(e, rid, {"canonical_total": 1})
        # Deliberately simulate a damaged restore in this disposable database.
        with c.transaction():
            c.execute("ALTER TABLE ing.run_effect DISABLE TRIGGER immutable_effect")
            c.execute("UPDATE ing.run_effect SET row_digest=repeat('0',64)")
            c.execute("ALTER TABLE ing.run_effect ENABLE TRIGGER immutable_effect")
        with pytest.raises(psycopg.errors.CheckViolation, match="receipt_inconsistent"):
            job.begin(i)


def test_bound_claim_requires_input_and_matching_fragment(db):
    job = Intake(db)
    outside = seed_provenance(db, job.oid, job.org["roles"], label="outside")
    with (
        db.connect("importer", autocommit=True) as i,
        db.connect("editor", autocommit=True) as e,
        db.admin() as c,
    ):
        rid = job.begin_bound(i)
        writer = RunWriter(i, job.it, job.oid, rid, "ingest")

        def create(obs):
            return writer.execute(
                """SELECT prv.record_claim(%s,%s,'organization',%s,'organization.official_name',
                   'candidate',NULL,NULL,NULL,NULL,'known',%s,'v1')""",
                (job.it, job.oid, job.oid, obs),
            ).fetchone()[0]

        with pytest.raises(psycopg.errors.CheckViolation, match="effect_input_missing"):
            create(None)
        with pytest.raises(psycopg.errors.CheckViolation, match="effect_artifact"):
            create(outside["observation_id"])
        obs = job.org["prov"]["observation_id"]
        cid = create(obs)
        fragment = c.execute(
            "select fragment_id from prv.observation where id=%s",
            (outside["observation_id"],),
        ).fetchone()[0]
        with pytest.raises(psycopg.errors.CheckViolation, match="effect_fragment"):
            writer.execute(
                """SELECT prv.link_evidence(%s,%s,%s,%s,%s,'supports','primary',NULL,'available')""",
                (job.it, job.oid, cid, obs, fragment),
            )
        proof = job.finish(e, rid, {"source_rows_total": 1})["receipt"]["effects"]
        assert proof["line_count"] == 1
        assert proof["by_table"] == {
            "prv.claim": {"INSERT": 1},
            "prv.claim_scope": {"INSERT": 1},
        }
