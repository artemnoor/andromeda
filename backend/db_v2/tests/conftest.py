"""Pytest fixtures: disposable PostgreSQL 16.12 cluster, migrated template, isolated databases."""
from __future__ import annotations

import os
import secrets
import shutil
import sys
import tempfile
from pathlib import Path

import psycopg
import pytest

sys.path.insert(0, str(Path(__file__).resolve().parent))
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from andromeda_db2.bootstrap import bootstrap_database, create_test_login

from helpers import (
    LOGIN_ROLES,
    GROUP_FOR_ROLE,
    DisposableCluster,
    TestDatabase,
    clone_from_template,
    pg_bin_dir,
    run_migrations,
)


def _dsn(port: int, user: str, password: str, database: str) -> str:
    return psycopg.conninfo.make_conninfo(
        host="127.0.0.1", port=str(port), user=user, password=password, dbname=database
    )


@pytest.fixture(scope="session")
def pg_cluster():
    base_root = Path(os.environ.get("ANDROMEDA_DB2_TMP") or tempfile.gettempdir())
    base_root.mkdir(parents=True, exist_ok=True)
    base = base_root / f"andromeda-db2-pytest-{secrets.token_hex(5)}"
    cluster = DisposableCluster(base)
    cluster.start()
    try:
        yield cluster
    finally:
        cluster.stop()
        shutil.rmtree(base, ignore_errors=True)


@pytest.fixture(scope="session")
def template_cluster(pg_cluster):
    admin_postgres = pg_cluster.admin_dsn("postgres")
    template_db = "andromeda_db2_test_template"
    with psycopg.connect(admin_postgres, autocommit=True) as admin:
        admin.execute(f'DROP DATABASE IF EXISTS "{template_db}" WITH (FORCE)')
    migrated = bootstrap_database(admin_postgres, template_db, "test", "template_migrator_pw")
    result = run_migrations(migrated["migrator_dsn"], template_db, "test")
    if result.returncode != 0:
        raise RuntimeError(
            "Alembic upgrade failed during template setup:\n"
            + result.stdout[-4000:] + "\n" + result.stderr[-8000:]
        )
    logins: dict[str, tuple[str, str]] = {}
    for key, login_role in LOGIN_ROLES.items():
        dsn, password = create_test_login(
            admin_postgres, "postgres", login_role, GROUP_FOR_ROLE[key], secrets.token_urlsafe(24)
        )
        logins[key] = (login_role, password)
    # Ensure template has no open connections.
    with psycopg.connect(admin_postgres, autocommit=True) as admin:
        admin.execute(
            "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = %s AND pid <> pg_backend_pid()",
            (template_db,),
        )
    return {
        "cluster": pg_cluster,
        "template_db": template_db,
        "migrator_password": migrated["migrator_password"],
        "logins": logins,
    }


@pytest.fixture()
def db(template_cluster):
    cluster: DisposableCluster = template_cluster["cluster"]
    name = f"andromeda_db2_test_{secrets.token_hex(4)}"
    admin_postgres = cluster.admin_dsn("postgres")
    clone_from_template(admin_postgres, template_cluster["template_db"], name, "test")
    role_dsns = {
        key: _dsn(cluster.port, template_cluster["logins"][key][0], template_cluster["logins"][key][1], name)
        for key in LOGIN_ROLES
    }
    from sqlalchemy.engine import URL

    migrator_dsn = URL.create(
        "postgresql+psycopg",
        username="andromeda_db2_migrator",
        password=template_cluster["migrator_password"],
        host="127.0.0.1",
        port=cluster.port,
        database=name,
    ).render_as_string(hide_password=False)
    test_db = TestDatabase(
        admin_dsn=cluster.admin_dsn(name),
        database=name,
        role_dsns=role_dsns,
        migrator_dsn=migrator_dsn,
    )
    try:
        yield test_db
    finally:
        with psycopg.connect(admin_postgres, autocommit=True) as admin:
            admin.execute(f'DROP DATABASE IF EXISTS "{name}" WITH (FORCE)')
