"""Ordinary psycopg configurations and identity chronology on an isolated DB."""

from datetime import UTC, date, datetime, timedelta
from uuid import UUID, uuid4

import psycopg
import pytest
from extension_approvals import approve_types
from psycopg.rows import dict_row
from remediation_helpers import add_full_dataset, make_org
from test_0512_isolation import _decision
from test_0513_extensions import ASSET, _publish, _roles
from test_0513_files import FILE
from test_0513_ingest import Intake

from andromeda_db2 import operations_publication as pub
from andromeda_db2.extensions import Item, Writer, describe
from andromeda_db2.intake import claim_run
from andromeda_db2.operations_identity import materialize_split, reserve_split
from andromeda_db2.sources import claim_files


def _claim(job, importer):
    return claim_run(
        importer,
        job.it,
        job.oid,
        "run",
        "r1",
        "e" * 64,
        [job.org["prov"]["artifact_id"]],
    )


def test_claim_finish_replay_with_mapping_rows(db):
    job = Intake(db)
    with (
        db.connect("importer", autocommit=True) as i,
        db.connect("editor", autocommit=True) as e,
    ):
        i.row_factory = e.row_factory = dict_row
        with _claim(job, i) as run:
            assert run.result is None
            rid = run.run_id
        with _claim(job, i) as run:
            assert run.resumed and run.run_id == rid
            done = run.finish(e, job.et, "succeeded", {})
        with _claim(job, i) as replay:
            assert replay.result == done
        for conn in (e, i):
            assert conn.execute("SELECT 1 AS n").fetchone() == {"n": 1}


@pytest.mark.parametrize("role", ["importer", "editor"])
def test_finish_during_open_writer_fails_without_waiting(db, role):
    job = Intake(db)
    with (
        db.connect("importer", autocommit=True) as i,
        db.connect("editor", autocommit=True) as e,
        db.connect("editor", autocommit=True) as other,
        _claim(job, i) as run,
    ):
        e.execute("SET lock_timeout='300ms'")
        writer = (
            run.writer(i, job.it, "ingest")
            if role == "importer"
            else run.writer(other, job.et, "edit")
        )
        sibling = run.writer(e, job.et, "edit")
        with writer.transaction():
            with pytest.raises(RuntimeError, match="active writer"):
                run.finish(e, job.et, "succeeded", {})
            with pytest.raises(RuntimeError, match="active writer"):
                sibling.execute("SELECT 1", ())
        assert sibling.execute("SELECT 1", ()).fetchone() == (1,)
        done = run.finish(e, job.et, "succeeded", {})
        assert done["run_id"] == run.run_id


def test_typed_delivery_and_publication_keep_application_row_factory(db):
    org = make_org(db, "mapping")
    et, it, _, rd = _roles(org)
    oid = org["org_id"]
    with db.admin() as owner:
        owner.row_factory = dict_row
        owner.execute("SET LOCAL ROLE andromeda_db2_owner")
        assert ASSET.install(owner)
    approve_types(db, org, ASSET)
    with (
        db.connect("importer", autocommit=True) as i,
        db.connect("editor", autocommit=True) as e,
        db.connect("reviewer", autocommit=True) as r,
        db.connect("reader", autocommit=True) as reader,
    ):
        for c in (i, e, r, reader):
            c.row_factory = dict_row
        args = (i, it, oid, "dataset", "edition", {"library": FILE})
        with claim_files(*args) as (run, files):
            writer = Writer(
                oid, run.writer(e, et, "edit"), et, run.writer(i, it, "ingest"), it
            )
            row = Item(
                ASSET,
                "asset",
                {"name": "Стеллаж"},
                files["library"].observation_id,
                org["prov"]["decision_id"],
                valid_from_open=True,
                valid_to_open=True,
            )
            result = writer.write([row])
            assert writer.write([row]) == result
            done = run.finish(e, et, "succeeded", {"canonical_total": 1})
        with claim_files(*args) as (run, files):
            assert not files and run.result == done
        release = _publish(e, r, org, ASSET, "mapping", date(2026, 1, 1))
        active = pub.read_active_release(reader, rd, oid, ASSET.channel, exact=True)
        assert active["id"] == release["release_id"]
        assert pub.verify_release(reader, rd, active["id"])["valid"]
        for c in (i, e, r, reader):
            assert c.execute("SELECT 1 AS n").fetchone() == {"n": 1}


def test_describe_preserves_cursor_rows(db):
    org = make_org(db, "cursor")
    et, _, _, _ = _roles(org)
    with db.admin() as owner:
        owner.execute("SET LOCAL ROLE andromeda_db2_owner")
        ASSET.install(owner)
    with (
        db.connect("editor", autocommit=True) as e,
        e.cursor(row_factory=dict_row) as cur,
    ):
        cur.execute("SELECT 2 AS saved")
        assert describe(cur, et, org["org_id"], ASSET.kind)
        assert cur.fetchone() == {"saved": 2}
        assert cur.execute("SELECT 1 AS n").fetchone() == {"n": 1}


def test_recode_respects_predecessor_knowledge_time(db):
    org = make_org(db, "recode-time")
    tok, oid = org["roles"]["editor"]["token"], org["org_id"]
    observation = org["prov"]["observation_id"]
    recode = _decision(db, org, "recode")
    anchor = datetime(2026, 12, 14, tzinfo=UTC)
    with db.connect("editor", autocommit=True) as c:
        source = c.execute(
            """SELECT idn.register_external_identifier(
                %s,%s,'inventory','lab','organization',%s,%s,'organization','A','organization',%s,
                NULL,NULL,true,true,'verified',%s,NULL,'start',%s)""",
            (tok, oid, oid, oid, oid, observation, anchor),
        ).fetchone()[0]
        cmd = "SELECT idn.recode_external_identifier(%s,%s,%s,'B',%s,%s,'move',%s)"
        args = (tok, oid, source["id"], recode, observation)
        with pytest.raises(
            psycopg.errors.CheckViolation, match="temporal_order_violation"
        ):
            c.execute(cmd, (*args, anchor - timedelta(microseconds=1)))
        moved = c.execute(cmd, (*args, anchor)).fetchone()[0]
        assert c.execute(cmd, (*args, anchor)).fetchone()[0] == moved


def test_split_normalizes_equivalent_uuid_spellings(db):
    org = make_org(db, "typed")
    source = add_full_dataset(db, org)["campus"]["entity_id"]
    tok, oid = org["roles"]["editor"]["token"], org["org_id"]
    target = UUID("a0000000-0000-4000-8000-00000000f001")
    with db.connect("editor", autocommit=True) as c:
        receipt = reserve_split(
            c,
            tok,
            oid,
            "campus",
            source,
            [str(target).upper(), uuid4()],
            decision_id=_decision(db, org, "split"),
            effective_at=datetime(2026, 12, 15, tzinfo=UTC),
            key="reserve",
        )

        def materialize(key):
            return materialize_split(
                c,
                tok,
                oid,
                "campus",
                receipt,
                key,
                name="East",
                name_status="known",
                address=None,
                city=None,
                region=None,
                coordinates=None,
                status="active",
                observation_id=org["prov"]["observation_id"],
                decision_id=org["prov"]["decision_id"],
            )

        created = materialize(str(target).upper())
        assert materialize(target) == created == materialize(target.hex)
