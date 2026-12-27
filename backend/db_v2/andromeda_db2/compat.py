"""DB 2.0 compatibility publication for the registered public BMSTU bundle.

This projection is read-only. Only a separate importer may install the approved
source and the editor may permanently withdraw that release. Each read holds
the publication gate for the caller's transaction.
"""

from __future__ import annotations

import json
from collections.abc import Callable, Iterator
from contextlib import contextmanager
from dataclasses import dataclass
from datetime import datetime
from typing import Any

import psycopg
from psycopg.types.json import Jsonb

from .config import (
    ROLE_EDITOR,
    ROLE_IMPORTER,
    ROLE_READER,
    ROLE_REVIEWER,
)
from .delivery import DeliveryDeadline
from .portal import PortalError
from .transport import LocalPool, transaction


class CompatibilityUnavailable(Exception):
    """The isolated target or publication is unavailable."""


class StaleResult(Exception):
    """This snapshot was produced for a different version."""


@dataclass(frozen=True)
class ReplayReceipt:
    """Service clock readings after ranking and after presentation was built."""

    version: str
    computed: datetime
    formed: datetime


@contextmanager
def _connect(dsn: str | LocalPool, role: str) -> Iterator[psycopg.Connection]:
    try:
        with transaction(
            dsn, role, timeout=120 if role == ROLE_IMPORTER else 8
        ) as conn:
            yield conn
    except (psycopg.Error, PortalError) as error:
        raise CompatibilityUnavailable(type(error).__name__) from None


def take_result_slot(dsn: str | LocalPool, endpoint: str) -> bool:
    """Commit a reservation before parsing the anonymous HTTP request."""
    if endpoint not in {"save", "resolve"}:
        raise ValueError("Unknown profile endpoint")
    with _connect(dsn, ROLE_READER) as conn:
        return conn.execute(
            "SELECT compat.take_result_slot(%s)", (endpoint,)
        ).fetchone()[0]


def canonical(value: Any) -> str:
    return json.dumps(
        value,
        ensure_ascii=False,
        sort_keys=True,
        separators=(",", ":"),
        allow_nan=False,
    )


def install(dsn: str | LocalPool, source_digest: str, records: list[dict]) -> dict:
    projection = canonical(records)
    with _connect(dsn, ROLE_IMPORTER) as conn:
        return conn.execute(
            "SELECT compat.install(%s,%s)", (source_digest, projection)
        ).fetchone()[0]


def withdraw(dsn: str | LocalPool, release_key: str, reason: str) -> dict:
    """Permanently withdraw one release, identifying retries by login and reason."""
    if not isinstance(reason, str) or "\x00" in reason:
        raise ValueError("An explicit text reason is required")
    with _connect(dsn, ROLE_EDITOR) as conn:
        return conn.execute(
            "SELECT compat.withdraw(%s,%s)", (release_key, reason)
        ).fetchone()[0]


def publication_history(dsn: str | LocalPool, release_key: str) -> list[dict]:
    """Reviewer-only service decisions. Never forward the actor or reason publicly."""
    with _connect(dsn, ROLE_REVIEWER) as conn:
        return conn.execute(
            "SELECT compat.publication_history(%s)", (release_key,)
        ).fetchone()[0]


class Snapshot:
    def __init__(self, conn: psycopg.Connection):
        self._conn = conn
        self.metadata = conn.execute("SELECT compat.current_release()").fetchone()[0]

    def replay_inputs(self) -> dict:
        try:
            records, definition = self._conn.execute(
                "SELECT compat.replay_inputs(), compat.questionnaire()"
            ).fetchone()
        except psycopg.Error as error:
            raise CompatibilityUnavailable(type(error).__name__) from None
        if not records or not definition:
            raise CompatibilityUnavailable("Missing result policy")
        return {**records, "questionnaire": definition}

    def results(
        self, *, verify: Callable[[Snapshot, dict], ReplayReceipt | None] | None = None
    ) -> SnapshotResults:
        """Hold release and result locks until the snapshot context exits."""
        return SnapshotResults(self, verify)

    def read(
        self, kind: str, criteria: dict, key: str | None, after: str | None, limit: int
    ):
        return self._conn.execute(
            "SELECT compat.read_records(%s,%s,%s,%s,%s)",
            (kind, Jsonb(criteria), key, after, limit),
        ).fetchone()[0]

    def get(self, kind: str, key: str) -> dict | None:
        rows = self.read(kind, {}, key, None, 1)["items"]
        return rows[0] if rows else None


@contextmanager
def snapshot(dsn: str | LocalPool) -> Iterator[Snapshot]:
    with _connect(dsn, ROLE_READER) as conn:
        yield Snapshot(conn)


class ResultStore:
    """Save opaque-token snapshots without granting the reader direct table access."""

    def __init__(
        self,
        dsn: str | LocalPool,
        notify: Callable[[dict], None] | None = None,
        *,
        verify: Callable[[Snapshot, dict], ReplayReceipt | None] | None = None,
    ):
        self._dsn = dsn
        self._notify = notify
        self._verify = verify

    def _invoke(
        self,
        query: str,
        args: tuple,
        writing: dict | None = None,
        *,
        declared_version: str | None = None,
        started: datetime | None = None,
        require_replay: bool = False,
    ):
        with _connect(self._dsn, ROLE_READER) as conn:
            reader = Snapshot(conn)
            if self._notify:
                self._notify(reader.metadata)
            if writing is not None:
                replay = self._verify(reader, writing) if self._verify else None
                if isinstance(replay, ReplayReceipt):
                    if any(
                        d.tzinfo is None
                        for d in (replay.computed, replay.formed, started)
                        if d is not None
                    ):
                        raise CompatibilityUnavailable("Missing replay timezone")
                    query = "SELECT compat.save_attempt(%s,%s,%s,%s,%s,%s,%s,%s)"
                    args += (
                        replay.version,
                        declared_version,
                        started,
                        replay.computed,
                        replay.formed,
                    )
                elif (
                    require_replay
                    or declared_version is not None
                    or started is not None
                ):
                    raise CompatibilityUnavailable("Missing replay receipt")
            value = conn.execute(query, args).fetchone()[0]
            if self._verify and writing is None and value is not None:
                self._verify(reader, value)
            return value

    def save(
        self,
        *,
        token_sha256: str,
        payload: dict,
        payload_sha256: str,
        declared_version: str | None = None,
        started: datetime | None = None,
        require_replay: bool = False,
    ) -> str:
        result = self._invoke(
            "SELECT compat.save_result(%s,%s,%s)",
            (token_sha256, canonical(payload), payload_sha256),
            writing=payload,
            declared_version=declared_version,
            started=started,
            require_replay=require_replay,
        )
        if result == "stale":
            raise StaleResult
        return result

    def resolve(self, *, token_sha256: str) -> dict | None:
        return self._invoke("SELECT compat.resolve_result(%s)", (token_sha256,))


class SnapshotResults:
    """Resolve on the request transaction. Saves require an independent commit."""

    def __init__(
        self,
        reader: Snapshot,
        verify: Callable[[Snapshot, dict], ReplayReceipt | None] | None,
    ):
        self._reader = reader
        self._verify = verify

    def resolve(
        self,
        *,
        token_sha256: str,
        on_delivery: Callable[[DeliveryDeadline], None] | None = None,
    ) -> dict | None:
        conn = self._reader._conn
        try:
            try:
                # The outer release snapshot is already open. Rolling back this
                # savepoint on rejection also cancels the tentative read event.
                with conn.transaction():
                    if on_delivery is None:
                        value = conn.execute(
                            "SELECT compat.resolve_result(%s)", (token_sha256,)
                        ).fetchone()[0]
                    else:
                        value, expires_at = conn.execute(
                            "SELECT * FROM compat.resolve_for_delivery(%s)",
                            (token_sha256,),
                        ).fetchone()
                        if value is not None:
                            on_delivery(DeliveryDeadline(conn, expires_at, 404))
                    if self._verify and value is not None:
                        self._verify(self._reader, value)
                    return value
            except psycopg.Error:
                raise
            except Exception:
                conn.execute("SELECT compat.deny_result(%s)", (token_sha256,))
                raise
        except psycopg.Error as error:
            raise CompatibilityUnavailable(type(error).__name__) from None


def _erase(dsn: str | LocalPool, token_sha256: str, action: str) -> bool:
    with _connect(dsn, ROLE_EDITOR) as conn:
        return conn.execute(
            "SELECT compat.erase_result(%s,%s)", (token_sha256, action)
        ).fetchone()[0]


def revoke_result(dsn: str | LocalPool, *, token_sha256: str) -> bool:
    """Invalidate one link and clear its content. Return whether it changed."""
    return _erase(dsn, token_sha256, "revoked")


def delete_result(dsn: str | LocalPool, *, token_sha256: str) -> bool:
    """Remove one snapshot, retaining a tombstone against token reuse."""
    return _erase(dsn, token_sha256, "deleted")


def expire_results(dsn: str | LocalPool, limit: int = 100) -> int:
    """Clear at most 100 due snapshots, skipping rows locked by active readers."""
    with _connect(dsn, ROLE_EDITOR) as conn:
        return conn.execute("SELECT compat.expire_results(%s)", (limit,)).fetchone()[0]
