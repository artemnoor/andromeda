"""Synthetic seat proof cases. No database or application configuration required."""

import pytest

from andromeda_db2.adm import seats
from andromeda_db2.adm.reference.place_aggregation import CONTEXT_DIMS
from andromeda_db2.adm.reference.proof import (
    GuardError,
    completeness_proof_allows_exact,
    validate_seat_aggregate_result,
)

NOW = "2026-06-02T00:00:00Z"


@pytest.fixture
def case():
    context = {"campaign_ref": "spring", "as_of": "2026-06-02"}
    allocation = {
        "id": "pool",
        "campaign_ref": "spring",
        "quantity": 11,
        "quantity_semantics": "official_asserted",
        "seat_semantics": "pool_capacity",
        "distribution_kind": "shared_pool",
        "target_scope_type": "pool",
        "target_refs": ["p"],
        "beneficiary_refs": ["one", "two"],
        "status": "accepted",
        "valid_from": "2026-01-01",
        "valid_to": "2027-01-01",
    }
    proof = {
        "id": "assertion",
        "proof_status": "complete",
        "scope": {**context, "target_refs": ["p"]},
        "source_ref": "fragment",
        "document_edition_ref": "edition",
        "corpus_ref": "test",
        "corpus_checksum": "0" * 64,
        "method": "manual",
        "method_version": "1",
        "exclusions": [],
        "review_ref": "review",
        "reviewed_at": "2026-06-01T10:00:00Z",
        "confirmed_at": "2026-06-01T12:00:00Z",
        "decision_ref": "decision",
        "invalidation_policy": "on change",
    }
    return {
        "allocations": [allocation],
        "query": {
            "query_kind": "pool_capacity",
            "target_ids": ["p"],
            "context": context,
        },
        "relations": [],
        "proof": proof,
        "corpus_checksum": proof["corpus_checksum"],
        "now": NOW,
    }


@pytest.mark.parametrize("field", sorted(set(CONTEXT_DIMS) - {"campaign_ref"}))
@pytest.mark.parametrize("source", ["context", "query_context", "top", "inferred"])
def test_scoped_proof(case, field, source):
    query = case["query"]
    if source == "query_context":
        query["query_context"], query["context"] = query["context"], None
        query["query_targets"], query["target_ids"] = query["target_ids"], None
    if source != "inferred":
        (query if source == "top" else query[source])[field] = "A"
    case["allocations"][0][field] = {"status": "known", "value": "A"}
    scope = case["proof"]["scope"]
    for value in (None, "B", "unknown", {"status": "unknown"}):
        if value is not None:
            scope[field] = value
        result = seats(**case)
        if (
            value is None
            and source == "inferred"
            and field in {"funding_type_ref", "quota_type_ref", "basis_ref"}
        ):
            assert result["value"] == 11
            continue
        assert result["status"] != "exact" and result["value"] is None
        assert result["lower_bound"] is result["upper_bound"] is None
    scope[field] = "A"
    result = seats(**case)
    assert result["status"] == "exact" and result["value"] == 11
    assert result["context"][field] == "A"
    validate_seat_aggregate_result(result, now=NOW)
    result["context"][field] = "B"
    with pytest.raises(GuardError, match="completeness_proof_scope_mismatch"):
        validate_seat_aggregate_result(result, now=NOW)
    assert not completeness_proof_allows_exact(
        case["proof"], now=NOW, expected_scope={**scope, field: "B"}
    )


@pytest.mark.parametrize(
    "value",
    [None, "", "?", " UNKNOWN ", "not_stated", {"status": "unknown"}, [], False],
)
@pytest.mark.parametrize("source", ["proof", "allocation", "query"])
def test_unconfirmed_dimension(case, source, value):
    target = {
        "proof": case["proof"]["scope"],
        "allocation": case["allocations"][0],
        "query": case["query"]["context"],
    }[source]
    target["organization_ref"] = value
    assert seats(**case)["value"] is None


def test_proof_cannot_impose_a_filter(case):
    case["proof"]["scope"]["organization_ref"] = "B"
    assert seats(**case)["value"] is None


@pytest.mark.parametrize("alias", ["context", "targets", "top"])
def test_conflicting_aliases(case, alias):
    q = case["query"]
    if alias == "context":
        q["query_context"] = {**q["context"], "stage_ref": "extra"}
    elif alias == "targets":
        q["query_targets"] = ["other"]
    else:
        q["campaign_ref"] = "other"
    assert seats(**case)["value"] is None


def test_only_matching_candidates_constrain_proof(case):
    allocation = case["allocations"][0]
    allocation["organization_ref"] = "A"
    case["proof"]["scope"]["organization_ref"] = "A"
    case["allocations"] = iter(
        [
            allocation,
            {
                **allocation,
                "id": "other",
                "organization_ref": "B",
                "target_refs": ["other"],
            },
        ]
    )
    assert seats(**case)["value"] == 11


@pytest.mark.parametrize(
    ("query_kind", "semantics", "target"),
    [
        ("pool_capacity", "pool_capacity", "p"),
        ("accessible_competition_capacity", "pool_capacity", "one"),
        ("aggregate_capacity", "pool_capacity", "one"),
        ("dedicated_allocation", "dedicated_allocation", "p"),
        ("sum_dedicated_allocations", "dedicated_allocation", "p"),
        ("observed_enrollment", "observed_enrollment", "p"),
        ("single_allocation", "pool_capacity", "p"),
    ],
)
def test_all_seat_questions_bind_organization(case, query_kind, semantics, target):
    case["query"].update(query_kind=query_kind, target_ids=[target])
    case["allocations"][0].update(seat_semantics=semantics, organization_ref="A")
    scope = case["proof"]["scope"]
    scope.update(target_refs=[target], organization_ref="B")
    assert seats(**case)["value"] is None
    scope["organization_ref"] = "A"
    assert seats(**case)["value"] == 11


@pytest.mark.parametrize("field", ["funding_type_ref", "quota_type_ref", "basis_ref"])
def test_unfiltered_category_union_requires_proven_relation(case, field):
    row = case["allocations"][0]
    row[field] = "A"
    case["allocations"].append({**row, "id": "second", field: "B"})
    assert seats(**case)["value"] is None
    case["relations"] = [
        {
            "a": "pool",
            "b": "second",
            "overlap_kind": "disjoint",
            "valid_from": row["valid_from"],
            "valid_to": row["valid_to"],
        }
    ]
    assert seats(**case)["value"] == 22
    case["proof"]["scope"][field] = "A"
    assert seats(**case)["value"] is None
    case["query"]["context"][field] = "A"
    assert seats(**case)["value"] == 11


@pytest.mark.parametrize(
    "bad",
    [
        "\u200b",
        "A\u2060",
        "unknown\ufeff",
        "\u00a0",
        "\x00",
        {"status": "known"},
        {"status": "known", "value": []},
        {"value": "A"},
    ],
)
def test_bad_value_cannot_confirm_itself(case, bad):
    for obj in (
        case["query"]["context"],
        case["allocations"][0],
        case["proof"]["scope"],
    ):
        obj["organization_ref"] = bad
    assert seats(**case)["value"] is None


@pytest.mark.parametrize(
    "bad",
    [
        "2026-06-02garbage",
        "2026-06-02T30:00:00",
        "2026-06-02\u200b",
        "2026-02-29",
        {"value": "2026-06-02"},
    ],
)
def test_invalid_as_of(case, bad):
    case["proof"]["scope"]["as_of"] = bad
    assert seats(**case)["value"] is None
    case["proof"]["scope"]["as_of"] = "2026-06-02"
    case["query"]["context"]["as_of"] = bad
    assert seats(**case)["value"] is None


def test_known_wrappers_and_saved_aliases(case):
    case["query"]["context"]["stage_ref"] = {"status": "known", "value": "S"}
    case["allocations"][0]["stage_ref"] = "S"
    case["proof"]["scope"]["stage_ref"] = "S"
    result = seats(**case)
    assert result["value"] == 11
    result["query_context"] = result.pop("context")
    result["targets"] = result.pop("query_targets")
    proof = result.pop("completeness_proof")
    validate_seat_aggregate_result(result, {proof["id"]: proof})
    result["query_context"]["stage_ref"] = "other"
    with pytest.raises(GuardError, match="completeness_proof_scope_mismatch"):
        validate_seat_aggregate_result(result, {proof["id"]: proof}, now=NOW)


@pytest.mark.parametrize(
    "reason", ["context", "proof", "absent", "clock", "quantity", "conflict"]
)
def test_unconfirmed_coverage(case, reason):
    row = case["allocations"][0]
    if reason == "context":
        case["query"]["query_targets"] = case["query"].pop("target_ids")
        case["query"]["context"] = {}
    elif reason == "proof":
        case["proof"]["scope"]["organization_ref"] = "unconfirmed"
    elif reason == "absent":
        case["proof"] = None
    elif reason == "clock":
        case["now"] = None
    elif reason == "quantity":
        row["quantity"] = {"status": "unknown"}
    else:
        case["allocations"].append({**row, "quantity": 12})
    result = seats(**case)
    assert result["value"] is None
    assert result["covered_targets"] == []
    assert result["missing_targets"] == ["p"]
    assert result["coverage_completeness"] != "complete"
    if reason in {"absent", "proof", "clock"}:
        assert result["union_completeness"] == "complete"
    validate_seat_aggregate_result(result, now=NOW)
    with pytest.raises(GuardError):
        validate_seat_aggregate_result({**result, "missing_targets": []}, now=NOW)


def test_partial_coverage_preserves_established_subset(case):
    case["allocations"][0]["seat_semantics"] = "dedicated_allocation"
    case["query"].update(query_kind="sum_dedicated_allocations", target_ids=["p", "q"])
    case["proof"] = None
    result = seats(**case)
    assert result["status"] == "partial_lower_bound"
    assert result["lower_bound"] == 11 and result["value"] is None
    assert result["covered_targets"] == ["p"] and result["missing_targets"] == ["q"]
    assert result["coverage_completeness"] == "partial"
    assert result["union_completeness"] == "complete"


def test_v3_coverage_must_agree_with_targets(case):
    result = seats(**case)
    assert result["missing_targets"] == [] and result["covered_targets"] == ["p"]
    for change in (
        {"covered_targets": ["other"]},
        {"covered_targets": []},
        {"missing_targets": None},
    ):
        with pytest.raises(GuardError):
            validate_seat_aggregate_result({**result, **change}, now=NOW)


def test_equivalent_and_contradictory_filter_aliases(case):
    query = case["query"]
    query["context"]["stage_ref"] = {"status": "known", "value": "S"}
    query["query_context"] = {**query["context"], "stage_ref": "S"}
    case["allocations"][0]["stage_ref"] = "S"
    case["proof"]["scope"]["stage_ref"] = "S"
    assert seats(**case)["value"] == 11
    query["query_stage_ref"] = "other"
    assert seats(**case)["value"] is None
    del query["context"], query["query_context"]
    query.update(
        query_campaign_ref="spring", query_as_of="2026-06-02", query_stage_ref="S"
    )
    assert seats(**case)["value"] == 11


def test_unknown_row_is_not_excluded_as_mismatch(case):
    row = case["allocations"][0]
    row["organization_ref"] = "A"
    case["allocations"].append({**row, "id": "second", "organization_ref": "unknown"})
    case["query"]["context"]["organization_ref"] = "A"
    case["proof"]["scope"]["organization_ref"] = "A"
    result = seats(**case)
    assert result["value"] is None
    assert result["uncertain_scope"] == [
        {"id": "second", "reason": "context_unknown:organization_ref"}
    ]


def test_invalid_scope_shape(case):
    proof = case["proof"]
    original = proof["scope"]
    for bad in (
        None,
        [],
        {"extra": "other", **original},
        {**original, "target_refs": [{}]},
    ):
        proof["scope"] = bad
        assert seats(**case)["value"] is None
    proof["scope"] = original
    proof["proof_status"] = {}
    assert seats(**case)["value"] is None


@pytest.mark.parametrize(
    "change",
    [
        {"campaign_ref": "previous"},
        {"valid_to": "2026-03-01"},
        {"status": "withdrawn"},
        {"funding_type_ref": "paid"},
        {"funding_type_ref": "paid", "campaign_ref": {"status": "unknown"}},
        {"funding_type_ref": "paid", "valid_to": None},
        {"target_scope_type": "offering"},
    ],
)
def test_excluded_rows_do_not_constrain_inferred_scope(case, change):
    row = case["allocations"][0]
    row.update(organization_ref="A", funding_type_ref="budget")
    case["proof"]["scope"].update(organization_ref="A", funding_type_ref="budget")
    case["query"]["context"]["funding_type_ref"] = "budget"
    case["query"]["target_scope_type"] = "pool"
    other = {**row, "id": "other", "organization_ref": "B", **change}
    for rows in ([row, other], [other, row]):
        result = seats(**{**case, "allocations": rows})
        assert result["value"] == 11 and result["status"] == "exact"
        assert result["context"]["organization_ref"] == "A"
        assert result["excluded_allocations"][0]["id"] == "other"
        validate_seat_aggregate_result(result, now=NOW)


@pytest.mark.parametrize(
    "field", ["organization_ref", "stage_ref", "study_form", "level_ref"]
)
def test_distinct_applicable_groups_still_require_a_filter(case, field):
    row = case["allocations"][0]
    row[field] = "A"
    case["allocations"].append({**row, "id": "second", field: "B"})
    case["proof"]["scope"][field] = "A"
    assert seats(**case)["status"] == "invalid_context"
    case["query"]["context"][field] = "A"
    assert seats(**case)["value"] == 11


@pytest.mark.parametrize("field", ["target_ids", "query_targets"])
@pytest.mark.parametrize("bad", ["?", "unknown", {}, "\u200b", None, False])
def test_bad_target_is_an_input_error(case, field, bad):
    case["query"].pop("target_ids")
    case["query"][field] = ["p", bad]
    with pytest.raises(GuardError, match="invalid_query_targets"):
        seats(**case)


@pytest.mark.parametrize(
    "change",
    [
        {"status": "indeterminate"},
        {"uncertain_scope": [{"id": "other", "reason": "valid_period_unknown"}]},
        {"covered_targets": None},
        {"conflict_pairs": [["first", "second"]]},
        {"lower_bound": 10},
        {"upper_bound": 12},
    ],
)
def test_saved_exact_cannot_contradict_its_own_fields(case, change):
    result = seats(**case)
    with pytest.raises(GuardError):
        validate_seat_aggregate_result({**result, **change}, now=NOW)


@pytest.mark.parametrize("bad", [False, "bad context", ["not", "an", "object"]])
def test_diagnostic_context_remains_revalidatable(case, bad):
    case["query"]["context"] = bad
    result = seats(**case)
    assert result["status"] == "invalid_context" and result["context"] == bad
    validate_seat_aggregate_result(result, now=NOW)


def test_external_proof_invalidates_stale_embedded_copy(case):
    result = seats(**case)
    proof = case["proof"]
    validate_seat_aggregate_result(result, {proof["id"]: dict(proof)}, now=NOW)
    latest = {**proof, "invalidated_at": "2026-06-01T22:00:00Z"}
    with pytest.raises(GuardError):
        validate_seat_aggregate_result(result, {proof["id"]: latest}, now=NOW)


def test_partial_proof_cannot_change_arithmetic(case):
    row = case["allocations"][0]
    row.update(seat_semantics="dedicated_allocation", funding_type_ref="budget")
    case["allocations"].append({**row, "id": "second", "funding_type_ref": "paid"})
    case["query"].update(query_kind="sum_dedicated_allocations", target_ids=["p", "q"])
    case["relations"] = [
        {
            "a": "pool",
            "b": "second",
            "overlap_kind": "disjoint",
            "valid_from": row["valid_from"],
            "valid_to": row["valid_to"],
        }
    ]
    case["proof"].update(proof_status="partial", missing_targets=["q"])
    case["proof"]["scope"].update(funding_type_ref="budget", target_refs=["p", "q"])
    for proof in (None, case["proof"]):
        result = seats(**{**case, "proof": proof})
        assert result["status"] == "partial_lower_bound"
        assert result["lower_bound"] == 22 and result["value"] is None
        assert result["covered_targets"] == ["p"] and result["missing_targets"] == ["q"]
