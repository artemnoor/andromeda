"""Allocation policy, multiple rights and large exact components in PostgreSQL."""

from contextlib import ExitStack
from dataclasses import replace
from itertools import combinations, product
from random import Random

import psycopg
import pytest
from psycopg.types.json import Jsonb
from test_0512_legacy import _upgrade
from test_0512_legacy import legacy as legacy  # noqa: PLC0414
from test_adm import Lab, application, manifest, u
from test_adm import lab as lab  # noqa: PLC0414
from test_adm_0019 import (
    END,
    START,
    attest,
    bind,
    delivery,
    load_stream,
    mandate,
    record,
)

from andromeda_db2.adm.engine import choose
from andromeda_db2.adm.selection import deferred, linear, objective


def catalog_for(lab, count, cap):
    catalog = manifest(lab.org)
    catalog["quotas"] = []
    catalog["members"] = []
    catalog["resources"] = [
        {"id": u(500 + i), "kind": "seat", "capacity": cap, "reusable": True}
        for i in range(count)
    ]
    catalog["pools"] = [
        {"id": u(6 + i), "fund": u(500 + i), "label": str(i),
         "funding": "budget", "scope_id": u(5), "cap": cap}
        for i in range(count)
    ]
    catalog["allocations"] = [
        {"id": u(1000 + i), "fund": u(500 + i), "state": "known",
         "quantity": cap, "semantics": "pool_capacity", "locator": str(i)}
        for i in range(count)
    ]
    catalog["relations"] = [
        {"a": a["id"], "b": b["id"], "kind": "disjoint"}
        for a, b in combinations(catalog["allocations"], 2)
    ]
    template = [row for row in catalog["slots"] if row["pool"] == u(6)]
    catalog["slots"] = [{**row, "pool": u(6 + i)} for i in range(count) for row in template]
    catalog["routes"] = [{"pool": u(6 + i), "route": u(700 + i), "cap": 10} for i in range(count)]
    catalog["bases"] = [
        {"pool": u(6 + i), "basis": u(20 + 6 + i), "effect": "standard", "cap": cap}
        for i in range(count)
    ]
    return catalog


def ready_packets(lab, packets, *, governed):
    entries = []
    if governed:
        for i, row in enumerate(packets, 1):
            item = {**delivery(row), "seq": str(i), "version": str(i), "application": "a" + str(i),
                    "event": "e" + str(i)}
            bind(lab, "application", item["application"], row["person"])
            bind(lab, "event", item["event"], row["event"])
            entries.append(item)
    rev = lab.reader.read("balance")["revision"]
    for i, row in enumerate(packets, 1):
        assert lab.packet(row, i, rev + i - 1)["status"] == "accepted"
    end = rev + len(packets)
    lab.seal(40, len(packets), end)
    lab.seal(41, 0, end + 1)
    if governed:
        attest(lab, 40, entries)
        attest(lab, 41, [])


def offer(person, pools, mark):
    row = application(person, 6, mark)
    row["preferences"] = [
        {"pool": u(pool), "basis": u(20 + pool), "priority": index, "bonus": 0, "right_id": None}
        for index, pool in enumerate(pools, 1)
    ]
    return row


def test_deferred_policy_is_certified_and_changes_map(lab):
    lab.setup(catalog_for(lab, 2, 1))
    mandate(lab)
    assert record(lab, "selection_policy", method="deferred-acceptance-v1", contests=[
        {"pool": u(6), "criteria": [{"key": "exam", "exam": u(11), "direction": "desc"}]},
        {"pool": u(7), "criteria": [{"key": "score", "direction": "desc"}]},
    ])["status"] == "accepted"
    first, second = offer(201, [6, 7], 90), offer(202, [6, 7], 80)
    next(s for s in second["scores"] if s["exam"] == u(11))["score"] = 95
    ready_packets(lab, [first, second], governed=True)
    rev, proposed = lab.editor.prepare()
    assert proposed["status"] == "candidate"
    assert proposed["plan"] == [[u(201), u(7), u(27)], [u(202), u(6), u(26)]]
    assert proposed["rounds"] == 2
    forged = {**proposed, "plan": [[u(201), u(6), u(26)], [u(202), u(7), u(27)]]}
    assert lab.editor.certify(forged)["status"] == "not_certified"
    proof = lab.editor.certify(proposed)
    assert proof["trace"] == proposed["trace"]
    cert = lab.editor.commit("deferred", rev, proposed)
    assert cert["status"] == "published"
    assert lab.editor.read("certificate", cert["certificate"])["algorithm"] == "deferred-acceptance-v1"
    assert lab.editor.read("allocation", u(201))["policy"] == "deferred-acceptance-v1"


def test_deferred_rejects_foreign_pool_and_holds_tie(lab):
    catalog = catalog_for(lab, 2, 1)
    listed = [{"pool": p["id"], "criteria": [{"key": "score", "direction": "desc"}]}
              for p in catalog["pools"]]
    lab.setup(catalog)
    mandate(lab)
    with pytest.raises(psycopg.errors.InvalidParameterValue, match="invalid_contest_order"):
        record(lab, "selection_policy", method="deferred-acceptance-v1",
               contests=[listed[0], {**listed[1], "pool": u(890)}])
    record(lab, "selection_policy", method="deferred-acceptance-v1", contests=listed)
    rows = [offer(201, [6], 90), offer(202, [6, 7], 90)]
    rows.extend(offer(203 + i, [7], 50 + i) for i in range(4))
    ready_packets(lab, rows, governed=True)
    rev, plan = lab.editor.prepare()
    assert plan["reason"] == "distinct_stable_maps"
    assert lab.editor.certify({**plan, "plan": []})["reason"] == "distinct_stable_maps"
    assert lab.editor.commit("tied", rev, plan)["status"] == "ambiguous"
    assert lab.reader.read("balance")["last_commit"] is None


def test_multiple_rights_are_spent_and_restored_by_their_own_policy(lab):
    j = manifest(lab.org)
    j["resources"].extend([
        {"id": u(91), "kind": "right", "holder": u(101), "reusable": False, "capacity": 1},
        {"id": u(92), "kind": "right", "holder": u(101), "reusable": True, "capacity": 1},
    ])
    lab.setup(j)
    mandate(lab)
    for right, kind, slot, points in [(4, "hundred", 2, None), (91, "bonus", None, 7), (92, "exempt", 1, None)]:
        record(lab, "benefit", right_id=u(right), pool=u(7), basis=u(27), effect=kind,
               slot=slot, points=points, valid_from=START, valid_to=END)
    with pytest.raises(psycopg.errors.InvalidParameterValue, match="incompatible_rights"):
        record(lab, "right_set", primary=u(4), pool=u(7), basis=u(27), additional=[u(91), u(91)])
    record(lab, "right_set", primary=u(4), pool=u(7), basis=u(27), additional=[u(91), u(92)])
    statement = application(101, 7, 90)
    statement["preferences"][0]["bonus"] = 0
    statement["scores"] = [s for s in statement["scores"] if s["exam"] == u(12)]
    load_stream(lab, statement)
    altered = lab.editor.read("snapshot")
    assert altered["input"]["needs"] == [[u(101), u(7), u(27), [u(3), u(4), u(91), u(92)]]]
    altered["input"]["needs"][0][-1].pop()
    assert choose(altered)["status"] == "projection_mismatch"
    rev, plan = lab.editor.prepare()
    assert plan["objective"] == [1, 197, -1]
    result = lab.editor.commit("all-rights", rev, plan)
    assert result["status"] == "published"
    with lab.db.admin() as conn:
        extras = conn.execute("SELECT right_id::text FROM adm.assignment_extra_right ORDER BY right_id").fetchall()
        assert extras == [(u(91),), (u(92),)]
        assert conn.execute("SELECT sum(used) FROM adm.resource WHERE kind='right'").fetchone()[0] == 3
    assert lab.reviewer.command(
        "withdraw", "return-rights", result["revision"], person=u(101),
        certificate=result["certificate"], decision=lab.decision,
    )["status"] == "released"
    with lab.db.admin() as conn:
        balances = conn.execute("SELECT id::text,used,epoch FROM adm.resource WHERE kind='right' ORDER BY id").fetchall()
        assert balances == [(u(4), 0, 2), (u(91), 1, 1), (u(92), 0, 2)]
    assert record(lab, "retain_spend", right_id=u(91), epoch=1, certificate=result["certificate"])["status"] == "accepted"


def test_bulk_fixation_has_one_movement_per_place(lab):
    catalog = catalog_for(lab, 8, 3)
    lab.setup(catalog)
    ready_packets(
        lab, [offer(1000 + i * 10 + j, [6 + i], 60 + j) for i in range(8) for j in range(6)],
        governed=False,
    )
    rev, plan = lab.editor.prepare()
    assert plan["components"] == 8
    proof = lab.editor.certify(plan)
    assert proof["components"] == 8 and proof["objective"][0] == 24
    result = lab.editor.commit("bulk", rev, plan)
    assert result["status"] == "published"
    with lab.db.admin() as conn:
        assert conn.execute("SELECT count(*) FROM adm.assignment").fetchone()[0] == 24
        assert conn.execute("SELECT count(*) FROM adm.movement").fetchone()[0] == 24
        assert conn.execute("SELECT count(*) FROM adm.resource WHERE used=3 AND epoch=3").fetchone()[0] == 8


def test_large_connected_optimum_has_witness(lab):
    j = catalog_for(lab, 40, 100)
    lab.setup(j)
    data = {"pools": j["pools"], "resources": j["resources"], "limits": j["bases"],
            "quotas": [], "members": []}
    options = [
        [u(2000 + i * 100 + person), u(6 + destination), u(26 + destination),
         u(500 + destination), None, score, pref]
        for i in range(40) for person in range(100)
        for destination, score, pref in [(i, 220, 1), ((i + 1) % 40, 200, 2), ((i + 2) % 40, 190, 3)]
    ]
    plan = linear(data, options)
    assert plan["components"] == 1 and len(plan["plan"]) == 4000
    with lab.db.admin() as conn:
        proof = conn.execute("SELECT adm.prove_linear(%s,%s,%s)", (
            lab.editor.campaign, Jsonb(options), Jsonb(plan["plan"]),
        )).fetchone()[0]
        assert proof["component_methods"] == {"upper_bound": 1}
        assert proof["objective"] == plan["objective"]
        forged = plan["plan"][:-1]
        assert conn.execute("SELECT adm.prove_linear(%s,%s,%s)", (
            lab.editor.campaign, Jsonb(options), Jsonb(forged),
        )).fetchone()[0]["status"] == "not_certified"


def test_linear_decomposition_matches_small_exhaustive_search():
    random = Random(260021)
    for _ in range(70):
        caps = [random.randint(1, 3) for _ in range(3)]
        data = {
            "pools": [{"id": i, "cap": caps[i], "fund": i} for i in range(3)],
            "resources": [{"kind": "seat", "id": i, "capacity": caps[i]} for i in range(3)],
            "limits": [{"pool": i, "basis": i, "cap": caps[i]} for i in range(3)],
            "quotas": [{"id": 0, "lo": 1, "hi": 2}],
            "members": [{"pool": i, "basis": i, "quota": 0} for i in (0, 1)],
        }
        groups = [[None, *[
            [p, i, i, i, None, random.randrange(8), random.randrange(1, 4)]
            for i in range(3) if random.random() < 0.6
        ]] for p in range(5)]
        options = [row for g in groups for row in g if row is not None]
        feasible = []
        for candidate in product(*groups):
            rows = [r for r in candidate if r is not None]
            counts = [sum(r[1] == i for r in rows) for i in range(3)]
            if 1 <= sum(counts[:2]) <= 2 and all(a <= b for a, b in zip(counts, caps, strict=True)):
                feasible.append(objective(rows))
        actual = linear(data, options)
        if not feasible:
            assert actual["status"] == "infeasible"
        else:
            best = max(feasible)
            if feasible.count(best) > 1:
                assert actual["status"] == "ambiguous"
            else:
                assert actual["status"] == "candidate" and actual["objective"] == best


def test_deferred_large_tie_requires_more_evidence():
    rows = [[p, 1, 1, 1, None, 100, 1] for p in range(6)]
    result = deferred(rows, {1: [{"key": "score", "direction": "desc"}]}, {}, {1: 2})
    assert result == {"status": "unproven", "reason": "cutoff_tie"}


def test_upgrade_preserves_0020_certificates(legacy):
    _upgrade(legacy.migrator_dsn, legacy.database, "0020_adm_temporal")
    with ExitStack() as stack:
        lab = Lab(legacy, stack)
        lab.ready()
        rev, plan = lab.editor.prepare()
        result = lab.editor.commit("original", rev, plan)
        certificate = lab.editor.read("certificate", result["certificate"])
    _upgrade(legacy.migrator_dsn, legacy.database, "head")
    with legacy.connect("editor", autocommit=True) as conn:
        editor = replace(lab.editor, connection=conn)
        assert editor.read("certificate", result["certificate"]) == certificate
        assert editor.commit("original", rev, plan) == result
