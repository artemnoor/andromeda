"""Exact linear components and a proposal-based competition policy."""

from collections import Counter, defaultdict, deque
from itertools import permutations

from .network import network


def objective(rows):
    return [len(rows), sum(row[5] for row in rows), -sum(row[6] for row in rows)]


def _assemble(rows):
    return {"status": "candidate", "plan": sorted(row[:3] for row in rows),
            "objective": objective(rows)}


def deferred(rows, rules, marks, caps):
    """Applicants propose in preference order. Only strict decisive comparisons commit."""
    queues = defaultdict(list)
    rankings = {}
    seen = set()
    priorities = set()
    for row in rows:
        person, pool, _, _, _, score, preference = row
        key = (person, pool)
        if key in seen or (person, preference) in priorities:
            return {"status": "unproven", "reason": "ambiguous_preference"}
        seen.add(key)
        priorities.add((person, preference))
        criteria = []
        for field in rules[pool]:
            value = score if field["key"] == "score" else marks.get((person, pool, field["exam"]))
            if value is None:
                return {"status": "unproven", "reason": "missing_criterion"}
            criteria.append(-value if field["direction"] == "desc" else value)
        rankings[key] = tuple(criteria)
        queues[person].append(row)
    initial = _propose(queues, rankings, caps, {})
    if initial.get("reason") != "cutoff_tie":
        return initial
    classes = Counter((key[1], rank) for key, rank in rankings.items())
    tied = sorted(key for key, rank in rankings.items() if classes[key[1], rank] > 1)
    if len(tied) > 5:
        return initial

    # Every strict refinement of the ties is represented by at least one
    # permutation of the eligible alternatives. The bounded proof explores all
    # permutations until it witnesses two different results.
    winner = None
    explored = 0
    for order in permutations(tied):
        explored += 1
        candidate = _propose(queues, rankings, caps, {key: i for i, key in enumerate(order)})
        if winner is None:
            winner = candidate
        elif candidate["plan"] != winner["plan"]:
            return {"status": "ambiguous", "reason": "distinct_stable_maps"}
    return {**winner, "tie_refinements": explored}


def _propose(queues, rankings, caps, refinement):
    queues = {person: sorted(rows, key=lambda row: row[6], reverse=True)
              for person, rows in queues.items()}
    pending = deque(queues)
    holders = defaultdict(list)
    trace = []
    left = sum(map(len, queues.values()))
    while pending:
        touched = set()
        proposed = []
        rejected = []
        for _ in range(len(pending)):
            person = pending.popleft()
            row = queues[person].pop()
            left -= 1
            proposed.append(row[:3])
            holders[row[1]].append(row)
            touched.add(row[1])
        for pool in sorted(touched):
            choices = holders[pool]
            choices.sort(key=lambda row: (*rankings[row[0], row[1]], refinement.get((row[0], row[1]), 0)))
            capacity = caps[pool]
            if not refinement and 0 < capacity < len(choices) and (
                rankings[choices[capacity - 1][0], pool] == rankings[choices[capacity][0], pool]
            ):
                return {"status": "unproven", "reason": "cutoff_tie"}
            pending.extend(row[0] for row in choices[capacity:] if queues[row[0]])
            rejected.extend(row[:3] for row in choices[capacity:])
            del choices[capacity:]
        trace.append([len(trace) + 1, left, len(rejected), sorted(proposed), sorted(rejected)])
    return {**_assemble([row for choices in holders.values() for row in choices]),
            "rounds": len(trace), "trace": trace}


def _components(rows, memberships):
    """Union choices using every constraint that can couple their decisions."""
    parents = list(range(len(rows)))
    seen = {}

    def root(index):
        while parents[index] != index:
            parents[index] = parents[parents[index]]
            index = parents[index]
        return index

    for index, row in enumerate(rows):
        person, pool, basis, fund = row[:4]
        keys = [("person", person), ("pool", pool), ("fund", fund)]
        keys.extend(("quota", q) for q in memberships[pool, basis])
        for key in keys:
            other = seen.setdefault(key, index)
            parents[root(index)] = root(other)
    groups = defaultdict(list)
    for index, row in enumerate(rows):
        groups[root(index)].append(row)
    return list(groups.values())


def _limited_list(data, rows, pair, memberships):
    pool, _ = pair
    caps = [
        next(r["capacity"] for r in data["resources"] if r["id"] == rows[0][3]),
        next(r["cap"] for r in data["pools"] if r["id"] == pool),
        next(r["cap"] for r in data["limits"] if (r["pool"], r["basis"]) == pair),
    ]
    quotas = [q for q in data["quotas"] if q["id"] in memberships[pair]]
    caps.extend(q["hi"] for q in quotas)
    count = min(len(rows), *caps)
    if count < max((q["lo"] for q in quotas), default=0):
        return {"status": "infeasible"}
    order = sorted(rows, key=lambda x: (-x[5], x[6]))
    if 0 < count < len(order) and order[count - 1][5:] == order[count][5:]:
        return {"status": "ambiguous"}
    return _assemble(order[:count])


def _upper_bound(data, rows, memberships):
    """A feasible sum of strict individual maxima attains the group upper bound."""
    by_person = defaultdict(list)
    for row in rows:
        by_person[row[0]].append(row)
    chosen = []
    for choices in by_person.values():
        greatest = max((x[5], -x[6]) for x in choices)
        best = [x for x in choices if (x[5], -x[6]) == greatest]
        if len(best) != 1:
            return None
        chosen.append(best[0])
    counts = Counter()
    for row in chosen:
        counts.update([("pool", row[1]), ("basis", row[1], row[2]), ("fund", row[3])])
        counts.update(("quota", q) for q in memberships[row[1], row[2]])
    bounds = [(("pool", r["id"]), 0, r["cap"]) for r in data["pools"]]
    bounds.extend((("fund", r["id"]), 0, r["capacity"]) for r in data["resources"] if r["kind"] == "seat")
    bounds.extend((("basis", r["pool"], r["basis"]), 0, r["cap"]) for r in data["limits"])
    bounds.extend((("quota", r["id"]), r["lo"], r["hi"]) for r in data["quotas"])
    if all(lo <= counts[key] <= hi for key, lo, hi in bounds):
        return _assemble(chosen)
    return None


def linear(data, options):
    """Solve independent components and certify a class of large connected maps."""
    memberships = defaultdict(set)
    for row in data["members"]:
        memberships[row["pool"], row["basis"]].add(row["quota"])
    pairs = {(r[1], r[2]) for r in options}
    populated = {quota for pair in pairs for quota in memberships[pair]}
    if any(q["lo"] > 0 and q["id"] not in populated for q in data["quotas"]):
        return {"status": "infeasible"}
    groups = _components(options, memberships)
    pools_by_id = {r["id"]: r for r in data["pools"]}
    funds_by_id = {r["id"]: r for r in data["resources"] if r["kind"] == "seat"}
    limits_by_pair = {(r["pool"], r["basis"]): r for r in data["limits"]}
    quotas_by_id = {q["id"]: q for q in data["quotas"]}
    members_by_quota = defaultdict(list)
    for member in data["members"]:
        members_by_quota[member["quota"]].append(member)

    results = []
    for group in groups:
        pairs = {(r[1], r[2]) for r in group}
        quotas = {q for pair in pairs for q in memberships[pair]}
        scoped = {
            "pools": [pools_by_id[p] for p in {p for p, _ in pairs}],
            "limits": [limits_by_pair[pair] for pair in pairs],
            "resources": [funds_by_id[f] for f in {r[3] for r in group}],
            "quotas": [quotas_by_id[q] for q in quotas],
            "members": [m for q in quotas for m in members_by_quota[q]],
        }
        if len(pairs) == 1 and len({r[0] for r in group}) == len(group):
            result = _limited_list(scoped, group, next(iter(pairs)), memberships)
        else:
            result = _upper_bound(scoped, group, memberships) or network(scoped, group)
        results.append(result)
    for terminal in ("infeasible", "unproven", "ambiguous"):
        if any(result["status"] == terminal for result in results):
            return {"status": terminal}
    return {
        "status": "candidate",
        "plan": sorted(choice for result in results for choice in result["plan"]),
        "objective": [sum(result["objective"][index] for result in results) for index in range(3)],
        "components": len(groups),
    }
