"""Transactional application-level operations for publication and governance.

Connections are expected to be psycopg3 connections with autocommit=True (the
test harness and deployment wrapper use this convention). Every operation is
executed through the SECURITY DEFINER database API and remains subject to DB
permission checks.
"""

from __future__ import annotations

import secrets
from collections.abc import Iterable
from datetime import date

from psycopg.types.json import Jsonb

from andromeda_db2._query import query_rows
from andromeda_db2.json_codec import loads_exact


def create_decision(
    reviewer_conn,
    reviewer_token: str,
    org_id: str,
    decision_kind: str,
    rationale: str,
    target_refs: Iterable[str],
    *,
    evidence_refs: Iterable[str] = (),
    idempotency_key: str | None = None,
) -> str:
    return str(
        query_rows(
            reviewer_conn,
            """SELECT gov.create_decision(%s,%s::uuid,%s,%s::text[],%s,%s::text[],NULL,NULL,%s)""",
            (
                reviewer_token,
                org_id,
                decision_kind,
                list(target_refs),
                rationale,
                list(evidence_refs),
                idempotency_key,
            ),
        ).fetchone()[0]
    )


def create_release(
    editor_conn,
    editor_token: str,
    org_id: str,
    channel: str,
    release_key: str,
    *,
    source_bundle_digest: str | None = None,
    supersedes_release_id: str | None = None,
    idempotency_key: str | None = None,
) -> str:
    return str(
        query_rows(
            editor_conn,
            """SELECT pub.create_release(p_token=>%s, p_organization_id=>%s::uuid,
                p_channel=>%s, p_release_key=>%s, p_source_bundle_digest=>%s,
                p_supersedes_release_id=>%s::uuid, p_idempotency_key=>%s)""",
            (
                editor_token,
                org_id,
                channel,
                release_key,
                source_bundle_digest,
                supersedes_release_id,
                idempotency_key,
            ),
        ).fetchone()[0]
    )


def exact_coverage(
    scope_org_ids: Iterable[str],
    component_refs: Iterable[tuple[str, str]],
    *,
    valid_on: date | None = None,
) -> dict:
    """Declare the intended version set independently of entries actually uploaded.

    PostgreSQL checks membership, authorization and closure. Input order is
    irrelevant, duplicates are errors, and a declaration alone adds no rows.
    """
    return {
        "selection": "exact-v1",
        **({"valid_on": valid_on.isoformat()} if valid_on is not None else {}),
        "scope_org_ids": [str(org) for org in scope_org_ids],
        "entries": [{"kind": kind, "ref": str(ref)} for kind, ref in component_refs],
    }


def declare_coverage(
    editor_conn,
    editor_token: str,
    release_id: str,
    *,
    valid_on: date | None = None,
    bounded: dict | None = None,
) -> dict:
    """Declare a business day or an exact set. The knowledge cutoff is server-owned."""
    criteria = dict(bounded) if bounded is not None else {}
    if (
        valid_on is not None
        and criteria.setdefault("valid_on", valid_on.isoformat())
        != valid_on.isoformat()
    ):
        raise ValueError("conflicting business dates")
    return query_rows(
        editor_conn,
        "SELECT pub.set_release_coverage(%s,%s::uuid,%s,%s::jsonb)",
        (
            editor_token,
            release_id,
            "full" if bounded is None else "bounded",
            Jsonb(criteria),
        ),
    ).fetchone()[0]


def plan_full_release(
    editor_conn, editor_token: str, release_id: str
) -> list[tuple[str, str, str]]:
    """Authorized preview only. Validation recomputes the selection in its own snapshot."""
    return [
        (kind, str(ref), state)
        for kind, ref, state in query_rows(
            editor_conn,
            "SELECT * FROM pub.plan_full_release(%s,%s::uuid)",
            (editor_token, release_id),
        )
    ]


def add_manifest_entries(
    editor_conn,
    editor_token: str,
    release_id: str,
    component_refs: Iterable[tuple[str, str]],
) -> dict[str, int]:
    """One transaction or nested savepoint. Keep the per-entry SQL guards."""
    counts: dict[str, int] = {}
    params = []
    for kind, ref in component_refs:
        params.append((editor_token, release_id, kind, ref))
        counts[kind] = counts.get(kind, 0) + 1
    if params:
        with editor_conn.transaction(), editor_conn.cursor() as cursor:
            cursor.executemany(
                "SELECT pub.add_release_entry(%s,%s::uuid,%s,%s::uuid)", params
            )
    return counts


def validate_release(
    reviewer_conn,
    reviewer_token: str,
    release_id: str,
    decision_id: str,
    *,
    policy_key: str = "academic-core-05.1",
    policy_version: str = "1",
    idempotency_key: str | None = None,
) -> dict:
    return query_rows(
        reviewer_conn,
        "SELECT pub.validate_release(%s,%s::uuid,%s,%s,%s::uuid,%s)",
        (
            reviewer_token,
            release_id,
            policy_key,
            policy_version,
            decision_id,
            idempotency_key,
        ),
    ).fetchone()[0]


def activate_release(
    editor_conn,
    editor_token: str,
    release_id: str,
    reason: str,
    idempotency_key: str | None = None,
) -> dict:
    return query_rows(
        editor_conn,
        "SELECT pub.activate_release(%s,%s::uuid,%s,%s)",
        (editor_token, release_id, reason, idempotency_key),
    ).fetchone()[0]


def retract_release(
    editor_conn,
    editor_token: str,
    release_id: str,
    reason: str,
    decision_id: str,
    idempotency_key: str | None = None,
) -> dict:
    return query_rows(
        editor_conn,
        "SELECT pub.retract_release(%s,%s::uuid,%s,%s::uuid,%s)",
        (editor_token, release_id, reason, decision_id, idempotency_key),
    ).fetchone()[0]


def _read_manifest(conn, query: str, params: tuple, exact: bool) -> dict:
    # Keep the existing connection's JSON codec for compatibility. Requesting
    # exact values only changes this call, never the caller's connection.
    if exact:
        data = query_rows(conn, query + "::text", params).fetchone()[0]
        return loads_exact(data) if data is not None else None
    return query_rows(conn, query, params).fetchone()[0]


def read_release(
    reader_conn, reader_token: str, release_id: str, *, exact: bool = False
) -> dict:
    """Pass exact=True to receive JSON fractions as Decimal without rounding."""
    return _read_manifest(
        reader_conn,
        "SELECT pub.read_release(%s,%s::uuid)",
        (reader_token, release_id),
        exact,
    )


def read_active_release(
    reader_conn, reader_token: str, org_id: str, channel: str, *, exact: bool = False
) -> dict:
    return _read_manifest(
        reader_conn,
        "SELECT pub.read_active_release(%s,%s::uuid,%s)",
        (reader_token, org_id, channel),
        exact,
    )


def read_release_at(
    reader_conn,
    reader_token: str,
    org_id: str,
    channel: str,
    at,
    *,
    exact: bool = False,
) -> dict:
    return _read_manifest(
        reader_conn,
        "SELECT pub.read_release_at(%s,%s::uuid,%s,%s)",
        (reader_token, org_id, channel, at),
        exact,
    )


def verify_release(reader_conn, reader_token: str, release_id: str) -> dict:
    return query_rows(
        reader_conn,
        "SELECT pub.verify_release(%s,%s::uuid)",
        (reader_token, release_id),
    ).fetchone()[0]


def read_joint_implementation(
    reader_conn, reader_token: str, implementation_id: str
) -> dict:
    return query_rows(
        reader_conn,
        "SELECT prg.read_joint_implementation(%s,%s::uuid)",
        (reader_token, implementation_id),
    ).fetchone()[0]


def publish_release(
    editor_conn,
    editor_token: str,
    reviewer_conn,
    reviewer_token: str,
    org_id: str,
    channel: str,
    release_key: str,
    component_refs: list[tuple[str, str]] | None = None,
    *,
    source_bundle_digest: str | None = None,
    supersedes_release_id: str | None = None,
    valid_on: date | None = None,
    bounded: dict | None = None,
    activate: bool = True,
    reason: str = "controlled Stage 05.1 release",
    policy_key: str = "academic-core-05.1",
    policy_version: str = "1",
) -> dict:
    """Create, populate, validate and optionally activate through application roles.

    Omit component_refs for the authorized full plan at valid_on. Supplying
    an explicit empty list still tests the empty manifest. Bounded releases
    always require an explicit list. SQL rechecks coverage at validation.
    """
    if component_refs is None and bounded is not None:
        raise ValueError("Bounded publication requires explicit component_refs")
    idem = f"publish:{release_key}:{secrets.token_hex(4)}"
    release_id = create_release(
        editor_conn,
        editor_token,
        org_id,
        channel,
        release_key,
        source_bundle_digest=source_bundle_digest,
        supersedes_release_id=supersedes_release_id,
        idempotency_key=f"create:{idem}",
    )
    if valid_on is not None or bounded is not None:
        declare_coverage(
            editor_conn, editor_token, release_id, valid_on=valid_on, bounded=bounded
        )
    if component_refs is None:
        component_refs = [
            (kind, ref)
            for kind, ref, _state in plan_full_release(
                editor_conn, editor_token, release_id
            )
        ]
    entry_counts = add_manifest_entries(
        editor_conn, editor_token, release_id, component_refs
    )
    decision_id = create_decision(
        reviewer_conn,
        reviewer_token,
        org_id,
        "publish",
        f"Validate release {release_key} under trusted policy {policy_key} v{policy_version}",
        [release_id],
        idempotency_key=f"decision:{idem}",
    )
    validation = validate_release(
        reviewer_conn,
        reviewer_token,
        release_id,
        decision_id,
        policy_key=policy_key,
        policy_version=policy_version,
        idempotency_key=f"validate:{idem}",
    )
    result = {
        "release_id": release_id,
        "release_key": release_key,
        "entry_counts": entry_counts,
        "validation": validation,
    }
    if validation.get("status") != "passed":
        return result
    if activate:
        activation = activate_release(
            editor_conn,
            editor_token,
            release_id,
            reason,
            idempotency_key=f"activate:{idem}",
        )
        result["activation"] = activation
    return result


def verify_in_writer_zone(
    reader_conn, reader_token: str, release_id: str, zone: str
) -> dict:
    """Check a supplied writer-zone hypothesis without mutating session or evidence.

    A digest match does not establish a unique zone or historical MVCC visibility.
    Existing authorization and full verification still apply.
    """
    with reader_conn.transaction():
        previous = query_rows(reader_conn, "SHOW TimeZone").fetchone()[0]
        if (
            not zone
            or not query_rows(
                reader_conn,
                "SELECT EXISTS(SELECT FROM pg_timezone_names WHERE name=%s)",
                (zone,),
            ).fetchone()[0]
        ):
            raise ValueError("unknown writer time zone")
        reader_conn.execute("SELECT set_config('TimeZone', %s, true)", (zone,))
        result = verify_release(reader_conn, reader_token, release_id)
        reader_conn.execute("SELECT set_config('TimeZone', %s, true)", (previous,))
        return {"tested_zone": zone, "verification": result}
