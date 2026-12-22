"""Comparison with an independent tiny enumerator and contract-level queries."""

from collections import Counter
from datetime import date, datetime, time
from decimal import Decimal
from itertools import product
from random import Random
from uuid import UUID

import pytest

from andromeda_db2.adm import assess, choose_route, quote, rank, relative_deadline
from andromeda_db2.adm.network import network


def test_exact_solver_against_enumeration():
    rng = Random(1701)
    statuses = Counter()
    for _ in range(120):
        n = rng.randrange(1, 7)
        hi = rng.randrange(1, n + 1)
        low = rng.randrange(hi + 1)
        shared = rng.randrange(1, n + 1)
        cap = [rng.randrange(1, n + 1) for _ in range(3)]
        data = {
            "resources": [{"kind": "seat", "id": "shared", "capacity": shared}],
            "pools": [{"id": i, "cap": cap[i], "fund": "shared"} for i in range(3)],
            "limits": [
                {"pool": i, "basis": "standard", "cap": cap[i]} for i in range(3)
            ],
            "quotas": [{"id": 1, "lo": low, "hi": hi}, {"id": 2, "lo": 0, "hi": hi}],
            "members": [
                {"quota": q, "pool": i, "basis": "standard"}
                for q, i in [(1, 0), (1, 1), (2, 1), (2, 2)]
            ],
        }
        options = [
            [
                person,
                p,
                "standard",
                "shared",
                None,
                rng.randrange(3),
                rng.randrange(1, 3),
            ]
            for person in range(n)
            for p in rng.sample(range(3), 2)
        ]
        choices = [[None, *[r for r in options if r[0] == i]] for i in range(n)]
        best = None
        plans = []
        for path in product(*choices):
            selected = [x for x in path if x is not None]
            counts = Counter(x[1] for x in selected)
            if (
                len(selected) > shared
                or any(counts[i] > cap[i] for i in range(3))
                or not low <= counts[0] + counts[1] <= hi
                or counts[1] + counts[2] > hi
            ):
                continue
            obj = (
                len(selected),
                sum(x[5] for x in selected),
                -sum(x[6] for x in selected),
            )
            if best is None or obj > best:
                best = obj
                plans = []
            if obj == best:
                plans.append([x[:3] for x in selected])
        answer = network(data, options)
        status = (
            "infeasible"
            if not plans
            else "ambiguous"
            if len(plans) > 1
            else "candidate"
        )
        assert answer["status"] == status
        statuses[status] += 1
        if plans:
            assert answer["plan"] in plans and tuple(answer["objective"]) == best
            if len(plans) > 1:
                assert (
                    answer["alternatives"][0] in plans
                    and answer["alternatives"][0] != answer["plan"]
                )
        assert network(data, options, budget=0) == {"status": "unproven"}
    assert len(statuses) == 3


def test_temporal_prices():
    ctx = {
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
    }
    t = datetime.fromisoformat("2026-07-01T10:00:00Z")
    row = {
        "scope": ctx,
        "amount": "9999.95",
        "state": "known",
        "evidence": "fragment",
        "decision": "D",
        "from": date(2026, 1, 1),
        "to": date(2027, 1, 1),
        "recorded": t,
        "retired": None,
    }
    assert quote([row], scope=ctx, valid_on=t.date(), known_at=t)["amount"] == Decimal(
        "9999.95"
    )
    assert (
        quote([row], scope=ctx, valid_on=row["to"], known_at=t)["status"] == "unknown"
    )
    assert (
        quote([row, row], scope=ctx, valid_on=t.date(), known_at=t)["status"]
        == "conflict"
    )
    with pytest.raises(TypeError):
        quote([{**row, "amount": 1.1}], scope=ctx, valid_on=t.date(), known_at=t)


def test_calendar_and_tie_blocks():
    anchor = datetime.fromisoformat("2026-07-03T08:00:00Z")
    limit = datetime.fromisoformat("2026-07-06T09:00:00Z")
    args = {
        "anchor": anchor,
        "zone": "Europe/Moscow",
        "offset": 1,
        "local_time": time(12),
        "inclusive": True,
        "calendar_version": "v1",
        "working_days": {date(2026, 7, d): d == 6 for d in range(4, 7)},
    }
    assert relative_deadline(limit, **args) == "on_time"
    args["working_days"].pop(date(2026, 7, 5))
    assert relative_deadline(limit, **args) == "deadline_unknown"
    rows = [
        {"key": i, "scope": "exam", "points": n} for i, n in enumerate([20, 20, 19])
    ]
    result = rank(rows, [("points", "desc")], scope="exam", version=1)
    assert result["blocks"] == [
        {"from": 1, "to": 2, "keys": [0, 1]},
        {"from": 3, "to": 3, "keys": [2]},
    ]
    rows[0]["points"] = None
    assert (
        rank(rows, [("points", "desc")], scope="exam", version=1)["status"]
        == "indeterminate"
    )


def test_whole_routes_and_effects():
    a, b, c, d = [str(UUID(int=n)) for n in range(1, 5)]

    def route(key, exams):
        return {
            "id": key,
            "decision": "D",
            "applicable": True,
            "cap": 10,
            "bonus": 9,
            "slots": [
                {"slot": i, "priority": i, "minimum": 50, "exam": exam}
                for i, exam in enumerate(exams, 1)
            ],
        }

    one, two = route("one", [a, b]), route("two", [c, d])
    facts = [{"exam": x, "score": y} for x, y in [(a, 60), (b, 40), (c, 40), (d, 70)]]
    assert choose_route([one, two], facts)["status"] == "not_eligible"
    assert (
        assess(one["slots"], facts, 0, 10, effect={"effect": "exempt", "slot": 2})[
            "total"
        ]
        == 60
    )
    assert assess(one["slots"], [], 0, 10, effect={"effect": "direct"})["total"] == 0
    assert (
        assess(one["slots"], facts, 9, 10, effect={"effect": "hundred", "slot": 2})[
            "total"
        ]
        == 169
    )
    assert (
        assess(one["slots"], facts, 9, 10, effect={"effect": "bonus", "points": 5})[
            "bonus_after"
        ]
        == 10
    )
    with pytest.raises(ValueError, match="unapproved_effect"):
        assess(one["slots"], facts, 1, 1, effect={"effect": "unspecified"})
