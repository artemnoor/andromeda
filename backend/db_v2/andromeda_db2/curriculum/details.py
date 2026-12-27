"""Source-bound curriculum observations, independent of the legacy route payload."""

from typing import Literal, NotRequired, TypedDict
from uuid import UUID

from psycopg.types.json import Json

from . import CurriculumClient, _json, _revision
from .routes import evaluate_route


class Block(TypedDict):
    block_key: str
    block_kind: Literal[
        "compulsory",
        "variable",
        "elective",
        "practice",
        "research",
        "final_attestation",
        "physical_education",
        "other",
    ]
    name: str
    ordinal: int
    source_locator: str
    parent_key: NotRequired[str]
    credits_range: NotRequired[str]


class Component(TypedDict):
    locator: str
    ordinal: int
    component_kind: Literal[
        "discipline", "practice", "research", "final_attestation", "coursework", "other"
    ]
    identity_status: Literal["unique", "ambiguous", "unverified"]
    # Supply this entire group only after resolving an identity.
    discipline_id: NotRequired[str]
    canonical_name: NotRequired[str]
    discipline_kind: NotRequired[
        Literal[
            "discipline", "module", "practice", "research", "final_attestation", "other"
        ]
    ]
    identity_basis: NotRequired[Literal["review", "content", "stable_id"]]
    basis_ref: NotRequired[str]


class ChoiceGroup(TypedDict):
    group_key: str
    name: str
    source_locator: str


class Snapshot(TypedDict):
    kind: Literal["snapshot"]
    review: str
    title: NotRequired[str]
    title_locator: NotRequired[str]
    blocks: list[Block]
    components: list[Component]
    choice_groups: NotRequired[list[ChoiceGroup]]


class RunResult(TypedDict):
    sequence: int
    input_sha256: NotRequired[str]
    confidence: NotRequired[str]


class ClassificationRun(TypedDict):
    kind: Literal["run"]
    review: str
    taxonomy_version_id: str
    algorithm: str
    method_kind: Literal["manual", "rule", "model", "hybrid"]
    provider_and_model: NotRequired[str]
    input_sha256: str
    result_sha256: NotRequired[str]
    started_at: str
    completed_at: NotRequired[str]
    status: Literal["completed", "partial", "failed", "cancelled"]
    cost_amount: NotRequired[str]
    cost_currency: NotRequired[str]
    results: list[RunResult]


class DetailsClient(CurriculumClient):
    """Use reviewer for observations and history, reader for current details."""

    def answer(self, *, plan=None, role=None, request=None, release=None) -> dict:
        """Add observed names only to current routes. Review prior details via details()."""
        if release is not None:
            return super().answer(
                plan=plan, role=role, request=request, release=release
            )
        if (plan is None) == (role is None):
            raise ValueError("select either a plan or a professional role")
        snapshot = self._query(
            "SELECT cur.current_answer_with_groups(%s,%s,%s,%s)", plan, role
        )
        if snapshot["status"] != "ready":
            return snapshot
        details = snapshot.pop("group_details")
        requirements = snapshot.pop("requirements")
        routes = []
        for edition in snapshot["editions"]:
            route = evaluate_route(edition, requirements, request)
            names = {g["group_key"]: g for g in details.get(edition["id"], [])}
            for group in route["choice_groups"]:
                if match := names.get(group["key"]):
                    group.update(
                        name=match["name"], source_locator=match["source_locator"]
                    )
            routes.append(route)
        snapshot["editions"] = routes
        return snapshot

    def observe(
        self,
        expected_revision: int,
        *,
        observation_id: UUID | str,
        edition: UUID | str,
        document: UUID | str,
        sha256: str,
        evidence: Snapshot | ClassificationRun,
    ) -> dict:
        """Append one full detail snapshot or one immutable run with its result links."""
        return self._query(
            "SELECT cur.observe_detail(%s,%s,%s,%s,%s,%s,%s,%s)",
            Json(_revision(expected_revision)),
            UUID(str(observation_id)),
            UUID(str(edition)),
            UUID(str(document)),
            sha256,
            Json(evidence, dumps=_json),
        )

    def details(
        self, edition: UUID | str, *, release: UUID | str | None = None
    ) -> dict:
        """Resolve only observations and decisions visible in the selected release."""
        if release is None:
            return self._query("SELECT cur.read_detail(%s,%s,%s)", UUID(str(edition)))
        return self._query(
            "SELECT cur.review_detail(%s,%s,%s,%s)",
            UUID(str(edition)),
            UUID(str(release)),
        )
