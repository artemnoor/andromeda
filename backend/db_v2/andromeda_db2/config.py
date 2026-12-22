"""Configuration and fail-closed migration target guard for DB 2.0.

The guard intentionally does not rely on the word "test" in a database name.
It requires all of:
  * ANDROMEDA_DB2_ENVIRONMENT in {test, ci};
  * exact match of database name with ANDROMEDA_DB2_EXPECTED_DATABASE and a
    dedicated db2_meta.environment marker row;
  * loopback host;
  * PostgreSQL server_version_num = 160012;
  * an explicit migration role able to assume the owner role.
"""
from __future__ import annotations

import os
import re
from dataclasses import dataclass
from pathlib import Path
from urllib.parse import quote, urlencode

import psycopg.conninfo
from sqlalchemy import create_engine
from sqlalchemy.engine import URL, Connection, Engine

ALLOWED_ENVIRONMENTS = {"test", "ci"}
REQUIRED_SERVER_VERSION_NUM = "160012"
DB_NAME_PATTERN = re.compile(r"^andromeda_db2_(test|ci)_[a-z0-9_]+$")
LOOPBACK_HOSTS = {"127.0.0.1", "localhost", "::1"}
LOOPBACK_ADDRESSES = {"127.0.0.1", "::1"}
URL_FIELDS = {"user", "password", "host", "port", "dbname"}
ROLE_OWNER = "andromeda_db2_owner"
ROLE_MIGRATOR = "andromeda_db2_migrator"
ROLE_IMPORTER = "andromeda_db2_importer"
ROLE_EDITOR = "andromeda_db2_editor"
ROLE_REVIEWER = "andromeda_db2_reviewer"
ROLE_READER = "andromeda_db2_reader"
ROLE_SERVICE = "andromeda_db2_service"
APP_GROUPS = (ROLE_IMPORTER, ROLE_EDITOR, ROLE_REVIEWER, ROLE_READER, ROLE_SERVICE)
PACKAGE_ROOT = Path(__file__).resolve().parent
PROJECT_ROOT = PACKAGE_ROOT.parent


class UnsafeMigrationTarget(RuntimeError):
    """Raised when a migration is attempted against a non-isolated target."""


@dataclass(frozen=True)
class Db2Target:
    environment: str
    expected_database: str
    url: str
    host: str
    database: str


def connection_url(info: dict[str, str], *, sqlalchemy: bool = True) -> str:
    authority = URL.create(
        "postgresql+psycopg" if sqlalchemy else "postgresql",
        username=info.get("user"),
        password=info.get("password"),
        host=info.get("host"),
        port=int(info["port"]) if info.get("port") else None,
        database=info.get("dbname"),
    ).render_as_string(hide_password=False)
    # libpq decodes URI percent escapes, but does not decode '+' as a space.
    parameters = {key: value for key, value in info.items() if key not in URL_FIELDS}
    query = urlencode(parameters, quote_via=quote)
    return f"{authority}?{query}" if query else authority


def target_from_env() -> Db2Target:
    environment = os.environ.get("ANDROMEDA_DB2_ENVIRONMENT", "")
    expected = os.environ.get("ANDROMEDA_DB2_EXPECTED_DATABASE", "")
    url = os.environ.get("ANDROMEDA_DB2_URL", "")
    problems: list[str] = []
    if environment not in ALLOWED_ENVIRONMENTS:
        problems.append(f"environment must be one of {sorted(ALLOWED_ENVIRONMENTS)}")
    if not expected:
        problems.append("ANDROMEDA_DB2_EXPECTED_DATABASE is required")
    elif not DB_NAME_PATTERN.match(expected):
        problems.append("expected database name must match andromeda_db2_(test|ci)_<id>")
    if not url:
        problems.append("ANDROMEDA_DB2_URL is required")
    if problems:
        raise UnsafeMigrationTarget("unsafe_migration_target: " + "; ".join(problems))
    try:
        info = psycopg.conninfo.conninfo_to_dict(url.replace("postgresql+psycopg://", "postgresql://", 1))
    except psycopg.ProgrammingError:
        raise UnsafeMigrationTarget("unsafe_migration_target: invalid PostgreSQL connection settings") from None
    host = info.get("host") or ""
    database = info.get("dbname") or ""
    hostaddr = info.get("hostaddr") or os.getenv("PGHOSTADDR")
    if host not in LOOPBACK_HOSTS:
        raise UnsafeMigrationTarget("unsafe_migration_target: host must be loopback")
    if hostaddr and hostaddr not in LOOPBACK_ADDRESSES:
        raise UnsafeMigrationTarget("unsafe_migration_target: address must be loopback")
    if info.get("service") or os.getenv("PGSERVICE"):
        raise UnsafeMigrationTarget("unsafe_migration_target: service routing is unsupported")
    if database != expected:
        raise UnsafeMigrationTarget("unsafe_migration_target: url database does not match expected database")
    if info.get("port") and not info["port"].isdigit():
        raise UnsafeMigrationTarget("unsafe_migration_target: port must be numeric")
    return Db2Target(environment=environment, expected_database=expected, url=connection_url(info),
                     host=host, database=database)


def assert_safe_migration_target(connection: Connection) -> dict[str, str]:
    target = target_from_env()
    raw = connection.connection.driver_connection if hasattr(connection.connection, "driver_connection") else connection.connection
    current_db = raw.execute("SELECT current_database()").fetchone()[0]
    server_version_num = raw.execute("SHOW server_version_num").fetchone()[0]
    if current_db != target.expected_database:
        raise UnsafeMigrationTarget("unsafe_migration_target: current_database mismatch")
    if server_version_num != REQUIRED_SERVER_VERSION_NUM:
        raise UnsafeMigrationTarget(
            f"unsafe_migration_target: PostgreSQL 16.12 required, got server_version_num={server_version_num}"
        )
    marker_exists = raw.execute(
        "SELECT to_regclass('db2_meta.environment') IS NOT NULL"
    ).fetchone()[0]
    if not marker_exists:
        raise UnsafeMigrationTarget("unsafe_migration_target: db2_meta.environment marker is missing")
    rows = raw.execute("SELECT environment, database_name FROM db2_meta.environment").fetchall()
    if len(rows) != 1:
        raise UnsafeMigrationTarget("unsafe_migration_target: marker must contain exactly one row")
    marker_env, marker_db = rows[0]
    if marker_env != target.environment or marker_db != current_db:
        raise UnsafeMigrationTarget("unsafe_migration_target: marker environment/database mismatch")
    migrator_can_assume_owner = raw.execute(
        "SELECT pg_has_role(current_user, %s, 'MEMBER')", (ROLE_OWNER,)
    ).fetchone()[0]
    if not migrator_can_assume_owner:
        raise UnsafeMigrationTarget("unsafe_migration_target: migration role must be able to assume owner")
    for group in APP_GROUPS:
        exists = raw.execute("SELECT EXISTS(SELECT 1 FROM pg_roles WHERE rolname=%s)", (group,)).fetchone()[0]
        if not exists:
            raise UnsafeMigrationTarget(f"unsafe_migration_target: required role {group} is missing")
    return {
        "environment": marker_env,
        "database": current_db,
        "server_version_num": str(server_version_num),
        "session_role": raw.execute("SELECT current_user").fetchone()[0],
    }


def make_engine(url: str | None = None) -> Engine:
    url = url or os.environ.get("ANDROMEDA_DB2_URL")
    if not url:
        raise RuntimeError("ANDROMEDA_DB2_URL is not set")
    return create_engine(url, pool_pre_ping=True, future=True)


def assert_safe_runtime_connection(connection: Connection) -> None:
    """Runtime guard: refuse a connection to an unmarked database even outside migrations."""
    raw = connection.connection.driver_connection if hasattr(connection.connection, "driver_connection") else connection.connection
    env = os.environ.get("ANDROMEDA_DB2_ENVIRONMENT", "")
    if env not in ALLOWED_ENVIRONMENTS:
        raise UnsafeMigrationTarget("unsafe_runtime_target: environment is not test/ci")
    marker = raw.execute("SELECT to_regclass('db2_meta.environment') IS NOT NULL").fetchone()[0]
    if not marker:
        raise UnsafeMigrationTarget("unsafe_runtime_target: marker table missing")
    row = raw.execute("SELECT environment, database_name FROM db2_meta.environment").fetchone()
    current_db = raw.execute("SELECT current_database()").fetchone()[0]
    if not row or row[0] != env or row[1] != current_db:
        raise UnsafeMigrationTarget("unsafe_runtime_target: marker mismatch")
