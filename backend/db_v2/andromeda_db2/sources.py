"""Capture one UTF-8 export and record it through the DB 2.0 import roles.

This adapter is for local deliveries where the whole file is the observed
unit. A line-level source needs its own locators and evidence.
"""

from __future__ import annotations

import hashlib
import json
from collections.abc import Iterator, Mapping
from contextlib import contextmanager
from dataclasses import dataclass, field
from datetime import UTC, datetime
from io import BytesIO, TextIOWrapper
from pathlib import Path
from uuid import UUID

from psycopg import Connection
from psycopg.errors import UniqueViolation

from andromeda_db2._query import query_rows

from .intake import BoundRun, RunWriter, _idle, claim_run

_MEDIA = {
    ".csv": "text/csv",
    ".tsv": "text/tab-separated-values",
    ".jsonl": "application/x-ndjson",
}


def _digest(fields: list) -> str:
    payload = json.dumps(fields, ensure_ascii=False, separators=(",", ":"))
    return hashlib.sha256(payload.encode("utf-8")).hexdigest()


def _register_once(action):
    # Two first deliveries can both observe a missing natural key before one
    # INSERT wins. Re-enter through the original functions in a NEW transaction
    # so they check the winner's metadata. A persistent conflict propagates.
    try:
        return action()
    except UniqueViolation:
        return action()


@dataclass(frozen=True, slots=True, kw_only=True)
class CapturedFile:
    """Immutable bytes for both parsing and provenance, with no machine path."""

    name: str
    payload: bytes = field(repr=False)
    supplier: str
    dataset: str
    edition: str
    observed_at: datetime

    @classmethod
    def read(
        cls,
        path: str | Path,
        *,
        supplier: str,
        dataset: str,
        edition: str,
        observed_at: datetime,
    ) -> CapturedFile:
        path = Path(path)
        return cls(
            name=path.name,
            payload=path.read_bytes(),
            supplier=supplier,
            dataset=dataset,
            edition=edition,
            observed_at=observed_at,
        )

    def __post_init__(self):
        for key in ("supplier", "dataset", "edition", "name"):
            value = getattr(self, key)
            if (
                not isinstance(value, str)
                or not value
                or value.strip() != value
                or any(ord(char) < 32 for char in value)
            ):
                raise ValueError(
                    f"{key} must be a nonempty label without surrounding whitespace"
                )
        if (
            any(c in self.name for c in "/\\:")
            or Path(self.name).suffix.lower() not in _MEDIA
        ):
            raise ValueError("use a CSV, TSV or JSONL filename without directories")
        if (
            not isinstance(self.payload, bytes)
            or not self.payload
            or b"\0" in self.payload
        ):
            raise ValueError("expected nonempty UTF-8 bytes without NUL")
        self.payload.decode("utf-8")
        if (
            not isinstance(self.observed_at, datetime)
            or self.observed_at.utcoffset() is None
        ):
            raise ValueError("observed_at requires a timezone-aware datetime")

    @property
    def content_type(self) -> str:
        return _MEDIA[Path(self.name).suffix.lower()]

    @property
    def content_digest(self) -> str:
        """SHA-256 of the bytes only. This is the artifact checksum."""
        return hashlib.sha256(self.payload).hexdigest()

    @property
    def input_digest(self) -> str:
        """One observed input, independent of how its timezone was written."""
        return _digest(
            [
                "captured-file-v1",
                self.supplier,
                self.dataset,
                self.name,
                self.edition,
                self.observed_at.astimezone(UTC).isoformat(timespec="microseconds"),
                self.content_type,
                self.content_digest,
            ]
        )

    def open_text(self) -> TextIOWrapper:
        """Parse the same bytes as Bundle.read(path), skipping a leading BOM only here."""
        return TextIOWrapper(BytesIO(self.payload), encoding="utf-8-sig", newline="")

    def store(
        self, importer: Connection, token: str, organization_id: str | UUID
    ) -> StoredFile:
        """Register a stable supplier and exact bytes before claiming the run."""
        _idle(importer)
        org = str(UUID(str(organization_id)))
        source_key = f"db2-file-v1:{org}:{self.supplier}"

        def insert():
            with importer.transaction():
                source = query_rows(
                    importer,
                    """SELECT prv.register_source(%s,%s::uuid,%s,%s,
                         'document_repository','unknown','unknown',NULL)""",
                    (token, org, source_key, self.supplier),
                ).fetchone()[0]
                artifact = query_rows(
                    importer,
                    """SELECT prv.ingest_artifact(%s,%s::uuid,%s::uuid,NULL,NULL,
                         %s::timestamptz,%s,%s,'stored',%s)""",
                    (
                        token,
                        org,
                        source,
                        self.observed_at,
                        self.content_type,
                        self.payload,
                        "file-v1:" + self.content_type,
                    ),
                ).fetchone()[0]
            return StoredFile(self, org, str(source), str(artifact))

        return _register_once(insert)


@dataclass(frozen=True, slots=True)
class StoredFile:
    """Use the returned handle together with its own immutable file."""

    file: CapturedFile
    organization_id: str
    source_id: str
    artifact_id: str

    def _record(self, conn: Connection, token: str) -> str:
        doc = self.file
        edition_id = query_rows(
            conn,
            """SELECT prv.register_document_edition(%s,%s::uuid,%s::uuid,
                 'source',%s::uuid,%s,'data_export',%s,%s,NULL,%s,NULL)""",
            (
                token,
                self.organization_id,
                self.artifact_id,
                self.source_id,
                doc.name,
                doc.name,
                doc.dataset,
                doc.edition,
            ),
        ).fetchone()[0]
        observation = query_rows(
            conn,
            """SELECT prv.record_observation(%s,%s::uuid,%s::uuid,%s::uuid,
                 'file',%s,%s,%s,'import',%s::timestamptz,'ok','known','captured-file-v1')""",
            (
                token,
                self.organization_id,
                self.artifact_id,
                edition_id,
                doc.name,
                doc.payload.decode("utf-8"),
                doc.dataset,
                doc.observed_at,
            ),
        ).fetchone()[0]
        return str(observation)


def _observe_files(
    writer: RunWriter, files: Mapping[str, StoredFile]
) -> dict[str, str]:
    if (
        not isinstance(writer, RunWriter)
        or writer.operation != "ingest"
        or any(
            UUID(str(writer.organization_id)) != UUID(f.organization_id)
            for f in files.values()
        )
    ):
        raise ValueError("use the bound importer for this organization")

    def insert():
        with writer.transaction() as conn:
            return {
                key: stored._record(conn, writer.token) for key, stored in files.items()
            }

    return _register_once(insert)


@dataclass(frozen=True, slots=True)
class FileEvidence:
    source_id: str
    artifact_id: str
    observation_id: str
    label: str | None = None
    delivery_digest: str | None = None
    run_id: str | None = None


def delivery_inputs(
    files: Mapping[str, CapturedFile],
) -> tuple[dict[str, CapturedFile], str]:
    """Use the same labels, metadata and original bytes for registration and reading."""
    if not isinstance(files, Mapping) or not files:
        raise ValueError("expected a nonempty collection of captured files")
    batch = dict(files)
    for label, item in batch.items():
        if not isinstance(label, str) or not label.strip():
            raise ValueError("each captured file needs a stable label")
        if not isinstance(item, CapturedFile):
            raise TypeError("expected a captured file as each input")
    # Order is immaterial. Two distinct observations can share one physical artifact.
    ordered = dict(sorted(batch.items()))
    inputs = [[key, file.input_digest] for key, file in ordered.items()]
    digest = _digest(["file-delivery-v1", inputs])
    return ordered, digest


@contextmanager
def claim_files(
    importer: Connection,
    token: str,
    organization_id: str | UUID,
    run_key: str,
    revision: str,
    files: Mapping[str, CapturedFile],
) -> Iterator[tuple[BoundRun, dict[str, FileEvidence]]]:
    """Stage exact bytes, claim the named delivery, then observe all files atomically.

    A finished replay returns the sealed result and no new observation IDs.
    Use a stable revision for the parser and the mapping, not a local clock.
    """
    org = str(UUID(str(organization_id)))
    ordered, digest = delivery_inputs(files)
    # Always derive registrations from these captures. Caller-supplied artifact
    # IDs cannot be paired accidentally with the bytes of a different document.
    stored = {key: file.store(importer, token, org) for key, file in ordered.items()}
    artifacts = sorted({f.artifact_id for f in stored.values()})
    with claim_run(importer, token, org, run_key, revision, digest, artifacts) as run:
        yield run, _delivery_evidence(run, importer, token, stored, digest)


def _delivery_evidence(run, importer, token, stored, digest):
    """Observe exactly the files staged by either delivery coordinator."""
    if run.result is not None:
        return {}
    observations = _observe_files(run.writer(importer, token, "ingest"), stored)
    return {
        key: FileEvidence(
            item.source_id, item.artifact_id, observations[key], key, digest, run.run_id
        )
        for key, item in stored.items()
    }
