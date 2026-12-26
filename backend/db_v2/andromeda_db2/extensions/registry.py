"""Scoped dictionaries and additional approval of installed extension schemas."""

from __future__ import annotations

from dataclasses import dataclass, field
from typing import Literal
from uuid import UUID

from psycopg import Connection
from psycopg.types.json import Jsonb

from .._query import query_rows


@dataclass(frozen=True)
class Registry:
    connection: Connection = field(repr=False)
    token: str = field(repr=False)
    organization: UUID

    def _call(self, sql, *params):
        return query_rows(
            self.connection, sql, (self.token, self.organization, *params)
        ).fetchone()[0]

    def publish(
        self,
        key: str,
        family: str,
        name: str,
        description: str,
        expected: int,
        values: list[dict] | None,
        reason: str,
        command_id: UUID,
    ) -> dict:
        """Publish a complete edition. None creates an explicit archival event."""
        return self._call(
            "SELECT ext.publish_vocabulary(%s,%s,%s,%s,%s,%s,%s,%s,%s,%s)",
            key,
            family,
            name,
            description,
            expected,
            None if values is None else Jsonb(values),
            reason,
            command_id,
        )

    def read(
        self, key: str, *, version: int | None = None, global_scope: bool = False
    ) -> dict | None:
        """Scopes never fall back to another organization's or the global codes."""
        return self._call(
            "SELECT prv.read_vocabulary(%s,%s,%s,%s,%s)", key, version, global_scope
        )

    def review(
        self,
        kind: str,
        version: int,
        expected_event: int,
        shape: Literal["entity_type", "relation_type"],
        meaning: str,
        verdict: Literal["approved", "rejected", "archived"],
        vocabularies: dict[str, UUID],
        reason: str,
        command_id: UUID,
    ) -> dict:
        """Enroll a schema. New writes then require a current approval for each owner."""
        return self._call(
            "SELECT ext.review_definition(%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s)",
            kind,
            version,
            expected_event,
            shape,
            meaning,
            verdict,
            Jsonb({k: str(v) for k, v in vocabularies.items()}),
            reason,
            command_id,
        )

    def history(self, kind: str, *, through_event: int | None = None) -> list[dict]:
        return self._call(
            "SELECT prv.definition_history(%s,%s,%s,%s)", kind, through_event
        )
