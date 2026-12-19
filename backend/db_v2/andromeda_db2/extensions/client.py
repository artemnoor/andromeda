"""Role-separated commands. Connections may also be bound ingestion writers."""

from __future__ import annotations

from collections.abc import Mapping, Sequence
from datetime import UTC, date, datetime
from decimal import Decimal
from uuid import UUID

from psycopg.types.json import Jsonb


def wire(value):
    """Preserve numbers exactly. Never interpret a naive timestamp in the host zone."""
    if isinstance(value, datetime):
        if value.utcoffset() is None:
            raise ValueError("An instant requires an explicit UTC offset")
        return value.astimezone(UTC).isoformat()
    if isinstance(value, date):
        return value.isoformat()
    if isinstance(value, UUID):
        return str(value)
    if isinstance(value, Decimal):
        if not value.is_finite():
            raise ValueError("A decimal must be finite")
        return format(value, "f")
    if isinstance(value, float):
        raise TypeError("Use Decimal or a decimal string for exact input")
    if isinstance(value, Mapping):
        if not all(isinstance(k, str) for k in value):
            raise ValueError("Field names must be strings")
        return {k: wire(v) for k, v in value.items()}
    if isinstance(value, (tuple, list)):
        return [wire(v) for v in value]
    return value


def describe(
    conn, token: str, organization_id, kind: str, schema_version: int | None = None
) -> dict:
    """Read an installed contract as editor. Omit the version to discover the latest."""
    return conn.execute(
        "SELECT ext.describe(%s,%s::uuid,%s,%s::int)",
        (token, organization_id, kind, schema_version),
    ).fetchone()[0]


def put_revision(
    conn,
    token: str,
    organization_id,
    kind: str,
    fields: Mapping,
    *,
    observation_id,
    decision_id,
    key: str,
    schema_version: int,
    entity_id=None,
    source_id=None,
    change_id=None,
    supersedes_version_id=None,
    valid_from: date | None = None,
    valid_to: date | None = None,
    valid_from_open: bool = False,
    valid_to_open: bool = False,
    partners: Sequence = (),
) -> dict:
    """Create or revise one typed object as editor.

    Omit entity_id on creation. Supply it to add an adjacent period. For a
    correction also supply supersedes_version_id. A split reservation must
    include all three identifiers. Missing date bounds are unknown unless
    the corresponding open flag explicitly declares an unbounded interval.
    """
    if any(isinstance(v, datetime) for v in (valid_from, valid_to)):
        raise ValueError("Business bounds must be dates without a time component")
    return conn.execute(
        "SELECT ext.put_revision(%s,%s::uuid,%s,%s,%s::uuid,%s::uuid,%s,%s::int,"
        "%s::uuid,%s::uuid,%s::date,%s::date,%s,%s,%s::uuid[],%s::uuid,%s::uuid)",
        (
            token,
            organization_id,
            kind,
            Jsonb(wire(fields)),
            observation_id,
            decision_id,
            key,
            schema_version,
            entity_id,
            supersedes_version_id,
            valid_from,
            valid_to,
            valid_from_open,
            valid_to_open,
            [str(x) for x in partners],
            source_id,
            change_id,
        ),
    ).fetchone()[0]


def record_fields(
    conn, token: str, organization_id, version_id, observation_id, fields: Mapping
) -> dict:
    """Submit the observed fields as importer. Returns predicate -> claim UUID."""
    return conn.execute(
        "SELECT ext.record_fields(%s,%s::uuid,%s::uuid,%s::uuid,%s)",
        (token, organization_id, version_id, observation_id, Jsonb(wire(fields))),
    ).fetchone()[0]


def accept_fields(
    conn, token: str, organization_id, version_id, decision_id, claims: Mapping
) -> dict:
    """Bind the matching claims to this version as editor. Returns predicate -> receipt UUID."""
    return conn.execute(
        "SELECT ext.accept_fields(%s,%s::uuid,%s::uuid,%s::uuid,%s)",
        (token, organization_id, version_id, decision_id, Jsonb(wire(claims))),
    ).fetchone()[0]


def value_at(
    conn, token: str, kind: str, entity_id, *, valid_on: date, known_at: datetime
) -> dict:
    """Read the authorized canonical value without converting numeric fields to float."""
    from .contract import parse_json

    if known_at.utcoffset() is None or isinstance(valid_on, datetime):
        raise ValueError("Use a date and a timezone-aware knowledge instant")
    data = conn.execute(
        "SELECT prv.canonical_version_at_checked(%s,%s,%s::uuid,%s::date,%s::timestamptz)::text",
        (token, kind, entity_id, valid_on, known_at),
    ).fetchone()[0]
    return parse_json(data, data=True)
