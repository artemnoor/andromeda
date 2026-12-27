"""Shared helpers for PostgreSQL 16.12 integration tests of DB 2.0."""
from __future__ import annotations

import json
import os
import secrets
import subprocess
import sys
from dataclasses import dataclass
from importlib.resources import files
from pathlib import Path

import psycopg

from andromeda_db2.bootstrap import bootstrap_database
from andromeda_db2.config import (
    ROLE_EDITOR,
    ROLE_IMPORTER,
    ROLE_OWNER,
    ROLE_READER,
    ROLE_REVIEWER,
    ROLE_SERVICE,
)

DB_V2_ROOT = Path(__file__).resolve().parents[1]
# This chain is independently pinned and checked against Alembic in
# test_remediation_orm_contract. Historical fixtures still pin their own revisions.
EXPECTED_HEAD = json.loads(
    files("andromeda_db2").joinpath("models", "schema-contract.json").read_text(encoding="utf-8")
)["migration_chain"][-1]


def pg_bin_dir() -> Path:
    env = os.environ.get("ANDROMEDA_DB2_PG_BIN") or os.environ.get("PG_BIN")
    candidates = [
        Path(env) if env else None,
        Path(r"C:\Program Files\PostgreSQL\16\bin"),
    ]
    for candidate in candidates:
        if candidate and (candidate / "initdb.exe").exists():
            return candidate
    raise RuntimeError("PostgreSQL 16.12 binaries not found; set ANDROMEDA_DB2_PG_BIN")


class DisposableCluster:
    def __init__(self, base: Path):
        self.base = base
        self.data = base / "data"
        self.port = _free_port()
        self.password = secrets.token_urlsafe(24)
        self.log = base / "postgres.log"
        # Roles belong to the cluster. Resetting the migrator with a new secret
        # on each database would invalidate existing fixtures' connection URLs.
        self._migrator_password = secrets.token_urlsafe(24)

    def bootstrap(self, name: str) -> dict[str, str]:
        return bootstrap_database(self.admin_dsn("postgres"), name, "test", self._migrator_password)

    def _bin(self, name: str) -> str:
        return str(pg_bin_dir() / (name + (".exe" if os.name == "nt" else "")))

    def start(self) -> None:
        self.base.mkdir(parents=True, exist_ok=True)
        pwfile = self.base / "pwfile"
        pwfile.write_text(self.password, encoding="ascii")
        try:
            subprocess.run(
                [
                    self._bin("initdb"), "-D", str(self.data), "-U", "postgres",
                    "--no-locale", "-E", "UTF8", "--auth=scram-sha-256", f"--pwfile={pwfile}",
                ],
                check=True, capture_output=True, timeout=120,
            )
        finally:
            pwfile.unlink(missing_ok=True)
        with (self.data / "postgresql.conf").open("a", encoding="ascii") as conf:
            conf.write(
                f"\nlisten_addresses = '127.0.0.1'\nport = {self.port}\n"
                "shared_buffers = '32MB'\nmax_connections = 64\n"
            )
        start_log = self.base / "pg_ctl_start.log"
        with start_log.open("w", encoding="utf-8") as out:
            subprocess.run(
                [self._bin("pg_ctl"), "-D", str(self.data), "-l", str(self.log), "-w", "start"],
                check=True, stdout=out, stderr=subprocess.STDOUT, timeout=90,
            )
        with psycopg.connect(self.admin_dsn("postgres"), connect_timeout=5) as conn:
            version = conn.execute("SHOW server_version_num").fetchone()[0]
            if version != "160012":
                raise RuntimeError(f"PostgreSQL 16.12 required, got server_version_num={version}")

    def stop(self) -> None:
        # Setup can fail either before or after postmaster starts. Never
        # remove its files if shutdown failed.
        if (self.data / "postmaster.pid").exists():
            subprocess.run(
                [self._bin("pg_ctl"), "-D", str(self.data), "-m", "fast", "-w", "stop"],
                check=True, capture_output=True, timeout=90,
            )

    def admin_dsn(self, database: str = "postgres") -> str:
        return (
            f"postgresql://postgres:{self.password}@127.0.0.1:{self.port}/{database}"
        )

    @property
    def server_version_num(self) -> str:
        with psycopg.connect(self.admin_dsn("postgres")) as conn:
            return conn.execute("SHOW server_version_num").fetchone()[0]


def _free_port() -> int:
    import socket

    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def run_migrations(url: str, database: str, environment: str = "test") -> subprocess.CompletedProcess:
    env = os.environ.copy()
    env.update(
        {
            "ANDROMEDA_DB2_ENVIRONMENT": environment,
            "ANDROMEDA_DB2_EXPECTED_DATABASE": database,
            "ANDROMEDA_DB2_URL": url,
            "PYTHONUTF8": "1",
            "PYTHONPATH": str(DB_V2_ROOT),
        }
    )
    return subprocess.run(
        [sys.executable, "-m", "alembic", "-c", str(DB_V2_ROOT / "alembic.ini"), "upgrade", "head"],
        check=False,
        cwd=str(DB_V2_ROOT),
        env=env,
        capture_output=True,
        text=True,
        encoding="utf-8",
        errors="replace",
        timeout=180,
    )


def clone_from_template(admin_dsn: str, template: str, new_db: str, environment: str = "test") -> None:
    with psycopg.connect(admin_dsn, autocommit=True) as admin:
        admin.execute(f'DROP DATABASE IF EXISTS "{new_db}" WITH (FORCE)')
        admin.execute(
            f'CREATE DATABASE "{new_db}" TEMPLATE "{template}" OWNER "{ROLE_OWNER}"'
        )
    new_dsn = psycopg.conninfo.make_conninfo(admin_dsn, dbname=new_db)
    with psycopg.connect(new_dsn, autocommit=True) as conn:
        conn.execute(f'SET ROLE "{ROLE_OWNER}"')
        conn.execute(
            "UPDATE db2_meta.environment SET database_name = current_database(), environment = %s",
            (environment,),
        )
        conn.execute("RESET ROLE")


LOGIN_ROLES = {
    "importer": "andromeda_test_importer",
    "editor": "andromeda_test_editor",
    "reviewer": "andromeda_test_reviewer",
    "reader": "andromeda_test_reader",
    "service": "andromeda_test_service",
}
GROUP_FOR_ROLE = {
    "importer": ROLE_IMPORTER,
    "editor": ROLE_EDITOR,
    "reviewer": ROLE_REVIEWER,
    "reader": ROLE_READER,
    "service": ROLE_SERVICE,
}


@dataclass
class TestDatabase:
    admin_dsn: str
    database: str
    role_dsns: dict[str, str]
    migrator_dsn: str
    environment: str = "test"

    def connect(self, role: str | None = None, *, autocommit: bool = False) -> psycopg.Connection:
        dsn = self.admin_dsn if role is None else self.role_dsns[role]
        return psycopg.connect(dsn, autocommit=autocommit, connect_timeout=5)

    def admin(self, *, autocommit: bool = False) -> psycopg.Connection:
        return psycopg.connect(self.admin_dsn, autocommit=autocommit, connect_timeout=5)

    def create_actor(self, admin_conn: psycopg.Connection, name: str, kind: str = "editor") -> str:
        row = admin_conn.execute(
            "INSERT INTO gov.actor(actor_kind, display_name) VALUES (%s, %s) RETURNING id",
            (kind, name),
        ).fetchone()
        return str(row[0])

    def issue_token_for(
        self,
        login_role_key: str,
        actor_id: str,
        roles: list[str],
        organization_id: str,
        **kwargs,
    ) -> str:
        with self.admin() as admin:
            epoch = admin.execute("SELECT gov.current_epoch(%s::uuid)", (organization_id,)).fetchone()[0]
            token, _ = self.issue_session(
                admin, login_role_key, actor_id, roles,
                authorization_version=int(epoch), organization_id=organization_id, **kwargs,
            )
            admin.commit()
        return token

    def issue_session(
        self,
        admin_conn: psycopg.Connection,
        login_role_key: str,
        actor_id: str,
        roles: list[str],
        *,
        token: str | None = None,
        authorization_version: int | None = None,
        organization_id: str | None = None,
        expires_in: str = "1 hour",
        revoked: bool = False,
    ) -> tuple[str, str]:
        token = token or secrets.token_urlsafe(32)
        login_role = LOGIN_ROLES[login_role_key]
        if authorization_version is None:
            if organization_id is not None:
                authorization_version = admin_conn.execute(
                    "SELECT gov.current_epoch(%s::uuid)", (organization_id,)
                ).fetchone()[0]
            else:
                authorization_version = 0
        admin_conn.execute(
            """
            INSERT INTO gov.server_session(token_hash, principal_role, actor_id, roles,
                authorization_version, expires_at, revoked_at)
            VALUES (sha256(convert_to(%s,'UTF8')), %s, %s, %s, %s,
                clock_timestamp() + %s::interval, CASE WHEN %s THEN clock_timestamp() ELSE NULL END)
            """,
            (token, login_role, actor_id, roles, authorization_version, expires_in, revoked),
        )
        return token, login_role
