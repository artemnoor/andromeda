"""REQ-PUB-03 on synthetic compatibility records and disposable PostgreSQL."""

from concurrent.futures import ThreadPoolExecutor
from datetime import datetime
from threading import Barrier

import psycopg
import pytest
from helpers import LOGIN_ROLES
from test_0512_legacy import _upgrade
from test_0512_legacy import legacy as legacy  # noqa: PLC0414
from test_compat import SOURCE, seed_profiles
from test_compat import profile_db as profile_db  # noqa: PLC0414

from andromeda_db2 import compat
from andromeda_db2.sandbox import _compare_publication

WHY = "Уточняются условия приёма"
OLD = "SELECT compat.withdraw('release')"
NEW = "SELECT compat.withdraw('release', %s)"


def history(db):
    return compat.publication_history(db.role_dsns["reviewer"], "release")


def assert_legacy(event, action, instant):
    assert datetime.fromisoformat(event["occurred_at"]) == instant
    assert event == {
        "release_key": "release",
        "action": action,
        "occurred_at": event["occurred_at"],
        "source_bundle_sha256": SOURCE,
        "projection_sha256": "0" * 64,
        "decision_id": None,
        "actor": None,
        "reason": None,
        "status": "legacy_unknown",
    }


def assert_unavailable(db):
    with (
        pytest.raises(compat.CompatibilityUnavailable),
        compat.snapshot(db.role_dsns["reader"]),
    ):
        pytest.fail("withdrawn projection is still current")


def test_decision_identity_time_and_exact_replay(profile_db):
    db = profile_db
    editor = db.role_dsns["editor"]
    assert compat.publication_history(db.role_dsns["reviewer"], "absent") == []
    with db.admin() as root:
        published = root.execute(
            "SELECT activated_at FROM compat.publication"
        ).fetchone()[0]
    (before,) = history(db)
    assert_legacy(before, "publish", published)
    reason = "я" * 500
    receipt = compat.withdraw(editor, "release", "\u2003\t" + reason + "\n\u00a0")
    assert receipt["replayed"] is False
    assert receipt["decision_id"]
    assert receipt["release_key"] == "release"
    assert compat.withdraw(editor, "release", reason) == dict(receipt, replayed=True)
    with pytest.raises(compat.CompatibilityUnavailable):
        compat.withdraw(editor, "release", WHY)
    with db.connect("editor") as conn, pytest.raises(psycopg.Error):
        conn.execute(OLD)
    # Same effective editor role, distinct login. SECURITY DEFINER must
    # distinguish these actors even when they send an identical reason.
    with db.admin() as root:
        withdrawn = root.execute(
            "SELECT withdrawn_at FROM compat.withdrawal"
        ).fetchone()[0]
        assert published <= withdrawn == datetime.fromisoformat(receipt["withdrawn_at"])
        root.execute("SET LOCAL ROLE andromeda_db2_editor")
        with pytest.raises(psycopg.Error):
            root.execute(NEW, (reason,))
    first, last = history(db)
    assert first == before
    assert last == dict(
        first,
        action="withdraw",
        occurred_at=receipt["withdrawn_at"],
        decision_id=receipt["decision_id"],
        actor=LOGIN_ROLES["editor"],
        reason=reason,
        status="recorded",
    )
    with db.connect("reviewer") as conn:
        conn.execute("SET LOCAL TIME ZONE 'Asia/Kathmandu'")
        events = conn.execute(
            "SELECT compat.publication_history('release')"
        ).fetchone()[0]
        assert events == [first, last]
        assert datetime.fromisoformat(events[1]["occurred_at"]) == withdrawn
    assert_unavailable(db)


def test_invalid_inputs_never_consume_release(profile_db):
    db = profile_db
    editor = db.role_dsns["editor"]
    for reason in (None, False, {}, 5, "\x00"):
        with pytest.raises(ValueError):
            compat.withdraw(editor, "release", reason)
    with db.connect("editor", autocommit=True) as conn:
        with pytest.raises(psycopg.Error):
            conn.execute(OLD)
        with pytest.raises(psycopg.Error):
            conn.execute(NEW, (None,))
        for reason in (
            "",
            " \t\n\u2003",
            "\u200b\u200d",
            "Portal revoke",
            " PORTAL\t Revoke ",
            "Portal\u200b revoke",
            "я" * 501,
        ):
            with pytest.raises(psycopg.Error):
                conn.execute(NEW, (reason,))
            with pytest.raises(compat.CompatibilityUnavailable):
                compat.withdraw(editor, "release", reason)
    with pytest.raises(compat.CompatibilityUnavailable):
        compat.withdraw(editor, "absent", WHY)
    with compat.snapshot(db.role_dsns["reader"]) as reader:
        assert reader.metadata["release_key"] == "release"
    assert len(history(db)) == 1
    assert not compat.withdraw(editor, "release", "Я")["replayed"]


@pytest.mark.parametrize("same", [True, False], ids=["retry", "conflict"])
def test_concurrent_withdrawals(profile_db, same):
    db = profile_db
    gate = Barrier(2, timeout=10)

    def attempt(reason):
        with db.connect("editor") as conn:
            conn.execute("SET LOCAL statement_timeout = '10s'")
            gate.wait()
            try:
                return conn.execute(NEW, (reason,)).fetchone()[0]
            except psycopg.Error as error:
                assert error.sqlstate == "23505"
                return None

    reasons = [WHY, WHY if same else "Отменён набор"]
    with ThreadPoolExecutor(2) as pool:
        results = list(pool.map(attempt, reasons))
    (winner,) = [i for i, r in enumerate(results) if r and not r["replayed"]]
    receipt = results[winner]
    assert results[1 - winner] == (dict(receipt, replayed=True) if same else None)
    _, event = history(db)
    assert event["reason"] == reasons[winner]
    assert event["decision_id"] == receipt["decision_id"]
    assert_unavailable(db)


def test_read_lock_and_rollback_preserve_visibility(profile_db):
    db = profile_db
    before = history(db)
    with compat.snapshot(db.role_dsns["reader"]), db.connect("editor") as conn:
        conn.execute("SET LOCAL lock_timeout='200ms'")
        with pytest.raises(psycopg.errors.LockNotAvailable):
            conn.execute(NEW, (WHY,))
    with db.connect("editor") as conn:
        assert not conn.execute(NEW, (WHY,)).fetchone()[0]["replayed"]
        conn.rollback()
    assert history(db) == before
    with compat.snapshot(db.role_dsns["reader"]) as reader:
        assert reader.metadata["release_key"] == "release"
    assert not compat.withdraw(db.role_dsns["editor"], "release", WHY)["replayed"]


def test_compat_decision_privileges_and_immutability(profile_db):
    db = profile_db
    with db.admin() as root:
        oid = root.execute("SELECT 'compat.decision_event'::regclass::oid").fetchone()[
            0
        ]
    for role in LOGIN_ROLES:
        with db.connect(role, autocommit=True) as conn:
            for privilege in ("SELECT", "INSERT", "UPDATE", "DELETE", "TRUNCATE"):
                assert not conn.execute(
                    "SELECT has_table_privilege(%s::oid, %s)",
                    (oid, privilege),
                ).fetchone()[0]
            with pytest.raises(psycopg.errors.InsufficientPrivilege):
                conn.execute("SELECT compat._install_reviewed('x','[]')")
            if role != "editor":
                with pytest.raises(psycopg.errors.InsufficientPrivilege):
                    conn.execute(NEW, (WHY,))
            if role != "reviewer":
                with pytest.raises(psycopg.errors.InsufficientPrivilege):
                    conn.execute("SELECT compat.publication_history('release')")
    compat.withdraw(db.role_dsns["editor"], "release", WHY)
    before = history(db)
    with db.admin(autocommit=True) as root:
        assert (
            root.execute("SELECT count(*) FROM compat.decision_event").fetchone()[0]
            == 1
        )
        assert root.execute(
            """SELECT EXISTS (SELECT FROM pg_constraint WHERE contype='f'
               AND conrelid='compat.decision_event'::regclass
               AND confrelid='compat.publication'::regclass AND convalidated)"""
        ).fetchone()[0]
        for sql in (
            "UPDATE compat.decision_event SET release_key=release_key",
            "DELETE FROM compat.decision_event",
        ):
            with pytest.raises(psycopg.Error):
                root.execute(sql)
    assert history(db) == before


def test_upgrade_preserves_unknown_decisions_and_old_replay(legacy):
    db = legacy
    _upgrade(db.migrator_dsn, db.database, "0039_taxonomy_guard")
    seed_profiles(db)
    with db.connect("editor") as conn:
        conn.execute(OLD)
    with db.admin() as root:
        stamps = root.execute(
            """SELECT activated_at, withdrawn_at FROM compat.publication
               JOIN compat.withdrawal USING (release_key)"""
        ).fetchone()
    _upgrade(db.migrator_dsn, db.database, "head")
    before = history(db)
    published, removed = before
    assert_legacy(published, "publish", stamps[0])
    assert_legacy(removed, "withdraw", stamps[1])
    with db.connect("editor") as conn:
        conn.execute(OLD)
    with pytest.raises(compat.CompatibilityUnavailable):
        compat.withdraw(db.role_dsns["editor"], "release", WHY)
    for sql, args in ((OLD, ()), (NEW, (WHY,))):
        with db.connect("editor") as conn:
            conn.execute("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ")
            with pytest.raises(psycopg.errors.InvalidParameterValue):
                conn.execute(sql, args)
    assert history(db) == before
    assert_unavailable(db)


def test_sealed_restore_requires_identical_decision_history(profile_db):
    # Two sessions observe the same release. Only one sees an extra, uncommitted
    # decision, simulating a copy whose decisions differ despite identical times.
    with profile_db.admin() as original, profile_db.admin() as copy:
        _compare_publication(original, copy)
        copy.execute(
            """INSERT INTO compat.decision_event(release_key, action, actor, reason)
               VALUES ('release', 'publish', session_user, 'Unmatched decision')"""
        )
        with pytest.raises(RuntimeError, match="Publication decisions changed"):
            _compare_publication(original, copy)
        copy.rollback()
        _compare_publication(original, copy)
