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


def direct(*, rule=None, node=None, applicant=None, exceptions=None, when="2026-01-01"):
    return evaluate_rule_set(
        {"id": "r", "status": "published"} | (rule or {}),
        [
            {"id": "e", "node_kind": "exam", "exam_ref": "x", "minimum_score": 45}
            | (node or {})
        ],
        {"exam_scores": {"x": 70}} if applicant is None else applicant,
        exceptions,
        as_of=when,
    )


@pytest.mark.parametrize(
    "node",
    [
        {"node_id": "other"},
        {"parent_node_ref": False},
        {"exam_ref": ["x"]},
        {"ordinal": "1"},
        {"ordinal": None},
        {"ordinal": 1.5},
        {"constant": True},
        {"children": []},
        {"achievement_rule_ref": "a"},
        {"rule_set_ref": False},
        {"minimum_score": " 40 "},
    ],
)
def test_malformed_node_never_contributes_to_a_result(node):
    assert direct(node=node)["status"] == "indeterminate"


@pytest.mark.parametrize(
    "fact",
    [
        {},
        {"status": []},
        {"status": "invalid"},
        {"status": "met", "score": False},
        {"status": "met", "score": 12},
        {"status": "unknown", "score": 70},
        {"status": "not_applicable", "score": 70},
        {"status": "not_met", "score": 70},
    ],
)
def test_bad_fact_or_unknown_never_falls_through_to_scores(fact):
    result = direct(applicant={"facts": {"e": fact}, "exam_scores": {"x": 70}})
    assert result["status"] == "indeterminate" and result["eligible"] is None


@pytest.mark.parametrize(
    "changes",
    [
        {"status": []},
        {"root_node_ref": ""},
        {"version_label": " "},
        {"rule_set_ref": "wrong"},
        {"valid_from": "2026-01-01", "valid_to": "2026-01-01"},
        {"valid_period": {"start": "2026-01-02", "open_end": True}},
        {"valid_period": {"start": "2025-01-01", "end": "2026-01-01"}},
        {"valid_period": {"start": "2025-01-01x", "open_end": True}},
        {
            "valid_period": {
                "start": "2025-01-01",
                "valid_from": "2025-01-01",
                "open_end": True,
            }
        },
        {"valid_period": {"status": [], "start": "2025-01-01", "open_end": True}},
    ],
)
def test_ambiguous_or_inactive_rule(changes):
    assert direct(rule=changes)["status"] == "indeterminate"


@pytest.mark.parametrize(
    "changes",
    [
        {"priority": False},
        {"status": []},
        {"status": "typo"},
        {"target_scope": "rule_set"},
        {"target_scope": "typo"},
        {"condition_expression": False, "applicability_condition": True},
        {"valid_from": "2025-01-01", "valid_to": "2027-01-01", "valid_period": {}},
        {"replacement": {"constant": True}},
        {"id": []},
    ],
)
def test_malformed_waiver(changes):
    assert (
        exam(0, benefit={"exception_kind": "waive"} | changes)["status"]
        == "indeterminate"
    )


def test_invalid_structure_in_disjunction_is_not_missing_evidence():
    tree = [
        {"id": "op", "node_kind": "operator", "operator": "OR"},
        {
            "id": "a",
            "node_kind": "exam",
            "exam_ref": "x",
            "parent_node_ref": "op",
            "ordinal": 0,
        },
        {
            "id": "b",
            "node_kind": "exam",
            "exam_ref": "y",
            "parent_node_ref": "op",
            "ordinal": 1,
        },
    ]
    rule = {"id": "r", "status": "active"}

    def check(nodes, **applicant):
        return evaluate_rule_set(rule, nodes, {"exam_scores": {"x": 0}, **applicant})[
            "status"
        ]

    assert check(tree) == "eligible"
    assert check(tree, facts={"b": {"status": "unknown"}}) == "eligible"
    assert check(tree, facts={"b": {"status": "alien"}}) == "indeterminate"
    assert check(tree, exam_scores={"x": 0, "y": True}) == "indeterminate"
    assert check([*tree, tree[2] | {"parent_node_ref": "a"}]) == "indeterminate"
    for patch in ({"minimum_score": "bad"}, {"ordinal": False}):
        assert check([*tree[:2], tree[2] | patch]) == "indeterminate"
    # BMSTU explicitly marks OR alternatives with a count of one.
    assert check([tree[0] | {"min_count": 1}, *tree[1:]]) == "eligible"
    for count in (True, 2, 0):
        assert check([tree[0] | {"min_count": count}, *tree[1:]]) == "indeterminate"


def test_replacement_is_a_tree_and_has_no_mixed_forms():
    yes = {"constant": True}
    cycle = operator("OR", yes)
    cycle["children"].append(cycle)
    for rep in (
        cycle,
        operator("OR", yes, yes),
        yes | {"achievement_rule_ref": "a"},
        {"node_kind": "exam", "exam_ref": " essay "},
        yes | {"ordinal": False},
    ):
        assert (
            exam(70, benefit={"exception_kind": "replace", "replacement": rep})[
                "status"
            ]
            == "indeterminate"
        )


def test_valid_direct_forms_and_half_open_dates():
    for minimum in (None, Decimal("44.999"), "45.000", 44.9):
        assert (
            direct(
                node={"minimum_score": minimum},
                applicant={"facts": {"e": {"status": "met", "score": 45}}},
            )["status"]
            == "eligible"
        )
    assert (
        direct(rule={"valid_period": {"start": "2026-01-01", "open_end": True}})[
            "status"
        ]
        == "eligible"
    )
    assert direct(when="2026-01-01x")["status"] == "indeterminate"
    assert (
        direct(applicant={"as_of": "2026-01-02", "exam_scores": {"x": 70}})["status"]
        == "indeterminate"
    )


def test_node_period_and_sibling_ordinals_are_validated_before_waiver():
    assert (
        direct(node={"valid_from": "2026-01-02", "open_end": True})["status"]
        == "indeterminate"
    )
    assert (
        direct(node={"valid_from": "2026-01-01", "open_end": True})["status"]
        == "eligible"
    )
    rule = {"id": "r", "status": "published"}
    root = {"id": "root", "node_kind": "operator", "operator": "AND"}
    leaf = {"node_kind": "exam", "parent_node_ref": "root"}
    nodes = [
        root,
        leaf | {"id": "a", "exam_ref": "x"},
        leaf | {"id": "b", "exam_ref": "y"},
    ]
    waiver = {"rule_set_ref": "r", "id": "w", "exception_kind": "waive"}
    assert (
        evaluate_rule_set(rule, nodes, exceptions=[waiver])["status"] == "indeterminate"
    )


def test_identical_priority_conflict_at_root_and_decimal_replacements():
    waive = {
        "id": "w",
        "exception_kind": "waive",
        "rule_set_ref": "r",
        "target_scope": "rule_set",
    }
    replace = {
        "id": "r1",
        "exception_kind": "replace",
        "target_node_ref": "e",
        "rule_set_ref": "r",
        "replacement": {
            "node_kind": "exam",
            "exam_ref": "x",
            "minimum_score": Decimal("12.34"),
        },
    }
    assert direct(exceptions=[replace, waive])["reasons"] == ["exception_priority_tie"]
    assert direct(exceptions=[replace, replace | {"id": "r2"}])["eligible"] is True


@pytest.mark.parametrize(
    "changes",
    [
        {"status": "met", "value": -1},
        {"status": "met", "valid_period": {"open_start": True, "end": "2026-01-01"}},
        {"status": "met", "fact_status": "not_met"},
        {"status": "met", "condition_node_ref": "other"},
        {"status": "met", "rule_set_ref": "other"},
    ],
)
def test_direct_fact_cannot_mix_identifiers_or_versions(changes):
    assert direct(applicant={"facts": {"e": changes}})["eligible"] is None


def test_minimum_override_cannot_increase_or_create_a_threshold():
    assert exam(55, 50, new=56)["eligible"] is None
    assert exam(55, None, new=56)["eligible"] is None


@pytest.mark.parametrize(
    "value", [float("inf"), {"status": "met", "points": False}, {"status": []}]
)
def test_invalid_achievement(value):
    rule = {"id": "r", "status": "active"}
    tree = [{"id": "a", "node_kind": "achievement", "achievement_rule_ref": "u"}]
    assert (
        evaluate_rule_set(rule, tree, {"achievements": {"u": value}})["eligible"]
        is None
    )


def test_condition_cycle_is_not_hidden_by_true_branch():
    condition = {"any": [True]}
    condition["any"].append(condition)
    assert (
        exam(
            0, benefit={"exception_kind": "waive", "applicability_condition": condition}
        )["eligible"]
        is None
    )


def test_selected_version_and_single_pass_inputs():
    rule = {"id": "r", "status": "published", "version_label": "v1"}
    node = {"id": "e", "exam_ref": "x", "node_kind": "exam", "version_label": "v1"}
    applicant = {"exam_scores": {"x": 75}}
    assert (
        evaluate_rule_set(rule, iter([node]), applicant, iter([]))["eligible"] is True
    )
    assert (
        evaluate_rule_set(rule, [node | {"version_label": "v2"}], applicant)["eligible"]
        is None
    )
