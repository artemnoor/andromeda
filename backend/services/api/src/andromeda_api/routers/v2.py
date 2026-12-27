"""Versioned DB 2.0 API. The composition root registers it only in DB 2.0 mode."""

from __future__ import annotations

from datetime import datetime
from typing import Annotated, Literal
from uuid import UUID

from andromeda_contracts.api.v1.models import ApiErrorEnvelope
from fastapi import APIRouter, Depends, Query, Request, Response, Security
from fastapi.security import HTTPAuthorizationCredentials, HTTPBearer
from pydantic import BaseModel, ConfigDict, Field, TypeAdapter, field_validator

from andromeda_api.application.compat_queries import CompatQueries
from andromeda_api.application.queries import ApiReadError
from andromeda_api.application.seat_aggregation import (
    SeatAnswer,
    SeatRequest,
    answer_seats,
)
from andromeda_api.dependencies.db2 import compat_reader, emission, portal, trace

trace_headers = {
    name: {"description": description, "schema": {"type": "string"}}
    for name, description in {
        "X-DB-Mode": "db2",
        "X-Request-Id": "Request correlation identifier",
        "X-Release-Id": "Catalog UUID or BMSTU compatibility release key",
        "X-Source-Id": "SHA-256 of the catalog manifest, card source, or BMSTU bundle",
    }.items()
}
router = APIRouter(
    prefix="/api/v2",
    tags=["DB 2.0"],
    responses={
        200: {"headers": trace_headers},
        503: {
            "model": ApiErrorEnvelope,
            "description": "Publication or database unavailable",
        },
    },
)
programs = APIRouter(
    prefix="/programs",
    dependencies=[Depends(emission, scope="request")],
    responses={
        status: {"model": ApiErrorEnvelope, "description": description}
        for status, description in {
            401: "Missing or invalid identity",
            403: "Identity does not have the requested scope",
            404: "Program unavailable in this publication",
            409: "Stale release, unavailable plan, or conflicting command",
            422: "Invalid request",
        }.items()
    },
)
bearer = HTTPBearer(auto_error=False)
Credentials = Annotated[HTTPAuthorizationCredentials | None, Security(bearer)]
Digest = Annotated[str, Field(pattern=r"^[a-f0-9]{64}$")]


class Source(BaseModel):
    id: str
    url: str
    locator: str
    sha256: Digest
    observed_at: str


class Exam(BaseModel):
    basis: str
    funding: str | None
    subject: str
    slot: int | None
    minimum_state: Literal["known", "unknown", "not_applicable"]
    minimum: int | None
    applicability: Literal["documented", "limited", "conflicting"]


class Admission(BaseModel):
    year: int
    statement: str
    source: Source
    exams: list[Exam]


class Editorial(BaseModel):
    note: str
    locator: str
    decision_id: str


class AdmissionRoute(BaseModel):
    scope: Literal["direction", "program"]
    program: str
    name: str
    code: str
    study_form: Literal["очная", "очно-заочная", "заочная", "дистанционная", "other"]
    duration_months: int | None
    delivery_mode: (
        Literal["campus", "online", "distance_technologies", "hybrid", "other"] | None
    )


class Summary(BaseModel):
    id: str
    program: str
    organization: str
    university: str
    code: str
    name: str
    campus: str | None
    level: str
    direction: str
    cohort: int | None
    source: Source
    admission: list[Admission]
    route: AdmissionRoute | None = None
    coverage: Literal["catalog", "outline", "parsed", "excerpt"]
    release_id: UUID
    editorial: Editorial | None
    review_decision_id: UUID
    program_version_id: UUID
    implementation_version_id: UUID | None
    curriculum_release: UUID | None
    direction_version_id: UUID


class Organization(BaseModel):
    organization: str
    university: str


class Facets(BaseModel):
    organizations: list[Organization]
    years: list[int]


class PortalCatalog(BaseModel):
    release_id: UUID
    manifest_sha256: Digest
    items: list[Summary]
    facets: Facets
    next_after: str | None


class ChoiceGroup(BaseModel):
    key: str
    name: str | None = Field(default=None, exclude_if=lambda value: value is None)
    source_locator: str | None = Field(default=None, exclude_if=lambda value: value is None)
    options: list[str]
    minimum: int | None
    maximum: int | None


class Quantity(BaseModel):
    measure: str
    unit: str
    state: str
    value: float | None


class Term(BaseModel):
    semester: int
    control_state: str
    controls: list[str]
    quantities: list[Quantity]


class Element(BaseModel):
    locator: str
    title: str
    kind: str
    scope: str
    group_key: str | None
    parent_locator: str | None
    selectable: bool
    terms: list[Term]


class ReviewedEvidence(BaseModel):
    organization_id: UUID
    sequence: int
    subject_key: str
    review: str
    document_edition: str
    source_key: str
    sha256: Digest
    origin: str


class Requirement(ReviewedEvidence):
    document_id: UUID
    role_key: str
    function_code: str
    statement: str
    locator: str


class Ground(ReviewedEvidence):
    requirement_sequence: int
    edition_id: UUID
    evidence_document_id: UUID
    plan_locator: str
    evidence_locator: str
    extent: str
    outcome: str
    corroboration_document_id: UUID | None
    corroboration_locator: str | None
    corroboration_sha256: Digest | None
    corroboration_origin: str | None
    applicability: str
    state: str


class Career(BaseModel):
    requirement: Requirement
    grounds: list[Ground]
    state: str


class Plan(BaseModel):
    id: str
    choice_groups: list[ChoiceGroup]
    elements: list[Element]
    career: list[Career]


class Card(Summary):
    plan: Plan | None


class HistoricalChoices(BaseModel):
    model_config = ConfigDict(extra="forbid")
    choices: dict[str, list[str]] = Field(max_length=100)


class Choices(HistoricalChoices):
    release_id: UUID


class Evaluation(BaseModel):
    release_id: UUID
    id: str
    source: Source
    status: str
    global_compatibility: str
    career: list[Career]
    compatibility: list[dict]


class Correction(BaseModel):
    model_config = ConfigDict(extra="forbid", str_strip_whitespace=True)
    note: str = Field(min_length=1, max_length=500)
    locator: str = Field(min_length=1, max_length=240)
    source_sha256: Digest


class Command(BaseModel):
    model_config = ConfigDict(extra="forbid")
    expected_release_id: UUID
    command_id: UUID


class PublishCommand(Command):
    correction: Correction


class RevokeCommand(Command):
    reason: str = Field(
        strict=True,
        min_length=1,
        max_length=500,
        description="Trimmed reason for withdrawal. The legacy placeholder Portal revoke is reserved.",
    )

    @field_validator("reason", mode="before")
    @classmethod
    def normalize_reason(cls, value: object) -> object:
        if not isinstance(value, str):
            return value
        value = value.strip()
        if value.casefold() == "portal revoke" or "\x00" in value:
            raise ValueError("Invalid withdrawal reason.")
        return value


class Withdrawal(BaseModel):
    model_config = ConfigDict(extra="forbid")
    id: str
    release_id: UUID
    previous_release_id: UUID
    decision_id: UUID
    recorded_at: datetime
    reason: str | None
    reason_status: Literal["recorded", "legacy_unknown"]
    source_sha256: Digest


class Mutation(BaseModel):
    release_id: UUID
    id: str
    action: Literal["publish", "revoke"]
    replayed: bool


class ProfileSnapshot(BaseModel):
    schema_version: Literal[2]
    method: str
    release: dict[str, str]
    taxonomy: dict[str, str]
    source_curriculum_sha256: Digest
    program_count: int
    selected_plan_count: int
    unavailable_program_count: int
    total_curriculum_rows: int
    classified_rows: int
    assigned_rows: int
    review_rows: int
    unmapped_rows: int
    profiles: list[dict]


def authorized(request: Request, credentials: Credentials):
    if not credentials or len(request.headers.getlist("authorization")) != 1:
        raise ApiReadError(
            401, "credentials_required", "A single bearer credential is required."
        )
    return portal(request, credentials.credentials)


Admin = Annotated[object, Depends(authorized)]


_catalog_model = TypeAdapter(PortalCatalog)
_card_model = TypeAdapter(Card)


def _validated_json(adapter: TypeAdapter, data: dict) -> Response:
    # Validate in the synchronous handler's worker and serialize to bytes once.
    # The request-scoped release guard stays alive until ASGI finishes the send.
    value = adapter.validate_python(data)
    return Response(
        adapter.dump_json(value, by_alias=True), media_type="application/json"
    )


@programs.get("", response_model=PortalCatalog)
def catalog(
    request: Request,
    q: str | None = Query(None, max_length=256),
    organization: str | None = Query(None, max_length=120),
    year: int | None = Query(None, ge=1900, le=2300),
    limit: int | None = Query(None, ge=1, le=500),
    after: str | None = Query(None, pattern=r"^[a-zA-Z0-9_-]{1,160}$"),
    expected_release_id: UUID | None = None,
) -> Response:
    """Search the current catalog. Facets are independent of the search results."""
    body = trace(
        request,
        portal(request).catalog(
            q=q,
            organization=organization,
            year=year,
            limit=limit,
            after=after,
            expected_release_id=expected_release_id,
        ),
    )
    return _validated_json(_catalog_model, body)


@programs.get("/{id}", response_model=Card)
def program(request: Request, id: str) -> Response:
    return _validated_json(_card_model, trace(request, portal(request).program(id)))


@programs.post("/{id}/evaluate")
def evaluate(request: Request, id: str, data: Choices) -> Evaluation:
    return trace(
        request, portal(request).evaluate(id, data.choices, str(data.release_id))
    )


@programs.get("/{id}/history/{release_id}")
def history(request: Request, id: str, release_id: UUID, admin: Admin) -> Card:
    """Read an immutable historical release with scoped authorization."""
    return trace(request, admin.history(id, str(release_id)))


@programs.get("/{id}/history/{release_id}/withdrawal")
def withdrawal(request: Request, id: str, release_id: UUID, admin: Admin) -> Withdrawal:
    """Read the withdrawal decision with scoped history authorization."""
    return trace(request, admin.withdrawal(id, str(release_id)))


@programs.post("/{id}/history/{release_id}/evaluate")
def evaluate_history(
    request: Request,
    id: str,
    release_id: UUID,
    data: HistoricalChoices,
    admin: Admin,
) -> Evaluation:
    return trace(request, admin.evaluate_history(id, data.choices, str(release_id)))


@programs.post("/{id}/publish")
def publish(request: Request, id: str, data: PublishCommand, admin: Admin) -> Mutation:
    """Publish a sourced note against an expected release. Reuse command_id for retries."""
    return trace(request, admin.publish(id, **data.model_dump(mode="json")))


@programs.post("/{id}/revoke")
def revoke(request: Request, id: str, data: RevokeCommand, admin: Admin) -> Mutation:
    return trace(request, admin.revoke(id, **data.model_dump(mode="json")))


router.include_router(programs)


@router.get("/prof-test/profiles")
def profiles(reader: Annotated[object, Depends(compat_reader)]) -> ProfileSnapshot:
    """Read provisional title-based profiles for the active v1 BMSTU release."""
    # PostgreSQL JSON omits trailing fractional zeros. Match the v1 release DTO.
    release = CompatQueries(reader).release().model_dump(mode="json")
    return {**reader.get("profiles", "current"), "release": release}


@router.post(
    "/admissions/seats",
    response_model_exclude_unset=True,
    responses={
        status: {"model": ApiErrorEnvelope, "description": description}
        for status, description in {
            404: "Campaign or target unavailable",
            409: "Stale BMSTU publication",
            422: "Invalid request or ambiguous seat context",
        }.items()
    },
)
def seats(
    data: SeatRequest, reader: Annotated[object, Depends(compat_reader)]
) -> SeatAnswer:
    """Evaluate one seat question. Raw pools are source assertions only.

    Request one funding and quota category per capacity question. The BMSTU
    publication has no independent completeness proof for an exact aggregate.
    """
    return answer_seats(reader, data)
