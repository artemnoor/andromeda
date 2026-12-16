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


def _make_test_database(template_cluster, name: str) -> TestDatabase:
    cluster: DisposableCluster = template_cluster["cluster"]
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
    return TestDatabase(
        admin_dsn=cluster.admin_dsn(name),
        database=name,
        role_dsns=role_dsns,
        migrator_dsn=migrator_dsn,
    )


@pytest.fixture()
def db(template_cluster):
    cluster: DisposableCluster = template_cluster["cluster"]
    name = f"andromeda_db2_test_{secrets.token_hex(4)}"
    admin_postgres = cluster.admin_dsn("postgres")
    clone_from_template(admin_postgres, template_cluster["template_db"], name, "test")
    test_db = _make_test_database(template_cluster, name)
    try:
        yield test_db
    finally:
        with psycopg.connect(admin_postgres, autocommit=True) as admin:
            admin.execute(f'DROP DATABASE IF EXISTS "{name}" WITH (FORCE)')


@pytest.fixture(scope="session")
def imported_base(template_cluster):
    """Session template with real BMSTU academic slice imported once via app roles."""
    from andromeda_db2.adapters.bmstu import (
        BMSTU_ORGANIZATION_ID,
        SOURCE_REVISION,
        import_academic_slice,
    )
    from auth_helpers import setup_org_roles

    cluster: DisposableCluster = template_cluster["cluster"]
    admin_postgres = cluster.admin_dsn("postgres")
    base_name = "andromeda_db2_test_imported_base"
    with psycopg.connect(admin_postgres, autocommit=True) as admin:
        admin.execute(f'DROP DATABASE IF EXISTS "{base_name}" WITH (FORCE)')
    clone_from_template(admin_postgres, template_cluster["template_db"], base_name, "test")
    test_db = _make_test_database(template_cluster, base_name)
    roles = setup_org_roles(test_db, BMSTU_ORGANIZATION_ID, ingest=True, edit=True, decide=True, read=True)
    with test_db.connect("importer", autocommit=True) as importer_conn, \
         test_db.connect("editor", autocommit=True) as editor_conn, \
         test_db.connect("reviewer", autocommit=True) as reviewer_conn:
        report = import_academic_slice(
            product_root=None,
            importer_conn=importer_conn,
            importer_token=roles["importer"]["token"],
            editor_conn=editor_conn,
            editor_token=roles["editor"]["token"],
            reviewer_conn=reviewer_conn,
            reviewer_token=roles["reviewer"]["token"],
            org_id=BMSTU_ORGANIZATION_ID,
        )
    roles["organization_id"] = BMSTU_ORGANIZATION_ID
    # Ensure no open connections before using this database as a clone template.
    with psycopg.connect(admin_postgres, autocommit=True) as admin:
        admin.execute(
            "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = %s AND pid <> pg_backend_pid()",
            (base_name,),
        )
    return {
        "template_cluster": template_cluster,
        "base_name": base_name,
        "roles": roles,
        "report": report,
        "organization_id": BMSTU_ORGANIZATION_ID,
        "source_revision": SOURCE_REVISION,
    }


@pytest.fixture()
def imported_db(imported_base):
    template_cluster = imported_base["template_cluster"]
    cluster: DisposableCluster = template_cluster["cluster"]
    admin_postgres = cluster.admin_dsn("postgres")
    name = f"andromeda_db2_test_{secrets.token_hex(4)}"
    clone_from_template(admin_postgres, imported_base["base_name"], name, "test")
    test_db = _make_test_database(template_cluster, name)
    try:
        yield test_db
    finally:
        with psycopg.connect(admin_postgres, autocommit=True) as admin:
            admin.execute(f'DROP DATABASE IF EXISTS "{name}" WITH (FORCE)')
