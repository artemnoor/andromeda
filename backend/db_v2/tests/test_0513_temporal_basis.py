"""Cross-check business periods, knowledge cutoffs and frozen receipt membership."""

from contextlib import contextmanager
from datetime import date, timedelta
from uuid import uuid4

import psycopg
import pytest
from auth_helpers import seed_provenance, setup_org_roles
from remediation_helpers import _facts, add_full_dataset, make_org
from test_0512_isolation import _decision
from test_0512_legacy import _upgrade
from test_0512_legacy import legacy as legacy  # noqa: PLC0414

from andromeda_db2 import operations_publication as pub

DAY = date(2026, 1, 1)
END = date(2027, 1, 1)


def _release(e, r, org, key, day=DAY, **options):
    return pub.publish_release(
        e,
        org["roles"]["editor"]["token"],
        r,
        org["roles"]["reviewer"]["token"],
        org["org_id"],
        "academic",
        key,
        valid_on=day,
        **options,
    )


def _relation(
    conn, org, src, dst=None, *, earlier=None, start=None, end=None, recorded=None
):
    return conn.execute(
        """SELECT core.create_org_relation(%s,%s,'administrative_subordination','org_unit',%s,%s,%s,%s,
                 %s,%s,%s,%s,%s,NULL,%s,%s,%s,%s,%s)""",
        (
            org["roles"]["editor"]["token"],
            org["org_id"],
            src,
            "org_unit" if dst else None,
            dst,
            dst is None,
            "verified" if dst else "unverified",
            start,
            end,
            start is None,
            end is None,
            earlier,
            org["prov"]["observation_id"],
            org["prov"]["decision_id"],
            str(uuid4()),
            recorded,
        ),
    ).fetchone()[0]


def _withdraw(conn, org, ref):
    return conn.execute(
        "SELECT core.retract_org_relation(%s,%s,%s)",
        (org["roles"]["editor"]["token"], org["org_id"], ref),
    ).fetchone()[0]


def _units(db):
    org = make_org(db, "replacement")
    ds = add_full_dataset(db, org, with_second_unit=True)
    return org, ds["unit"]["entity_id"], ds["unit2"]["entity_id"]


def _members(c, org, day=DAY, at=None):
    return dict(
        c.execute(
            """SELECT s.row_version_ref,s.period_state
           FROM pub._selection(%s,'academic',%s,coalesce(%s::timestamptz,clock_timestamp())) s
           JOIN core.org_relation r ON s.row_version_ref=r.id
          WHERE s.component_kind='org_relation' AND r.relation_kind='administrative_subordination'""",
            (org["org_id"], day, at),
        )
    )


def test_relation_timed_replacement(db):
    org, src, dst = _units(db)
    tok = org["roles"]["reader"]["token"]
    with (
        db.connect("editor", autocommit=True) as e,
        db.connect("reviewer", autocommit=True) as r,
        db.connect("reader", autocommit=True) as rd,
        db.admin() as c,
    ):
        first = _relation(e, org, src)
        old = _release(e, r, org, "before")
        assert old["validation"]["status"] == "passed", old["validation"]
        rid = old["release_id"]
        frozen = pub.read_release(rd, tok, rid, exact=True)
        before = c.execute("SELECT clock_timestamp()").fetchone()[0]
        after = _relation(e, org, src, dst, earlier=first, start=DAY, end=END)
        assert _members(c, org, at=before) == {first: "active"}
        assert _members(c, org, DAY - timedelta(days=1)) == {first: "active"}
        assert _members(c, org, END) == {first: "active"}
        assert _members(c, org) == {after: "active"}, (
            "displaced relation in current snapshot"
        )
        assert _members(c, org, END - timedelta(days=1)) == {after: "active"}
        new = _release(e, r, org, "after")
        assert new["validation"]["status"] == "passed"
        active = pub.read_active_release(rd, tok, org["org_id"], "academic", exact=True)
        refs = {item["row_version_ref"] for item in active["entries"]}
        assert str(after) in refs and str(first) not in refs
        withdrawn = _withdraw(e, org, after)
        assert _members(c, org, at=withdrawn - timedelta(microseconds=1)) == {
            after: "active"
        }
        assert _members(c, org, at=withdrawn) == {}
        assert _members(c, org, END) == {first: "active"}
        assert pub.read_release(rd, tok, rid, exact=True) == frozen
        for release in (old, new):
            proof = pub.verify_release(rd, tok, release["release_id"])
            assert proof["valid"] and proof["receipt_snapshot_verified"]


def test_competing_replacements_are_visible_but_not_publishable(db):
    org, src, dst = _units(db)
    with (
        db.connect("editor", autocommit=True) as e,
        db.connect("reviewer", autocommit=True) as r,
        db.admin() as c,
    ):
        old = _relation(e, org, src)
        left = _relation(e, org, src, dst, earlier=old, start=DAY, end=END)
        right = _relation(e, org, src, earlier=old, start=DAY, end=END)
        assert _members(c, org) == {left: "ambiguous", right: "ambiguous"}
        issue = _release(e, r, org, "ambiguous")
        assert "full_coverage_ambiguous:org_relation" in str(issue["validation"])
        assert "activation" not in issue
        _withdraw(e, org, right)
        assert _members(c, org) == {left: "active"}
        assert _release(e, r, org, "resolved")["validation"]["status"] == "passed"


def test_replacement_is_transitive_across_shorter_windows(db):
    org, src, dst = _units(db)
    with db.connect("editor", autocommit=True) as e, db.admin() as c:
        first = _relation(e, org, src)
        second = _relation(e, org, src, earlier=first, start=END)
        third = _relation(e, org, src, dst, earlier=second, start=DAY, end=END)
        assert _members(c, org, DAY - timedelta(days=1)) == {first: "active"}
        assert _members(c, org) == {third: "active"}
        assert _members(c, org, END) == {second: "active"}
        at = c.execute(
            "SELECT recorded_at FROM core.org_relation WHERE id=%s", (third,)
        ).fetchone()[0]
        with pytest.raises(
            psycopg.errors.CheckViolation, match="temporal_order_violation"
        ):
            _relation(
                e, org, src, earlier=third, recorded=at - timedelta(microseconds=1)
            )


def test_cycle_guard_uses_both_axes_and_displacement(db):
    org, a, b = _units(db)
    with db.connect("editor", autocommit=True) as e, db.admin() as c:
        first = _relation(e, org, a, b)
        at = c.execute("SELECT clock_timestamp()").fetchone()[0]
        change = _relation(e, org, a, earlier=first, start=DAY, end=END)
        with pytest.raises(psycopg.errors.CheckViolation, match="administrative_cycle"):
            _relation(e, org, b, a, start=DAY, end=END, recorded=at)
        with pytest.raises(psycopg.errors.CheckViolation, match="administrative_cycle"):
            _relation(e, org, b, a, start=DAY, end=END + timedelta(days=1))
        reverse = _relation(e, org, b, a, start=DAY, end=END)
        assert _members(c, org) == {change: "active", reverse: "active"}
        _withdraw(e, org, change)
        assert _members(c, org) == {reverse: "active"}


def test_repeatable_read_must_retry_a_concurrent_relation_change(db):
    org, a, b = _units(db)
    with (
        db.connect("editor", autocommit=True) as one,
        db.connect("editor", autocommit=True) as two,
    ):
        with pytest.raises(psycopg.errors.SerializationFailure), one.transaction():
            one.execute("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ")
            one.execute("SELECT pg_current_snapshot()")
            _relation(two, org, a, b)
            _relation(one, org, b, a)
        with pytest.raises(psycopg.errors.CheckViolation, match="administrative_cycle"):
            _relation(one, org, b, a)


@contextmanager
def _school(db):
    oid = str(uuid4())
    roles = setup_org_roles(db, oid, read=True)
    prov = seed_provenance(db, oid, roles, label="timed")
    org = {"org_id": oid, "prov": prov, "roles": roles}
    et, it, rt = (roles[k]["token"] for k in ("editor", "importer", "reader"))
    obs, dec = prov["observation_id"], prov["decision_id"]
    with (
        db.connect("editor", autocommit=True) as e,
        db.connect("reviewer", autocommit=True) as r,
        db.connect("importer", autocommit=True) as i,
        db.connect("reader", autocommit=True) as rd,
    ):
        org["org_version_id"] = e.execute(
            """SELECT core.create_organization(%s,%s,'Timed','university',NULL,NULL,'active',
            NULL,NULL,true,true,%s,%s,'org')""",
            (et, oid, obs, dec),
        ).fetchone()[0]["version_id"]
        ver = org["org_version_id"]
        _facts(
            i,
            e,
            oid,
            roles,
            prov,
            "organization",
            oid,
            ver,
            {"status": "active"},
            "status",
        )
        add_full_dataset(db, org)

        def accept(
            key, start=DAY, end=END, *, future=False, claim_end=None, prior=None
        ):
            claim = i.execute(
                """SELECT prv.record_claim(%s,%s,'organization',%s,'organization.official_name',
                       'Timed',NULL,NULL,NULL,NULL,'known',%s,%s,p_valid_to=>%s)""",
                (it, oid, oid, obs, key, claim_end),
            ).fetchone()[0]
            i.execute(
                """SELECT prv.link_evidence(%s,%s,%s,%s,NULL,'supports','primary',NULL,'available')""",
                (it, oid, claim, obs),
            )
            return e.execute(
                """SELECT prv.accept_fact(%s,%s,'organization',%s,%s,'organization.official_name',
                      ARRAY[%s]::uuid[],'organization',%s,%s,p_valid_from=>%s,p_valid_to=>%s,
                      p_idempotency_key=>%s,p_supersedes_id=>%s,
                      p_recorded_at=>CASE WHEN %s THEN clock_timestamp()+interval '1 day' END)""",
                (et, oid, oid, ver, claim, oid, dec, start, end, key, prior, future),
            ).fetchone()[0]["id"]

        def status(day=DAY, at=None):
            return rd.execute(
                """SELECT prv.accepted_fact_at_checked(%s,'organization.official_name',
                'organization',%s,%s,coalesce(%s::timestamptz,clock_timestamp()))""",
                (rt, oid, day, at),
            ).fetchone()[0]

        yield org, accept, status, e, r, rd


def _receipt_set(c, rid):
    ids, proof = c.execute(
        """SELECT receipt_ids::text[],coverage_report->'receipt_snapshot'
              FROM pub.release_validation WHERE release_id=%s AND validation_status='passed'""",
        (rid,),
    ).fetchone()
    assert proof["contract"] == "receipt-set-v1"
    assert proof["count"] == len(set(ids)) == len(ids)
    assert proof["count"] <= proof["claim_links"]
    assert 0 < proof["unknown_periods"] < proof["count"]
    assert proof["unknown_claim_periods"] > 0
    return set(ids), proof


@pytest.mark.parametrize("reason", ["outside", "future", "claim"])
def test_academic_receipt_must_apply_to_release(db, reason):
    with _school(db) as (org, accept, status, e, r, rd), db.admin() as c:
        original = accept(
            "original",
            date(2025, 1, 1),
            DAY if reason == "outside" else END,
            future=reason == "future",
            claim_end=DAY if reason == "claim" else None,
        )
        assert status()["status"] == "unknown"
        result = _release(e, r, org, "after")
        assert result["validation"]["status"] == "failed", (
            "accepted an inapplicable receipt"
        )
        assert "entry_missing_receipt:organization:" in str(result["validation"])
        assert "activation" not in result
        current = accept("current")
        assert status()["receipt_id"] == current
        fixed = _release(e, r, org, "repaired")
        assert fixed["validation"]["status"] == "passed"
        rid = fixed["release_id"]
        ids, _ = _receipt_set(c, rid)
        assert current in ids and original not in ids
        assert pub.verify_release(rd, org["roles"]["reader"]["token"], rid)[
            "receipt_snapshot_verified"
        ]


def test_late_commit_does_not_change_frozen_receipt_membership(db):
    with (
        _school(db) as (org, accept, _status, e, r, rd),
        db.connect("editor", autocommit=True) as publisher,
        db.admin() as c,
    ):
        for connection in (publisher, r, rd):
            connection.execute("SET lock_timeout='3s'")
        original = accept("original")
        tok = org["roles"]["reader"]["token"]
        with e.transaction():
            pending = accept("pending")
            assert c.execute(
                "SELECT NOT EXISTS(SELECT FROM prv.accepted_fact WHERE id=%s)",
                (pending,),
            ).fetchone() == (True,)
            old = _release(publisher, r, org, "visible")
            rid = old["release_id"]
            ids, snapshot = _receipt_set(c, rid)
            assert original in ids and pending not in ids
            frozen = pub.read_release(rd, tok, rid, exact=True)
        # Replaying the time predicate now would include a transaction which
        # was invisible at validation, even with no clock skew or backdating.
        assert c.execute(
            """SELECT f.recorded_at<=v.evaluated_at FROM prv.accepted_fact f
                 CROSS JOIN pub.release_validation v WHERE f.id=%s AND v.release_id=%s""",
            (pending, rid),
        ).fetchone() == (True,)
        check = pub.verify_release(rd, tok, rid)
        assert check["valid"] and check["receipt_snapshot_verified"]
        assert _receipt_set(c, rid) == (ids, snapshot)
        assert pub.read_release(rd, tok, rid, exact=True) == frozen
        next_issue = _release(publisher, r, org, "also-pending")
        later, proof = _receipt_set(c, next_issue["release_id"])
        assert later == ids | {pending}
        assert proof["bindings"] != snapshot["bindings"]


def test_sealed_receipt_ids_survive_withdrawal_and_new_evidence(db):
    with _school(db) as (org, accept, status, e, r, rd), db.admin() as c:
        original = accept("original")
        tok = org["roles"]["reader"]["token"]
        old = _release(e, r, org, "initial")
        rid = old["release_id"]
        ids, proof = _receipt_set(c, rid)
        assert original in ids
        frozen = pub.read_release(rd, tok, rid, exact=True)
        at = c.execute("SELECT clock_timestamp()").fetchone()[0]
        e.execute(
            "SELECT prv.retract_fact(%s,%s,%s,%s)",
            (
                org["roles"]["editor"]["token"],
                org["org_id"],
                original,
                _decision(db, org, "retract"),
            ),
        )
        assert status(at=at)["receipt_id"] == original
        assert status()["status"] == "unknown"
        rd.execute("SET TIME ZONE 'America/New_York'")
        rd.execute("SET DateStyle='German, DMY'")
        checked = pub.verify_release(rd, tok, rid)
        assert checked["receipt_snapshot_verified"] and checked["snapshot_verified"]
        assert not checked["valid"] and "entry_missing_receipt" in str(
            checked["errors"]
        )
        current = accept("current")
        assert current not in ids
        assert pub.verify_release(rd, tok, rid)["valid"]
        assert (ids, proof) == _receipt_set(c, rid)
        rd.execute("RESET TimeZone")
        rd.execute("RESET DateStyle")
        assert pub.read_release(rd, tok, rid, exact=True) == frozen
        new = _release(e, r, org, "next")
        subsequent, summary = _receipt_set(c, new["release_id"])
        assert subsequent == (ids - {original}) | {current}
        assert proof["bindings"] != summary["bindings"]
        # Simulate a different in-memory UUID array. Never mutate the stored proof.
        errors = c.execute(
            """SELECT pub._proof_errors(jsonb_populate_record(v,
             jsonb_build_object('receipt_ids',array_replace(receipt_ids,%s::uuid,%s::uuid))))
             FROM pub.release_validation v WHERE release_id=%s""",
            (original, current, rid),
        ).fetchone()[0]
        assert "snapshot_proof_mismatch" in errors


def test_transitive_receipt_correction_uses_the_same_date_as_the_reader(db):
    with _school(db) as (org, accept, status, e, r, _rd), db.admin() as c:
        first = accept("one", date(2025, 1, 1), date(2028, 1, 1))
        second = accept("two", END, date(2028, 1, 1), prior=first)
        third = accept("three", prior=second)
        timeline = [
            (DAY - timedelta(days=1), first),
            (DAY, third),
            (END, second),
        ]
        for day, expected in timeline:
            assert status(day)["receipt_id"] == expected, (
                "wrong receipt after correction"
            )
        for day, expected in timeline:
            issue = _release(e, r, org, str(day), day)
            ids, _ = _receipt_set(c, issue["release_id"])
            assert ids & {first, second, third} == {expected}


def test_future_replacement_cannot_be_withdrawn_before_recording(db):
    org, a, b = _units(db)
    with db.connect("editor", autocommit=True) as e, db.admin() as c:
        now = c.execute("SELECT clock_timestamp()").fetchone()[0]
        old = _relation(e, org, a)
        when = now + timedelta(days=1)
        new = _relation(e, org, a, b, earlier=old, recorded=when)
        assert _members(c, org) == {old: "active"}
        with pytest.raises(
            psycopg.errors.CheckViolation, match="org_relation_retraction_order"
        ):
            _withdraw(e, org, new)
        assert _members(c, org, at=when) == {new: "active"}


def test_future_receipt_cannot_be_withdrawn_before_recording(db):
    with _school(db) as (org, accept, status, e, _r, _rd), db.admin() as c:
        now = c.execute("SELECT clock_timestamp()").fetchone()[0]
        old = accept("old")
        new = accept("new", future=True, prior=old)
        assert status()["receipt_id"] == old
        with pytest.raises(
            psycopg.errors.CheckViolation, match="accepted_fact_retraction_order"
        ):
            e.execute(
                "SELECT prv.retract_fact(%s,%s,%s,%s)",
                (
                    org["roles"]["editor"]["token"],
                    org["org_id"],
                    new,
                    _decision(db, org, "retract"),
                ),
            )
        assert status(at=now + timedelta(days=2))["receipt_id"] == new


def test_empty_legacy_interval_cannot_displace_a_predecessor(legacy):
    _upgrade(legacy.migrator_dsn, legacy.database, "0016_dependencies")
    first_org, a, b = _units(legacy)
    with legacy.connect("editor", autocommit=True) as e:
        at = e.execute("SELECT clock_timestamp()").fetchone()[0] + timedelta(days=1)
        first = _relation(e, first_org, a)
        replacement = _relation(e, first_org, a, b, earlier=first, recorded=at)
        withdrawn_at = _withdraw(e, first_org, replacement)
        assert withdrawn_at < at
    with _school(legacy) as (org, accept, status, e, _r, rd):
        old = accept("old")
        new = accept("new", future=True, prior=old)
        ts = e.execute(
            "SELECT prv.retract_fact(%s,%s,%s,%s)",
            (
                org["roles"]["editor"]["token"],
                org["org_id"],
                new,
                _decision(legacy, org, "retract"),
            ),
        ).fetchone()[0]
        assert status()["receipt_id"] == old
    _upgrade(legacy.migrator_dsn, legacy.database, "head")
    later = at + timedelta(days=1)
    with legacy.admin() as c, legacy.connect("reader", autocommit=True) as rd:
        assert _members(c, first_org, at=later) == {first: "active"}
        assert c.execute(
            "SELECT recorded_at,retracted_at FROM core.org_relation WHERE id=%s",
            (replacement,),
        ).fetchone() == (at, withdrawn_at)
        assert c.execute(
            "SELECT recorded_at>retracted_at,retracted_at FROM prv.accepted_fact WHERE id=%s",
            (new,),
        ).fetchone() == (True, ts)
        assert c.execute(
            """SELECT count(*) FROM pg_constraint WHERE NOT convalidated
               AND conname IN ('org_relation_retraction_order','accepted_fact_retraction_order')"""
        ).fetchone() == (2,)
        assert rd.execute(
            """SELECT prv.accepted_fact_at_checked(%s,'organization.official_name',
                  'organization',%s,%s,%s)->>'receipt_id'""",
            (org["roles"]["reader"]["token"], org["org_id"], DAY, later),
        ).fetchone() == (old,)
        assert (
            c.execute(
                "SELECT id::text FROM prv._displaced_receipts(%s,%s) WHERE id = %s",
                (DAY, later, old),
            ).fetchall()
            == []
        )


def test_pre_0017_receipt_set_is_irrecoverable(legacy):
    _upgrade(legacy.migrator_dsn, legacy.database, "0016_dependencies")
    with _school(legacy) as (org, accept, _status, e, r, rd):
        accept("expired", date(2025, 1, 1), DAY)
        rid = _release(e, r, org, "pre-0017")["release_id"]
        token = org["roles"]["reader"]["token"]
        payload = pub.read_release(rd, token, rid, exact=True)
        assert "receipt_snapshot" not in payload["coverage_report"]
        assert pub.verify_release(rd, token, rid)["valid"]
    _upgrade(legacy.migrator_dsn, legacy.database, "head")
    with legacy.connect("reader", autocommit=True) as rd, legacy.admin() as c:
        assert pub.read_release(rd, token, rid, exact=True) == payload
        check = pub.verify_release(rd, token, rid)
        assert check["snapshot_verified"] and not check["receipt_snapshot_verified"]
        assert not check["valid"] and "entry_missing_receipt" in str(check["errors"])
        assert c.execute(
            "SELECT receipt_ids IS NULL FROM pub.release_validation WHERE release_id=%s",
            (rid,),
        ).fetchone() == (True,)
