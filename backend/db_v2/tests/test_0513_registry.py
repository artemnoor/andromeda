"""One reader must not lock every other module's table or block installation."""

from datetime import date
from pathlib import Path

from extension_approvals import approve_types
from helpers import run_migrations
from remediation_helpers import make_org
from test_0512_legacy import _upgrade
from test_0512_legacy import legacy as legacy  # noqa: PLC0414 - pytest fixture
from test_0513_audit import _joint
from test_0513_extensions import _forever, _publish, _roles

from andromeda_db2 import operations_publication as pub
from andromeda_db2.extensions import Bundle, Contract, Writer


def sample(n):
    return Contract(
        {
            "kind": f"ext_reading_{n}",
            "channel": "instruments",
            "version": 1,
            "fields": {"value": {"type": "integer"}},
        }
    )


def _published(db, *, legacy=False):
    org = make_org(db, "registry")
    et, it, _, rd = _roles(org)
    with db.admin() as c:
        c.execute("SET LOCAL ROLE andromeda_db2_owner")
        Bundle(sample(i) for i in range(12)).install(c)
    with (
        db.connect("editor", autocommit=True) as e,
        db.connect("importer", autocommit=True) as i,
        db.connect("reviewer", autocommit=True) as r,
    ):
        kind = sample(11)
        if not legacy:
            approve_types(db, org, kind)
        row = _forever(org, kind, "input-a", {"value": 93})
        written = Writer(org["org_id"], e, et, i, it).write([row])["input-a"]
        release = _publish(e, r, org, kind, "first", date(2026, 1, 1))
        assert release["entry_counts"] == {kind.kind: 1}
    return rd, release["release_id"], written["version_id"]


def test_point_read_opens_only_referenced_storage(db):
    token, rid, vid = _published(db)
    with db.connect("reader") as reader, db.admin() as c:
        payload = pub.read_release(reader, token, rid)
        assert payload["entries"][0]["canonical"]["fields"] == {"value": 93}
        tables = c.execute(
            """SELECT DISTINCT c.relname FROM pg_locks l
                 JOIN pg_class c ON c.oid=l.relation
                WHERE l.pid=%s AND c.relnamespace='ext'::regnamespace
                  AND c.relkind='r' AND starts_with(c.relname,'ext_reading_')""",
            (reader.info.backend_pid,),
        ).fetchall()
        assert tables == [("ext_reading_11_v1",)]
        assert c.execute(
            "SELECT fields FROM ext.payload WHERE version_id=%s", (vid,)
        ).fetchall() == [({"value": 93},)]


def test_long_reader_does_not_block_installing_an_unrelated_type(db):
    token, rid, _ = _published(db)
    with db.connect("reader") as reader:
        reader.execute("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ")
        before = pub.read_release(reader, token, rid)
        with db.admin() as c:
            c.execute("SET LOCAL ROLE andromeda_db2_owner")
            c.execute("SET LOCAL lock_timeout='800ms'")
            sample(12).install(c)
        assert pub.read_release(reader, token, rid) == before
    with db.connect("reader") as reader:
        assert pub.verify_release(reader, token, rid)["valid"]
        assert pub.read_release(reader, token, rid) == before


def test_registry_upgrade_preserves_storage_and_stops_on_incomplete_load(legacy):
    _upgrade(legacy.migrator_dsn, legacy.database, "0012_extension")
    token, rid, vid = _published(legacy, legacy=True)
    with legacy.connect("reader") as reader:
        before = pub.read_release(reader, token, rid)
    with legacy.admin() as c:
        # Simulate the header of a partly restored revision in a synthetic
        # 0012 database. The old projection silently omits this incomplete row.
        missing = c.execute(
            """
            INSERT INTO ext.revision
            SELECT gen_random_uuid(),kind,schema_version,entity_id,organization_id,ordinal+1,
                   owners,observation_id,decision_id,valid_from,valid_to,
                   valid_from_open,valid_to_open,clock_timestamp(),version_id
              FROM ext.revision WHERE version_id=%s RETURNING version_id
        """,
            (vid,),
        ).fetchone()[0]
        original = c.execute(
            "SELECT pg_get_viewdef('ext.payload'::regclass)"
        ).fetchone()
        assert c.execute("SELECT count(*) FROM ext.payload").fetchone() == (1,)
    failed = run_migrations(legacy.migrator_dsn, legacy.database, "test")
    assert failed.returncode and "missing_typed_payload" in failed.stderr
    with legacy.admin() as c:
        assert c.execute(
            "SELECT version_num FROM db2_meta.alembic_version_db2"
        ).fetchone() == ("0012_extension",)
        assert (
            c.execute("SELECT pg_get_viewdef('ext.payload'::regclass)").fetchone()
            == original
        )
        assert c.execute("SELECT count(*) FROM ext.revision").fetchone() == (2,)
        # Finish that synthetic load with its known value, never a migration default.
        c.execute(
            "INSERT INTO ext.ext_reading_11_v1(version_id,kind,schema_version,value) VALUES(%s,'ext_reading_11',1,27)",
            (missing,),
        )
    for _ in range(2):
        _upgrade(legacy.migrator_dsn, legacy.database, "head")
    with legacy.admin() as c:
        c.execute("SET LOCAL ROLE andromeda_db2_owner")
        new = sample(11).spec()
        new["version"] = 2
        new["fields"]["unit"] = {"type": "text"}
        Contract(new).install(c)
        assert c.execute(
            "SELECT fields FROM ext.payload ORDER BY fields->>'value'"
        ).fetchall() == [({"value": 27},), ({"value": 93},)]
    with legacy.connect("reader") as reader:
        assert pub.read_release(reader, token, rid) == before
        assert pub.verify_release(reader, token, rid)["valid"]


def test_history_reads_only_the_fields_bound_to_its_entries(db):
    org = make_org(db, "historic")
    et, it, _, rd = _roles(org)
    with db.admin() as c:
        c.execute("SET LOCAL ROLE andromeda_db2_owner")
        Bundle(sample(i) for i in range(12)).install(c)
    with (
        db.connect("editor", autocommit=True) as e,
        db.connect("importer", autocommit=True) as i,
        db.connect("reviewer", autocommit=True) as r,
        db.connect("reader", autocommit=True) as reader,
    ):
        approve_types(db, org, *(sample(n) for n in range(12)))
        writer = Writer(org["org_id"], e, et, i, it)
        rows = [_forever(org, sample(n), f"input-{n}", {"value": n}) for n in range(12)]
        writer.write(rows[:1])
        old = _publish(e, r, org, sample(0), "first", date(2026, 1, 1))["release_id"]
        writer.write(rows[1:])
        new = _publish(e, r, org, sample(0), "later", date(2026, 1, 1))["release_id"]
        for rid, size in ((old, 1), (new, 12)):
            assert pub.verify_release(reader, rd, rid)["entries_checked"] == size
            with db.admin() as c:
                c.execute("SET LOCAL track_functions='all'")
                assert c.execute(
                    """SELECT pub._basis_proof(release_id)=coverage_report->'evidence',
                              pub._collect_provenance_errors(release_id)
                         FROM pub.release_validation WHERE release_id=%s""",
                    (rid,),
                ).fetchone() == (True, [])
                assert c.execute(
                    """SELECT calls FROM pg_stat_xact_user_functions
                        WHERE schemaname='ext' AND funcname='_fields_at'"""
                ).fetchone() == (size * 2,)


def test_scoped_selection_matches_0012_including_partner_dependencies(db):
    lead, partner, _, before = _joint(db, "2024-01-01", "2025-01-01")
    start, end = date(2024, 1, 1), date(2025, 1, 1)
    source = (
        Path(__file__).parents[1] / "andromeda_db2/sql/0012_publication.sql"
    ).read_text(encoding="utf-8")
    with db.admin() as c, c.transaction(force_rollback=True):
        # Run the published implementation on the very same visible rows.
        for signature in (
            "CREATE OR REPLACE FUNCTION pub._academic_scope(",
            "CREATE FUNCTION pub._visible_versions(",
            "CREATE OR REPLACE FUNCTION pub._selection(",
        ):
            sql = source[source.index(signature) :].split("$$;", 1)[0] + "$$;"
            c.execute(
                sql.replace("pub._academic_scope(", "pg_temp.old_scope(")
                .replace("pub._visible_versions(", "pg_temp.old_visible(")
                .replace("pub._selection(", "pg_temp.old_selection(")
            )
        after = c.execute("SELECT clock_timestamp()").fetchone()[0]
        for org in (lead["org_id"], partner["org_id"]):
            for day, known in ((start, before), (start, after), (end, after)):
                args = (org, day, known)
                expected = c.execute(
                    "SELECT * FROM pg_temp.old_selection(%s,'academic',%s,%s) ORDER BY 1,2,3,4",
                    args,
                ).fetchall()
                actual = c.execute(
                    "SELECT * FROM pub._selection(%s,'academic',%s,%s) ORDER BY 1,2,3,4",
                    args,
                ).fetchall()
                assert actual == expected and actual
                if org == partner["org_id"] and day == start and known == after:
                    roots = set(
                        c.execute("SELECT * FROM pub._academic_scope(%s,%s,%s)", args)
                    )
                    assert any((k, subject) not in roots for k, _, subject, _ in actual)
