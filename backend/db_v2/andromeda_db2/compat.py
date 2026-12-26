"""DB 2.0 compatibility publication for the registered public BMSTU bundle.

This projection is read-only. Only a separate importer may install the approved
source and the editor may permanently withdraw that release. Each read holds
the publication gate for the caller's transaction.
"""
from __future__ import annotations

import json
from collections.abc import Callable, Iterator
from contextlib import contextmanager
from typing import Any

import psycopg
from psycopg.types.json import Jsonb

from .config import (
    REQUIRED_SERVER_VERSION_NUM,
    ROLE_EDITOR,
    ROLE_IMPORTER,
    ROLE_READER,
)
from .portal import PortalError, check_local_dsn


class CompatibilityUnavailable(Exception):
    """The isolated target or publication is unavailable."""


class StaleResult(Exception):
    """This snapshot was produced for a different version."""


@contextmanager
def _connect(dsn: str, role: str) -> Iterator[psycopg.Connection]:
    try:
        check_local_dsn(dsn)
        info = psycopg.conninfo.conninfo_to_dict(dsn)
        with psycopg.connect(dsn, connect_timeout=3, hostaddr=info["host"]) as conn:
            conn.execute("SET TRANSACTION ISOLATION LEVEL READ COMMITTED")
            conn.execute("SET LOCAL lock_timeout='3s'")
            conn.execute("SET LOCAL statement_timeout='120s'" if role == ROLE_IMPORTER
                         else "SET LOCAL statement_timeout='8s'")
            if conn.info.server_version != int(REQUIRED_SERVER_VERSION_NUM) or not conn.execute(
                """SELECT current_database()=%s AND pg_has_role(current_user,%s,'USAGE')
                   AND NOT pg_has_role(current_user,'andromeda_db2_owner','MEMBER')
                   AND to_regclass('compat.publication') IS NOT NULL""",
                (info["dbname"], role),
            ).fetchone()[0]:
                raise CompatibilityUnavailable
            yield conn
    except (psycopg.Error, PortalError) as error:
        raise CompatibilityUnavailable(type(error).__name__) from None


def canonical(value: Any) -> str:
    return json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(",", ":"), allow_nan=False)


def install(dsn: str, source_digest: str, records: list[dict]) -> dict:
    projection = canonical(records)
    with _connect(dsn, ROLE_IMPORTER) as conn:
        return conn.execute(
            "SELECT compat.install(%s,%s)", (source_digest, projection)
        ).fetchone()[0]


def withdraw(dsn: str, release_key: str) -> None:
    with _connect(dsn, ROLE_EDITOR) as conn:
        conn.execute("SELECT compat.withdraw(%s)", (release_key,))


class Snapshot:
    def __init__(self, conn: psycopg.Connection):
        self._conn = conn
        self.metadata = conn.execute("SELECT compat.current_release()").fetchone()[0]

    def read(self, kind: str, criteria: dict, key: str | None, after: str | None, limit: int):
        return self._conn.execute(
            "SELECT compat.read_records(%s,%s,%s,%s,%s)",
            (kind, Jsonb(criteria), key, after, limit),
        ).fetchone()[0]

    def get(self, kind: str, key: str) -> dict | None:
        rows = self.read(kind, {}, key, None, 1)["items"]
        return rows[0] if rows else None


@contextmanager
def snapshot(dsn: str) -> Iterator[Snapshot]:
    with _connect(dsn, ROLE_READER) as conn:
        yield Snapshot(conn)


class ResultStore:
    """Save opaque-token snapshots without granting the reader direct table access."""

    def __init__(self, dsn: str, notify: Callable[[dict], None] | None = None):
        self._dsn = dsn
        self._notify = notify

    def _invoke(self, query: str, args: tuple):
        with _connect(self._dsn, ROLE_READER) as conn:
            if self._notify:
                self._notify(Snapshot(conn).metadata)
            return conn.execute(query, args).fetchone()[0]

    def save(self, *, token_sha256: str, payload: dict, payload_sha256: str) -> str:
        result = self._invoke(
            "SELECT compat.save_result(%s,%s,%s)",
            (token_sha256, canonical(payload), payload_sha256),
        )
        if result == "stale":
            raise StaleResult
        return result

    def resolve(self, *, token_sha256: str) -> dict | None:
        return self._invoke("SELECT compat.resolve_result(%s)", (token_sha256,))
