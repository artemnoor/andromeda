"""Capture one UTF-8 export and record it through the DB 2.0 import roles.

This adapter is for local deliveries where the whole file is the observed
unit. A line-level source needs its own locators and evidence.
"""

from __future__ import annotations

import hashlib
from dataclasses import dataclass, field
from datetime import datetime
from io import BytesIO, TextIOWrapper
from pathlib import Path
from uuid import UUID

from psycopg import Connection
from psycopg.errors import UniqueViolation

from .intake import RunWriter, _idle

_MEDIA = {
    ".csv": "text/csv",
    ".tsv": "text/tab-separated-values",
    ".jsonl": "application/x-ndjson",
}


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
    def digest(self) -> str:
        return hashlib.sha256(self.payload).hexdigest()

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
                source = importer.execute(
                    """SELECT prv.register_source(%s,%s::uuid,%s,%s,
                         'document_repository','unknown','unknown',NULL)""",
                    (token, org, source_key, self.supplier),
                ).fetchone()[0]
                artifact = importer.execute(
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

    def observe(self, writer: RunWriter) -> str:
        """Record one whole-file observation inside an attached import transaction."""
        if (
            not isinstance(writer, RunWriter)
            or writer.operation != "ingest"
            or UUID(str(writer.organization_id)) != UUID(self.organization_id)
        ):
            raise ValueError("use the bound importer for this organization")
        doc = self.file

        def insert():
            with writer.transaction() as conn:
                edition_id = conn.execute(
                    """SELECT prv.register_document_edition(%s,%s::uuid,%s::uuid,
                         'source',%s::uuid,%s,'data_export',%s,%s,NULL,%s,NULL)""",
                    (
                        writer.token,
                        self.organization_id,
                        self.artifact_id,
                        self.source_id,
                        doc.name,
                        doc.name,
                        doc.dataset,
                        doc.edition,
                    ),
                ).fetchone()[0]
                observation = conn.execute(
                    """SELECT prv.record_observation(%s,%s::uuid,%s::uuid,%s::uuid,
                         'file',%s,%s,%s,'import',%s::timestamptz,'ok','known','captured-file-v1')""",
                    (
                        writer.token,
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

        return _register_once(insert)
