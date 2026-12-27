"""M6 A: clean deployment, Alembic state, schema reproducibility and migration guard."""
from __future__ import annotations

import hashlib
import json
import secrets

import psycopg
from helpers import EXPECTED_HEAD, run_migrations

from andromeda_db2.config import ROLE_OWNER


def schema_fingerprint(conn: psycopg.Connection) -> tuple[str, dict]:
    queries = {
        "tables": """
            SELECT table_schema, table_name, column_name, data_type, udt_name,
                   is_nullable, column_default, is_generated, generation_expression
              FROM information_schema.columns
             WHERE table_schema NOT IN ('pg_catalog','information_schema')
             ORDER BY 1,2,ordinal_position
        """,
        "constraints": """
            SELECT n.nspname, c.relname, con.conname, con.contype, pg_get_constraintdef(con.oid)
              FROM pg_constraint con
              JOIN pg_class c ON c.oid = con.conrelid
              JOIN pg_namespace n ON n.oid = c.relnamespace
             WHERE n.nspname NOT IN ('pg_catalog','information_schema')
             ORDER BY 1,2,3
        """,
        "indexes": """
            SELECT schemaname, tablename, indexname, indexdef
              FROM pg_indexes
             WHERE schemaname NOT IN ('pg_catalog','information_schema')
             ORDER BY 1,2,3
        """,
        "triggers": """
            SELECT event_object_schema, event_object_table, trigger_name,
                   action_timing, event_manipulation, action_statement
              FROM information_schema.triggers
             WHERE trigger_schema NOT IN ('pg_catalog','information_schema')
             ORDER BY 1,2,3,5
        """,
        "views": """
            SELECT schemaname, viewname, definition
              FROM pg_views
             WHERE schemaname NOT IN ('pg_catalog','information_schema')
             ORDER BY 1,2
        """,
        "functions": """
            SELECT n.nspname, p.proname, pg_get_function_identity_arguments(p.oid),
                   p.prosecdef, p.proconfig, pg_get_functiondef(p.oid)
              FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
             WHERE n.nspname NOT IN ('pg_catalog','information_schema')
               AND p.prokind = 'f'
             ORDER BY 1,2,3
        """,
        "rls": """
            SELECT n.nspname, c.relname, c.relrowsecurity
              FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
             WHERE n.nspname NOT IN ('pg_catalog','information_schema')
               AND c.relkind = 'r'
             ORDER BY 1,2
        """,
    }
    data = {}
    for name, sql in queries.items():
        data[name] = [list(r) for r in conn.execute(sql).fetchall()]
    payload = json.dumps(data, ensure_ascii=False, sort_keys=True, default=str)
    return hashlib.sha256(payload.encode("utf-8")).hexdigest(), data


def test_clean_deploy_reproducible_schema_and_repeat_migration(template_cluster):
    cluster = template_cluster["cluster"]
    admin_postgres = cluster.admin_dsn("postgres")
    names = [f"andromeda_db2_test_repro_{secrets.token_hex(3)}" for _ in range(2)]
    fingerprints = []
    migrator_dsns = []
    try:
        for name in names:
            res = cluster.bootstrap(name)
            migrator_dsns.append(res["migrator_dsn"])
            first = run_migrations(res["migrator_dsn"], name, "test")
            assert first.returncode == 0, first.stderr
            second = run_migrations(res["migrator_dsn"], name, "test")
            assert second.returncode == 0, second.stderr
            with psycopg.connect(cluster.admin_dsn(name)) as conn:
                versions = [r[0] for r in conn.execute(
                    "SELECT version_num FROM db2_meta.alembic_version_db2 ORDER BY version_num"
                ).fetchall()]
                assert versions == [EXPECTED_HEAD], versions
                # app roles have no direct table privileges; PUBLIC has no function execute
                leaked = conn.execute(
                    """
                    SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
                    WHERE n.nspname NOT IN ('pg_catalog','information_schema')
                      AND n.nspname <> 'db2_meta' AND c.relkind='r'
                      AND has_table_privilege('andromeda_db2_reader', c.oid, 'SELECT')
                    """
                ).fetchone()[0]
                assert leaked == 0
                owners = conn.execute(
                    "SELECT DISTINCT tableowner FROM pg_tables WHERE schemaname NOT IN ('pg_catalog','information_schema','db2_meta')"
                ).fetchall()
                assert owners == [(ROLE_OWNER,)]
                fp, _ = schema_fingerprint(conn)
                fingerprints.append(fp)
        assert fingerprints[0] == fingerprints[1]
    finally:
        for name in names:
            with psycopg.connect(admin_postgres, autocommit=True) as admin:
                admin.execute(f'DROP DATABASE IF EXISTS "{name}" WITH (FORCE)')


def test_disposable_sandbox_waits_for_inherited_logs(tmp_path):
    import os
    import tempfile
    from pathlib import Path
    from threading import Timer

    import pytest

    from andromeda_db2.sandbox import Sandbox, _wait_for_log_writers

    # Always exercise real init/stop/removal, including an immediate restart.
    with tempfile.TemporaryDirectory(dir=tmp_path) as directory:
        box = Sandbox(Path(directory) / "fixture", creating=True)
        try:
            box.init_cluster()
            box.stop()
            if os.name == "nt":
                # Deterministically hold another launcher's writable handle.
                with (box.home / "control.log").open("ab") as writer:
                    with pytest.raises(PermissionError) as busy:
                        _wait_for_log_writers(box.home / "control.log", timeout=0)
                    assert busy.value.winerror == 32
                    timer = Timer(0.2, writer.close)
                    timer.start()
                    try:
                        _wait_for_log_writers(box.home / "control.log")
                        assert writer.closed
                    finally:
                        timer.join()
            box.start()
        finally:
            box.stop()
        assert not (box.pg / "postmaster.pid").exists()
    assert not Path(directory).exists()


def test_shutdown_waits_for_the_local_listener():
    import socket
    from threading import Timer

    import pytest

    from andromeda_db2.sandbox.runtime import check_port, wait_port_release

    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        port = listener.getsockname()[1]
        listener.listen()
        with pytest.raises(RuntimeError, match="still occupied"):
            wait_port_release(port, timeout=0)
        # A timeout is a failure, never an instruction to stop the other user.
        with pytest.raises(OSError):
            check_port(port)
        timer = Timer(0.1, listener.close)
        timer.start()
        try:
            wait_port_release(port)
            check_port(port)
        finally:
            timer.join()


def test_shutdown_reuses_the_same_port_after_interrupted_service(tmp_path):
    import sys
    import time

    import pytest

    from andromeda_db2.sandbox import reserve_port
    from andromeda_db2.sandbox.runtime import check_port, child, local_env

    port = reserve_port()
    code = """
import socket, sys, time
from pathlib import Path
listener = socket.socket()
listener.bind(("127.0.0.1", int(sys.argv[1])))
listener.listen()
Path(sys.argv[2]).touch()
time.sleep(30)
"""
    for run in range(3):
        ready = tmp_path / f"ready-{run}"
        cmd = [sys.executable, "-BI", "-c", code, str(port), str(ready)]
        with pytest.raises(InterruptedError, match="test interruption"), child(
            cmd, tmp_path, local_env(), tmp_path / "listener.log", listener=port
        ) as proc:
            deadline = time.monotonic() + 10
            while not ready.exists():
                assert proc.poll() is None and time.monotonic() < deadline
                time.sleep(0.01)
            with pytest.raises(OSError):
                check_port(port)
            raise InterruptedError("test interruption")
        assert proc.poll() is not None
        check_port(port)
