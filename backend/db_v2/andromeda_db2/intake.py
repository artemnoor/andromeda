"""Transaction-bound writers and crash-safe worker handoff for source adapters."""

from contextlib import contextmanager
from dataclasses import dataclass, field
from typing import Literal

from psycopg import Connection
from psycopg.pq import TransactionStatus
from psycopg.types.json import Jsonb

Operation = Literal["ingest", "edit", "decide"]


def _idle(connection: Connection) -> None:
    if (
        not connection.autocommit
        or connection.info.transaction_status != TransactionStatus.IDLE
    ):
        raise ValueError("import requires an idle autocommit connection")


@dataclass(frozen=True)
class RunWriter:
    """Bind one role to a run. No mutable connection-local settings."""

    connection: Connection = field(repr=False)
    token: str = field(repr=False)
    organization_id: str
    run_id: str
    operation: Operation
    ticket: str | None = field(default=None, repr=False)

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
        _idle(self.connection)
        with self.connection.transaction():
            self.connection.execute(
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
        )

    def _release(self) -> None:
        if self._lock is not None:
            lock, self._lock = self._lock, None
            if (
                not self._importer.closed
                and not self._importer.execute(
                    "SELECT pg_catalog.pg_advisory_unlock(%s::bigint)", (lock,)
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
        if self._lock is None or self._importer.closed:
            raise RuntimeError("run has no active worker")
        _idle(editor)
        if editor.info.backend_pid == self._importer.info.backend_pid:
            raise ValueError("finish requires a dedicated editor connection")
        args = token, self.organization_id, self.run_id
        with editor.transaction():
            editor.execute("SELECT ing.prepare_finish(%s,%s::uuid,%s::uuid)", args)
            if self._importer.closed:
                raise RuntimeError("importer disconnected during handoff")
            self._release()
            result = editor.execute(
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
    info = importer.execute(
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
