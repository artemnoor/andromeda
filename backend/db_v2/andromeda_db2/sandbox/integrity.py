"""Operator-only reconciliation. Digests contain no table contents or credentials."""

from __future__ import annotations

import hashlib
import json
from time import perf_counter

from psycopg import sql

from . import Sandbox, need


def snapshot(s: Sandbox):
    """Hash the multiset of complete rows per logical application table, in one snapshot."""
    s.verify()
    tables = {}
    start = perf_counter()
    with s.connect() as db:
        db.execute("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY")
        db.execute("SET LOCAL timezone='UTC'")
        db.execute("SET LOCAL datestyle='ISO, YMD'")
        db.execute("SET LOCAL bytea_output='hex'")
        for namespace, relation in db.execute("""
            SELECT n.nspname, c.relname FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
            WHERE relkind IN ('r','p','m') AND NOT relispartition
              AND n.nspname NOT IN ('pg_catalog','information_schema','db2_meta')
              AND n.nspname NOT LIKE 'pg_%'
            ORDER BY 1,2
        """).fetchall():
            count, digest = db.execute(
                sql.SQL("""
                SELECT count(*), encode(sha256(coalesce(string_agg(h,''::bytea ORDER BY h),''::bytea)),'hex')
                FROM (SELECT sha256(convert_to(to_jsonb(t)::text,'UTF8')) h FROM {}.{} t) rows
                """).format(sql.Identifier(namespace), sql.Identifier(relation))
            ).fetchone()
            tables[namespace + "." + relation] = [count, digest]
    body = json.dumps(tables, separators=(",", ":"), sort_keys=True).encode()
    return {
        "tables": tables,
        "count": len(tables),
        "sha256": hashlib.sha256(body).hexdigest(),
        "seconds": perf_counter() - start,
    }


def diagnostics(s: Sandbox):
    """Verify the release chain, current pointers, events and public result counts."""
    s.verify()
    with s.connect() as db:
        db.execute("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY")
        counters = db.execute("""
            WITH log AS (SELECT r.*, lag(r.id) OVER w predecessor,
                   lag(r.manifest_sha256) OVER w prior, row_number() OVER w position
                FROM portal.release r WINDOW w AS (ORDER BY r.revision)),
            mismatch AS (
                SELECT r.id FROM log r LEFT JOIN portal.outbox e ON e.release_id=r.id
                LEFT JOIN portal.delivery b ON b.id=r.delivery_id
                LEFT JOIN portal.delta d ON d.revision=r.revision AND r.action<>'install'
                LEFT JOIN portal.card c ON (c.delivery_id,c.card_key)=(d.delivery_id,d.card_key)
                LEFT JOIN portal.source src ON src.id=c.source_id
                WHERE r.revision<>r.position OR r.previous_id IS DISTINCT FROM r.predecessor
                   OR r.action IS DISTINCT FROM e.event_type
                   OR r.manifest_sha256 IS DISTINCT FROM cur.hash(jsonb_build_array(
                       r.prior,r.fingerprint,coalesce(b.fingerprint,src.sha256),r.decision_id,r.revision))
                   OR NOT EXISTS (SELECT FROM portal.delta x WHERE x.revision=r.revision)
            ), stale AS (
                SELECT card_key FROM portal.current_card FULL JOIN (
                   SELECT card_key, max(revision) AS latest FROM portal.delta GROUP BY card_key
                ) d USING (card_key) WHERE revision IS DISTINCT FROM latest
            )
            SELECT (SELECT count(*) FROM mismatch), (SELECT count(*) FROM stale),
                (SELECT count(*) FROM portal.release), (SELECT revision FROM portal.head),
                (SELECT count(*) FROM portal.delivery WHERE issue IS NOT NULL),
                (SELECT count(*) FROM portal.current_card JOIN portal.delta USING(card_key,revision)
                    WHERE NOT withdrawn),
                (SELECT count(*) FROM portal.institution), (SELECT count(*) FROM compat.record),
                (SELECT row_count FROM compat.publication), (SELECT count(*) FROM compat.withdrawal),
                (SELECT count(*) FROM compat.result), pg_database_size(current_database())
        """).fetchone()
        (
            bad,
            stale,
            total,
            head,
            quarantine,
            cards,
            owners,
            loaded,
            expected,
            withdrawn,
            results,
            size,
        ) = counters
        need(
            not bad and not stale and head == total and loaded == expected,
            "Publication reconciliation failed",
        )
        release = db.execute(
            "SELECT id FROM portal.release WHERE revision=%s", (head,)
        ).fetchone()[0]
        return {
            "schema": s.schema(),
            "releases": total,
            "release_id": str(release),
            "programs": cards,
            "organizations": owners,
            "quarantine": quarantine,
            "v1_records": loaded,
            "v1_withdrawn": bool(withdrawn),
            "profile_results": results,
            "database_bytes": size,
        }
