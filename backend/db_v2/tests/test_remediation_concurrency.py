"""Remediation regressions for publication concurrency/idempotency and unmerge time.

Covers F-08 and F-09.
"""
from __future__ import annotations

import secrets
import time
from concurrent.futures import ThreadPoolExecutor
from datetime import timedelta

import psycopg
import pytest
from remediation_helpers import add_full_dataset, make_org, publish_release
from test_m1_foundation import insert_grant


def _grant(db, org_id, actor_id, permission, *, module="unrestricted"):
    with db.admin() as admin:
        insert_grant(
            admin, organization_id=org_id, actor_id=actor_id, permission=permission,
            module_scope=module, object_scope="unrestricted",
            operation_scope=f"explicit:{permission}", release_scope="unrestricted",
            data_status_scope="unrestricted", organization_scope=f"explicit:{org_id}",
        )
        admin.commit()


def _wait_lock_wait(db, fragment: str, timeout: float = 10.0) -> bool:
    deadline = time.time() + timeout
    while time.time() < deadline:
        with db.admin() as admin:
            n = admin.execute(
                """SELECT count(*) FROM pg_stat_activity
                   WHERE datname=current_database() AND pid<>pg_backend_pid()
                     AND wait_event_type='Lock' AND query ILIKE %s""",
                (f"%{fragment}%",),
            ).fetchone()[0]
        if n:
            return True
        time.sleep(0.05)
    return False


def _decision(db, org, kind, label="dec"):
    with db.connect("reviewer", autocommit=True) as rc:
        return str(rc.execute(
            """SELECT gov.create_decision(%s,%s::uuid,%s,ARRAY[%s]::text[],
                'remediation decision','{}'::text[],NULL,NULL,%s)""",
            (org["roles"]["reviewer"]["token"], org["org_id"], kind, label,
             f"rem-dec-{kind}-{label}-{secrets.token_hex(3)}"),
        ).fetchone()[0])


def test_remediation_f08_activation_timestamp_after_lock_and_history(db):
    org = make_org(db, "race-ts")
    ds = add_full_dataset(db, org, label="race-ts")
    r1 = publish_release(db, org, ds["components"], key="race-ts-v1", activate=False)
    r2 = publish_release(db, org, ds["components"], key="race-ts-v2", activate=False)
    assert r1["validation"]["status"] == "passed" and r2["validation"]["status"] == "passed"
    r1_id, r2_id = r1["release_id"], r2["release_id"]
    reason1 = "race activation R1"
    key1 = "race-idem-" + secrets.token_hex(3)
    blocker = psycopg.connect(db.admin_dsn, autocommit=False)
    try:
        scope = "pub.activate_release:" + r1_id
        digest = "a" * 64
        blocker.execute(
            "INSERT INTO ing.idempotency_record(scope, idempotency_key, payload_digest, state) "
            "VALUES (%s,%s,%s,'in_progress')",
            (scope, key1, digest),
        )
        with ThreadPoolExecutor(max_workers=1) as pool:
            def activate_r1():
                with db.connect("editor", autocommit=True) as ec:
                    return ec.execute(
                        "SELECT pub.activate_release(%s,%s::uuid,%s,%s)",
                        (org["roles"]["editor"]["token"], r1_id, reason1, key1),
                    ).fetchone()[0]
            fut = pool.submit(activate_r1)
            assert _wait_lock_wait(db, "activate_release")
            with db.connect("editor", autocommit=True) as ec:
                result2 = ec.execute(
                    "SELECT pub.activate_release(%s,%s::uuid,'race activation R2',NULL)",
                    (org["roles"]["editor"]["token"], r2_id),
                ).fetchone()[0]
            assert result2["release_id"] == r2_id
            blocker.rollback()
            result1 = fut.result(timeout=25)
            assert result1["release_id"] == r1_id
    finally:
        blocker.close()
    with db.admin() as admin:
        rows = admin.execute(
            """SELECT release_id, id, activated_at, deactivated_at, status, previous_activation_id
               FROM pub.release_activation WHERE scope_org_id=%s::uuid AND channel='academic'
               ORDER BY activated_at, id""",
            (org["org_id"],),
        ).fetchall()
        assert len(rows) == 2
        by_rel = {str(r[0]): r for r in rows}
        a1, a2 = by_rel[r1_id], by_rel[r2_id]
        assert str(a1[5]) == str(a2[1]), (a1, a2)
        assert a2[4] == "completed" and a1[4] == "active"
        assert a1[2] > a2[2], (a1[2], a2[2])
        assert a2[3] >= a2[2], (a2[2], a2[3])
        mid = a2[2] + (a2[3] - a2[2]) / 2
    with db.connect("reader", autocommit=True) as rc:
        hist = rc.execute(
            "SELECT pub.read_release_at(%s,%s::uuid,'academic',%s)",
            (org["roles"]["reader"]["token"], org["org_id"], mid),
        ).fetchone()[0]
        assert hist["id"] == r2_id, hist


def test_remediation_f08_activation_blocked_by_inflight_revocation(db):
    org = make_org(db, "race-rev")
    ds = add_full_dataset(db, org, label="race-rev")
    rel = publish_release(db, org, ds["components"], key="race-rev-v1", activate=False)
    release_id = rel["release_id"]
    assert rel["validation"]["status"] == "passed"
    with db.admin() as admin:
        service_actor = db.create_actor(admin, "race-service", "service")
        editor_actor = org["roles"]["editor"]["actor_id"]
        grant_id = str(admin.execute(
            "SELECT id FROM gov.permission_grant WHERE actor_id=%s::uuid AND permission_code='publish' LIMIT 1",
            (editor_actor,),
        ).fetchone()[0])
        admin.commit()
    _grant(db, org["org_id"], service_actor, "administer", module="explicit:access")
    service_token = db.issue_token_for("service", service_actor, ["service"], org["org_id"])
    blocker = psycopg.connect(db.admin_dsn, autocommit=False)
    try:
        blocker.execute(
            "SELECT pg_advisory_xact_lock(hashtextextended('pub:activate:academic:' || %s::text, 0))",
            (org["org_id"],),
        )
        with ThreadPoolExecutor(max_workers=1) as pool:
            def activate():
                with db.connect("editor", autocommit=True) as ec:
                    return ec.execute(
                        "SELECT pub.activate_release(%s,%s::uuid,'activation before revoke',NULL)",
                        (org["roles"]["editor"]["token"], release_id),
                    ).fetchone()[0]
            fut = pool.submit(activate)
            assert _wait_lock_wait(db, "activate_release")
            with db.connect("service", autocommit=True) as sc:
                sc.execute(
                    "SELECT gov.revoke_grant(%s,%s::uuid,%s::uuid,'revoked during activation')",
                    (service_token, org["org_id"], grant_id),
                )
            blocker.rollback()
            exc = None
            try:
                fut.result(timeout=25)
            except psycopg.Error as err:
                exc = err
            assert exc is not None and "permission_denied" in exc.diag.message_primary, exc
    finally:
        blocker.close()
    with db.admin() as admin:
        assert admin.execute(
            "SELECT count(*) FROM pub.release_activation WHERE release_id=%s::uuid", (release_id,)
        ).fetchone()[0] == 0
        assert admin.execute(
            "SELECT count(*) FROM pub.publication_event WHERE release_id=%s::uuid", (release_id,)
        ).fetchone()[0] == 0
        assert admin.execute(
            "SELECT status FROM pub.release WHERE id=%s::uuid", (release_id,)
        ).fetchone()[0] == "validated"


def test_remediation_f08_validate_idempotency_payload_and_positive_retry(db):
    org = make_org(db, "val-idem")
    ds = add_full_dataset(db, org, label="val-idem")
    with db.connect("editor", autocommit=True) as ec, db.connect("reviewer", autocommit=True) as rc:
        release_id = str(ec.execute(
            "SELECT pub.create_release(%s,%s::uuid,'academic','val-idem',NULL,NULL,NULL)",
            (org["roles"]["editor"]["token"], org["org_id"]),
        ).fetchone()[0])
        ec.execute(
            "SELECT pub.add_release_entry(%s,%s::uuid,'organization',%s::uuid)",
            (org["roles"]["editor"]["token"], release_id, org["org_version_id"]),
        )
        decision = _decision(db, org, "publish", "val-idem")
        first = rc.execute(
            "SELECT pub.validate_release(%s,%s::uuid,'academic-core-05.1','1',%s::uuid,'val-key-1')",
            (org["roles"]["reviewer"]["token"], release_id, decision),
        ).fetchone()[0]
        assert first["status"] == "failed"
        for kind, ref in ds["components"]:
            if kind == "organization":
                continue
            ec.execute(
                "SELECT pub.add_release_entry(%s,%s::uuid,%s,%s::uuid)",
                (org["roles"]["editor"]["token"], release_id, kind, ref),
            )
        exc = None
        try:
            rc.execute(
                "SELECT pub.validate_release(%s,%s::uuid,'academic-core-05.1','1',%s::uuid,'val-key-1')",
                (org["roles"]["reviewer"]["token"], release_id, decision),
            )
        except psycopg.Error as err:
            exc = err
        assert exc is not None and "idempotency_conflict" in exc.diag.message_primary
        # A different request key cannot repurpose an approval for a
        # smaller manifest. Bind a new decision before retrying validation.
        with pytest.raises(psycopg.errors.CheckViolation, match="release_decision_stale"):
            rc.execute(
                "SELECT pub.validate_release(%s,%s::uuid,'academic-core-05.1','1',%s::uuid,'val-key-2')",
                (org["roles"]["reviewer"]["token"], release_id, decision),
            )
        decision = _decision(db, org, "publish", release_id)
        second = rc.execute(
            "SELECT pub.validate_release(%s,%s::uuid,'academic-core-05.1','1',%s::uuid,'val-key-2')",
            (org["roles"]["reviewer"]["token"], release_id, decision),
        ).fetchone()[0]
        assert second["status"] == "passed", second
        # Positive concurrent same-key activation and rollback retry.
        key = "same-activation-key"
        barrier = __import__("threading").Barrier(2)
        def job():
            with db.connect("editor", autocommit=True) as conn:
                barrier.wait(timeout=10)
                return conn.execute(
                    "SELECT pub.activate_release(%s,%s::uuid,'concurrent same key',%s)",
                    (org["roles"]["editor"]["token"], release_id, key),
                ).fetchone()[0]
        with ThreadPoolExecutor(max_workers=2) as pool:
            results = list(pool.map(lambda _: job(), [1, 2]))
        assert results[0]["activation_id"] == results[1]["activation_id"]
        with db.connect("editor") as conn:
            exc = None
            try:
                conn.execute(
                    "SELECT pub.activate_release(%s,%s::uuid,'different reason',%s)",
                    (org["roles"]["editor"]["token"], release_id, key),
                )
            except psycopg.Error as err:
                exc = err
            assert exc is not None and "idempotency_conflict" in exc.diag.message_primary
            conn.rollback()


def test_remediation_f08_retract_blocked_by_inflight_revocation(db):
    org = make_org(db, "race-retract")
    ds = add_full_dataset(db, org, label="race-retract")
    rel = publish_release(db, org, ds["components"], key="race-retract-v1", activate=True)
    release_id = rel["release_id"]
    assert rel["validation"]["status"] == "passed"
    org_id = org["org_id"]
    with db.admin() as admin:
        service_actor = db.create_actor(admin, "race-retract-service", "service")
        grant_id = str(admin.execute(
            "SELECT id FROM gov.permission_grant WHERE actor_id=%s::uuid AND permission_code='publish' LIMIT 1",
            (org["roles"]["editor"]["actor_id"],),
        ).fetchone()[0])
        admin.commit()
    _grant(db, org_id, service_actor, "administer", module="explicit:access")
    service_token = db.issue_token_for("service", service_actor, ["service"], org_id)
    retract_dec = _decision(db, org, "retract", "race-retract")
    blocker = psycopg.connect(db.admin_dsn, autocommit=False)
    try:
        blocker.execute(
            "SELECT pg_advisory_xact_lock(hashtextextended('pub:activate:academic:' || %s::text, 0))",
            (org_id,),
        )
        with ThreadPoolExecutor(max_workers=1) as pool:
            def retract():
                with db.connect("editor", autocommit=True) as ec:
                    return ec.execute(
                        "SELECT pub.retract_release(%s,%s::uuid,'retract before revoke',%s::uuid,NULL)",
                        (org["roles"]["editor"]["token"], release_id, retract_dec),
                    ).fetchone()[0]
            fut = pool.submit(retract)
            assert _wait_lock_wait(db, "retract_release")
            with db.connect("service", autocommit=True) as sc:
                sc.execute(
                    "SELECT gov.revoke_grant(%s,%s::uuid,%s::uuid,'revoked during retract')",
                    (service_token, org_id, grant_id),
                )
            blocker.rollback()
            exc = None
            try:
                fut.result(timeout=25)
            except psycopg.Error as err:
                exc = err
            assert exc is not None and "permission_denied" in exc.diag.message_primary, exc
    finally:
        blocker.close()
    with db.admin() as admin:
        assert admin.execute(
            "SELECT status FROM pub.release WHERE id=%s::uuid", (release_id,)
        ).fetchone()[0] == "validated"
        assert admin.execute(
            "SELECT status FROM pub.release_activation WHERE release_id=%s::uuid", (release_id,)
        ).fetchone()[0] == "active"
        assert admin.execute(
            "SELECT count(*) FROM pub.publication_event WHERE release_id=%s::uuid AND event_type='retracted'",
            (release_id,),
        ).fetchone()[0] == 0


def test_remediation_f09_unmerge_uses_effective_at_for_redirect(db):
    a = make_org(db, "unm-a")
    b = make_org(db, "unm-b")
    _grant(db, b["org_id"], a["roles"]["editor"]["actor_id"], "edit")
    _grant(db, a["org_id"], b["roles"]["editor"]["actor_id"], "edit")
    with db.admin() as admin:
        now = admin.execute("SELECT clock_timestamp()").fetchone()[0]
    merge_dec = _decision(db, b, "merge", "unm-merge")
    unmerge_dec = _decision(db, b, "unmerge", "unm-unmerge")
    eff_merge = now - timedelta(days=2)
    eff_unmerge = now - timedelta(days=1)
    with db.connect("editor", autocommit=True) as ec:
        merged = ec.execute(
            """SELECT idn.merge_identity(%s,%s::uuid,'organization',%s::uuid,
                'organization',%s::uuid,%s::uuid,%s,%s)""",
            (b["roles"]["editor"]["token"], b["org_id"], b["org_id"], a["org_id"],
             merge_dec, eff_merge, "unm-merge-" + secrets.token_hex(3)),
        ).fetchone()[0]
        unmerged = ec.execute(
            """SELECT idn.unmerge_identity(%s,%s::uuid,%s::uuid,%s::uuid,%s,%s)""",
            (b["roles"]["editor"]["token"], b["org_id"], merged["change_id"],
             unmerge_dec, eff_unmerge, "unm-unmerge-" + secrets.token_hex(3)),
        ).fetchone()[0]
    with db.admin() as admin:
        redirect = admin.execute(
            """SELECT valid_from, valid_to, active FROM idn.identity_redirect
               WHERE change_id=%s::uuid AND relation_kind='merge'""",
            (merged["change_id"],),
        ).fetchone()
        assert redirect[2] is False
        assert abs((redirect[1] - eff_unmerge).total_seconds()) < 1, (redirect[1], eff_unmerge)
        change = admin.execute(
            "SELECT effective_at FROM idn.identity_change WHERE id=%s::uuid",
            (unmerged["change_id"],),
        ).fetchone()[0]
        assert change == eff_unmerge
        before_unmerge = admin.execute(
            "SELECT idn.resolve_identity_at('organization',%s::uuid,%s)",
            (b["org_id"], eff_unmerge - timedelta(hours=12)),
        ).fetchone()[0]
        after_unmerge = admin.execute(
            "SELECT idn.resolve_identity_at('organization',%s::uuid,%s)",
            (b["org_id"], eff_unmerge + timedelta(hours=12)),
        ).fetchone()[0]
        assert before_unmerge == __import__("uuid").UUID(a["org_id"])
        assert after_unmerge == __import__("uuid").UUID(b["org_id"])
