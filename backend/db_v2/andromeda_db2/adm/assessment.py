"""Independent replay of the approved, single-route admission policy."""

from collections import defaultdict
from datetime import datetime
from uuid import UUID


def _id(key):
    return str(UUID(str(key)))


def assess(slots, scores, bonus, cap, *, effect=None, bundle=None):
    """Report admission and exact total separately. No persistence of user answers."""
    if any(type(n) is not int or n < 0 for n in (bonus, cap)):
        raise ValueError("invalid_bonus")
    marks = {}
    for row in scores:
        key = _id(row["exam"])
        value = row["score"]
        state = row.get("state", "scored")
        known = state == "scored" and type(value) is int and 0 <= value <= 100
        absent = state == "not_taken" and value is None
        if key in marks or not (known or absent):
            raise ValueError("invalid_attempt")
        marks[key] = value
    buckets = defaultdict(list)
    exams = set()
    ranks = {}
    for option in slots:
        key = _id(option["exam"])
        slot = option["slot"]
        minimum = option["minimum"]
        rank = option["priority"]
        if (
            key in exams
            or type(minimum) is not int
            or not 0 <= minimum <= 100
            or type(rank) is not int
            or rank < 1
            or type(slot) is not int
            or slot < 1
            or ranks.setdefault(slot, rank) != rank
        ):
            raise ValueError("invalid_rule")
        exams.add(key)
        buckets[slot].append((key, marks.get(key), minimum))
    if not buckets or len(set(ranks.values())) != len(buckets):
        raise ValueError("incomplete_rule")
    effect = effect or {}
    kind = effect.get("effect", "quota")
    if kind not in {"quota", "direct", "exempt", "hundred", "bonus"}:
        raise ValueError("unapproved_effect")
    if kind in {"exempt", "hundred"} and effect.get("slot") not in buckets:
        raise ValueError("invalid_slot")
    if kind == "bonus":
        if type(effect.get("points")) is not int or not 0 <= effect["points"] <= 100:
            raise ValueError("invalid_bonus")
        bonus += effect["points"]
    replacements = {}
    if kind in {"hundred", "exempt"}:
        replacements[effect["slot"]] = kind
    if bundle is not None:
        if not bundle or kind not in {"quota", "direct"}:
            raise ValueError("unapproved_effect")
        for rule in bundle:
            add = rule.get("effect")
            if add == "direct" and len(bundle) == 1 and set(rule) == {"effect"}:
                kind = "direct"
            elif add == "bonus" and set(rule) == {"effect", "points"}:
                points = rule["points"]
                if type(points) is not int or not 0 <= points <= 100:
                    raise ValueError("invalid_bonus")
                bonus += points
            elif add in {"hundred", "exempt"} and set(rule) == {"effect", "slot"}:
                position = rule["slot"]
                if type(position) is not int or position not in buckets or position in replacements:
                    raise ValueError("incompatible_slot_effects")
                replacements[position] = add
            else:
                raise ValueError("unapproved_effect")
    contributions = []
    failed = unknown = uncertain = False
    for slot in sorted(buckets, key=ranks.get):
        group = buckets[slot]
        replacement = "direct" if kind == "direct" else replacements.get(slot)
        if replacement:
            contributions.append(
                {
                    "slot": slot,
                    "priority": ranks[slot],
                    "points": 100 if replacement == "hundred" else 0,
                    "reason": replacement,
                    "options": [],
                }
            )
            continue
        best = max((s for _, s, m in group if s is not None and s >= m), default=None)
        missing = any(key not in marks for key, _, _ in group)
        failed |= best is None and not missing
        unknown |= best is None and missing
        uncertain |= missing and best != 100
        contributions.append(
            {
                "slot": slot,
                "priority": ranks[slot],
                "points": None if missing and best != 100 else best,
                "options": [
                    {
                        "exam": key,
                        "mark": mark,
                        "minimum": minimum,
                        "reason": "missing"
                        if key not in marks
                        else "not_taken"
                        if mark is None
                        else "below_minimum"
                        if mark < minimum
                        else "best"
                        if mark == best
                        else "alternative",
                    }
                    for key, mark, minimum in group
                ],
            }
        )
    status = "ineligible" if failed else "indeterminate" if unknown else "eligible"
    total = (
        None
        if failed or uncertain
        else sum(c["points"] for c in contributions) + min(bonus, cap)
    )
    return {
        "status": status,
        "total": total,
        "bonus_before": bonus,
        "bonus_after": min(bonus, cap),
        "contributions": contributions,
    }


def compare(left, right, criteria):
    """Compare two evaluated rows on explicitly ordered, comparable criteria."""
    if (
        not criteria
        or len({key for key, _ in criteria}) != len(criteria)
        or any(direction not in {"asc", "desc"} for _, direction in criteria)
    ):
        raise ValueError("invalid_order")
    for key, direction in criteria:
        x, y = left.get(key), right.get(key)
        if x is None or y is None:
            return "indeterminate"
        if type(x) is not int or type(y) is not int:
            raise ValueError("invalid_scale")
        if x != y:
            return "left" if (x > y) == (direction == "desc") else "right"
    return "tie"


def effective_people(data):
    """Reconstruct temporal bindings independently of the SQL resolver."""
    if not data.get("mandate"):
        return {}
    dead = {b["predecessor"] for b in data["bindings"]}
    live = defaultdict(list)
    for b in data["bindings"]:
        if b["version"] not in dead:
            live[b["channel"], b["kind"], b["external_id"]].append(b)
    events = {}
    deliveries = {(d["channel"], d["seq"]): d for d in data["deliveries"]}
    for (ch, seq, _), j in zip(data["packets"] or [], data["statements"], strict=True):
        when = datetime.fromisoformat(j["occurred_at"])
        targets = {}
        for kind in ("application", "event"):
            raw = deliveries[ch, seq]["external_" + kind]
            matching = [
                b["target"]
                for b in live[ch, kind, raw]
                if datetime.fromisoformat(b["valid_from"])
                <= when
                < datetime.fromisoformat(b["valid_to"])
            ]
            if len(matching) != 1:
                raise ValueError("binding_review")
            targets[kind] = matching[0]
        event = _id(j["event"])
        if (
            targets["event"] != event
            or events.setdefault(event, targets["application"])
            != targets["application"]
        ):
            raise ValueError("binding_review")
    return events


def effect_inputs(data):
    """Resolve reviewed instances for each explicit choice of basis and primary right."""
    rights = {(r["right_id"], r["pool"], r["basis"]): r for r in data.get("rights", [])}
    bundles = {(r["right_id"], r["pool"], r["basis"]): r["effects"]
               for r in data.get("bundles", [])}
    original_rights, original_bundles = rights.copy(), bundles.copy()
    for row in data.get("right_sets", []):
        primary, pool, basis = row["primary_right"], row["pool"], row["basis"]
        combined = []
        for right in [primary, *row["additional"]]:
            key = (right, pool, basis)
            instance = original_rights[key]
            effects = original_bundles.get(key, [
                {name: instance[name] for name in ("effect", "slot", "points")
                 if instance[name] is not None}
            ])
            combined.extend(item for item in effects if item["effect"] != "quota")
        key = (primary, pool, basis)
        rights[key] = {"effect": "quota"}
        if combined:
            bundles[key] = combined
    return rights, bundles


def replay(data):
    """Reconstruct heads and decisions from primary documents, without SQL views."""
    catalog = data["source"]
    people = effective_people(data)
    if "identity" in data:
        people = {}
        for row in data["identity"]:
            successors = defaultdict(set)
            for edge in row["edges"]:
                successors[edge["source"]].add(edge["target"])
            visited = set()
            person = row["anchor"]
            while person in successors:
                options = successors[person]
                if len(options) != 1 or person in visited:
                    raise ValueError("identity_review")
                visited.add(person)
                person = next(iter(options))
            if person is None or row["targets"] != [person]:
                raise ValueError("identity_review")
            people[row["event"]] = person
    packets = {_id(row["event"]): row for row in data["statements"]}
    parents = {_id(key) for row in packets.values() for key in row["parents"]}
    withdrawn = set(data["withdrawn"])
    funds = {_id(p["id"]): _id(p["fund"]) for p in catalog["pools"]}
    caps = {_id(p["pool"]): p["cap"] for p in catalog["routes"]}
    slots = defaultdict(list)
    for rule in catalog["slots"]:
        slots[_id(rule["pool"])].append(rule)
    rows = []
    decisions = []
    needs = []
    effects, bundles = effect_inputs(data)
    sets = {(r["primary_right"], r["pool"], r["basis"]): r["additional"]
            for r in data.get("right_sets", [])}
    instances = {(r["right_id"], r["pool"], r["basis"]): r for r in data.get("rights", [])}
    holders = {r["id"]: r["holder"] for r in data["resources"] if r["kind"] == "right"}
    for key in packets.keys() - parents:
        row = packets[key]
        person = people.get(key, _id(row["person"]))
        for pref in row["preferences"]:
            pool = _id(pref["pool"])
            basis = _id(pref["basis"])
            right = _id(pref["right_id"]) if pref.get("right_id") else None
            prefix = [key, person, row["consent"], pool, basis]
            if person in withdrawn or not row["consent"]:
                decisions.append(
                    [*prefix, "withdrawn" if person in withdrawn else "no_consent"]
                )
                continue
            added = sets.get((right, pool, basis))
            if added is not None:
                when = datetime.fromisoformat(row["occurred_at"])
                for resource in [right, *added]:
                    instance = instances[resource, pool, basis]
                    if holders[resource] != person or not (
                        datetime.fromisoformat(instance["valid_from"])
                        <= when < datetime.fromisoformat(instance["valid_to"])
                    ):
                        return None
            result = assess(
                slots[pool],
                row["scores"],
                pref["bonus"],
                caps[pool],
                effect=effects.get((right, pool, basis)),
                bundle=bundles.get((right, pool, basis)),
            )
            if result["status"] == "ineligible":
                decisions.append([*prefix, "below_minimum"])
                continue
            if result["total"] is None:
                raise ValueError("missing_result")
            decisions.append([*prefix, "eligible"])
            if "needs" in data:
                used_rights = [right, *(added or [])] if right else []
                needs.append([person, pool, basis, [funds[pool], *used_rights]])
            rows.append(
                [
                    person,
                    pool,
                    _id(pref["basis"]),
                    funds[pool],
                    _id(right) if right else None,
                    result["total"],
                    pref["priority"],
                ]
            )
    if "admissions" in data and sorted(decisions) != data["admissions"]:
        return None
    if "needs" in data and sorted(needs) != data["needs"]:
        return None
    return sorted(rows)
