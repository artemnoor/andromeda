"""Public binary curriculum ingestion and career publication API."""

from __future__ import annotations

import hashlib
import json
import re
from collections.abc import Mapping, Sequence
from dataclasses import dataclass, field
from datetime import datetime
from pathlib import Path
from typing import Protocol
from urllib.parse import urlsplit
from uuid import UUID

from psycopg import Connection
from psycopg.types.json import Json, Jsonb

from andromeda_db2._query import query_rows

from .routes import evaluate_route

PDF = "application/pdf"
XLSX = "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"


class UnsupportedDocument(ValueError):
    """The adapter could not determine the format or its observations."""


@dataclass(frozen=True, slots=True, kw_only=True)
class BinarySource:
    source_key: str
    edition: str
    publisher: str
    origin: str
    observed_at: datetime
    media_type: str
    expected_sha256: str
    payload: bytes = field(repr=False)
    supersedes: UUID | str | None = None
    scope_plan: str | None = None
    scope_cohort: int | None = None

    def __post_init__(self):
        for value in (self.source_key, self.edition, self.publisher, self.media_type):
            if (
                not isinstance(value, str)
                or not value.strip()
                or any(ord(c) < 32 for c in value)
            ):
                raise ValueError("publication metadata requires nonempty labels")
        if (self.scope_plan is None) != (self.scope_cohort is None):
            raise ValueError("evidence scope requires both plan and cohort")
        if self.scope_plan is not None and (
            not isinstance(self.scope_plan, str)
            or not self.scope_plan.strip()
            or type(self.scope_cohort) is not int
            or not 1900 <= self.scope_cohort <= 2300
        ):
            raise ValueError("invalid evidence plan and cohort")
        location = urlsplit(self.origin)
        if (
            location.scheme not in {"https", "http"}
            or not location.hostname
            or location.username
            or location.password
            or any(c.isspace() for c in self.origin)
        ):
            raise ValueError("origin requires an HTTP(S) URL without credentials")
        if (
            not isinstance(self.observed_at, datetime)
            or self.observed_at.utcoffset() is None
        ):
            raise ValueError("observed_at requires a timezone")
        if not isinstance(self.payload, bytes) or not self.payload:
            raise ValueError("source requires nonempty immutable bytes")
        if not isinstance(self.expected_sha256, str) or not re.fullmatch(
            r"[a-f0-9]{64}", self.expected_sha256
        ):
            raise ValueError("expected_sha256 requires the registered artifact hash")

    @classmethod
    def from_file(cls, path: str | Path, **metadata) -> BinarySource:
        return cls(payload=Path(path).read_bytes(), **metadata)

    @property
    def sha256(self) -> str:
        return hashlib.sha256(self.payload).hexdigest()

    def metadata(self) -> dict:
        return {
            "source_key": self.source_key,
            "edition": self.edition,
            "publisher": self.publisher,
            "origin": self.origin,
            "observed_at": self.observed_at.isoformat(),
            "media_type": self.media_type,
            "sha256": self.expected_sha256,
            "scope_plan": self.scope_plan,
            "scope_cohort": self.scope_cohort,
            "supersedes": str(UUID(str(self.supersedes)))
            if self.supersedes is not None
            else None,
        }


class CurriculumAdapter(Protocol):
    """Convert exact captured bytes to normalized editions. Source-specific code lives here."""

    version: str

    def parse(self, source: BinarySource) -> Sequence[Mapping]:
        """Return editions containing Academic references, groups, elements and terms."""
        ...


def _json(value):
    return json.dumps(
        value,
        ensure_ascii=False,
        allow_nan=False,
        sort_keys=True,
        separators=(",", ":"),
    )


def _revision(value, *, initial=False):
    if type(value) is not int or not (0 if initial else 1) <= value <= 2**63 - 1:
        raise ValueError("revision requires an integer in the agreed range")
    return value


class CurriculumClient:
    """A session-scoped client. All writes participate in the caller's PostgreSQL transaction."""

    def __init__(self, connection: Connection, token: str, organization: str | UUID):
        self._connection = connection
        self._token = token
        self._organization = UUID(str(organization))

    def _query(self, statement, *params):
        return query_rows(
            self._connection, statement, (self._token, self._organization, *params)
        ).fetchone()[0]

    def deliver(
        self, key: str, source: BinarySource, adapter: CurriculumAdapter | None = None
    ) -> dict:
        """Register a source and its normalized editions together, or a quarantine receipt.

        For an unparsed evidence document, pass no adapter. For a curriculum document an
        adapter must produce at least one edition. The expected digest is checked first.
        """
        body = {"editions": [], "adapter": "evidence-v1"}
        if source.sha256 == source.expected_sha256 and adapter is not None:
            if not isinstance(adapter.version, str) or not adapter.version.strip():
                raise ValueError("adapter version required")
            body["adapter"] = adapter.version
            try:
                body["editions"] = list(adapter.parse(source))
                if not body["editions"]:
                    raise UnsupportedDocument("no editions")
            except UnsupportedDocument:
                body["issue"] = "unsupported_observations"
        return self._query(
            "SELECT cur.receive(%s,%s,%s,%s,%s,%s)",
            key,
            Jsonb(source.metadata(), dumps=_json),
            source.payload,
            Jsonb(body, dumps=_json),
        )

    def edit_catalog(self, expected_revision: int, events: Sequence[Mapping]) -> dict:
        """Submit the complete ordered journal with any new events appended."""
        expected_revision = _revision(expected_revision, initial=True)
        for event in events:
            _revision(event["sequence"])
            if event.get("kind") == "claim" and event.get("action") == "accept":
                _revision(event["requirement_sequence"])
        return self._query(
            "SELECT cur.catalog(%s,%s,%s,%s)",
            Json(expected_revision),
            Json(list(events), dumps=_json),
        )

    def publish(self, expected_revision: int) -> dict:
        return self._query(
            "SELECT cur.publish(%s,%s,%s)", Json(_revision(expected_revision))
        )

    def answer(self, *, plan=None, role=None, request=None, release=None) -> dict:
        """Read a current or explicit historical release by plan or professional role.

        Without a selection the answer describes opportunities across the program. With
        an explicit selection it describes the selected route. Both directions use the
        same evidence, coverage and scope logic.
        """
        if (plan is None) == (role is None):
            raise ValueError("select either a plan or a professional role")
        current_release = UUID(str(release)) if release is not None else None
        snapshot = self._query(
            "SELECT cur.answer(%s,%s,%s,%s,%s)", current_release, plan, role
        )
        if snapshot["status"] != "ready":
            return snapshot
        result = {
            key: snapshot[key] for key in ("status", "revision", "release", "algorithm")
        }
        result["editions"] = [
            evaluate_route(edition, snapshot["requirements"], request)
            for edition in snapshot["editions"]
        ]
        return result


__all__ = [
    "PDF",
    "XLSX",
    "BinarySource",
    "CurriculumAdapter",
    "CurriculumClient",
    "UnsupportedDocument",
]
