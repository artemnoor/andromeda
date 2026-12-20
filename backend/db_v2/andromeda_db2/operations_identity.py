"""Named, typed split operations over psycopg3. PostgreSQL owns all authorization."""

from __future__ import annotations

from collections.abc import Mapping, Sequence
from dataclasses import dataclass
from datetime import datetime
from uuid import UUID

from psycopg import sql

from andromeda_db2._query import query_rows


@dataclass(frozen=True)
class SplitWriter:
    schema: str
    name: str
    required: tuple[str, ...]
    optional: tuple[str, ...]


def split_writers(conn) -> dict[str, SplitWriter]:
    """Discover installed editor endpoints and their domain arguments without maintaining a shadow registry."""
    rows = query_rows(
        conn,
        """
        SELECT n.nspname, p.proname, p.proargnames, p.pronargs - p.pronargdefaults
        FROM pg_catalog.pg_proc p JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
        WHERE n.nspname IN ('core','cls','prg')
          AND starts_with(p.proname::text, 'materialize_split_')
          AND p.prosecdef AND p.prorettype = 'jsonb'::regtype
          AND has_function_privilege('andromeda_db2_editor',p.oid,'execute')
        ORDER BY p.proname
        """,
    ).fetchall()
    result = {}
    for schema, name, args, required in rows:
        key = name.removeprefix("materialize_split_")
        base = ["p_token", "p_source_id", "p_change_id", "p_target_id"]
        if key != "organization":
            base.insert(1, "p_organization_id")
        if key in result or args[: len(base)] != base:
            raise ValueError(f"Ambiguous split endpoint {key}")
        fields = tuple(a.removeprefix("p_") for a in args)
        # Provenance arguments have SQL defaults for positional compatibility
        # but are mandatory on every version.
        required_fields = tuple(
            f
            for i, f in enumerate(fields)
            if i >= len(base)
            and (i < required or f in {"observation_id", "decision_id"})
        )
        result[key] = SplitWriter(
            schema,
            name,
            required_fields,
            tuple(f for f in fields[len(base) :] if f not in required_fields),
        )
    return result


def reserve_split(
    conn,
    token: str,
    organization_id: str | UUID,
    kind: str,
    source_id: str | UUID,
    targets: Sequence[str | UUID],
    *,
    decision_id: str | UUID,
    effective_at: datetime,
    key: str,
) -> dict:
    """Supply stable targets across retries. The caller may reserve first and supply data later."""
    if not key or not key.strip():
        raise ValueError("A stable split key is required")
    if effective_at.utcoffset() is None:
        raise ValueError("effective_at must include a time zone")
    return query_rows(
        conn,
        "SELECT idn.split_identity(%s,%s,%s,%s,%s::uuid[],%s,%s,%s)",
        (
            token,
            organization_id,
            kind,
            source_id,
            [str(UUID(str(i))) for i in targets],
            decision_id,
            effective_at,
            key,
        ),
    ).fetchone()[0]


def materialize_split(
    conn,
    token: str,
    organization_id: str | UUID,
    writer: str,
    reservation: Mapping,
    target_id: str | UUID,
    **fields,
) -> dict:
    """Use a reserve_split receipt. Choose joint_program for an explicit new partnership."""
    # Compare UUID values and derive the same command key for equivalent spellings.
    target_id = UUID(str(target_id))
    if target_id not in {UUID(str(i)) for i in reservation["target_ids"]}:
        raise ValueError("Target outside reservation")
    if writer.startswith("ext_"):
        from andromeda_db2.extensions import put_revision

        reserved = {
            "key",
            "entity_id",
            "source_id",
            "change_id",
            "supersedes_version_id",
        }
        if reserved.intersection(fields):
            raise ValueError(
                "Pass only initial revision fields, evidence, period and partners"
            )
        change_id = UUID(str(reservation["change_id"]))
        result = put_revision(
            conn,
            token,
            organization_id,
            writer,
            entity_id=target_id,
            source_id=reservation["source_id"],
            change_id=change_id,
            key=f"split:{change_id}:{target_id}",
            **fields,
        )
        return result | {"change_id": str(change_id)}
    spec = split_writers(conn).get(writer)
    if not spec:
        raise ValueError(f"Unknown split writer {writer}")
    missing = set(spec.required) - fields.keys()
    extra = fields.keys() - set(spec.required + spec.optional)
    if missing or extra:
        raise ValueError(
            f"Missing fields {sorted(missing)}, unexpected fields {sorted(extra)}"
        )
    args = [token]
    if writer != "organization":
        args.append(organization_id)
    elif UUID(str(organization_id)) != UUID(str(reservation["source_id"])):
        raise ValueError("Organization must match the source")
    args.extend([reservation["source_id"], reservation["change_id"], target_id])
    params = [sql.Placeholder() for _ in args]
    for field, value in fields.items():
        template = (
            "{} => %s::uuid[]" if field == "partner_organization_ids" else "{} => %s"
        )
        params.append(sql.SQL(template).format(sql.Identifier("p_" + field)))
        args.append(value)
    query = sql.SQL("SELECT {}({})").format(
        sql.Identifier(spec.schema, spec.name), sql.SQL(", ").join(params)
    )
    return query_rows(conn, query, args).fetchone()[0]
