"""Pure contract checks, including negative decisions and ambiguous schedules."""

from datetime import datetime

import pytest

from andromeda_db2.adm import assess, compare, deadline, evaluate_rule_set, seats
from andromeda_db2.adm.messages import checksum, terminal

NOW = "2026-06-02T00:00:00Z"


@pytest.mark.parametrize(
    ("state", "expected"),
    [
        ("absent", "indeterminate"),
        ("fresh", "exact"),
        ("zero", "exact"),
        ("unknown", "indeterminate"),
        ("expired", "indeterminate"),
        ("changed", "indeterminate"),
    ],
)
def test_seats(state, expected):
    allocation = {
        "id": "A1",
        "seat_semantics": "pool_capacity",
        "quantity": 100,
        "quantity_semantics": "official_asserted",
        "distribution_kind": "shared_pool",
        "target_scope_type": "pool",
        "target_refs": ["P1"],
        "campaign_ref": "C1",
        "status": "accepted",
        "valid_from": "2026-01-01",
        "valid_to": "2027-01-01",
        "beneficiary_refs": ["O1", "O2"],
    }
    q = {
        "query_kind": "pool_capacity",
        "target_ids": ["P1"],
        "context": {"campaign_ref": "C1", "as_of": "2026-06-01"},
    }
    proof = {
        "id": "proof",
        "proof_status": "complete",
        "scope": {**q["context"], "target_refs": ["P1"]},
        "source_ref": "source",
        "document_edition_ref": "ed",
        "corpus_ref": "corpus",
        "corpus_checksum": "a" * 64,
        "method": "full",
        "method_version": "1",
        "exclusions": [],
        "review_ref": "review",
        "reviewed_at": "2026-05-01T00:00:00Z",
        "confirmed_at": "2026-06-01T00:00:00Z",
        "decision_ref": "decision",
        "invalidation_policy": "change",
        "valid_until": "2026-12-01T00:00:00Z",
    }
    if state == "zero":
        allocation["quantity"] = 0
    if state == "unknown":
        allocation["quantity"] = {"status": "unknown"}
    if state == "expired":
        proof["valid_until"] = NOW
    result = seats(
        [allocation],
        q,
        [],
        proof=None if state == "absent" else proof,
        corpus_checksum=("b" if state == "changed" else "a") * 64,
        now=NOW,
    )
    assert result["aggregation_status"] == expected
    assert result["value"] == (allocation["quantity"] if expected == "exact" else None)
    assert (
        seats(
            [allocation],
            {**q, "context": {}},
            [],
            proof=proof,
            corpus_checksum="a" * 64,
            now=NOW,
        )["status"]
        == "invalid_context"
    )


def test_admission_is_distinct_from_score_and_rank():
    from uuid import UUID

    a, b, c = (str(UUID(int=n)) for n in (1, 2, 3))
    rules = [
        {"exam": x, "slot": n, "minimum": 46, "priority": n}
        for x, n in [(a, 1), (b, 1), (c, 2)]
    ]
    marks = [{"exam": a, "score": 70}, {"exam": c, "score": 80}]
    partial = assess(rules, marks, 12, 10)
    assert partial["status"] == "eligible" and partial["total"] is None
    exact = assess(rules, [*marks, {"exam": b, "score": 85}], 12, 10)
    assert exact["total"] == 175 and exact["bonus_after"] == 10
    assert exact["contributions"][0]["options"][0]["reason"] == "alternative"
    assert compare(exact, partial, [("total", "desc")]) == "indeterminate"
    assert compare(exact, exact, [("total", "desc")]) == "tie"
    assert (
        compare(exact, {"total": 174}, [("total", "desc"), ("other", "asc")]) == "left"
    )
    with pytest.raises(ValueError, match="invalid_attempt"):
        assess(rules, marks + marks, 0, 10)


def test_cutoff_fold_gap():
    instant = datetime.fromisoformat("2026-08-01T09:00:00Z")
    local = datetime.fromisoformat("2026-08-01T12:00")
    assert deadline(instant, local, "Unknown/Zone", False) == "deadline_unknown"
    assert deadline(instant, local, "Europe/Moscow", False) == "late"
    assert deadline(instant, local, "Europe/Moscow", True) == "on_time"
    assert deadline(instant, None, "Europe/Moscow", True) == "deadline_unknown"
    assert (
        deadline(
            instant, datetime.fromisoformat("2026-10-25T02:30"), "Europe/Berlin", True
        )
        == "deadline_unknown"
    )
    assert (
        deadline(
            instant, datetime.fromisoformat("2026-03-29T02:30"), "Europe/Berlin", True
        )
        == "deadline_unknown"
    )


def test_ege_and_dvi():
    rule = {
        "id": "R1",
        "status": "published",
        "root_node_ref": "a",
        "valid_from": "2026-01-01",
        "valid_to": "2027-01-01",
    }
    tree = [{"id": "a", "node_kind": "operator", "operator": "AND"}] + [
        {
            "id": name,
            "node_kind": "exam",
            "exam_ref": name,
            "minimum_score": 46,
            "parent_node_ref": "a",
            "ordinal": i,
        }
        for i, name in enumerate(["math:e", "math:d"])
    ]

    def test(scores):
        return evaluate_rule_set(
            rule, tree, {"exam_scores": scores}, as_of="2026-08-01"
        )["status"]

    assert test({"math:e": 100}) == "indeterminate"
    assert test({"math:e": 100, "math:d": 45}) == "not_eligible"
    assert test({"math:e": 100, "math:d": 46}) == "eligible"


def test_delivery():
    owner = "00000000-0000-4000-8000-000000000001"
    initial = {
        "release_code": "r1",
        "seats": 1,
        "university": owner,
        "operation": "initial",
        "predecessor": "root",
    }
    initial["checksum"] = checksum(initial)
    back = {
        **initial,
        "seats": 0,
        "release_code": "w2",
        "operation": "withdrawal",
        "predecessor": "r1",
    }
    back["checksum"] = checksum(back)
    assert terminal([back], owner, {"r1", "w2"}) == ("pending", {})
    assert terminal([back, initial, initial], owner, {"r1", "w2"}) == (
        "ready",
        {"w2": 0},
    )
    for key, value in [("person", 1), ("seats", 2), ("university", "not-an-id")]:
        with pytest.raises(ValueError):
            terminal([{**initial, key: value}], owner, {"r1"})
