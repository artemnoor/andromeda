"""Bound indexed work before the first autoanalyze and retain every historical guard."""

import psycopg
import pytest
from remediation_helpers import add_full_dataset, make_org
from test_0512_legacy import _upgrade
from test_0512_legacy import legacy as legacy  # noqa: PLC0414 - pytest fixture

from andromeda_db2 import operations_publication as pub


def _reads(conn):
    # This view reports work for the current transaction, independent of concurrent
    # databases, wall clock speed and asynchronous shared-statistics flushes.
    return conn.execute(
        """SELECT seq_tup_read + idx_tup_fetch FROM pg_stat_xact_user_tables
           WHERE schemaname='pub' AND relname='release_manifest_entry'"""
    ).fetchone()[0]


def test_fresh_manifest_entry_probes_are_bounded(db):
    org = make_org(db, "probes")
    token, oid = org["roles"]["editor"]["token"], org["org_id"]
    size = 1024
    with db.connect("editor", autocommit=True) as conn:
        refs = conn.execute(
            """SELECT core.add_designation(%s,%s::uuid,'organization',%s::uuid,
                    'Library ' || n,'official','en',NULL,NULL,false,false,
                    'active',NULL,%s::uuid,%s::uuid,'index-test-'||n)
                 FROM generate_series(1,%s::int) n""",
            (
                token,
                oid,
                oid,
                org["prov"]["observation_id"],
                org["prov"]["decision_id"],
                size,
            ),
        ).fetchall()
        assert len(set(refs)) == size
        rid = pub.create_release(conn, token, oid, "academic", "index-study")
        entries = [("designation", str(ref)) for (ref,) in refs]
        # No previously committed rows, even on a host running autovacuum.
        with conn.transaction():
            before = _reads(conn)
            assert pub.add_manifest_entries(conn, token, rid, entries) == {
                "designation": size
            }
            first = _reads(conn)
            assert pub.add_manifest_entries(conn, token, rid, reversed(entries)) == {
                "designation": size
            }
            replay = _reads(conn)
            assert first - before < 12 * size
            assert replay - first < 12 * size
    with db.admin() as c:
        assert c.execute(
            """SELECT count(*), count(DISTINCT subject_ref)
               FROM pub.release_manifest_entry WHERE release_id=%s""",
            (rid,),
        ).fetchone() == (size, size)


def test_old_and_new_draft_entries_keep_exact_replay_and_duplicate_checks(legacy):
    _upgrade(legacy.migrator_dsn, legacy.database, "0011_hardening")
    org = make_org(legacy, "old-draft")
    data = add_full_dataset(legacy, org, label="mixed", with_extra_program=True)
    oid = org["org_id"]
    token = org["roles"]["editor"]["token"]
    program = data["program2"]
    initial = ("program", program["program_version_id"])

    def entry(conn, pair):
        return conn.execute(
            "SELECT pub.add_release_entry(%s,%s,%s,%s)", (token, rid, *pair)
        ).fetchone()[0]

    with legacy.connect("editor", autocommit=True) as e:
        rid = pub.create_release(e, token, oid, "academic", "mixed")
        old = entry(e, initial)
    _upgrade(legacy.migrator_dsn, legacy.database, "0013_registry")
    with legacy.connect("editor", autocommit=True) as e:
        new = entry(e, ("organization", org["org_version_id"]))
    with legacy.admin() as c:
        rows = c.execute(
            """SELECT id, subject_ref, content_digest FROM pub.release_manifest_entry
               WHERE release_id=%s ORDER BY id""",
            (rid,),
        ).fetchall()
        assert len(rows) == 2 and {i for i, subject, _ in rows if subject is None} == {
            old
        }
    for _ in range(2):
        _upgrade(legacy.migrator_dsn, legacy.database, "head")
    with legacy.connect("editor", autocommit=True) as e:
        assert old == entry(e, initial)
        assert new == entry(e, ("organization", org["org_version_id"]))
        other = e.execute(
            """SELECT prg.add_program_version(p_token=>%s,p_organization_id=>%s::uuid,
                 p_program_id=>%s::uuid,p_name=>'Change',p_program_kind=>'main',
                 p_status=>'active',p_first_admission_year=>2026,p_description=>'v2',
                 p_supersedes_version_id=>%s::uuid,p_observation_id=>%s::uuid,
                 p_decision_id=>%s::uuid,p_idempotency_key=>'change')->>'version_id'""",
            (
                token,
                oid,
                program["program_entity_id"],
                initial[1],
                org["prov"]["observation_id"],
                org["prov"]["decision_id"],
            ),
        ).fetchone()[0]
        with pytest.raises(
            psycopg.errors.CheckViolation, match="manifest_duplicate_entity_version"
        ):
            entry(e, ("program", other))
    with legacy.admin() as c:
        assert (
            c.execute(
                """SELECT id, subject_ref, content_digest FROM pub.release_manifest_entry
               WHERE release_id=%s ORDER BY id""",
                (rid,),
            ).fetchall()
            == rows
        )


def test_inline_scalars_match_the_published_truth_table_and_transaction_key(legacy):
    def contract():
        with legacy.admin() as c:
            # Previously accepted, omitted, blank and SQL NULL are distinct cases.
            checks = c.execute(
                """WITH samples AS (
                     SELECT * FROM unnest(ARRAY[NULL,'','   ','unknown','OMITTED',
                        'not_applicable','01','01 ','обычный','Москва']) WITH ORDINALITY t(s,i)
                   )
                   SELECT gov._request_invalid(a.s),gov._scope_matches(k.s,a.s,b.s)
                     FROM samples a CROSS JOIN samples b CROSS JOIN
                          unnest(ARRAY['explicit','unrestricted','not_applicable',
                                       'unknown','omitted',NULL]) WITH ORDINALITY k(s,i)
                    ORDER BY k.i,a.i,b.i"""
            ).fetchall()
            assert len(checks) == 600
            attrs = c.execute(
                """SELECT proname,provolatile,proisstrict,prosecdef,proacl::text
                     FROM pg_proc WHERE oid IN (
                       'gov._scope_matches(text,text,text)'::regprocedure,
                       'gov._request_invalid(text)'::regprocedure,
                       'ing._transaction_key()'::regprocedure)
                     ORDER BY 1"""
            ).fetchall()
            assert len(attrs) == 3 and not any(a[3] for a in attrs)
            return checks, attrs

    def key():
        with legacy.admin() as c:
            assert c.execute("SELECT ing._transaction_key()").fetchone() == (None,)
            c.execute("SELECT pg_current_xact_id()")
            expected = c.execute(
                """SELECT pg_current_xact_id_if_assigned()::text || '/' ||
                    (extract(epoch FROM transaction_timestamp()) * 1000000)::bigint::text"""
            ).fetchone()
            for zone in ("Pacific/Apia", "UTC", "America/Los_Angeles"):
                with c.transaction():
                    c.execute("SELECT set_config('TimeZone',%s,true)", (zone,))
                    assert (
                        c.execute("SELECT ing._transaction_key()").fetchone()
                        == expected
                    )
            return expected

    _upgrade(legacy.migrator_dsn, legacy.database, "0013_registry")
    saved = contract()
    old = key()
    _upgrade(legacy.migrator_dsn, legacy.database, "head")
    assert contract() == saved
    assert key() != old
