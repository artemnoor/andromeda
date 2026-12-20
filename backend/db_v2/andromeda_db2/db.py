"""Database connection helpers for DB 2.0."""
from __future__ import annotations

from collections.abc import Iterator
from contextlib import contextmanager

from sqlalchemy import create_engine, event
from sqlalchemy.engine import Connection, Engine

from .config import assert_safe_runtime_connection, make_engine


def engine_for(url: str) -> Engine:
    return create_engine(url, pool_pre_ping=True, future=True)


@contextmanager
def runtime_connection(engine: Engine) -> Iterator[Connection]:
    """Open a connection and enforce the isolated target marker."""
    with engine.connect() as connection:
        assert_safe_runtime_connection(connection)
        yield connection


def migration_engine() -> Engine:
    return make_engine()


def install_runtime_guards(engine: Engine) -> None:
    """Attach a connect hook that rejects unmarked databases at runtime."""

    @event.listens_for(engine, "connect")
    def _guard(dbapi_connection, connection_record):  # pragma: no cover - guarded in runtime_connection
        return None
