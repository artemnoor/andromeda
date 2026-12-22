"""Exact allocation for linked lists. No floating-point weights or tie breakers."""

from collections import defaultdict


def network(data, options, *, budget=2_000_000):
    """Keep up to two optimal witnesses per occupancy vector.

    Use basis counts as the sufficient statistic. All other limits are
    linear combinations of those counts, including overlapping quotas.
    Rights are holder-specific and each holder occurs in a single step.
    """
    pairs = sorted({(x[1], x[2]) for x in options})
    idx = {key: i for i, key in enumerate(pairs)}
    people = defaultdict(list)
    for row in options:
        people[row[0]].append(row)
    fund = {p["id"]: p["fund"] for p in data["pools"]}
    groups = []
    for rule in data["limits"]:
        key = (rule["pool"], rule["basis"])
        if key in idx:
            groups.append(((idx[key],), 0, rule["cap"]))
    for p in data["pools"]:
        groups.append(
            (
                tuple(i for i, (pool, _) in enumerate(pairs) if pool == p["id"]),
                0,
                p["cap"],
            )
        )
    for r in data["resources"]:
        if r["kind"] == "seat":
            groups.append(
                (
                    tuple(
                        i for i, (pool, _) in enumerate(pairs) if fund[pool] == r["id"]
                    ),
                    0,
                    r["capacity"],
                )
            )
    members = defaultdict(set)
    for m in data["members"]:
        members[m["quota"]].add((m["pool"], m["basis"]))
    for q in data["quotas"]:
        groups.append(
            (tuple(idx[p] for p in members[q["id"]] if p in idx), q["lo"], q["hi"])
        )
    states = {(0,) * len(pairs): ((0, 0, 0), [()])}
    for _, rows in sorted(people.items()):
        budget -= len(states) * (len(rows) + 1)
        if budget < 0 or len(states) > 25000:
            return {"status": "unproven"}
        nxt = states.copy()
        for counts, (obj, paths) in states.items():
            for row in rows:
                j = idx[(row[1], row[2])]
                vals = counts[:j] + (counts[j] + 1,) + counts[j + 1 :]
                if any(sum(vals[i] for i in indices) > hi for indices, _, hi in groups):
                    continue
                goal = (obj[0] + 1, obj[1] + row[5], obj[2] - row[6])
                if vals in nxt and nxt[vals][0] > goal:
                    continue
                prev = nxt[vals][1] if vals in nxt and nxt[vals][0] == goal else []
                nxt[vals] = (goal, (prev + [p + (tuple(row[:3]),) for p in paths])[:2])
        states = nxt
    best = None
    winners = []
    for counts, (goal, paths) in states.items():
        if any(sum(counts[i] for i in ids) < lo for ids, lo, _ in groups):
            continue
        if best is None or goal > best:
            best = goal
            winners = []
        if goal == best:
            winners = (winners + paths)[:2]
    if not winners:
        return {"status": "infeasible"}
    plans = [[list(triple) for triple in p] for p in winners]
    return {
        "status": "candidate" if len(plans) == 1 else "ambiguous",
        "objective": list(best),
        "plan": plans[0],
        "alternatives": plans[1:],
    }
