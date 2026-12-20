"""Run DB 2.0 schema changes as a single transaction on the guarded database."""

from __future__ import annotations

import logging
from collections.abc import Callable
from time import sleep

import psycopg
from sqlalchemy.engine import Connection, Engine
from sqlalchemy.exc import DBAPIError

from andromeda_db2.config import ROLE_OWNER, assert_safe_migration_target

_log = logging.getLogger("alembic.runtime.migration")
_RETRY = {"40P01", "40001"}


def _prepare(connection: Connection) -> None:
    assert_safe_migration_target(connection)
    connection.exec_driver_sql(f'SET LOCAL ROLE "{ROLE_OWNER}"')
    if connection.exec_driver_sql("SELECT current_user").scalar_one() != ROLE_OWNER:
        raise RuntimeError("unsafe_migration_target: failed to assume owner role")
    # Database-local. Wait BEFORE reading either the version table or the
    # extension registry. READ COMMITTED then sees the previous runner's commit.
    connection.exec_driver_sql(
        "SELECT pg_advisory_xact_lock(hashtextextended('andromeda.db2.migrations', 0))"
    )


def run_transaction(
    engine: Engine, migrate: Callable[[Connection], None], *, retry: bool
) -> None:
    """Retry only an explicitly aborted transaction, including checks and planning."""
    attempts = 3 if retry else 1
    for attempt in range(1, attempts + 1):
        try:
            with engine.begin() as connection:
                _prepare(connection)
                migrate(connection)
            return
        except (psycopg.Error, DBAPIError) as error:
            if isinstance(error, DBAPIError) and error.connection_invalidated:
                raise
            cause = error.orig if isinstance(error, DBAPIError) else error
            state = getattr(cause, "sqlstate", None)
            if state not in _RETRY or attempt == attempts:
                raise
            # The entire transaction has rolled back and released its locks.
            _log.warning(
                "DB 2.0 migration rolled back (SQLSTATE %s), retrying %d/%d",
                state,
                attempt + 1,
                attempts,
            )
            sleep(0.1 * 2 ** (attempt - 1))
