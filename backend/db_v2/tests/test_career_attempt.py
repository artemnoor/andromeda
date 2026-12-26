"""Synthetic, disposable PostgreSQL checks. The SDK callback here models the API clock only."""

from concurrent.futures import ThreadPoolExecutor
from datetime import UTC, datetime, timedelta

import psycopg
import pytest
from test_compat import _request
from test_compat import (
    profile_db as profile_db,  # noqa: PLC0414 - re-export the synthetic fixture
)

from andromeda_db2.compat import (
    CompatibilityUnavailable,
    ReplayReceipt,
    ResultStore,
    StaleResult,
    delete_result,
    expire_results,
    revoke_result,
    snapshot,
    withdraw,
)

VERSION = "discover-1"


def command(marker="case", rank=1):
    return _request(
        marker,
        recommendations=[{"programKey": "program", "rank": rank}],
        otherPrograms=[],
    )


def replay(reader, payload):
    now = datetime.now(UTC)
    return ReplayReceipt(VERSION, now, datetime.now(UTC))


def counts(db):
    with db.admin() as conn:
        return conn.execute("""SELECT (SELECT count(*) FROM compat.test_attempt),
            (SELECT count(*) FROM compat.test_result),(SELECT count(*) FROM compat.recommendation)""").fetchone()


def test_definition_and_private_roles(profile_db):
    db = profile_db
    with snapshot(db.role_dsns["reader"]) as reader:
        definition = reader.replay_inputs()["questionnaire"]
    assert definition["version"] == VERSION
    assert [
        (q["code"], q["kind"], len(q["options"])) for q in definition["questions"]
    ] == [
        ("interests", "multi_choice", 1),
        ("activity", "single_choice", 5),
        ("avoid", "multi_choice", 1),
        ("compare", "scale", 5),
    ]
    assert counts(db) == (0, 0, 0)
    with db.admin() as conn:
        assert conn.execute("""SELECT count(*) FROM pg_class WHERE relnamespace='compat'::regnamespace
            AND relname IN ('test_attempt','test_result','recommendation','career_test','career_version',
                'test_question','test_option') AND relrowsecurity""").fetchone() == (7,)
        with pytest.raises(psycopg.Error):
            conn.execute("UPDATE compat.test_option SET label='Different'")
    for role, stmt in [
        ("reader", "SELECT * FROM compat.test_attempt"),
        ("reader", "DELETE FROM compat.recommendation"),
        ("editor", "SELECT * FROM compat.test_result"),
        ("importer", "INSERT INTO compat.test_attempt DEFAULT VALUES"),
        ("editor", "SELECT compat.questionnaire()"),
        ("reviewer", "UPDATE compat.test_question SET title='Other'"),
    ]:
        with (
            db.connect(role) as conn,
            pytest.raises(psycopg.errors.InsufficientPrivilege),
        ):
            conn.execute(stmt)


def test_result_binding_and_concurrent_idempotency(profile_db):
    db = profile_db
    store = ResultStore(db.role_dsns["reader"], verify=replay)
    cmd = command()
    start = datetime.now(UTC) - timedelta(minutes=1)

    def save(_):
        return store.save(
            **cmd, declared_version=VERSION, started=start, require_replay=True
        )

    with ThreadPoolExecutor(2) as pool:
        assert sorted(pool.map(save, range(2))) == ["created", "existing"]
    assert (
        store.save(
            **cmd, declared_version=VERSION, started=start - timedelta(seconds=5)
        )
        == "existing"
    )
    assert counts(db) == (1, 1, 1)
    with db.admin() as conn:
        assert (
            conn.execute("""SELECT a.version_source,a.start_status,a.started_at,
            a.started_at<t.recalculated_at AND t.recalculated_at<=t.recommendations_at
            AND t.recommendations_at<=r.saved_at,
            r.payload->'recommendations'->(m.rank-1)->>'programKey',v.test_key,v.algorithm_key
            FROM compat.result r JOIN compat.test_attempt a USING(result_id)
            JOIN compat.test_result t USING(result_id) JOIN compat.recommendation m USING(result_id)
            JOIN compat.career_version v USING(version_label,policy_version)""").fetchone()
            == (
                "client_claim",
                "client_claim",
                start,
                True,
                "program",
                "discover",
                "rankPrograms",
            )
        )
    assert store.resolve(token_sha256=cmd["token_sha256"]) == cmd["payload"]


def test_no_backfill_no_downgrade_and_uncertain_clocks(profile_db):
    db = profile_db
    store = ResultStore(db.role_dsns["reader"], verify=replay)
    legacy = ResultStore(db.role_dsns["reader"])
    assert legacy.save(**command()) == "created"
    assert store.save(**command()) == "existing"
    assert counts(db) == (0, 0, 0)
    assert store.save(**command("old browser")) == "created"
    for hours in (-2, 1):
        assert (
            store.save(
                **command(str(hours)),
                declared_version=VERSION,
                started=datetime.now(UTC) + timedelta(hours=hours),
            )
            == "created"
        )
    with db.admin() as conn:
        assert set(
            conn.execute(
                "SELECT version_source,start_status,started_at FROM compat.test_attempt"
            )
        ) == {
            ("replay_only", "unknown", None),
            ("client_claim", "late", None),
            ("client_claim", "invalid", None),
        }
    with pytest.raises(CompatibilityUnavailable):
        legacy.save(**command("no callback"), require_replay=True)
    with pytest.raises(StaleResult):
        store.save(**command("stale"), declared_version="discover-0")
    assert counts(db) == (3, 3, 3)


def test_rollback_bad_rank_version_and_clock(profile_db):
    db = profile_db
    reader = db.role_dsns["reader"]
    with pytest.raises(CompatibilityUnavailable):
        ResultStore(reader, verify=replay).save(**command(rank=2))
    past = datetime.now(UTC) - timedelta(days=2)
    with pytest.raises(CompatibilityUnavailable):
        ResultStore(reader, verify=lambda *_: ReplayReceipt(VERSION, past, past)).save(
            **command()
        )
    with pytest.raises(StaleResult):
        ResultStore(
            reader, verify=lambda *_: ReplayReceipt("unknown", past, past)
        ).save(**command())
    with db.admin() as conn:
        assert conn.execute("SELECT count(*) FROM compat.result").fetchone() == (0,)
        assert conn.execute("SELECT count(*) FROM compat.result_event").fetchone() == (
            0,
        )
    assert counts(db) == (0, 0, 0)


def test_erasure_and_publication_withdrawal(profile_db):
    db = profile_db
    reader, editor = (db.role_dsns[r] for r in ("reader", "editor"))
    store = ResultStore(reader, verify=replay)
    for name in ("delete", "revoke", "withdraw", "expire"):
        assert store.save(**command(name)) == "created"
    assert counts(db) == (4, 4, 4)
    assert delete_result(editor, token_sha256=command("delete")["token_sha256"])
    assert revoke_result(editor, token_sha256=command("revoke")["token_sha256"])
    assert counts(db) == (2, 2, 2)
    with db.admin() as conn:
        conn.execute("ALTER TABLE compat.result DISABLE TRIGGER result_transition")
        conn.execute(
            """UPDATE compat.result SET saved_at=saved_at-interval '2 hours',
            expires_at=expires_at-interval '2 hours' WHERE token_sha256=%s""",
            (command("expire")["token_sha256"],),
        )
        conn.execute("ALTER TABLE compat.result ENABLE TRIGGER result_transition")
    assert store.resolve(token_sha256=command("expire")["token_sha256"]) is None
    assert expire_results(editor) == 1 and counts(db) == (1, 1, 1)
    withdraw(editor, "release")
    assert counts(db) == (0, 0, 0)
    with db.admin() as conn:
        assert (
            conn.execute("""SELECT count(*) FROM compat.result
            WHERE payload IS NULL AND payload_sha256 IS NULL AND status<>'active'""").fetchone()
            == (4,)
        )
        assert conn.execute(
            "SELECT count(*) FROM compat.result_event WHERE action='created'"
        ).fetchone() == (4,)
        assert conn.execute("SELECT count(*) FROM compat.test_question").fetchone() == (
            4,
        )
