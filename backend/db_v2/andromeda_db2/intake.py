"""Transaction-bound writers and crash-safe worker handoff for source adapters."""

from contextlib import contextmanager
from dataclasses import dataclass, field
from threading import Lock
from typing import Literal

from psycopg import Connection
from psycopg.pq import TransactionStatus
from psycopg.types.json import Jsonb

from andromeda_db2._query import query_rows

Operation = Literal["ingest", "edit", "decide"]


def _idle(connection: Connection) -> None:
    if (
        not connection.autocommit
        or connection.info.transaction_status != TransactionStatus.IDLE
    ):
        raise ValueError("import requires an idle autocommit connection")


class _Worker:
    """One attached transaction owns the run row until it ends.

    A second connection on the same worker cannot finish or write while
    that row is held. Decline the nested operation before it waits on itself.
    Other workers and drivers are still coordinated by PostgreSQL.
    """

    def __init__(self):
        self._busy = Lock()

    @contextmanager
    def exclusive(self):
        if not self._busy.acquire(blocking=False):
            raise RuntimeError("run has an active writer, exit its transaction first")
        try:
            yield
        finally:
            self._busy.release()


@dataclass(frozen=True)
class RunWriter:
    """Bind one role to a run. No mutable connection-local settings."""

    connection: Connection = field(repr=False)
    token: str = field(repr=False)
    organization_id: str
    run_id: str
    operation: Operation
    ticket: str | None = field(default=None, repr=False)
    _worker: _Worker = field(
        default_factory=_Worker, kw_only=True, repr=False, compare=False
    )

    def _attachment(self):
        return (
            self.token,
            self.organization_id,
            self.run_id,
            self.operation,
            self.ticket,
        )

    def execute(self, query: str, params: tuple):
        """One trusted scalar SELECT expression per autocommit transaction.

        The FROM function runs before the target expression. A failure
        rolls back the attachment and all effects together. Use transaction()
        for other SQL shapes such as queries containing a FROM clause.
        """
        with self._worker.exclusive():
            _idle(self.connection)
            if not query.lstrip().upper().startswith("SELECT ") or ";" in query:
                raise ValueError("expected one SELECT expression without a semicolon")
            return self.connection.execute(
                query + " FROM ing.attach_run(%s,%s::uuid,%s::uuid,%s,%s::uuid)",
                (*params, *self._attachment()),
            )

    @contextmanager
    def transaction(self):
        """Batch several calls under the same role, with a single commit."""
        with self._worker.exclusive():
            _idle(self.connection)
            with self.connection.transaction():
                query_rows(
                    self.connection,
                    "SELECT ing.attach_run(%s,%s::uuid,%s::uuid,%s,%s::uuid)",
                    self._attachment(),
                )
                yield self.connection


@dataclass(repr=False)
class BoundRun:
    """Returned by claim_run. A replay has a result and cannot open writers."""

    organization_id: str
    run_id: str
    resumed: bool
    result: dict | None
    _importer: Connection
    _ticket: str | None
    _lock: int | None
    _worker: _Worker = field(default_factory=_Worker, init=False)

    def writer(
        self, connection: Connection, token: str, operation: Operation
    ) -> RunWriter:
        if self._lock is None:
            raise RuntimeError("run has no active worker")
        return RunWriter(
            connection,
            token,
            self.organization_id,
            self.run_id,
            operation,
            self._ticket,
            _worker=self._worker,
        )

    def _release(self) -> None:
        if self._lock is not None:
            lock, self._lock = self._lock, None
            if (
                not self._importer.closed
                and not query_rows(
                    self._importer,
                    "SELECT pg_catalog.pg_advisory_unlock(%s::bigint)",
                    (lock,),
                ).fetchone()[0]
            ):
                raise RuntimeError("ingestion lock lost")

    def finish(
        self, editor: Connection, token: str, status: str, counts: dict, errors=()
    ) -> dict:
        """Hand off to the editor without opening a gap for another worker.

        After a failed handoff release the context and claim the same key
        again. Already committed rows remain visible for idempotent retries.
        """
        with self._worker.exclusive():
            return self._finish(editor, token, status, counts, errors)

    def _finish(self, editor, token, status, counts, errors):
        if self._lock is None or self._importer.closed:
            raise RuntimeError("run has no active worker")
        _idle(self._importer)
        _idle(editor)
        if editor.info.backend_pid == self._importer.info.backend_pid:
            raise ValueError("finish requires a dedicated editor connection")
        args = token, self.organization_id, self.run_id
        with editor.transaction():
            query_rows(editor, "SELECT ing.prepare_finish(%s,%s::uuid,%s::uuid)", args)
            if self._importer.closed:
                raise RuntimeError("importer disconnected during handoff")
            self._release()
            result = query_rows(
                editor,
                "SELECT ing.finish_ingestion_run(%s,%s::uuid,%s::uuid,%s,%s::jsonb,%s::text[])",
                (*args, status, Jsonb(counts), list(errors)),
            ).fetchone()[0]
        self.result = result
        return result


@contextmanager
def claim_run(
    importer: Connection,
    token: str,
    organization_id: str,
    run_key: str,
    revision: str,
    digest: str,
    artifact_ids,
):
    """Claim a prepared input set. Exiting without finish leaves a resumable run."""
    _idle(importer)
    info = query_rows(
        importer,
        "SELECT ing.claim_bound_run(%s,%s::uuid,%s,%s,%s,%s::uuid[])",
        (token, organization_id, run_key, revision, digest, list(artifact_ids)),
    ).fetchone()[0]
    run = BoundRun(
        organization_id,
        str(info["run_id"]),
        info.get("resumed", False),
        {k: v for k, v in info.items() if k != "replayed"}
        if info["replayed"]
        else None,
        importer,
        info.get("ticket"),
        info.get("lock_key"),
    )
    try:
        yield run
    finally:
        run._release()
