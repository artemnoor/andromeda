"""Independent acceptance regressions for write conflicts and approval scope."""

from uuid import uuid4

import psycopg
import pytest
from remediation_helpers import add_full_dataset, make_org
from test_0512_isolation import _decision

from andromeda_db2 import operations_publication as pub


def _snapshot(conn):
    conn.execute("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ")
    conn.execute("SELECT pg_current_snapshot()")


def _split(conn, org, decision, at, key):
    oid = org["org_id"]
    return conn.execute(
        """SELECT idn.split_identity(%s,%s,'organization',%s,%s::uuid[],%s,%s,%s)""",
        (
            org["roles"]["editor"]["token"],
            oid,
            oid,
            [uuid4(), uuid4()],
            decision,
            at,
            key,
        ),
    ).fetchone()[0]


def test_two_transactions_split_same_source(db):
    org = make_org(db, "stale")
    first, second = (_decision(db, org, "split") for _ in range(2))
    at = "2026-01-15T00:00:00Z"
    with (
        db.connect("editor", autocommit=True) as one,
        db.connect("editor", autocommit=True) as two,
    ):
        with pytest.raises(psycopg.errors.SerializationFailure), two.transaction():
            _snapshot(two)
            _split(one, org, first, at, "first")
            _split(two, org, second, at, "second")
        with pytest.raises(psycopg.errors.CheckViolation, match="already_split"):
            _split(two, org, second, at, "second")
    with db.admin() as c:
        assert c.execute(
            "SELECT count(DISTINCT change_id),count(*) FROM idn.identity_redirect WHERE from_id=%s",
            (org["org_id"],),
        ).fetchone() == (1, 2)


def test_invalid_split_and_empty_redirect(db):
    org = make_org(db, "finite")
    ds = add_full_dataset(db, org, with_extra_program=True)
    a, b = ds["program"]["entity_id"], ds["program2"]["program_entity_id"]
    tok, oid = org["roles"]["editor"]["token"], org["org_id"]
    with db.connect("editor", autocommit=True) as c:
        for at in ("infinity", "-infinity"):
            with pytest.raises(
                psycopg.errors.CheckViolation, match="invalid_effective_at"
            ):
                _split(c, org, _decision(db, org, "split"), at, "nonfinite")
        joined = c.execute(
            """SELECT idn.merge_identity(%s,%s,'program',%s,'program',%s,%s,'2026-01-15 00:00:00+00','merge')""",
            (tok, oid, a, b, _decision(db, org, "merge")),
        ).fetchone()[0]
        with pytest.raises(psycopg.errors.CheckViolation, match="invalid_effective_at"):
            c.execute(
                """SELECT idn.unmerge_identity(%s,%s,%s,%s,'2026-01-15 00:00:00+00','unmerge')""",
                (tok, oid, joined["change_id"], _decision(db, org, "unmerge")),
            )


def test_stale_manifest_never_seals_a_different_set(db):
    org = make_org(db, "manifest")
    ds = add_full_dataset(db, org, with_extra_program=True)
    desired = [x for x in ds["components"] if x not in ds["components2"]]
    oid = org["org_id"]
    et, rt = (org["roles"][k]["token"] for k in ("editor", "reviewer"))
    with (
        db.connect("editor", autocommit=True) as e,
        db.connect("reviewer", autocommit=True) as r,
    ):
        rid = pub.create_release(e, et, oid, "academic", "key")
        pub.declare_coverage(e, et, rid, bounded=pub.exact_coverage([oid], desired))
        pub.add_manifest_entries(e, et, rid, desired)
        decision = pub.create_decision(r, rt, oid, "publish", "ok", [rid])
        with pytest.raises(psycopg.errors.SerializationFailure), r.transaction():
            _snapshot(r)
            pub.add_manifest_entries(e, et, rid, ds["components2"])
            pub.validate_release(r, rt, rid, decision)
        with db.admin() as c:
            assert c.execute(
                "SELECT status,manifest_digest FROM pub.release WHERE id=%s", (rid,)
            ).fetchone() == (
                "draft",
                None,
            )
        pub.declare_coverage(
            e, et, rid, bounded=pub.exact_coverage([oid], ds["components"])
        )
        decision = pub.create_decision(r, rt, oid, "publish", "complete set", [rid])
        assert pub.validate_release(r, rt, rid, decision)["status"] == "passed"


def test_failed_empty_approval_does_not_authorize_later_payload(db):
    org = make_org(db, "empty")
    refs = add_full_dataset(db, org)["components"]
    oid = org["org_id"]
    et, rt = (org["roles"][k]["token"] for k in ("editor", "reviewer"))
    with (
        db.connect("editor", autocommit=True) as e,
        db.connect("reviewer", autocommit=True) as r,
    ):
        rid = pub.create_release(e, et, oid, "academic", "key")
        decision = pub.create_decision(r, rt, oid, "publish", "empty", ["key"])
        assert pub.validate_release(r, rt, rid, decision)["status"] == "failed"
        pub.add_manifest_entries(e, et, rid, refs)
        with pytest.raises(
            psycopg.errors.CheckViolation, match="release_decision_stale"
        ):
            pub.validate_release(r, rt, rid, decision)
        with db.admin() as c:
            assert c.execute(
                "SELECT validation_status FROM pub.release_validation WHERE release_id=%s",
                (rid,),
            ).fetchall() == [("failed",)]
            assert c.execute(
                "SELECT count(*) FROM pub.publication_event WHERE release_id=%s", (rid,)
            ).fetchone() == (0,)
