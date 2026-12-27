"""Read-only seat questions against a single published BMSTU compatibility snapshot."""

from __future__ import annotations

from datetime import date, datetime
from typing import Annotated, Literal

from pydantic import BaseModel, ConfigDict, Field, field_validator

from andromeda_api.application.queries import ApiReadError

QueryKind = Literal[
    "pool_capacity",
    "accessible_competition_capacity",
    "dedicated_allocation",
    "sum_dedicated_allocations",
    "aggregate_capacity",
]
Key = Annotated[str, Field(min_length=1, max_length=256, pattern=r"^[^\s\x00-\x1f]+$")]


class SeatContext(BaseModel):
    model_config = ConfigDict(extra="forbid")
    campaign_ref: Key
    as_of: date
    funding_type_ref: Literal["budget", "paid"] | None = None
    quota_type_ref: (
        Literal["general_competition", "special", "separate", "targeted"] | None
    ) = None

    @field_validator("as_of", mode="before")
    @classmethod
    def calendar_day(cls, value):
        if not isinstance(value, str) or date.fromisoformat(value).isoformat() != value:
            raise ValueError("Expected YYYY-MM-DD")
        return value


class SeatRequest(SeatContext):
    query_kind: QueryKind
    target_ids: list[Key] = Field(
        min_length=1,
        max_length=100,
        description="Unique v1 pool keys for pool_capacity, v1 offering keys otherwise.",
    )
    expected_release_key: Key

    @field_validator("target_ids")
    @classmethod
    def unique_targets(cls, keys):
        if len(set(keys)) != len(keys):
            raise ValueError("Duplicate seat target")
        return keys


class RawPool(BaseModel):
    pool_key: str
    pool_capacity: int | None
    funding_type: str | None
    quota_type: str | None
    evidence_refs: list[str]


class AllocationReason(BaseModel):
    id: str
    reason: str


# An independent completeness proof is absent from the v1 publication.
# Even an individually known raw quantity cannot become an exact v3 answer.
Status = Literal[
    "unknown",
    "indeterminate",
    "partial_lower_bound",
    "conflict",
    "not_applicable",
    "invalid_context",
]


class SeatAnswer(BaseModel):
    release_key: str
    corpus_checksum: str
    rule_version: Literal["seat-aggregation-v3"]
    computed_at: datetime
    query_kind: QueryKind
    query_scope: str
    query_targets: list[str]
    context: SeatContext
    status: Status
    aggregation_status: Status
    value: None
    lower_bound: int | None
    upper_bound: int | None
    completeness: str
    coverage_completeness: str
    union_completeness: str
    included_allocations: list[str]
    excluded_allocations: list[AllocationReason]
    uncertain_scope: list[AllocationReason]
    covered_targets: list[str]
    missing_targets: list[str]
    reasons: list[str]
    raw_pools: list[RawPool]


def _lookup(reader, kind, key):
    row = reader.get(kind, key)
    if row is None or row["external_key"] != key:
        raise ApiReadError(404, "record_not_found", "Seat query record not found.")
    return row


_POOL_PAGE_SIZE = 100
_MAX_POOLS = 1000


def _linked_pools(reader, filters, targets):
    # compat.read_records returns one lookahead row. Never calculate from
    # a truncated page or follow an unbounded chain on a broken projection.
    seen = set()
    after = None
    total = None
    for _ in range(0, _MAX_POOLS, _POOL_PAGE_SIZE):
        page = reader.read("pools", filters, None, after, _POOL_PAGE_SIZE)
        if total is None:
            total = page["total"]
        if (
            type(total) is not int
            or not 0 <= total <= _MAX_POOLS
            or total != page["total"]
            or len(page["items"]) != min(total - len(seen), _POOL_PAGE_SIZE + 1)
        ):
            break
        for pool in page["items"][:_POOL_PAGE_SIZE]:
            after = pool["external_key"]
            if after in seen or any(pool[k] != v for k, v in filters.items()):
                raise ApiReadError(503, "invalid_seat_projection", "Invalid pool page.")
            seen.add(after)
            if targets.intersection(pool["offering_keys"]):
                yield pool
        if len(page["items"]) <= _POOL_PAGE_SIZE:
            if len(seen) == total:
                return
            break
    raise ApiReadError(
        503, "incomplete_seat_projection", "Cannot read the complete pool scope."
    )


def _allocation(row):
    # Keep the actual assertion at pool granularity. Participation is not
    # an allocation. Observation/ingestion timestamps are not validity dates.
    return {
        "id": row["external_key"],
        "seat_semantics": "pool_capacity",
        "target_scope_type": "pool",
        "target_refs": [row["external_key"]],
        "beneficiary_refs": row["offering_keys"],
        "quantity_semantics": "official_asserted",
        "quantity": row["places"]
        if row["places"] is not None
        else {"status": "not_stated"},
        "distribution_kind": "unknown",
        "campaign_ref": row["campaign_key"],
        "funding_type_ref": row["funding_type"],
        "quota_type_ref": row["quota_type"],
        "valid_from": row["valid_from"],
        "valid_to": row["valid_to"],
        "evidence_refs": [e["evidence_key"] for e in row["evidence"]],
    }


def answer_seats(reader, data: SeatRequest) -> SeatAnswer:
    from andromeda_db2.adm.details import aggregate_seats

    release = reader.metadata
    if release["release_key"] != data.expected_release_key:
        raise ApiReadError(409, "stale_release", "The active release changed.")
    campaign = _lookup(reader, "campaigns", data.campaign_ref)
    if campaign["year"] != data.as_of.year:
        raise ApiReadError(
            422, "invalid_campaign_date", "Date outside the BMSTU campaign year."
        )

    filters = {"campaign_key": data.campaign_ref}
    if data.funding_type_ref:
        filters["funding_type"] = data.funding_type_ref
    if data.quota_type_ref:
        filters["quota_type"] = data.quota_type_ref
    direct = data.query_kind == "pool_capacity"
    kind = "pools" if direct else "offerings"
    targets = [_lookup(reader, kind, key) for key in data.target_ids]
    required = filters if direct else {"campaign_key": data.campaign_ref}
    if any(row[k] != v for row in targets for k, v in required.items()):
        raise ApiReadError(
            422, "seat_context_mismatch", "Target outside requested scope."
        )
    if (
        not direct
        and len({row["study_form"] for row in targets if row["study_form"]}) > 1
    ):
        raise ApiReadError(422, "ambiguous_seat_context", "Select one study form.")
    pools = (
        targets
        if direct
        else list(_linked_pools(reader, filters, set(data.target_ids)))
    )
    if (
        data.query_kind.endswith("_capacity")
        and len({(p["funding_type"], p["quota_type"]) for p in pools}) > 1
    ):
        raise ApiReadError(
            422, "ambiguous_seat_context", "Select one funding and quota category."
        )

    allocations = [_allocation(row) for row in pools]
    result = aggregate_seats(
        allocations,
        {
            "query_kind": data.query_kind,
            "target_ids": data.target_ids,
            "context": data.model_dump(
                mode="json", include=set(SeatContext.model_fields), exclude_none=True
            ),
        },
        [],  # No reviewed overlap relations or completeness proof in v1.
        query_scope=kind,
        proof=None,
        corpus_checksum=release["source_bundle_sha256"],
    )
    return SeatAnswer(
        **result,
        release_key=release["release_key"],
        raw_pools=[
            RawPool(
                pool_key=a["id"],
                pool_capacity=p["places"],
                funding_type=p["funding_type"],
                quota_type=p["quota_type"],
                evidence_refs=a["evidence_refs"],
            )
            for p, a in zip(pools, allocations, strict=True)
        ],
    )
