"""Role-separated commands. Connections may also be bound ingestion writers."""

from __future__ import annotations

from collections.abc import Mapping, Sequence
from datetime import UTC, date, datetime
from decimal import Decimal
from uuid import UUID

from psycopg.types.json import Jsonb

from andromeda_db2._query import query_rows

from .codec import decimal_text, parse_json, render_json
from .period import BusinessPeriod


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
    if type(value) is int and not -(2**63) <= value < 2**63:
        return decimal_text(Decimal(value))
    if isinstance(value, Decimal):
        return decimal_text(value)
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
    raw = query_rows(
        conn,
        "SELECT ext.describe(%s,%s::uuid,%s,%s::int)::text",
        (token, organization_id, kind, schema_version),
    ).fetchone()[0]
    return parse_json(raw)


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
    period: BusinessPeriod | None = None,
    expected_spec: dict | None = None,
) -> dict:
    """Create or revise one typed object as editor.

    Omit entity_id on creation. Supply it to add an adjacent period. For a
    correction also supply supersedes_version_id. A split reservation must
    include all three identifiers. Missing date bounds are unknown unless
    the corresponding open flag explicitly declares an unbounded interval.
    """
    if period is None:
        period = BusinessPeriod(valid_from, valid_to, valid_from_open, valid_to_open)
    elif (
        not isinstance(period, BusinessPeriod)
        or valid_from is not None
        or valid_to is not None
        or valid_from_open is not False
        or valid_to_open is not False
    ):
        raise ValueError("use one BusinessPeriod or individual date arguments")
    return query_rows(
        conn,
        "SELECT ext.put_revision(%s,%s::uuid,%s,%s,%s::uuid,%s::uuid,%s,%s::int,"
        "%s::uuid,%s::uuid,%s::date,%s::date,%s,%s,%s::uuid[],%s::uuid,%s::uuid,%s::jsonb)",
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
            *period.parameters(),
            [str(x) for x in partners],
            source_id,
            change_id,
            Jsonb(expected_spec, dumps=render_json)
            if expected_spec is not None
            else None,
        ),
    ).fetchone()[0]


def record_fields(
    conn, token: str, organization_id, version_id, observation_id, fields: Mapping
) -> dict:
    """Submit the observed fields as importer. Returns predicate -> claim UUID."""
    return query_rows(
        conn,
        "SELECT ext.record_fields(%s,%s::uuid,%s::uuid,%s::uuid,%s)",
        (token, organization_id, version_id, observation_id, Jsonb(wire(fields))),
    ).fetchone()[0]


def accept_fields(
    conn, token: str, organization_id, version_id, decision_id, claims: Mapping
) -> dict:
    """Bind the matching claims to this version as editor. Returns predicate -> receipt UUID."""
    return query_rows(
        conn,
        "SELECT ext.accept_fields(%s,%s::uuid,%s::uuid,%s::uuid,%s)",
        (token, organization_id, version_id, decision_id, Jsonb(wire(claims))),
    ).fetchone()[0]


def value_at(
    conn, token: str, kind: str, entity_id, *, valid_on: date, known_at: datetime
) -> dict:
    """Read the authorized canonical value without converting numeric fields to float."""

    if known_at.utcoffset() is None or isinstance(valid_on, datetime):
        raise ValueError("Use a date and a timezone-aware knowledge instant")
    data = query_rows(
        conn,
        "SELECT prv.canonical_version_at_checked(%s,%s,%s::uuid,%s::date,%s::timestamptz)::text",
        (token, kind, entity_id, valid_on, known_at),
    ).fetchone()[0]
    return parse_json(data)
