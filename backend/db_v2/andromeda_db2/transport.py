"""Small, lazy, process-local connection pools for the HTTP composition root.

Each pool is bound to one PostgreSQL login. A checkout validates the server
and starts a new transaction. Data, identity and authorization are never cached.
"""

from __future__ import annotations

from contextlib import contextmanager

import psycopg
from sqlalchemy.exc import TimeoutError as PoolTimeout
from sqlalchemy.pool import QueuePool

from .config import REQUIRED_SERVER_VERSION_NUM, ROLE_OWNER


def _open(dsn):
    from .portal import check_local_dsn

    check_local_dsn(dsn)
    host = psycopg.conninfo.conninfo_to_dict(dsn)["host"]
    return psycopg.connect(
        dsn, connect_timeout=3, hostaddr=host, application_name="andromeda-db2"
    )


class LocalPool:
    """The API may share sockets. Credentials are checked inside each query."""

    def __init__(self, dsn: str, capacity: int):
        self._pool = QueuePool(
            lambda: _open(dsn),
            pool_size=capacity,
            max_overflow=0,
            timeout=3,
            recycle=300,
            use_lifo=True,
        )
        self.dsn = dsn

    def close(self):
        self._pool.dispose()

    @contextmanager
    def checkout(self):
        try:
            slot = self._pool.connect()
        except PoolTimeout:
            raise psycopg.OperationalError("No database capacity") from None
        try:
            yield slot.dbapi_connection
        except BaseException:
            if slot.dbapi_connection is not None and slot.dbapi_connection.closed:
                slot.invalidate()
            raise
        finally:
            slot.close()


@contextmanager
def _borrow(target):
    if isinstance(target, LocalPool):
        with target.checkout() as conn:
            yield conn
    else:
        with _open(target) as conn:
            yield conn


@contextmanager
def transaction(target, role=None, *, timeout=15):
    """Retry only a failed liveness probe, never user commands."""
    from .portal import PortalError, check_local_dsn

    dsn = target.dsn if isinstance(target, LocalPool) else target
    check_local_dsn(dsn)
    dbname = psycopg.conninfo.conninfo_to_dict(dsn)["dbname"]
    for attempt in range(2):
        issued = False
        try:
            with _borrow(target) as conn, conn.transaction():
                conn.execute("SET TRANSACTION ISOLATION LEVEL READ COMMITTED")
                conn.execute("SET LOCAL lock_timeout='3s'")
                conn.execute(
                    "SELECT set_config('statement_timeout',%s,true)", (f"{timeout}s",)
                )
                if (
                    conn.info.server_version != int(REQUIRED_SERVER_VERSION_NUM)
                    or not conn.execute(
                        """SELECT current_database()=%s AND NOT pg_has_role(current_user,%s,'MEMBER')
                       AND (%s::text IS NULL OR pg_has_role(current_user,%s,'USAGE'))""",
                        (dbname, ROLE_OWNER, role, role),
                    ).fetchone()[0]
                ):
                    raise PortalError(503, "unexpected_server")
                issued = True
                yield conn
                return
        except psycopg.OperationalError:
            if attempt or issued or not isinstance(target, LocalPool):
                raise
