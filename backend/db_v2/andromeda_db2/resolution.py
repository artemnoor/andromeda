"""Transactional review of competing evidence for a canonical academic fact."""

from __future__ import annotations

from dataclasses import dataclass, field
from datetime import date
from typing import Literal
from uuid import UUID

from psycopg import Connection
from psycopg.types.json import Jsonb

from ._query import query_rows


@dataclass(frozen=True)
class Review:
    """Use one authenticated role per connection and the caller's transaction.

    A retry carries exactly the same command UUID and payload. The expected
    event is the number from the preceding response, starting at zero.
    """

    connection: Connection = field(repr=False)
    token: str = field(repr=False)
    organization: UUID

    def _one(self, sql: str, *args) -> dict:
        return query_rows(
            self.connection, sql, (self.token, self.organization, *args)
        ).fetchone()[0]

    def approve_policy(
        self,
        kind: str,
        predicate: str,
        expected_version: int,
        valid_from: date,
        valid_to: date,
        priorities: dict[UUID, int],
        reason: str,
        command_id: UUID,
    ) -> dict:
        """Register a reviewer-approved order of explicit sources in [from,to)."""
        if type(expected_version) is not int or any(
            type(rank) is not int for rank in priorities.values()
        ):
            raise ValueError("Versions and ranks must be integers")
        pairs = {str(UUID(str(key))): rank for key, rank in priorities.items()}
        if len(pairs) != len(priorities):
            raise ValueError("Duplicate source")
        return self._one(
            "SELECT prv.approve_source_policy(%s,%s,%s,%s,%s,%s,%s,%s,%s,%s)",
            kind,
            predicate,
            expected_version,
            valid_from,
            valid_to,
            Jsonb(pairs),
            reason,
            command_id,
        )

    def propose(
        self,
        task: UUID,
        kind: str,
        subject: UUID,
        predicate: str,
        valid_on: date,
        base_version: UUID,
        expected_event: int,
        note: str,
        command_id: UUID,
        *,
        priority: Literal["P1", "P2", "P3", "P4"] | None = None,
        proposal_type: Literal["correct", "update"] = "correct",
    ) -> dict:
        """Collect every relevant claim. The editor cannot choose a subset."""
        return self._one(
            "SELECT gov.propose_resolution(%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s)",
            task,
            kind,
            subject,
            predicate,
            valid_on,
            base_version,
            expected_event,
            note,
            command_id,
            priority,
            proposal_type,
        )

    def review(
        self,
        task: UUID,
        expected_event: int,
        approve: bool,
        reason: str,
        command_id: UUID,
        *,
        review_kind: Literal["factual", "editorial"] = "factual",
    ) -> dict:
        if type(approve) is not bool:
            raise ValueError("Explicit review required")
        return self._one(
            "SELECT gov.review_resolution(%s,%s,%s,%s,%s,%s,%s,%s)",
            task,
            expected_event,
            approve,
            reason,
            command_id,
            review_kind,
        )

    def apply(self, task: UUID, expected_event: int, command_id: UUID) -> dict:
        """Issue the standard fact receipt for the reviewed day only."""
        return self._one(
            "SELECT gov.apply_resolution(%s,%s,%s,%s,%s)",
            task,
            expected_event,
            command_id,
        )

    def history(
        self,
        task: UUID,
        *,
        operation: Literal["edit", "decide"],
        through_event: int | None = None,
    ) -> dict:
        return self._one(
            "SELECT gov.resolution_history(%s,%s,%s,%s,%s)",
            task,
            operation,
            through_event,
        )
