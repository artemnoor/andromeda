"""Independently reviewed ADM inputs that previously produced definite answers."""

from datetime import datetime
from decimal import Decimal

import pytest

from andromeda_db2.adm import evaluate_rule_set, quote, seats
from andromeda_db2.adm.reference.place_aggregation import AllocationInputError


def capacity(**changes):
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
    context = {"campaign_ref": "spring", "as_of": "2026-06-02"}
    query = {"query_kind": "pool_capacity", "target_ids": ["p"], "context": context}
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
        "valid_until": "2026-12-01T00:00:00Z",
    }
    return seats(
        iter([allocation | changes]),
        query,
        [],
        proof=proof,
        corpus_checksum=proof["corpus_checksum"],
        now="2026-06-02T00:00:00Z",
    )


def test_complete_pool_retains_capacity():
    answer = capacity()
    assert answer["status"] == "exact" and answer["value"] == 11


@pytest.mark.parametrize(
    "field",
    ["seat_semantics", "quantity_semantics", "distribution_kind", "target_scope_type"],
)
@pytest.mark.parametrize("value", [None, "", "alien", False, []])
def test_bad_allocations_never_infer_a_meaning(field, value):
    with pytest.raises(AllocationInputError):
        capacity(**{field: value})


def exam(score, threshold=50, *, new=None, benefit=None):
    rule = {
        "id": "r",
        "root_node_ref": "op",
        "status": "published",
        "valid_from": "2026-01-01",
        "valid_to": "2027-01-01",
    }
    tree = [
        {"id": "op", "node_kind": "operator", "operator": "AT_LEAST", "min_count": 1},
        {
            "id": "e",
            "parent_node_ref": "op",
            "node_kind": "exam",
            "exam_ref": "essay",
            "minimum_score": threshold,
            "ordinal": 0,
        },
    ]
    shifts = (
        []
        if new is None
        else [
            {
                "id": "benefit",
                "rule_set_ref": "r",
                "exception_kind": "lower_minimum",
                "priority": 1,
                "target_node_ref": "e",
                "new_minimum_score": new,
            }
        ]
    )
    return evaluate_rule_set(
        rule,
        tree,
        {"exam_scores": {"essay": score}},
        exceptions=shifts
        if benefit is None
        else [
            {
                "id": "benefit",
                "rule_set_ref": "r",
                "priority": 1,
                "target_node_ref": "e",
                **benefit,
            }
        ],
        as_of="2026-06-02",
    )


@pytest.mark.parametrize(
    "invalid",
    [
        True,
        False,
        "invalid",
        "1_0",
        "Infinity",
        "NaN",
        float("inf"),
        float("nan"),
        Decimal("-Infinity"),
        {},
        -1,
    ],
)
def test_invalid_scores_cannot_imply_success_or_rejection(invalid):
    for result in (
        exam(invalid),
        exam(invalid, None),
        exam(55, invalid),
        exam(39, 70, new=invalid),
    ):
        assert result["status"] == "indeterminate" and result["eligible"] is None


def test_minima_compare_exactly_before_and_after_override():
    above = "50.00000000000000001"
    assert exam("49.99999999999999999")["status"] == "not_eligible"
    assert exam("50", above)["status"] == "not_eligible"
    assert exam(50, 60, new=above)["status"] == "not_eligible"
    accepted = exam(50, 60, new="50.0000")
    assert accepted["status"] == "exception_applied" and accepted["eligible"] is True
    assert accepted["applied_exceptions"] == ["benefit"]
    assert exam(0, 0)["status"] == "eligible"


def price(**changes):
    scope = {
        "course": 1,
        "year": 2026,
        "pool": "P",
        "payer": "A",
        "form": "F",
        "campus": "C",
        "period": "year",
        "currency": "RUB",
        "discount": "none",
        "indexation": "flat",
        "bound": "max",
    } | changes
    t = datetime.fromisoformat("2026-07-01T10:00:00Z")
    row = {
        "scope": scope,
        "amount": "9999.95",
        "state": "known",
        "evidence": "fragment",
        "decision": "D",
        "from": t.date(),
        "to": t.replace(year=2027).date(),
        "recorded": t,
        "retired": None,
    }
    return quote([row], scope=scope, valid_on=t.date(), known_at=t)


@pytest.mark.parametrize(
    "changes",
    [
        {"currency": " "},
        {"currency": "rub"},
        {"currency": "1"},
        {"currency": False},
        {"currency": "Руб"},
        {"period": " "},
        {"period": False},
        {"payer": "\t"},
        {"form": []},
        {"year": True},
        {"course": False},
    ],
)
def test_invalid_price_context(changes):
    assert price(**changes) == {"status": "invalid_context"}


def operator(name, *children, **kwargs):
    return {
        "node_kind": "operator",
        "operator": name,
        "children": list(children),
        **kwargs,
    }


@pytest.mark.parametrize(
    "rep",
    [
        operator("AND"),
        operator("OR"),
        operator("AND", {"constant": True}, min_count=1),
        *[
            operator("AT_LEAST", {"constant": False}, min_count=n)
            for n in (False, True, 0, -1, "1", "x", 1.3, 2, None)
        ],
        operator("AT_LEAST", {"constant": True}),
        operator("X", {"constant": False}),
        {"node_kind": "operator", "operator": "AND", "children": "x"},
        {"node_kind": "operator", "operator": "AND", "children": None},
        {"node_kind": "exam", "exam_ref": []},
        {"node_kind": "exam", "exam_ref": "essay", "minimum_score": "NaN"},
        {"node_kind": "exam", "exam_ref": "essay", "children": [{"constant": True}]},
        {"constant": True, "node_kind": "operator", "operator": "AND"},
        {"constant": True, "condition": False},
        {"condition": None},
        {"condition": {"all": []}},
        {"condition": {"any": [True, {"not": None}]}},
        {"condition": {"fact": []}},
    ],
)
def test_invalid_replacement_does_not_grant_exception_even_below_or(rep):
    for replacement in (rep, operator("OR", {"constant": True}, rep)):
        r = exam(
            None, benefit={"exception_kind": "replace", "replacement": replacement}
        )
        assert r["status"] == "indeterminate" and r["eligible"] is None
        assert r["reasons"] == ["invalid_replacement"]


def test_valid_replacement_and_unknown_scores_are_distinct():
    def replace(node):
        return exam(None, benefit={"exception_kind": "replace", "replacement": node})

    test = {"node_kind": "exam", "exam_ref": "essay", "minimum_score": "50.00"}
    assert (
        replace(operator("AT_LEAST", test, {"constant": True}, min_count=1))["status"]
        == "exception_applied"
    )
    assert (
        replace(operator("AND", test, {"constant": True}))["status"] == "indeterminate"
    )
    assert (
        replace(operator("OR", {"condition": {"not": True}}, {"constant": False}))[
            "status"
        ]
        == "not_eligible"
    )


@pytest.mark.parametrize(
    "condition",
    [
        {"all": []},
        {"all": None},
        {"any": [True, {"not": None}]},
        {"not": {"any": []}},
        {"fact": []},
    ],
)
def test_malformed_conditions_cannot_grant_a_waiver(condition):
    r = exam(
        None, benefit={"exception_kind": "waive", "applicability_condition": condition}
    )
    assert r["status"] == "indeterminate" and r["eligible"] is None
