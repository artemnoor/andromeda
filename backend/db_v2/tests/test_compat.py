"""DB permissions and fail-closed gates before any compatible publication."""

from __future__ import annotations

import hashlib
from concurrent.futures import ThreadPoolExecutor

import psycopg
import pytest

from andromeda_db2.compat import (
    CompatibilityUnavailable,
    ResultStore,
    StaleResult,
    canonical,
    delete_result,
    expire_results,
    install,
    revoke_result,
    snapshot,
    take_result_slot,
    withdraw,
)

SOURCE = "296d966d921e8640f149b21a317000997084e3858e1704c48bd21cfcd0404f2c"


def test_reject_unregistered_source_and_unverified_content(db):
    for source in ("0" * 64, SOURCE):
        with pytest.raises(CompatibilityUnavailable):
            install(db.role_dsns["importer"], source, [])
    with db.admin() as conn:
        assert (
            conn.execute("SELECT count(*) FROM compat.publication").fetchone()[0] == 0
        )
    with pytest.raises(CompatibilityUnavailable), snapshot(db.role_dsns["reader"]):
        pytest.fail("unavailable release")


def test_compat_privilege_boundary(db):
    for role, query in [
        ("reader", "SELECT * FROM compat.result"),
        ("reader", "SELECT * FROM compat.result_window"),
        ("reader", "UPDATE compat.result_window SET used_at=NULL"),
        ("editor", "SELECT compat.take_result_slot('save')"),
        ("reader", "SELECT * FROM compat.result_event"),
        ("reader", "SELECT compat.erase_result(NULL,NULL)"),
        ("reader", "SELECT compat.expire_results(1)"),
        ("importer", "SELECT compat.erase_result(NULL,NULL)"),
        ("editor", "DELETE FROM compat.result"),
        ("editor", "UPDATE compat.result_policy SET retention_seconds=1"),
        ("editor", "SELECT compat.resolve_result('x')"),
        ("reader", "SELECT * FROM compat.record"),
        ("reader", "SELECT compat.withdraw('x')"),
        ("reader", "SELECT compat.install('x','[]')"),
        ("importer", "SELECT compat.current_release()"),
        ("importer", "SELECT compat.resolve_result('x')"),
        ("editor", "SELECT * FROM compat.publication"),
    ]:
        with (
            db.connect(role) as conn,
            pytest.raises(psycopg.errors.InsufficientPrivilege),
        ):
            conn.execute(query)


@pytest.mark.parametrize(
    "dsn", ["", "host=localhost dbname=test", "host=example.invalid dbname=test"]
)
def test_compat_requires_explicit_isolated_target(dsn):
    with pytest.raises(CompatibilityUnavailable), snapshot(dsn):
        pytest.fail("unsafe target")


@pytest.mark.parametrize("variable", ["PGSERVICE", "PGHOSTADDR"])
def test_compat_rejects_routing_overrides(variable, monkeypatch):
    monkeypatch.setenv(variable, "unsupported")

    def forbidden(*args, **kwargs):
        pytest.fail("a connection attempt was made")

    monkeypatch.setattr(psycopg, "connect", forbidden)
    with (
        pytest.raises(CompatibilityUnavailable),
        snapshot("host=127.0.0.1 port=5432 dbname=andromeda_db2_test_example"),
    ):
        pytest.fail("unexpected redirect")


@pytest.fixture
def profile_db(db):
    """Synthetic registered projection. The full import is covered by the API suite."""
    return seed_profiles(db)


def seed_profiles(db):
    with db.admin() as conn:
        conn.execute(
            """INSERT INTO compat.publication
                   (release_key, source_bundle_sha256, mapper_version, projection_sha256, row_count)
               VALUES ('release', %s, 'bmstu-2026-bundle-v5+db2-profile-1', %s, 4)""",
            (SOURCE, "0" * 64),
        )
        conn.execute(
            """INSERT INTO compat.record VALUES
               ('release','profiles','current',
               '{"method":"title-rules-v1","schema_version":2,"program_count":1,
                 "selected_plan_count":1,"profiles":[{"program_key":"program","plan_key":"plan"}]}'),
               ('release','programs','program','{"external_key":"program"}'),
               ('release','plans','plan','{"external_key":"plan","program_key":"program",
                 "status":"parsed","profile_link_status":"verified"}'),
               ('release','items','item','{"study_plan_key":"plan","external_key":"item"}')"""
        )
    return db


def test_exact_item_lookup(profile_db):
    with snapshot(profile_db.role_dsns["reader"]) as reader:
        scoped = reader.read("items", {"study_plan_key": "plan"}, "item", None, 1)
        assert scoped["total"] == 1
        assert reader.get("items", "item") == scoped["items"][0]
        assert not reader.read("items", {"study_plan_key": "other"}, "item", None, 1)[
            "items"
        ]


def test_profile_lifecycle_schema(profile_db):
    with profile_db.admin() as conn:
        columns = conn.execute(
            """SELECT column_name FROM information_schema.columns
               WHERE table_schema='compat' AND table_name='result'"""
        ).fetchall()
        assert {"algorithm_version", "policy_version", "expires_at", "status"} <= {
            name for (name,) in columns
        }


def _request(marker="one", **changes):
    payload = {
        "releaseKey": "release",
        "schemaVersion": 1,
        "programCount": 1,
        "rankedProgramCount": 1,
        "answers": {"activity": "", "interests": [], "avoid": [], "comparisons": []},
        "preferences": {"interests": [], "activity": None, "avoid": []},
        "recommendations": [],
        "otherPrograms": [
            {"programKey": "program", "code": "01", "name": "План", "score": 1}
        ],
        **changes,
    }
    return {
        "token_sha256": hashlib.sha256(marker.encode()).hexdigest(),
        "payload": payload,
        "payload_sha256": hashlib.sha256(canonical(payload).encode()).hexdigest(),
    }


def test_revoke_delete_and_tombstone(profile_db):
    reader, editor = (profile_db.role_dsns[r] for r in ("reader", "editor"))
    store = ResultStore(reader)
    cmd = _request()
    key = {"token_sha256": cmd["token_sha256"]}
    assert store.save(**cmd) == "created"
    assert store.save(**cmd) == "existing"
    assert store.save(**_request("second")) == "created"
    assert store.resolve(**key) == cmd["payload"]
    with pytest.raises(CompatibilityUnavailable):
        revoke_result(reader, **key)
    assert revoke_result(editor, **key)
    assert not revoke_result(editor, **key)
    assert store.resolve(**key) is None
    assert store.save(**cmd) == "conflict"
    assert delete_result(editor, **key)
    assert not delete_result(editor, **key)
    assert store.resolve(**key) is None
    assert store.save(**cmd) == "conflict"
    assert (
        store.resolve(token_sha256=_request("second")["token_sha256"]) == cmd["payload"]
    )
    with profile_db.admin() as conn:
        assert conn.execute(
            """SELECT status, payload, payload_sha256, revoked_at IS NOT NULL, policy_version,
                      algorithm_version, expires_at=saved_at+interval '1 hour'
               FROM compat.result WHERE token_sha256=%s""",
            (cmd["token_sha256"],),
        ).fetchone() == (
            "deleted",
            None,
            None,
            True,
            "lab-opt-in-v1",
            "title-rules-v1+rankPrograms-v1",
            True,
        )
        assert sorted(
            row[0]
            for row in conn.execute(
                """SELECT action FROM compat.result_event JOIN compat.result USING(result_id)
               WHERE token_sha256=%s""",
                (cmd["token_sha256"],),
            )
        ) == [
            "access_denied",
            "access_denied",
            "created",
            "deleted",
            "resolved",
            "revoked",
        ]


def test_expiry_gate_and_bounded_sweep(profile_db):
    store = ResultStore(profile_db.role_dsns["reader"])
    editor = profile_db.role_dsns["editor"]
    for marker in ("one", "two", "fresh"):
        assert store.save(**_request(marker)) == "created"
    # Synthetic clock fixture. Only the test administrator may backdate the rows.
    with profile_db.admin() as conn:
        conn.execute("ALTER TABLE compat.result DISABLE TRIGGER result_transition")
        conn.execute(
            """UPDATE compat.result SET saved_at=saved_at-interval '2 hours',
               expires_at=expires_at-interval '2 hours' WHERE token_sha256<>%s""",
            (_request("fresh")["token_sha256"],),
        )
        conn.execute("ALTER TABLE compat.result ENABLE TRIGGER result_transition")
    assert store.resolve(token_sha256=_request()["token_sha256"]) is None
    assert store.save(**_request()) == "conflict"
    with pytest.raises(CompatibilityUnavailable):
        expire_results(editor, 101)
    assert expire_results(editor, 1) == 1
    assert expire_results(editor) == 1
    assert expire_results(editor) == 0
    assert store.resolve(token_sha256=_request("fresh")["token_sha256"]) is not None
    with profile_db.admin() as conn:
        assert (
            conn.execute(
                """SELECT count(*) FROM compat.result JOIN compat.result_event USING(result_id)
               WHERE status='expired' AND action='expired' AND payload IS NULL AND payload_sha256 IS NULL"""
            ).fetchone()[0]
            == 2
        )


def test_bad_version_checksum_and_withdrawal(profile_db):
    store = ResultStore(profile_db.role_dsns["reader"])
    editor = profile_db.role_dsns["editor"]
    for field in (
        {"schemaVersion": 2},
        {"releaseKey": "unknown"},
        {"rankedProgramCount": 10},
    ):
        with pytest.raises(StaleResult):
            store.save(**_request(**field))
    with pytest.raises(CompatibilityUnavailable):
        store.save(**dict(_request(), payload_sha256="0" * 64))
    assert store.save(**_request()) == "created"
    key = {"token_sha256": _request()["token_sha256"]}
    withdraw(editor, "release", "Retire the verified test snapshot")
    with pytest.raises(CompatibilityUnavailable):
        store.resolve(**key)
    assert delete_result(editor, **key)


def test_result_lock_lasts_through_snapshot(profile_db):
    reader, editor = (profile_db.role_dsns[r] for r in ("reader", "editor"))
    store = ResultStore(reader)
    assert store.save(**_request()) == "created"
    key = {"token_sha256": _request()["token_sha256"]}
    with ThreadPoolExecutor(1) as pool:
        with snapshot(reader) as current:
            assert current.results().resolve(**key) == _request()["payload"]
            future = pool.submit(revoke_result, editor, **key)
            with pytest.raises(TimeoutError):
                future.result(timeout=0.25)
        assert future.result(timeout=5)
    assert store.resolve(**key) is None


def test_incompatible_algorithm_denied_on_write_and_read(profile_db):
    store = ResultStore(profile_db.role_dsns["reader"])
    assert store.save(**_request()) == "created"
    with profile_db.admin() as conn:
        # Simulate a different profile build under the same release key.
        conn.execute("ALTER TABLE compat.record DISABLE TRIGGER immutable")
        conn.execute(
            """UPDATE compat.record SET body=body||'{"method":"unknown"}'::jsonb
               WHERE kind='profiles'"""
        )
        conn.execute("ALTER TABLE compat.record ENABLE TRIGGER immutable")
    assert store.resolve(token_sha256=_request()["token_sha256"]) is None
    with pytest.raises(StaleResult):
        store.save(**_request("second"))


def test_reject_unexpected_data_and_deadline_extension(profile_db):
    store = ResultStore(profile_db.role_dsns["reader"])
    args = _request()
    with pytest.raises(CompatibilityUnavailable):
        store.save(
            **_request(answers={**args["payload"]["answers"], "contact": "unexpected"})
        )
    assert store.save(**args) == "created"
    with (
        profile_db.admin() as conn,
        pytest.raises(psycopg.errors.InvalidParameterValue),
    ):
        conn.execute(
            """UPDATE compat.result SET saved_at=saved_at+interval '1 second',
               expires_at=expires_at+interval '1 second'"""
        )
    with profile_db.admin() as conn, pytest.raises(psycopg.Error, match="immutable"):
        conn.execute("DELETE FROM compat.result_event")


def test_profile_quota_is_shared_across_connections_and_expires(db):
    from andromeda_db2.transport import LocalPool

    dsn = db.role_dsns["reader"]
    first, second = LocalPool(dsn, 3), LocalPool(dsn, 3)
    try:

        def reserve(i):
            return take_result_slot(first if i % 2 else second, "save")

        with ThreadPoolExecutor(max_workers=6) as pool:
            outcomes = list(pool.map(reserve, range(74)))
        assert sum(outcomes) == 60
        assert not take_result_slot(dsn, "save")
        assert take_result_slot(second, "resolve")
        with pytest.raises(ValueError):
            take_result_slot(second, "unknown")
        with db.admin() as root:
            assert root.execute(
                "SELECT endpoint,count(used_at) FROM compat.result_window GROUP BY 1 ORDER BY 1"
            ).fetchall() == [("resolve", 1), ("save", 60)]
            root.execute(
                "UPDATE compat.result_window SET used_at=clock_timestamp()-interval '61 seconds' WHERE endpoint='save' AND slot=1"
            )
            root.commit()
        assert take_result_slot(second, "save")
        assert not take_result_slot(first, "save")
    finally:
        first.close()
        second.close()
