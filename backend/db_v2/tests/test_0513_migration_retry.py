"""Exercise the actual Alembic transaction with two isolated PostgreSQL sessions."""

from __future__ import annotations

import json
import secrets
from concurrent.futures import ThreadPoolExecutor
from time import monotonic, sleep

import psycopg
import pytest
from helpers import DB_V2_ROOT, run_migrations
from psycopg import sql
from test_remediation_migration_upgrade import _upgrade


@pytest.fixture
def before_receipts(template_cluster):
    cluster = template_cluster["cluster"]
    name = "andromeda_db2_test_retry_" + secrets.token_hex(4)
    try:
        info = cluster.bootstrap(name)
        _upgrade(info["migrator_dsn"], name, "0010_snapshot")
        yield cluster.admin_dsn(name), info["migrator_dsn"], name
    finally:
        with psycopg.connect(cluster.admin_dsn("postgres"), autocommit=True) as c:
            c.execute(
                sql.SQL("DROP DATABASE IF EXISTS {} WITH (FORCE)").format(
                    sql.Identifier(name)
                )
            )


def _await_lock(connection, future, statement, params=()):
    deadline = monotonic() + 60
    while monotonic() < deadline:
        if future.done():
            pytest.fail(
                f"migration left before lock wait, exit {future.result().returncode}"
            )
        waiting = connection.execute(statement, params).fetchone()
        if waiting:
            return waiting[0]
        sleep(0.02)
    pytest.fail("migration did not request the expected lock")


def _await_ddl(blocker, future):
    # Wait for the real lock request. The migration's deadlock timer starts
    # before the blocker makes its second request, so the migrator is the victim.
    return _await_lock(
        blocker,
        future,
        """SELECT pid FROM pg_locks WHERE NOT granted AND locktype='relation'
        AND mode='AccessExclusiveLock' AND relation='ing.idempotency_record'::regclass
        AND database=(SELECT oid FROM pg_database WHERE datname=current_database())
        AND pg_backend_pid()=ANY(pg_blocking_pids(pid))""",
    )


def _expected_head():
    path = DB_V2_ROOT / "andromeda_db2/models/schema-contract.json"
    return json.loads(path.read_text(encoding="utf-8"))["migration_chain"][-1]


def _version(c, *, lock=False):
    statement = "SELECT version_num FROM db2_meta.alembic_version_db2"
    return c.execute(statement + (" FOR UPDATE" if lock else "")).fetchall()


def test_upgrade_retries_whole_transaction_after_deadlock(before_receipts):
    admin, migrator, name = before_receipts
    with ThreadPoolExecutor(max_workers=1) as pool:
        with psycopg.connect(admin) as c:
            c.execute("SET LOCAL deadlock_timeout='15s'")
            c.execute("SET LOCAL lock_timeout='25s'")
            c.execute("LOCK TABLE ing.idempotency_record IN ACCESS SHARE MODE")
            future = pool.submit(run_migrations, migrator, name)
            _await_ddl(c, future)
            # 0011 updated Alembic's row, 0012 is now waiting on our table.
            # PostgreSQL aborts that attempt. Neither revision is visible.
            assert _version(c, lock=True) == [("0010_snapshot",)]
            assert c.execute("SELECT to_regclass('ext.contract')").fetchone() == (None,)
        result = future.result()
    assert result.returncode == 0, result.stderr[-700:]
    assert "40P01" in result.stderr
    assert result.stderr.count("Running upgrade 0010_snapshot -> 0011_hardening") == 2
    with psycopg.connect(admin) as c:
        assert _version(c) == [(_expected_head(),)]
        assert c.execute(
            "SELECT to_regclass('ext.contract') IS NOT NULL"
        ).fetchone() == (True,)


def test_two_upgrades_wait_for_the_same_migration_plan(before_receipts):
    admin, migrator, name = before_receipts
    with ThreadPoolExecutor(max_workers=2) as pool:
        with psycopg.connect(admin) as c:
            c.execute("LOCK TABLE ing.idempotency_record IN ACCESS SHARE MODE")
            first = pool.submit(run_migrations, migrator, name)
            pid = _await_ddl(c, first)
            second = pool.submit(run_migrations, migrator, name)
            # The second CLI must wait before it reads the old revision.
            lock_type = _await_lock(
                c,
                second,
                """SELECT locktype FROM pg_locks
                WHERE NOT granted AND %s=ANY(pg_blocking_pids(pid))""",
                (pid,),
            )
            assert lock_type == "advisory", "migration_gate_not_held"
        one, two = first.result(), second.result()
    assert one.returncode == two.returncode == 0
    assert "Running upgrade" in one.stderr
    assert "Running upgrade" not in two.stderr
    with psycopg.connect(admin) as c:
        assert _version(c) == [(_expected_head(),)]


@pytest.fixture
def migration_engine(db, monkeypatch):
    from sqlalchemy import create_engine
    from sqlalchemy.pool import NullPool

    monkeypatch.setenv("ANDROMEDA_DB2_ENVIRONMENT", "test")
    monkeypatch.setenv("ANDROMEDA_DB2_EXPECTED_DATABASE", db.database)
    monkeypatch.setenv("ANDROMEDA_DB2_URL", db.migrator_dsn)
    engine = create_engine(db.migrator_dsn, poolclass=NullPool)
    try:
        yield engine
    finally:
        engine.dispose()


@pytest.mark.parametrize(
    ("state", "retry", "attempts"),
    [
        ("40001", True, 3),
        ("40P01", False, 1),
        ("23505", True, 1),
        ("08007", True, 1),
    ],
)
def test_retry_limit_and_nonrecoverable_states(
    db, migration_engine, state, retry, attempts
):
    from sqlalchemy.exc import DBAPIError

    from andromeda_db2.migrations.transaction import run_transaction

    transactions = set()

    def failing_step(connection):
        transactions.add(
            connection.exec_driver_sql("SELECT pg_current_xact_id()").scalar_one()
        )
        # A previous attempt's DDL must never escape a failed transaction.
        connection.exec_driver_sql("CREATE TABLE db2_meta.retry_marker(id int)")
        connection.exec_driver_sql(f"DO $$ BEGIN RAISE SQLSTATE '{state}'; END $$")

    with pytest.raises(DBAPIError) as failed:
        run_transaction(migration_engine, failing_step, retry=retry)
    assert failed.value.orig.sqlstate == state
    assert len(transactions) == attempts
    with db.admin() as c:
        assert c.execute("SELECT to_regclass('db2_meta.retry_marker')").fetchone() == (
            None,
        )


def test_target_is_rechecked_before_retry(db, monkeypatch, migration_engine):
    from andromeda_db2.config import UnsafeMigrationTarget
    from andromeda_db2.migrations.transaction import run_transaction

    calls = []

    def interrupted(connection):
        calls.append(True)
        monkeypatch.setenv("ANDROMEDA_DB2_EXPECTED_DATABASE", db.database + "_other")
        connection.exec_driver_sql("DO $$ BEGIN RAISE SQLSTATE '40001'; END $$")

    with pytest.raises(UnsafeMigrationTarget, match="unsafe_migration_target"):
        run_transaction(migration_engine, interrupted, retry=True)
    assert len(calls) == 1
