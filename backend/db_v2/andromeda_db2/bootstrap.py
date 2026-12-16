"""Bootstrap of an isolated DB 2.0 test/ci database.

This module is intended for the trusted deployment/test harness only. It
creates cluster-level roles once, a dedicated marked database, and login test
roles for the test harness. Application runtime connects only through the
dedicated login roles and the guarded migration/runtime configuration.
"""
from __future__ import annotations

import secrets

import psycopg
from sqlalchemy.engine import URL

from .config import (
    ALLOWED_ENVIRONMENTS,
    APP_GROUPS,
    DB_NAME_PATTERN,
    ROLE_EDITOR,
    ROLE_IMPORTER,
    ROLE_MIGRATOR,
    ROLE_OWNER,
    ROLE_READER,
    ROLE_REVIEWER,
    ROLE_SERVICE,
)


def _quote_ident(name: str) -> str:
    if not name.replace("_", "").isalnum():
        raise ValueError(f"unsafe identifier: {name}")
    return '"' + name + '"'


def _quote_literal(value: str) -> str:
    return "'" + value.replace("'", "''") + "'"


def bootstrap_database(
    admin_dsn: str,
    database: str,
    environment: str = "test",
    migrator_password: str | None = None,
) -> dict[str, str]:
    if environment not in ALLOWED_ENVIRONMENTS:
        raise ValueError("environment must be test or ci")
    if not DB_NAME_PATTERN.match(database):
        raise ValueError("database must match andromeda_db2_(test|ci)_<id>")
    migrator_password = migrator_password or secrets.token_urlsafe(24)
    with psycopg.connect(admin_dsn, autocommit=True) as admin:
        for role in (ROLE_OWNER, *APP_GROUPS):
            admin.execute(
                f"DO $$ BEGIN IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = {_quote_literal(role)}) "
                f"THEN CREATE ROLE {_quote_ident(role)} NOLOGIN; END IF; END $$;"
            )
        admin.execute(
            f"DO $$ BEGIN IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = {_quote_literal(ROLE_MIGRATOR)}) "
            f"THEN CREATE ROLE {_quote_ident(ROLE_MIGRATOR)} LOGIN PASSWORD {_quote_literal(migrator_password)}; "
            f"ELSE ALTER ROLE {_quote_ident(ROLE_MIGRATOR)} LOGIN PASSWORD {_quote_literal(migrator_password)}; END IF; END $$;"
        )
        admin.execute(f"GRANT {_quote_ident(ROLE_OWNER)} TO {_quote_ident(ROLE_MIGRATOR)}")
        exists = admin.execute("SELECT 1 FROM pg_database WHERE datname = %s", (database,)).fetchone()
        if not exists:
            admin.execute(
                f"CREATE DATABASE {_quote_ident(database)} OWNER {_quote_ident(ROLE_OWNER)} "
                "ENCODING 'UTF8' TEMPLATE template0"
            )
        admin.execute(f"REVOKE ALL ON DATABASE {_quote_ident(database)} FROM PUBLIC")
        for group in (ROLE_MIGRATOR, *APP_GROUPS):
            admin.execute(f"GRANT CONNECT ON DATABASE {_quote_ident(database)} TO {_quote_ident(group)}")
    db_dsn = _replace_database(admin_dsn, database)
    with psycopg.connect(db_dsn, autocommit=True) as admin:
        admin.execute(f"SET ROLE {_quote_ident(ROLE_OWNER)}")
        admin.execute("CREATE SCHEMA IF NOT EXISTS db2_meta")
        admin.execute(
            "CREATE TABLE IF NOT EXISTS db2_meta.environment ("
            "environment text PRIMARY KEY CHECK (environment IN ('test','ci')), "
            "database_name text NOT NULL UNIQUE, "
            "created_at timestamptz NOT NULL DEFAULT clock_timestamp())"
        )
        admin.execute("DELETE FROM db2_meta.environment")
        admin.execute(
            "INSERT INTO db2_meta.environment(environment, database_name) VALUES (%s, current_database())",
            (environment,),
        )
        admin.execute("REVOKE ALL ON SCHEMA db2_meta FROM PUBLIC")
        admin.execute("REVOKE ALL ON ALL TABLES IN SCHEMA db2_meta FROM PUBLIC")
        for group in APP_GROUPS:
            admin.execute(f"REVOKE ALL ON SCHEMA db2_meta FROM {_quote_ident(group)}")
        admin.execute("RESET ROLE")
    return {
        "database": database,
        "environment": environment,
        "migrator_role": ROLE_MIGRATOR,
        "migrator_password": migrator_password,
        "migrator_dsn": _replace_user_password(
            admin_dsn, ROLE_MIGRATOR, migrator_password, database=database, sqlalchemy=True
        ),
    }


def create_test_login(
    admin_dsn: str, database: str, login_role: str, group_role: str, password: str | None = None
) -> tuple[str, str]:
    """Create a login role that is a member of one application group role."""
    if group_role not in APP_GROUPS:
        raise ValueError("group_role must be one of the application group roles")
    password = password or secrets.token_urlsafe(24)
    with psycopg.connect(admin_dsn, autocommit=True) as admin:
        admin.execute(
            f"DO $$ BEGIN IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = {_quote_literal(login_role)}) "
            f"THEN CREATE ROLE {_quote_ident(login_role)} LOGIN PASSWORD {_quote_literal(password)}; "
            f"ELSE ALTER ROLE {_quote_ident(login_role)} LOGIN PASSWORD {_quote_literal(password)}; END IF; END $$;"
        )
        admin.execute(f"GRANT {_quote_ident(group_role)} TO {_quote_ident(login_role)}")
    dsn = _replace_user_password(admin_dsn, login_role, password, database=database)
    return dsn, password


def _parse(dsn: str) -> dict:
    return psycopg.conninfo.conninfo_to_dict(dsn.replace("postgresql+psycopg://", "postgresql://", 1))


def _url_from(info: dict, sqlalchemy: bool = True) -> str:
    return URL.create(
        "postgresql+psycopg" if sqlalchemy else "postgresql",
        username=info.get("user"),
        password=info.get("password"),
        host=info.get("host"),
        port=int(info["port"]) if info.get("port") else None,
        database=info.get("dbname"),
    ).render_as_string(hide_password=False)


def _replace_database(dsn: str, database: str) -> str:
    info = _parse(dsn)
    info["dbname"] = database
    return _url_from(info, sqlalchemy=False)


def _replace_user_password(dsn: str, user: str, password: str, database: str, sqlalchemy: bool = False) -> str:
    info = _parse(dsn)
    info.update({"user": user, "password": password, "dbname": database})
    return _url_from(info, sqlalchemy=sqlalchemy)
