"""Expiry checks for a response bound to a live, locked read transaction."""

from __future__ import annotations

from dataclasses import dataclass, field
from datetime import datetime
from time import monotonic_ns

import psycopg
from psycopg.pq import TransactionStatus


@dataclass(frozen=True)
class DeliveryDeadline:
    """The caller must hold the original read transaction until the last send.

    The session, actor, scope and release (or shared result) are locked there.
    Check that the server still answers on this connection. Bound the time
    spent waiting for the worker and the network by starting the local timer
    before PostgreSQL takes its time sample. No wall-clock offset is assumed.
    """

    connection: psycopg.Connection = field(repr=False)
    expires_at: datetime
    expired_status: int

    def cutoff_ns(self) -> int | None:
        db = self.connection
        try:
            if db.closed or db.info.transaction_status != TransactionStatus.INTRANS:
                return None
            before = monotonic_ns()
            remaining = db.execute(
                """SELECT floor(extract(epoch FROM
                      (%s::timestamptz - clock_timestamp())) * 1000000)::bigint""",
                (self.expires_at,),
            ).fetchone()[0]
            return before + remaining * 1000
        except psycopg.Error:
            return None
