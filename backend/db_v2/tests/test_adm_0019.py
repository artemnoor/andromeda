"""End-to-end admission evidence, including denials through DB 2.0 roles."""

import json
from contextlib import ExitStack
from dataclasses import replace
from hashlib import sha256

import psycopg
import pytest
from test_0512_legacy import _upgrade
from test_0512_legacy import legacy as legacy  # noqa: PLC0414
from test_adm import Lab, application, manifest, u
from test_adm import lab as lab  # noqa: PLC0414

from andromeda_db2.adm import commit_joint, prepare_joint

START = "2026-01-01T00:00:00Z"
END = "2027-01-01T00:00:00Z"
CUT = "2026-08-01T09:00:00Z"


def record(lab, op, **body):
    doc = {"operation": op, "campaign": lab.editor.campaign, **body}
    prov, _ = lab.evidence(doc)
    rev = lab.reader.read("balance")["revision"]
    return (lab.importer if op == "incident" else lab.reviewer).command(
        op,
        op + str(rev),
        rev,
        observation=prov["observation_id"],
        decision=prov["decision_id"],
    )


def mandate(lab, parts=None):
    return record(
        lab,
        "mandate",
        group=u(980),
        members=parts or [u(1)],
        agreement="approved-fixture",
        threshold=5,
        valid_until="2090-01-01T00:00:00Z",
        corpus="a" * 64,
    )


def bind(lab, kind, raw, target, old=None):
    return record(
        lab,
        "bind",
        channel=u(40),
        epoch=u(50),
        kind=kind,
        raw=raw,
        target=target,
        valid_from=START,
        valid_to=END,
        predecessor=old,
    )


def attest(lab, ch, rows):
    return record(
        lab, "attest", channel=u(ch), epoch=u(ch + 10), cutoff=CUT, deliveries=rows
    )


def delivery(j):
    return {
        "seq": "1",
        "application": "001",
        "event": "e1",
        "version": "1",
        "delivered_at": CUT,
        "digest": sha256(json.dumps(j, sort_keys=True).encode()).hexdigest(),
    }


def load_stream(lab, j):
    bind(lab, "application", "001", j["person"])
    bind(lab, "event", "e1", j["event"])
    n = lab.reader.read("balance")["revision"]
    lab.packet(j, 1, n)
    lab.seal(40, 1, n + 1)
    lab.seal(41, 0, n + 2)
    assert lab.editor.prepare()[1]["status"] == "input_gap"
    attest(lab, 40, [delivery(j)])
    attest(lab, 41, [])


def test_governed_cycle(lab):
    lab.setup()
    mandate(lab)
    j = application(101, 7, 90)
    j["scores"] = [x for x in j["scores"] if x["exam"] != u(10)]
    record(
        lab,
        "benefit",
        right_id=u(4),
        pool=u(7),
        basis=u(27),
        effect="hundred",
        slot=2,
        points=None,
        valid_from=START,
        valid_to=END,
    )
    load_stream(lab, j)
    rev, plan = lab.editor.prepare()
    assert plan["objective"] == [1, 290, -1]
    with pytest.raises(psycopg.errors.InsufficientPrivilege):
        lab.reader.read("history", u(40))
    assert (
        lab.editor.command(
            "commit",
            "bypass",
            rev,
            **{x: plan[x] for x in ["plan", "projection", "stamp"]},
        )["status"]
        == "not_certified"
    )
    issued = lab.editor.commit("published", rev, plan)
    assert issued["status"] == "published"
    assert lab.reader.read("public") == {"status": "withheld"}
    assert lab.reader.read("statistics") == []
    assert lab.editor.read("enrollment", u(101)) == {"status": "unknown"}
    record(
        lab,
        "order",
        certificate=issued["certificate"],
        person=u(101),
        outcome="enrolled",
    )
    assert lab.editor.read("enrollment", u(101))["status"] == "enrolled"
    assert lab.editor.read("allocation", u(101))["status"] == "assigned"
    record(lab, "incident", channel=u(40), epoch=u(50), event=u(888))
    assert lab.editor.prepare()[1]["status"] == "dispute"
    assert len(lab.editor.read("attestations")["reports"]) == 1
    assert len(lab.editor.read("envelopes")) == 2


def test_binding_history_and_invalid_delivery(lab):
    lab.setup()
    mandate(lab)
    wrong = bind(lab, "application", "001", u(700))
    with pytest.raises(psycopg.errors.InvalidParameterValue, match="binding_conflict"):
        bind(lab, "application", "001", u(101))
    bind(lab, "application", "1", u(801))
    bind(lab, "application", "001", u(101), wrong["revision"])
    bind(lab, "event", "e1", u(201))
    assert len(lab.editor.read("history", u(40))) == 4
    j = application(101, 6, 75)
    lab.packet(j, 1, 5)
    lab.seal(40, 1, 6)
    lab.seal(41, 0, 7)
    for change in (
        {"event": "1"},
        {"application": "1"},
        {"digest": "b" * 64},
        {"delivered_at": "2026-08-01T09:00:01Z"},
    ):
        with pytest.raises(
            psycopg.errors.InvalidParameterValue, match="untrusted_delivery"
        ):
            attest(lab, 40, [{**delivery(j), **change}])
    attest(lab, 40, [delivery(j)])
    attest(lab, 41, [])
    assert lab.editor.prepare()[1]["status"] == "candidate"


def test_rebuild_corrected_identity(lab):
    lab.setup()
    mandate(lab)
    load_stream(lab, application(101, 6, 79))
    e, r = lab.editor, lab.reviewer
    before = e.commit("first", *e.prepare())
    cert = e.read("certificate", before["certificate"])
    r.command("dispute", "reassign", before["revision"], decision=lab.decision)
    change = bind(lab, "application", "001", u(600), 2)
    assert e.read("allocation", u(101))["status"] == "assigned"
    fixed = r.command("resolve", "accepted", change["revision"], decision=lab.decision)
    r.command(
        "prepare", "replace", fixed["revision"], case=u(980), decision=lab.decision
    )
    rev, plan = e.prepare()
    assert plan["plan"] == [[u(600), u(6), u(26)]]
    assert e.commit("replace", rev, plan)["status"] == "published"
    assert e.read("certificate", before["certificate"]) == cert
    assert e.read("allocation", u(101))["status"] == "unassigned"
    assert e.read("allocation", u(600))["status"] == "assigned"


def test_simulation_has_no_authority(lab):
    from andromeda_db2.adm import choose, simulate

    lab.setup()
    lab.packet({**application(101, 7, 90), "consent": False}, 1, 0)
    lab.packet(application(102, 6, 80), 2, 1)
    lab.seal(40, 2, 2)
    lab.seal(41, 0, 3)
    snap = lab.editor.read("snapshot")
    result = simulate(snap)
    assert result["plan"][0][0] == u(101)
    assert choose(snap)["plan"][0][0] == u(102)
    with pytest.raises(ValueError, match="simulation_only"):
        lab.editor.commit("sim", 4, result)
    assert lab.editor.read("outbox") == []


def test_reviewed_non_reusable_right_stays_spent(lab):
    j = manifest(lab.org)
    j["resources"][1]["reusable"] = False
    lab.setup(j)
    lab.packet(application(101, 7, 90), 1, 0)
    lab.packet(application(102, 6, 80), 2, 1)
    lab.seal(40, 2, 2)
    lab.seal(41, 0, 3)
    e = lab.editor
    issued = e.commit("issued", *e.prepare())
    with pytest.raises(psycopg.errors.InvalidParameterValue, match="invalid_spend"):
        record(
            lab,
            "retain_spend",
            right_id=u(4),
            epoch=1,
            certificate=issued["certificate"],
        )
    lab.reviewer.command(
        "withdraw",
        "back",
        5,
        decision=lab.decision,
        person=u(101),
        certificate=issued["certificate"],
    )
    reviewed = record(
        lab, "retain_spend", right_id=u(4), epoch=1, certificate=issued["certificate"]
    )
    lab.reviewer.command(
        "prepare", "retry", reviewed["revision"], decision=lab.decision, case=u(555)
    )
    assert e.commit("replace", *e.prepare())["status"] == "published"
    assert e.read("allocation", u(102))["status"] == "assigned"
    with lab.db.admin() as c:
        assert c.execute(
            "SELECT used,epoch FROM adm.resource WHERE id=%s", (u(4),)
        ).fetchone() == (1, 1)


def test_phased_transfers_rollback(lab):
    j = manifest(lab.org)
    j["resources"].append({"id": u(9), "kind": "seat", "reusable": True, "capacity": 0})
    j["pools"][1]["fund"] = u(9)
    j["allocations"].append(
        {
            "id": u(18),
            "fund": u(9),
            "quantity": 0,
            "state": "known",
            "semantics": "pool_capacity",
            "locator": "1:2:4",
        }
    )
    j["relations"] = [{"a": u(8), "b": u(18), "kind": "disjoint"}]
    lab.setup(j)
    step = {"phase": 1, "from": u(3), "to": u(9), "units": 1}
    old = lab.reader.read("balance")
    with pytest.raises(psycopg.errors.CheckViolation):
        record(lab, "transfer_batch", steps=[step, {**step, "phase": 2}])
    assert lab.reader.read("balance") == old
    record(
        lab,
        "transfer_batch",
        steps=[step, {"phase": 2, "from": u(9), "to": u(3), "units": 1}],
    )
    assert [r["epoch"] for r in lab.reader.read("balance")["funds"]] == [2, 2]


def test_linked_selection(lab):
    j = manifest(lab.org)
    j["resources"][0]["capacity"] = j["allocations"][0]["quantity"] = 3
    for b in j["bases"]:
        b.update(cap=3, effect="standard")
    for p in j["pools"]:
        p["cap"] = 2
    j["quotas"][0].update(lo=2, hi=3)
    lab.setup(j)
    for i in range(10):
        row = application(200 + i, 6, 60 + i)
        row["preferences"].append(
            {**row["preferences"][0], "pool": u(7), "basis": u(27), "priority": 2 + i}
        )
        lab.packet(row, i + 1, i)
    lab.seal(40, 10, 10)
    lab.seal(41, 0, 11)
    rev, plan = lab.editor.prepare()
    assert plan["plan"] == [
        [u(207), u(7), u(27)],
        [u(208), u(6), u(26)],
        [u(209), u(6), u(26)],
    ]
    assert (
        lab.editor.certify({**plan, "plan": plan["plan"][:-1]})["status"]
        == "not_certified"
    )
    issued = lab.editor.commit("linked", rev, plan)
    assert issued["objective"] == plan["objective"]
    cert = lab.editor.read("certificate", issued["certificate"])
    assert cert["algorithm"] == "counted-states-v1"
    assert cert["snapshot"]["proof"]["states_checked"] > 0


@pytest.mark.parametrize("overlap", ["independent", "same", "tie"])
def test_joint_transaction(db, overlap):
    with ExitStack() as stack:
        first = Lab(db, stack)
        second = Lab(db, stack)
        for role in ("editor", "importer", "reviewer", "reader"):
            setattr(second, role, replace(getattr(second, role), campaign=u(501)))
        for i, org in enumerate([first, second]):
            j = manifest(org.org)
            j["id"] = org.editor.campaign
            j["resources"] = j["resources"][:1]
            j["resources"][0]["id"] = j["allocations"][0]["fund"] = u(5000 + i)
            for p in j["pools"]:
                p["fund"] = u(5000 + i)
            if overlap != "independent":
                j["quotas"][0]["lo"] = 0
            org.setup(j)
            mandate(org, [u(1), u(501)])
            row = application(
                101 + (i if overlap == "independent" else 0),
                6,
                88 - (i if overlap == "same" else 0),
            )
            row["campaign"] = org.editor.campaign
            load_stream(org, row)
        a, b = [(org.editor, *org.editor.prepare()) for org in (first, second)]
        if overlap != "independent":
            with pytest.raises(
                psycopg.errors.InvalidParameterValue, match="joint_choice_conflict"
            ):
                commit_joint(u(604), [a, b])
            solution = prepare_joint([second.editor, first.editor])
            if overlap == "tie":
                assert solution["status"] == "ambiguous"
                assert not first.editor.read("outbox") and not second.editor.read(
                    "outbox"
                )
                return
            assert solution["status"] == "candidate"
            a, b = solution["participants"]
            assert a[2]["plan"] and b[2]["plan"] == []
            with pytest.raises(
                psycopg.errors.InvalidParameterValue, match="joint_not_certified"
            ):
                commit_joint(u(605), [(a[0], a[1], {**a[2], "plan": []}), b])
        with pytest.raises(
            psycopg.errors.InvalidParameterValue, match="joint_required"
        ):
            a[0].commit("single", *a[1:])
        with pytest.raises(
            psycopg.errors.InvalidParameterValue, match="joint_rejected"
        ):
            commit_joint(u(602), [a, (b[0], b[1] - 1, b[2])])
        assert first.editor.read("outbox") == second.editor.read("outbox") == []
        result = commit_joint(u(603), [a, b])
        assert len(result["parts"]) == 2 and result == commit_joint(u(603), [b, a])
        for org in (first, second):
            assert org.editor.read("envelopes")[0]["batch"] == u(603)
            assert org.reader.read("balance")["funds"][0]["used"] == int(
                org is first or overlap == "independent"
            )


def test_query_and_delivery(lab):
    import sqlite3
    from contextlib import closing
    from datetime import date, datetime

    from andromeda_db2.adm import Inbox, delivery_manifest

    lab.ready()
    e = lab.editor
    price = lab.reader.query("tuition", u(6), valid_on=date(2026, 8, 1))
    assert price["status"] == "ready" and price["value"][0]["state"] == "unknown"
    assert lab.reader.query("balance", release=u(10))["status"] == "stale"
    assert lab.reader.query("deadline", u(2))["value"]["zone"] == "Europe/Moscow"
    issue = e.commit("issued", *e.prepare())
    lab.reviewer.command(
        "withdraw",
        "back",
        5,
        decision=lab.decision,
        person=u(101),
        certificate=issue["certificate"],
    )
    assert (
        lab.reader.query("balance", known_at=datetime.fromisoformat(price["K"]))[
            "status"
        ]
        == "stale"
    )
    initial, change = e.read("envelopes")[:2], e.read("envelopes")[2:]
    first, second = initial[0]["batch"], change[0]["batch"]
    m1, m2 = delivery_manifest(initial), delivery_manifest(change)
    with closing(sqlite3.connect(":memory:")) as db:
        receiver = Inbox(db, "reader", lambda who, owners: owners == {lab.owner})
        assert receiver.accept(second, m2, change) == "pending"
        assert receiver.accept(first, m1, initial[:1]) == "pending"
        assert not db.execute("SELECT * FROM current_head").fetchall()
        assert receiver.accept(first, m1, initial[1:]) == "applied"
        assert receiver.accept(second, m2, []) == "applied"
        assert receiver.accept(first, m1, initial) == "duplicate"
        assert db.execute("SELECT sum(seats) FROM current_head").fetchone() == (0,)
        assert (
            receiver.accept(first, m1, [{**initial[0], "stream": u(2000)}])
            == "quarantine"
        )
        assert db.execute("SELECT count(*) FROM processed").fetchone() == (2,)


def test_preserve_0018(legacy):
    _upgrade(legacy.migrator_dsn, legacy.database, "0018_admission")
    with ExitStack() as stack:
        seed = Lab(legacy, stack)
        seed.ready()
        rev, plan = seed.editor.prepare()
        result = seed.editor.command(
            "commit",
            "legacy",
            rev,
            **{k: plan[k] for k in ("plan", "projection", "stamp")},
        )
        before = seed.editor.read("certificate", result["certificate"])
        events = seed.editor.read("outbox")
    _upgrade(legacy.migrator_dsn, legacy.database, "head")
    with legacy.connect("editor", autocommit=True) as conn:
        ed = replace(seed.editor, connection=conn)
        assert before == ed.read("certificate", result["certificate"])
        assert ed.read("outbox") == events
        assert ed.commit("legacy", rev, plan) == result
