"""An ordinary coordinate must never replace a complete row in an SQL expression."""

from datetime import date

import psycopg
import pytest
from extension_approvals import approve_types
from test_0512_legacy import _upgrade
from test_0512_legacy import legacy as legacy  # noqa: PLC0414 - pytest fixture
from test_0513_extensions import _forever, _install, _publish, _roles
from test_0513_ingest import Intake

from andromeda_db2 import operations_publication as pub
from andromeda_db2.extensions import Contract, Writer
from andromeda_db2.intake import RunWriter


@pytest.mark.parametrize("names", ["x", "v", "t", "xvt"])
def test_short_field_names_in_import_reuse_and_publication(db, names):
    job = Intake(db)
    fields = {"value": 27, "select": -1, **{k: ord(k) for k in names}}
    kind = Contract(
        {
            "kind": "ext_coordinate",
            "channel": "survey",
            "version": 1,
            "fields": {name: {"type": "integer"} for name in fields},
        }
    )
    _install(db, kind)
    approve_types(db, job.org, kind)
    item = _forever(job.org, kind, "point", fields)
    et, it, _, rd = _roles(job.org)
    with (
        db.connect("editor", autocommit=True) as e,
        db.connect("importer", autocommit=True) as i,
        db.connect("reviewer", autocommit=True) as r,
        db.connect("reader", autocommit=True) as reader,
    ):
        rid = job.begin_bound(i)
        writer = Writer(
            job.oid,
            RunWriter(e, et, job.oid, rid, "edit"),
            et,
            RunWriter(i, it, job.oid, rid, "ingest"),
            it,
        )
        result = writer.write([item])
        assert len(result["point"]["receipts"]) == len(fields)
        assert writer.write([item]) == result
        effects = job.finish(e, rid, {"canonical_total": 1})["receipt"]["effects"]
        assert effects["by_table"]["ext.ext_coordinate_v1"] == {"INSERT": 1, "REUSE": 1}
        with db.admin() as c:
            assert c.execute(
                """SELECT count(*), count(DISTINCT row_digest),
                          bool_and(row_digest=prv.json_digest(ing._snapshot(p.*)))
                     FROM ing.run_effect e CROSS JOIN ext.ext_coordinate_v1 p
                    WHERE e.relation_name='ext.ext_coordinate_v1'
                      AND e.row_key=jsonb_build_object('version_id',p.version_id)"""
            ).fetchone() == (2, 1, True)
        release = _publish(e, r, job.org, kind, "points", date(2026, 1, 1))
        active = pub.read_active_release(reader, rd, job.oid, "survey")
        assert active["entries"][0]["canonical"]["fields"] == fields
        assert pub.verify_release(reader, rd, release["release_id"])["valid"]


def test_failed_0012_reuse_recovers_the_same_receipts_after_upgrade(legacy):
    _upgrade(legacy.migrator_dsn, legacy.database, "0012_extension")
    job = Intake(legacy)
    kind = Contract(
        {
            "kind": "ext_stations",
            "version": 1,
            "channel": "survey",
            "fields": {"t": {"type": "integer"}, "site": {"type": "text"}},
        }
    )
    _install(legacy, kind)
    item = _forever(job.org, kind, "readings", {"t": 20, "site": "A"})
    et, it, _, _ = _roles(job.org)

    def write(rid=None):
        with (
            legacy.connect("editor", autocommit=True) as e,
            legacy.connect("importer", autocommit=True) as i,
        ):
            if rid is None:
                rid = job.begin_bound(i)
            writer = Writer(
                job.oid,
                RunWriter(e, et, job.oid, rid, "edit"),
                et,
                RunWriter(i, it, job.oid, rid, "ingest"),
                it,
            )
            return rid, writer.write([item])

    rid, initial = write()
    with pytest.raises(psycopg.errors.NoDataFound):
        write(rid)
    _upgrade(legacy.migrator_dsn, legacy.database, "head")
    assert write(rid) == (rid, initial)
    with legacy.connect("editor", autocommit=True) as e:
        effects = job.finish(e, rid, {"canonical_total": 1})["receipt"]["effects"]
    assert effects["by_table"]["ext.ext_stations_v1"] == {"INSERT": 1, "REUSE": 1}
