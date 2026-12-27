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
    withdraw(editor, "release", "Retire the verified test snapshot")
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


@pytest.mark.parametrize(
    "defect",
    ["ambiguous", "unverified", "other_program", "missing_program", "other_plan"],
)
def test_profile_rank_requires_exact_release_plan(profile_db, defect):
    db = profile_db
    with db.admin() as conn:
        # Simulate an inconsistent materialization before an attempted save.
        conn.execute("ALTER TABLE compat.record DISABLE TRIGGER immutable")
        if defect == "ambiguous":
            conn.execute("""INSERT INTO compat.record
                SELECT release_key,kind,'other',body||'{"external_key":"other"}'::jsonb
                FROM compat.record WHERE kind='plans'""")
        elif defect == "missing_program":
            conn.execute("DELETE FROM compat.record WHERE kind='programs'")
        elif defect == "other_plan":
            conn.execute("""UPDATE compat.record SET body=jsonb_set(body,
                '{profiles,0,plan_key}','"other"') WHERE kind='profiles'""")
        else:
            field = "profile_link_status" if defect == "unverified" else "program_key"
            conn.execute(
                """UPDATE compat.record SET body=body||jsonb_build_object(%s::text,'other')
                WHERE kind='plans'""",
                (field,),
            )
        conn.execute("ALTER TABLE compat.record ENABLE TRIGGER immutable")
    with pytest.raises(CompatibilityUnavailable):
        ResultStore(db.role_dsns["reader"], verify=replay).save(**command())
    assert counts(db) == (0, 0, 0)
    with db.admin() as conn:
        assert conn.execute("SELECT count(*) FROM compat.result_event").fetchone() == (
            0,
        )


def test_profile_does_not_authorize_an_implementation(profile_db):
    db = profile_db
    ResultStore(db.role_dsns["reader"], verify=replay).save(**command())
    with db.admin() as conn:
        assert conn.execute(
            """SELECT status,release_key,plan_key FROM compat.recommendation"""
        ).fetchall() == [("preliminary", "release", "plan")]
        for field, value, error in [
            ("status", "active", psycopg.errors.CheckViolation),
            ("release_key", "another", psycopg.errors.InvalidParameterValue),
            ("plan_key", "another", psycopg.errors.InvalidParameterValue),
        ]:
            with pytest.raises(error), conn.transaction():
                (result_id,) = conn.execute(
                    "DELETE FROM compat.recommendation RETURNING result_id"
                ).fetchone()
                conn.execute(
                    f"INSERT INTO compat.recommendation(result_id,rank,{field}) VALUES (%s,1,%s)",
                    (result_id, value),
                )
        assert conn.execute(
            "SELECT count(*) FROM compat.recommendation"
        ).fetchone() == (1,)


def test_legacy_0026_result_replayed_without_attribution_backfill(template_cluster):
    from uuid import uuid4

    from conftest import _make_test_database
    from test_compat import seed_profiles
    from test_remediation_migration_upgrade import _upgrade

    cluster = template_cluster["cluster"]
    name = "andromeda_db2_test_upgrade_" + uuid4().hex[:8]
    cluster.bootstrap(name)
    db = _make_test_database(template_cluster, name)
    with db.admin() as conn:
        assert conn.execute("SELECT current_database()").fetchone() == (name,)
    _upgrade(db.migrator_dsn, name, "0026_compat")
    seed_profiles(db)
    dsn = db.role_dsns["reader"]
    old = command("from 26")
    store = ResultStore(dsn)
    assert store.save(**old) == "created"
    with snapshot(dsn) as reader:
        assert reader.metadata["schema_revision"] == "0026_compat"
    with db.admin() as conn:
        original = conn.execute("SELECT * FROM compat.result").fetchone()
        old_verifier = conn.execute(
            "SELECT verifier_sha256 FROM compat.result_policy"
        ).fetchone()[0]
    _upgrade(db.migrator_dsn, name, "0027_review")
    _upgrade(db.migrator_dsn, name, "0027_review")
    with snapshot(dsn) as reader:
        assert reader.metadata["schema_revision"] == "0027_review"
        inputs = reader.replay_inputs()
    with db.admin() as conn:
        assert conn.execute("SELECT * FROM compat.result").fetchone() == original
        assert (
            conn.execute("SELECT verifier_sha256 FROM compat.result_policy").fetchone()[
                0
            ]
            == old_verifier
        )
        assert (
            conn.execute(
                "SELECT verifier_sha256 FROM compat.career_version"
            ).fetchone()[0]
            == inputs["verifier"]
        )
        assert old_verifier != inputs["verifier"]
    current = ResultStore(dsn, verify=replay)
    assert current.resolve(token_sha256=old["token_sha256"]) == old["payload"]
    assert current.save(**old, require_replay=True) == "existing"
    assert counts(db) == (0, 0, 0)
    assert current.save(**command("from 27"), require_replay=True) == "created"
    assert counts(db) == (1, 1, 1)


@pytest.mark.parametrize("level", ["repeatable read", "serializable"])
def test_concurrent_withdrawal_clears_committed_attempts(profile_db, level):
    db = profile_db
    store = ResultStore(db.role_dsns["reader"], verify=replay)
    assert store.save(**command("first")) == "created"
    with db.connect("editor") as editor:
        editor.execute("SET TRANSACTION ISOLATION LEVEL " + level)
        editor.execute("SELECT 1")
        assert store.save(**command("second")) == "created"
        with pytest.raises(
            psycopg.errors.InvalidParameterValue, match="requires read committed"
        ):
            editor.execute("SELECT compat.withdraw('release','Require a fresh snapshot')")
        editor.rollback()
    withdraw(db.role_dsns["editor"], "release", "Withdraw both concurrent attempts")
    assert counts(db) == (0, 0, 0)
    with db.admin() as root:
        assert root.execute("""
            SELECT count(*) FROM compat.result
            WHERE status='revoked' AND payload IS NULL AND payload_sha256 IS NULL
        """).fetchone() == (2,)


@pytest.mark.parametrize("level", ["repeatable read", "serializable"])
@pytest.mark.parametrize("action", ["revoked", "deleted", "expired"])
def test_cleanup_rejects_stale_snapshot(profile_db, level, action):
    db = profile_db
    store = ResultStore(db.role_dsns["reader"], verify=replay)
    cmd = command("new")
    key = cmd["token_sha256"]
    with db.connect("editor") as editor:
        editor.execute("SET TRANSACTION ISOLATION LEVEL " + level)
        editor.execute("SELECT 1")
        assert store.save(**cmd) == "created"
        if action == "expired":
            # Same synthetic ageing as test_erasure_and_publication_withdrawal.
            with db.admin() as root:
                root.execute(
                    "ALTER TABLE compat.result DISABLE TRIGGER result_transition"
                )
                root.execute(
                    """UPDATE compat.result SET saved_at=saved_at-interval '2 hours',
                    expires_at=expires_at-interval '2 hours' WHERE token_sha256=%s""",
                    (key,),
                )
                root.execute(
                    "ALTER TABLE compat.result ENABLE TRIGGER result_transition"
                )
        with pytest.raises(
            psycopg.errors.InvalidParameterValue, match="requires read committed"
        ):
            if action == "expired":
                editor.execute("SELECT compat.expire_results(100)")
            else:
                editor.execute("SELECT compat.erase_result(%s,%s)", (key, action))
        editor.rollback()
    assert counts(db) == (1, 1, 1)
    if action == "expired":
        assert expire_results(db.role_dsns["editor"]) == 1
    else:
        erase = revoke_result if action == "revoked" else delete_result
        assert erase(db.role_dsns["editor"], token_sha256=key)
    assert counts(db) == (0, 0, 0)
    assert store.resolve(token_sha256=key) is None
