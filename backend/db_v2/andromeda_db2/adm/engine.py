"""Read-only admission queries and independent construction of proposed assignments."""

from collections import Counter, defaultdict
from copy import deepcopy
from datetime import datetime
from itertools import combinations
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

from .assessment import effect_inputs, replay
from .reference.place_aggregation import (
    ALLOWED_SEAT_SEMANTICS,
    AllocationInputError,
    aggregate_places,
)
from .reference.proof import (
    GuardError,
    completeness_proof_digest,
    validate_seat_aggregate_result,
    validate_seat_query,
)
from .selection import deferred, linear

# Stage 03 ADM-008. The reference arithmetic accepts historical input
# formats. The public SDK never infers an allocation type from another field.
_ALLOCATION_TAGS = {
    "seat_semantics": frozenset(ALLOWED_SEAT_SEMANTICS),
    "quantity_semantics": frozenset(
        {
            "official_asserted",
            "computed",
            "aggregated",
            "quota_component",
            "total",
        }
    ),
    "distribution_kind": frozenset(
        {
            "independent",
            "shared_pool",
            "child_allocation",
            "joint_competition",
            "intersecting",
            "unknown",
            "aggregate",
        }
    ),
    "target_scope_type": frozenset(
        {
            "pool",
            "offering",
            "direction",
            "program",
            "program_implementation",
            "campaign",
            "organization",
        }
    ),
}


def _typed_allocations(allocations):
    for allocation in allocations:
        if not isinstance(allocation, dict):
            raise AllocationInputError("allocation must be an object")
        for field, permitted in _ALLOCATION_TAGS.items():
            value = allocation.get(field)
            if not isinstance(value, str) or value not in permitted:
                raise AllocationInputError(f"invalid {field}")
        yield allocation


def seats(allocations, query, relations, *, proof, corpus_checksum, now):
    """No exact result without an independently supplied corpus anchor and a matching proof."""
    try:
        request = validate_seat_query(query)
    except GuardError as exc:
        if "context" not in exc.code:
            raise
        # A bad filter is an explained query result. Invalid query kinds and empty
        # target collections remain input errors.
        # Mirror validate_seat_query: null selects the alias, while false
        # and empty values remain explicit input to the failed validation.
        targets = query.get("target_ids")
        if targets is None:
            targets = query.get("query_targets")
        context = query.get("context")
        return {
            "query_kind": query["query_kind"],
            "query_targets": targets,
            "context": query.get("query_context") if context is None else context,
            "rule_version": "seat-aggregation-v3",
            "status": "invalid_context",
            "aggregation_status": "invalid_context",
            "value": None,
            "lower_bound": None,
            "upper_bound": None,
            "completeness": "invalid_context",
            "coverage_completeness": "invalid_context",
            "union_completeness": "invalid_context",
            "covered_targets": [],
            "missing_targets": list(targets),
            "uncertain_scope": [],
            "included_allocations": [],
            "excluded_allocations": [],
            "reasons": [exc.code],
        }
    result = aggregate_places(
        _typed_allocations(allocations),
        {**query, "target_ids": request["targets"], "context": request["context"]},
        relations,
        proof_scope=proof.get("scope") if isinstance(proof, dict) else None,
    )
    result.update(
        rule_version="seat-aggregation-v3",
        query_targets=request["targets"],
        aggregation_status=result["status"],
        included_allocations=result.get("included", []),
        excluded_allocations=result.get("excluded", []),
        corpus_checksum=corpus_checksum,
    )
    # The arithmetic knows which targets have rows. A non-exact v3 answer
    # cannot attest full coverage from that fact alone. Retain any established
    # partial partition (e.g. AP-26) and the separate union completeness.
    if result["status"] != "exact" and not result["missing_targets"]:
        result.update(
            covered_targets=[],
            missing_targets=sorted(set(request["targets"])),
            coverage_completeness="unknown",
        )
    try:
        if isinstance(proof, dict) and proof:
            result.update(
                completeness_proof_ref=proof.get("id"),
                completeness_proof_digest=completeness_proof_digest(proof),
                completeness_proof=proof,
            )
        if result["status"] == "exact" and now is None:
            raise GuardError("missing_evaluation_time")
        validate_seat_aggregate_result(result, now=now)
    except GuardError as exc:
        if result["status"] != "exact":
            raise
        result.update(
            value=None,
            lower_bound=None,
            upper_bound=None,
            completeness="unknown",
            coverage_completeness="unknown",
            covered_targets=[],
            missing_targets=sorted(set(request["targets"])),
            aggregation_status="indeterminate",
            status="indeterminate",
        )
        result["reasons"] = sorted(set(result.get("reasons", [])) | {exc.code})
    return result


def deadline(
    moment: datetime,
    local: datetime,
    zone: str,
    inclusive: bool | None,
    *,
    fold: int | None = None,
):
    """A missing or ambiguous wall time never implies midnight or the machine zone."""
    if (
        moment.tzinfo is None
        or local is None
        or local.tzinfo is not None
        or not zone
        or type(inclusive) is not bool
    ):
        return "deadline_unknown"
    try:
        tz = ZoneInfo(zone)
    except (ZoneInfoNotFoundError, ValueError):
        return "deadline_unknown"
    instants = set()
    for i in (0, 1):
        instant = local.replace(tzinfo=tz, fold=i).timestamp()
        if datetime.fromtimestamp(instant, tz).replace(
            tzinfo=None
        ) == local and fold in (None, i):
            instants.add(instant)
    if len(instants) != 1:
        return "deadline_unknown"
    limit = instants.pop()
    return (
        "on_time"
        if moment.timestamp() < limit or inclusive and moment.timestamp() == limit
        else "late"
    )


def project(data):
    """Alternative options occupy one slot. Only eligible, complete triples enter the solver."""
    slots = defaultdict(lambda: defaultdict(list))
    for row in data["slots"]:
        slots[row["pool"]][row["slot"]].append(row)
    marks = {(row["event"], row["exam"]): row["score"] for row in data["facts"]}
    funds = {p["id"]: p["fund"] for p in data["pools"]}
    effects, bundles = effect_inputs(data)
    options = []
    for p in data["preferences"]:
        pool = p["pool"]
        key = (p["right_id"], pool, p["basis"])
        effect = effects.get(key, {})
        bundle = bundles.get(key, [])
        extra = (effect.get("points") or 0) + sum(row.get("points", 0) for row in bundle)
        total = min(p["bonus"] + extra, data["bonus"][pool])
        changes = {row["slot"]: row["effect"] for row in bundle if "slot" in row}
        for slot, variants in slots[pool].items():
            if effect.get("effect") == "direct":
                continue
            if slot in changes:
                total += 100 if changes[slot] == "hundred" else 0
                continue
            if effect.get("slot") == slot:
                total += 100 if effect["effect"] == "hundred" else 0
                continue
            passed = [
                mark
                for opt in variants
                if (mark := marks.get((p["event"], opt["exam"]))) is not None
                and mark >= opt["minimum"]
            ]
            if not passed:
                break
            total += max(passed)
        else:
            options.append(
                [
                    p["person"],
                    pool,
                    p["basis"],
                    funds[pool],
                    p["right_id"],
                    total,
                    p["priority"],
                ]
            )
    return sorted(options)


def simulate(snapshot):
    """Use exactly the frozen statements, including non-consenting applicants."""
    data = deepcopy(snapshot["input"])
    data["mode"] = "simulation"
    data["preferences"] = data["all_preferences"]
    data.pop("admissions", None)
    data.pop("needs", None)
    for row in data["statements"]:
        row["consent"] = True
    try:
        result = choose({"input": data, "stamp": "simulation"})
    except ValueError as exc:
        if str(exc) != "missing_result":
            raise
        result = {"status": "missing_result"}
    return {**result, "mode": "simulation", "source_stamp": snapshot["stamp"]}


def _choose_deferred(data, options):
    policy = data["selection"]
    rules = {row["pool"]: row["criteria"] for row in policy["contests"]}
    marks_by_event = defaultdict(list)
    for row in data["facts"]:
        marks_by_event[row["event"]].append((row["exam"], row["score"]))
    marks = {}
    for row in data["preferences"]:
        for exam, score in marks_by_event[row["event"]]:
            marks[row["person"], row["pool"], exam] = score
    funds = {r["id"]: r["capacity"] for r in data["resources"] if r["kind"] == "seat"}
    caps = {p["id"]: min(p["cap"], funds[p["fund"]]) for p in data["pools"]}
    for r in data["limits"]:
        caps[r["pool"]] = min(caps[r["pool"]], r["cap"])
    quotas = {q["id"]: q["hi"] for q in data["quotas"]}
    for row in data["members"]:
        caps[row["pool"]] = min(caps[row["pool"]], quotas[row["quota"]])
    return deferred(options, rules, marks, caps)


def choose(snapshot):
    """Exact grouped subset search. PostgreSQL independently verifies every proposed optimum."""
    data = snapshot["input"]
    if data["readiness"] != "ready":
        return {"status": data["readiness"]}
    if data["policy"] not in {"fill-score-preference-v1", "deferred-acceptance-v1"}:
        return {"status": "unproven"}
    options = project(data)
    if replay(data) != options:
        return {"status": "projection_mismatch"}
    evidence = {"stamp": snapshot["stamp"], "projection": options}
    if data["policy"] == "deferred-acceptance-v1":
        return {**_choose_deferred(data, options), **evidence}
    if len(options) > 16:
        return {**linear(data, options), **evidence}
    cap = {r["id"]: r["capacity"] for r in data["resources"]}
    pools = {p["id"]: p["cap"] for p in data["pools"]}
    bases = {(b["pool"], b["basis"]): b["cap"] for b in data["limits"]}
    members = defaultdict(set)
    for m in data["members"]:
        members[m["quota"]].add((m["pool"], m["basis"]))

    def feasible(rows):
        if len({r[0] for r in rows}) != len(rows):
            return False
        for counts, limits in (
            (Counter(r[1] for r in rows), pools),
            (Counter((r[1], r[2]) for r in rows), bases),
            (Counter(x for r in rows for x in r[3:5] if x is not None), cap),
        ):
            if any(n > limits[key] for key, n in counts.items()):
                return False
        return all(
            q["lo"] <= sum((x[1], x[2]) in members[q["id"]] for x in rows) <= q["hi"]
            for q in data["quotas"]
        )

    for n in range(min(len(options), len({x[0] for x in options})), -1, -1):
        best = None
        plans = []
        for rows in combinations(options, n):
            if not feasible(rows):
                continue
            goal = (sum(r[5] for r in rows), -sum(r[6] for r in rows))
            if best is None or goal > best:
                best = goal
                plans = []
            if goal == best and len(plans) < 2:
                plans.append([r[:3] for r in rows])
        if plans:
            return {
                "status": "candidate" if len(plans) == 1 else "ambiguous",
                "stamp": snapshot["stamp"],
                "projection": options,
                "plan": plans[0],
                "objective": [n, *best],
                "alternatives": plans[1:],
            }
    return {
        "status": "infeasible",
        "stamp": snapshot["stamp"],
        "projection": options,
        "plan": [],
    }
