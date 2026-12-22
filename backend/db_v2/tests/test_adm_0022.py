"""Regressions from published exam alternatives in the 2026 document sample."""

import psycopg
import pytest
from test_adm import application, manifest, u
from test_adm import lab as lab  # noqa: PLC0414

from andromeda_db2.adm import achievement_points, assess

# ITMO pages 74 and 73, eligibility profile 05.03.06. The marks are synthetic.
SLOTS = [
    {"exam": u(exam), "slot": slot, "minimum": 60, "priority": slot}
    for exam, slot in ((10, 1), (11, 2), (13, 2), (12, 3))
]
MARKS = [{"exam": u(exam), "score": score} for exam, score in ((10, 65), (11, 70), (12, 75))]
ABSENCE = {"exam": u(13), "score": None, "state": "not_taken"}


def test_published_alternatives_need_a_confirmed_absence_for_exact_score():
    unknown = assess(SLOTS, MARKS, 0, 10)
    assert unknown["status"] == "eligible" and unknown["total"] is None
    rated = assess(SLOTS, [*MARKS, ABSENCE], 0, 10)
    assert rated["status"] == "eligible" and rated["total"] == 210
    assert {row["reason"] for row in rated["contributions"][1]["options"]} == {"best", "not_taken"}
    no_option = [row for row in MARKS if row["exam"] != u(11)]
    assert assess(SLOTS, [*no_option, ABSENCE], 0, 10)["status"] == "indeterminate"
    assert assess(SLOTS, [
        *no_option, ABSENCE, {"exam": u(11), "score": None, "state": "not_taken"},
    ], 0, 10)["status"] == "ineligible"
    with pytest.raises(ValueError, match="invalid_attempt"):
        assess(SLOTS, [*MARKS, {"exam": u(13), "score": None}], 0, 10)


def test_confirmed_absence_is_replayed_and_certified(lab):
    catalog = manifest(lab.org)
    catalog["slots"] = [{**slot, "pool": u(pool)} for pool in (6, 7) for slot in SLOTS]
    lab.setup(catalog)
    row = application(505, 6, 70)
    row["preferences"][0]["bonus"] = 0
    row["scores"] = [*MARKS, ABSENCE]
    assert lab.packet(row, 1, 0)["status"] == "accepted"
    lab.seal(40, 1, 1)
    lab.seal(41, 0, 2)
    rev, proposed = lab.editor.prepare()
    assert proposed["objective"] == [1, 210, -1]
    result = lab.editor.commit("document-alternative", rev, proposed)
    assert result["status"] == "published"
    assert lab.editor.read("certificate", result["certificate"])["objective"] == [1, 210, -1]


def test_bare_null_and_scored_absence_are_rejected(lab):
    lab.setup()
    row = application(505, 6, 70)
    for mark in [{"exam": u(13), "score": None}, {**ABSENCE, "score": 75}]:
        row["scores"] = [*MARKS, mark]
        with pytest.raises(psycopg.errors.InvalidParameterValue, match="invalid_attempt"):
            lab.packet(row, 1, 0)
    assert lab.reader.read("balance")["revision"] == 0


def test_hse_merit_maximum_precedes_the_total_cap():
    # Appendix 6, items 2.1, 10 and 11. Evidence flags are synthetic.
    rules = [
        {"code": "gto_gold", "points": 2, "group": "4-16"},
        {"code": "sport_candidate", "points": 5, "group": "4-16"},
        {"code": "sport_title", "points": 7, "group": "4-16"},
    ]
    facts = {rule["code"]: True for rule in rules}
    assert achievement_points(rules, facts, cap=10)["value"] == 7
    unresolved = achievement_points(rules, {**facts, "sport_title": None}, cap=10)
    assert unresolved["status"] == "indeterminate"
    assert (unresolved["lower_bound"], unresolved["upper_bound"]) == (5, 7)
    assert achievement_points(rules, {**facts, "sport_title": None}, cap=5)["value"] == 5
