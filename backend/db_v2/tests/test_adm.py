"""ADM end to end using only the isolated DB 2.0 fixtures and role connections."""

import json
from contextlib import ExitStack
from datetime import date
from uuid import UUID, uuid4

import psycopg
import pytest
from auth_helpers import seed_provenance
from extension_approvals import approve_types
from remediation_helpers import add_full_dataset, make_org, publish_release
from test_0512_legacy import _upgrade
from test_0512_legacy import legacy as legacy  # noqa: PLC0414
from test_0513_extensions import _publish

from andromeda_db2 import operations_publication as pub
from andromeda_db2.adm import (
    Admission,
    catalog_item,
    contracts,
    outcome_items,
    read_outcomes,
)
from andromeda_db2.extensions import Writer


def u(i):
    return str(UUID(int=i))


def manifest(org):
    return {
        "id": u(1),
        "owner": org["org_id"],
        "format": "adm-1",
        "year": 2026,
        "level": "bachelor",
        "title": "Test",
        "intake": "main",
        "policy": "fill-score-preference-v1",
        "unresolved": [],
        "closed_group": True,
        "proofs": [
            {
                "task": task,
                "corpus": "a" * 64,
                "reviewed_at": "2026-01-01T00:00:00Z",
                "expires": "2099-01-01T00:00:00Z",
            }
            for task in ("scope", "eligibility", "rank", "seats", "deadline")
        ],
        "stages": [
            {
                "id": u(2),
                "action": "apply",
                "zone": "Europe/Moscow",
                "local_day": "2026-08-01",
                "local_time": "12:00",
                "cutoff": "2026-08-01T09:00:00Z",
                "inclusive": True,
            }
        ],
        "resources": [
            {"id": u(3), "kind": "seat", "reusable": True, "capacity": 1},
            {
                "id": u(4),
                "kind": "right",
                "holder": u(101),
                "reusable": True,
                "capacity": 1,
            },
        ],
        "pools": [
            {
                "id": u(p),
                "fund": u(3),
                "label": str(p),
                "funding": "budget",
                "scope_id": u(5),
                "cap": 1,
            }
            for p in (6, 7)
        ],
        "allocations": [
            {
                "id": u(8),
                "fund": u(3),
                "state": "known",
                "quantity": 1,
                "semantics": "pool_capacity",
                "locator": "1:2:3",
            }
        ],
        "exams": [
            {"id": u(i), "subject": s, "channel": "EGE"}
            for i, s in [(10, "math"), (11, "physics"), (12, "russian"), (13, "it")]
        ],
        "routes": [{"pool": u(p), "route": u(p + 10), "cap": 10} for p in (6, 7)],
        "slots": [
            {"pool": u(p), "slot": n, "exam": u(i), "minimum": 46, "priority": n}
            for p in (6, 7)
            for i, n in [(10, 2), (11, 1), (12, 3), (13, 1)]
        ],
        "bases": [
            {
                "pool": u(p),
                "basis": u(20 + p),
                "effect": "quota" if p == 7 else "standard",
                "cap": 1,
            }
            for p in (6, 7)
        ],
        "prices": [
            {
                "pool": u(6),
                "period": "year",
                "amount": None,
                "currency": "RUB",
                "state": "unknown",
            }
        ],
        "statistics": [
            {
                "pool": u(6),
                "year": 2025,
                "kind": "passing",
                "as_of": "2025-08-01",
                "admitted": 0,
            }
        ],
        "quotas": [{"id": u(31), "lo": 1, "hi": 1}],
        "members": [{"quota": u(31), "pool": u(p), "basis": u(20 + p)} for p in (6, 7)],
        "channels": [
            {
                "id": u(i),
                "sender": org["roles"]["importer"]["actor_id"],
                "epoch": u(i + 10),
            }
            for i in (40, 41)
        ],
    }


def application(person, pool, score):
    return {
        "campaign": u(1),
        "format": "application-1",
        "person": u(person),
        "event": u(person + 100),
        "occurred_at": "2026-08-01T09:00:00Z",
        "parents": [],
        "consent": True,
        "scores": [
            {"exam": u(i), "score": score if i != 13 else 46} for i in (10, 11, 12, 13)
        ],
        "preferences": [
            {
                "pool": u(pool),
                "basis": u(20 + pool),
                "priority": 1,
                "bonus": 12,
                "right_id": u(4) if pool == 7 else None,
            }
        ],
    }


class Lab:
    def __init__(self, db, stack, org=None):
        self.db = db
        with db.admin() as c:
            c.execute("set role andromeda_db2_owner")
            bundle = contracts()
            bundle.install(c)
            # Upgrade tests also seed releases before the 0027 registry exists.
            has_registry = c.execute(
                "SELECT to_regclass('ext.extension_definition') IS NOT NULL"
            ).fetchone()[0]
        self.org = org or make_org(db, "university")
        if has_registry:
            approve_types(db, self.org, *bundle.contracts)
        self.owner = self.org["org_id"]
        roles = self.org["roles"]
        for role in ("editor", "importer", "reviewer", "reader"):
            conn = stack.enter_context(db.connect(role, autocommit=True))
            setattr(self, role, Admission(conn, roles[role]["token"], self.owner, u(1)))
        self.writer = Writer(
            self.owner,
            self.editor.connection,
            self.editor.token,
            self.importer.connection,
            self.importer.token,
        )

    def evidence(self, j):
        raw = json.dumps(j, sort_keys=True)
        return seed_provenance(
            self.db,
            self.owner,
            self.org["roles"],
            label=uuid4().hex,
            payload=raw.encode(),
            raw_value=raw,
        ), raw

    def publish(self, kind, key):
        return _publish(
            self.editor.connection,
            self.reviewer.connection,
            self.org,
            contracts().lookup(kind, 1),
            key,
            date(2026, 8, 1),
        )["release_id"]

    def setup(self, j=None):
        j = manifest(self.org) if j is None else j
        prov, raw = self.evidence(j)
        self.decision = prov["decision_id"]
        item = catalog_item(j, raw, prov["observation_id"], self.decision)
        assert self.writer.write([item])[item.key]["receipts"]
        rel = self.publish("ext_adm_catalog", "catalog")
        result = self.reviewer.command(
            "catalog",
            "load",
            -1,
            decision=self.decision,
            observation=prov["observation_id"],
            release=rel,
        )
        assert result["revision"] == 0

    def packet(self, j, seq, rev, source=40):
        prov, _ = self.evidence(j)
        return self.importer.command(
            "receive",
            "packet-" + str(uuid4()),
            rev,
            observation=prov["observation_id"],
            channel=u(source),
            epoch=u(source + 10),
            seq=seq,
        )

    def seal(self, ch, n, rev):
        return self.reviewer.command(
            "seal",
            "seal-" + str(ch),
            rev,
            channel=u(ch),
            epoch=u(ch + 10),
            last=n,
            decision=self.decision,
        )

    def ready(self):
        self.setup()
        assert self.packet(application(101, 7, 90), 1, 0)["revision"] == 1
        assert self.packet(application(102, 6, 80), 2, 1)["revision"] == 2
        assert self.seal(40, 2, 2)["revision"] == 3
        assert self.editor.prepare()[1]["status"] == "input_gap"
        assert self.seal(41, 0, 3)["revision"] == 4


@pytest.fixture
def lab(db):
    with ExitStack() as stack:
        yield Lab(db, stack)


def test_catalog_on_imported_academic_release(imported_db, imported_base):
    with ExitStack() as stack:
        org = {
            "org_id": str(imported_base["organization_id"]),
            "roles": imported_base["roles"],
        }
        lab = Lab(imported_db, stack, org)
        report = imported_base["report"]
        refs = [(c["kind"], c["ref"]) for c in report["components"]]
        rel = pub.publish_release(
            lab.editor.connection,
            lab.editor.token,
            lab.reviewer.connection,
            lab.reviewer.token,
            lab.owner,
            "academic",
            "adm-base",
            refs,
            source_bundle_digest=report["bundle_digest"],
            activate=True,
            reason="ADM academic linkage",
        )
        assert rel["validation"]["status"] == "passed"
        with imported_db.admin() as c:
            row = c.execute("""
                SELECT i.version_id,d.version_id,i.admission_year,d.level_code,i.study_form
                FROM prg.implementation_version i JOIN prg.program p ON p.id=i.program_id
                JOIN prg.direction_version d ON d.entity_id=p.direction_id
                WHERE i.study_form_status='known' AND i.status='unknown'
                  AND i.joint_agreement_id IS NULL ORDER BY i.version_id LIMIT 1
            """).fetchone()
        assert row and row[3] == "not_stated"
        j = manifest(org)
        j.update(
            academic_release=str(rel["release_id"]),
            year=row[2],
            level=row[3],
            offerings=[
                {
                    "id": u(71),
                    "scope_id": u(5),
                    "implementation": str(row[0]),
                    "direction": str(row[1]),
                    "study_form": row[4],
                }
            ],
            links=[{"offering": u(71), "pool": u(6)}],
        )
        with pytest.raises(
            psycopg.errors.InvalidParameterValue, match="unresolved_catalog"
        ):
            lab.setup(j)


@pytest.mark.parametrize("wrong_form", [False, True])
def test_active_academic_release(lab, wrong_form):
    ds = add_full_dataset(lab.db, lab.org)
    rel = publish_release(lab.db, lab.org, ds["components"], key="adm-academic")
    assert rel["activation"]
    j = manifest(lab.org)
    j.update(
        academic_release=rel["release_id"],
        offerings=[
            {
                "id": u(71),
                "scope_id": u(5),
                "implementation": ds["implementation"]["version_id"],
                "direction": ds["direction"]["version_id"],
                "study_form": "заочная" if wrong_form else "очная",
            }
        ],
        links=[{"offering": u(71), "pool": u(6)}],
    )
    if wrong_form:
        with pytest.raises(
            psycopg.errors.InvalidParameterValue, match="academic_scope_mismatch"
        ):
            lab.setup(j)
    else:
        lab.setup(j)
        assert lab.editor.read("catalog")["offerings"] == j["offerings"]


def test_lifecycle(lab):
    from andromeda_db2.adm import choose

    lab.ready()
    snapshot = lab.editor.read("snapshot")
    snapshot["input"]["statements"][0]["scores"][0]["score"] = 50
    assert choose(snapshot)["status"] == "projection_mismatch"
    e, r = lab.editor, lab.reviewer
    assert lab.reader.read("prices")[0]["amount"] is None
    assert lab.reader.read("statistics")[0]["admitted"] == 0
    rev, plan = e.prepare()
    assert plan["plan"] == [[u(101), u(7), u(27)]]
    assert plan["objective"] == [1, 280, -1]
    assert (
        e.commit("tamper", rev, {**plan, "projection": plan["projection"][:-1]})[
            "status"
        ]
        == "projection_mismatch"
    )
    assert e.commit("wrong", rev, {**plan, "plan": []})["status"] == "not_certified"
    issued = e.commit("issue", rev, plan)
    assert issued["status"] == "published"
    assert set(issued["events"]) == {row["release_code"] for row in e.read("outbox")}
    assert e.commit("issue", rev, plan) == issued
    assert e.commit("issue", rev, {**plan, "plan": []})["status"] == "key_conflict"
    assert e.commit("other", rev, plan)["status"] == "stale"
    assert e.read("certificate", issued["certificate"])["plan"] == plan["plan"]
    d = lab.decision
    r.command("prepare", "first", 5, decision=d, case=u(921))
    old = e.prepare()
    r.command("dispute", "late", 6, decision=d)
    assert e.commit("stale", *old)["status"] == "stale"
    withdrawal = {"decision": d, "person": u(101), "certificate": issued["certificate"]}
    released = r.command("withdraw", "withdraw", 5, **withdrawal)
    assert released["status"] == "released"
    balance = lab.reader.read("balance")
    assert (
        balance["last_commit"] == issued["certificate"]
        and balance["funds"][0]["used"] == 0
    )
    assert balance["deficits"][0]["deficit"] == 1
    assert e.prepare()[1]["status"] == "dispute"
    dec = seed_provenance(lab.db, lab.owner, lab.org["roles"], decision_kind="reject")[
        "decision_id"
    ]
    r.command("dispose", "close", 8, decision=dec, case=u(921), state="rejected")
    r.command("resolve", "cleared", 9, decision=d)
    r.command("prepare", "again", 10, decision=d, case=u(923))
    rev, plan = e.prepare()
    assert plan["plan"] == [[u(102), u(6), u(26)]]
    assert e.commit("successor", rev, plan)["status"] == "published"
    assert r.command("withdraw", "withdraw", 5, **withdrawal) == released
    assert lab.reader.read("balance")["funds"][0]["used"] == 1
    events = e.read("outbox")
    assert len(events) == 6
    prov, _ = lab.evidence(events)
    for i, batch in enumerate((events[:4], events)):
        codes = {row["release_code"] for row in batch}
        expected = outcome_items(
            batch, lab.owner, prov["observation_id"], prov["decision_id"], codes
        )
        items = outcome_items(
            iter(batch), lab.owner, prov["observation_id"], prov["decision_id"], iter(codes)
        )
        assert [item.fields for item in items] == [item.fields for item in expected]
        assert len(items) == len(batch)
        assert lab.writer.write(items) == lab.writer.write(items)
        rel = lab.publish("ext_adm_outcome", f"result-{i}")

        def read(ref):
            return pub.read_release(
                lab.reader.connection, lab.reader.token, ref, exact=True
            )

        response = read(rel)
        state, heads = read_outcomes(response, lab.owner, iter(codes))
        assert state == "ready" and sum(heads.values()) == i
        if not i:
            first, frozen = rel, response["entries"]
    assert read(first)["entries"] == frozen
    row = events[0]
    assert (
        e.command(
            "ack",
            "sent",
            rev,
            code=row["release_code"],
            checksum=row["checksum"],
            recipient=u(81),
            release=rel,
        )["status"]
        == "accepted"
    )
    with lab.db.admin() as c:
        assert c.execute(
            "select used,epoch from adm.resource where id=%s", (u(4),)
        ).fetchone() == (0, 2)
        assert c.execute("select count(*) from adm.ack").fetchone() == (1,)
    assert row["release_code"] not in e.read("pending", u(81))
    assert len(e.read("pending", u(82))) == 6


@pytest.mark.parametrize(
    ("change", "error"),
    [
        (lambda j: j["unresolved"].append("4.1"), "unresolved_catalog"),
        (lambda j: j["slots"][0].update(extra_effect=True), "unsupported_field"),
        (
            lambda j: j["allocations"][0].update(quantity=None, state="unknown"),
            "unproved_capacity",
        ),
        (
            lambda j: j["stages"][0].update(local_time=None, cutoff=None),
            "deadline_unknown",
        ),
        (lambda j: j["slots"][0].update(priority=1), "incomplete_rules"),
        (lambda j: j["proofs"].pop(), "incomplete_proof"),
    ],
)
def test_catalog_is_fail_closed(lab, change, error):
    j = manifest(lab.org)
    change(j)
    with pytest.raises(psycopg.errors.InvalidParameterValue, match=error):
        lab.setup(j)
    with lab.db.admin() as c:
        assert c.execute("select count(*) from adm.campaign").fetchone() == (0,)


def test_guards_and_gaps(lab):
    lab.setup()
    with pytest.raises(
        psycopg.errors.InvalidParameterValue, match="invalid_command_body"
    ):
        lab.reviewer.command(
            "seal",
            "extra",
            0,
            channel=u(40),
            epoch=u(50),
            last=0,
            decision=lab.decision,
            unreviewed=True,
        )
    with pytest.raises(psycopg.errors.InsufficientPrivilege):
        lab.reader.connection.execute("select * from adm.requirement_fact")
    with pytest.raises(psycopg.errors.InsufficientPrivilege):
        lab.editor.connection.execute("update adm.resource set capacity=10")
    with pytest.raises(psycopg.errors.InsufficientPrivilege):
        lab.reader.read("snapshot")
    with pytest.raises(psycopg.errors.InsufficientPrivilege):
        Admission(lab.editor.connection, lab.editor.token, u(300), u(1)).read(
            "snapshot"
        )
    a = application(101, 7, 90)
    a["scores"].pop(0)
    assert lab.packet(a, 2, 0)["revision"] == 1
    with pytest.raises(psycopg.errors.InvalidParameterValue, match="input_gap"):
        lab.seal(40, 2, 1)
    with pytest.raises(psycopg.errors.InvalidParameterValue, match="invalid_right"):
        lab.packet(application(102, 7, 80), 1, 1)
    with pytest.raises(
        psycopg.errors.InvalidParameterValue, match="deadline_violation"
    ):
        lab.packet({**a, "occurred_at": "2026-08-01T09:00:01Z"}, 1, 1)
    assert lab.packet(application(102, 6, 80), 1, 1)["revision"] == 2
    lab.seal(40, 2, 2)
    lab.seal(41, 0, 3)
    assert lab.editor.prepare()[1]["status"] == "missing_result"


def test_mirror_conflict_is_a_durable_dispute(lab):
    lab.setup()
    initial = application(101, 7, 90)
    lab.packet(initial, 1, 0)
    lab.packet(initial, 1, 1, source=41)
    conflict = lab.packet(application(101, 7, 80), 2, 2, source=41)
    assert conflict["status"] == "mirror_conflict" and conflict["observation"]
    lab.seal(40, 1, 3)
    lab.seal(41, 1, 4)
    assert lab.editor.prepare()[1]["status"] == "dispute"
    lab.reviewer.command("resolve", "adjudicate", 5, decision=lab.decision)
    assert len(lab.editor.prepare()[1]["projection"]) == 1


def test_arbiter_merges_all_branches_out_of_order(lab):
    j = manifest(lab.org)
    j["channels"][1]["sender"] = lab.org["roles"]["reviewer"]["actor_id"]
    lab.setup(j)
    parent = application(101, 7, 90)
    a = {**parent, "event": u(401), "parents": [parent["event"]]}
    b = {**a, "event": u(402), "consent": False}
    lab.packet(a, 2, 0)
    lab.packet(b, 3, 1)
    lab.packet(parent, 1, 2)
    lab.seal(40, 3, 3)
    merged = {**a, "event": u(403), "parents": [b["event"], a["event"]]}
    prov, _ = lab.evidence(merged)
    lab.reviewer.command(
        "merge",
        "branches",
        4,
        decision=lab.decision,
        channel=u(41),
        epoch=u(51),
        seq=1,
        observation=prov["observation_id"],
    )
    lab.seal(41, 1, 5)
    assert lab.editor.commit("merged", *lab.editor.prepare())["status"] == "published"


@pytest.mark.parametrize("reason", ["cycle", "parent_gap", "dispute"])
def test_incomplete_or_conflicting_graph(lab, reason):
    lab.setup()
    parent = application(101, 7, 90)
    a = {
        **parent,
        "event": u(401),
        "parents": [] if reason == "dispute" else [parent["event"]],
    }
    lab.packet(a, 1, 0)
    if reason != "parent_gap":
        lab.packet({**parent, "parents": [u(401)] if reason == "cycle" else []}, 2, 1)
    n = 1 if reason == "parent_gap" else 2
    lab.seal(40, n, n)
    lab.seal(41, 0, n + 1)
    assert lab.editor.prepare()[1]["status"] == reason


def test_equal_objective_blocks_allocation(lab):
    lab.setup()
    lab.packet(application(101, 7, 90), 1, 0)
    lab.packet(application(102, 6, 90), 2, 1)
    lab.seal(40, 2, 2)
    lab.seal(41, 0, 3)
    rev, proposal = lab.editor.prepare()
    assert proposal["status"] == "ambiguous"
    assert lab.editor.commit("ambiguous", rev, proposal)["status"] == "ambiguous"
    assert lab.editor.read("outbox") == []


def test_two_writers_and_rollback(lab):
    from concurrent.futures import ThreadPoolExecutor
    from threading import Barrier

    lab.ready()
    rev, proposal = lab.editor.prepare()
    with lab.editor.connection.transaction(force_rollback=True):
        assert lab.editor.commit("aborted", rev, proposal)["status"] == "published"
    assert lab.editor.read("outbox") == []
    gate = Barrier(4, timeout=30)

    def run(i):
        with lab.db.connect("editor", autocommit=True) as conn:
            worker = Admission(conn, lab.editor.token, lab.owner, u(1))
            gate.wait()
            return worker.commit(f"write-{i}", rev, proposal)["status"]

    with ThreadPoolExecutor(4) as pool:
        assert sorted(pool.map(run, range(4))) == [
            "published",
            "stale",
            "stale",
            "stale",
        ]
    assert len(lab.editor.read("outbox")) == 2


def test_non_reusable_right(lab):
    j = manifest(lab.org)
    j["resources"][1]["reusable"] = False
    lab.setup(j)
    lab.packet(application(101, 7, 90), 1, 0)
    lab.packet(application(102, 6, 80), 2, 1)
    lab.seal(40, 2, 2)
    lab.seal(41, 0, 3)
    e = lab.editor
    issued = e.commit("first", *e.prepare())
    lab.reviewer.command(
        "withdraw",
        "back",
        5,
        decision=lab.decision,
        person=u(101),
        certificate=issued["certificate"],
    )
    lab.reviewer.command("prepare", "retry", 6, decision=lab.decision, case=u(555))
    assert e.commit("replace", *e.prepare())["status"] == "right_review"
    assert lab.reader.read("balance")["funds"][0]["used"] == 0
    with lab.db.admin() as conn:
        assert conn.execute(
            "select used from adm.resource where id=%s", (u(4),)
        ).fetchone() == (1,)


def test_ordered_list(lab):
    lab.setup()
    for i in range(17):
        lab.packet(application(i + 200, 6, 60 + i), i + 1, i)
    lab.seal(40, 17, 17)
    lab.seal(41, 0, 18)
    rev, plan = lab.editor.prepare()
    assert plan["plan"] == [[u(216), u(6), u(26)]]
    assert (
        lab.editor.commit("wrong-list", rev, {**plan, "plan": []})["status"]
        == "not_certified"
    )
    issued = lab.editor.commit("list", rev, plan)
    assert issued["objective"] == [1, 238, -1]
    assert (
        lab.editor.read("certificate", issued["certificate"])["algorithm"]
        == "ordered-list-v1"
    )


def test_late_correction_and_empty_reserve(lab):
    lab.setup()
    lab.packet(application(101, 7, 90), 1, 0)
    lab.seal(40, 1, 1)
    lab.seal(41, 0, 2)
    e, r = lab.editor, lab.reviewer
    issued = e.commit("initial", *e.prepare())
    d = lab.decision
    r.command(
        "withdraw",
        "back",
        4,
        decision=d,
        person=u(101),
        certificate=issued["certificate"],
    )
    r.command("prepare", "first", 5, decision=d, case=u(702))
    rev, proposal = e.prepare()
    assert proposal["status"] == "infeasible"
    assert e.commit("gap", rev, proposal)["status"] == "infeasible"
    assert lab.reader.read("balance")["revision"] == 7
    assert lab.reader.read("balance")["deficits"][0]["deficit"] == 1
    dec = seed_provenance(lab.db, lab.owner, lab.org["roles"], decision_kind="resolve")[
        "decision_id"
    ]
    r.command("dispose", "declined", 7, decision=dec, case=u(702), state="superseded")
    r.command("dispute", "late", 8, decision=d)
    prov, _ = lab.evidence(application(102, 6, 85))
    r.command(
        "correct",
        "evidence",
        9,
        channel=u(951),
        epoch=u(952),
        seq=1,
        decision=d,
        observation=prov["observation_id"],
    )
    r.command("resolve", "resolved", 10, decision=d)
    r.command("prepare", "second", 11, decision=d, case=u(703))
    assert e.commit("replacement", *e.prepare())["status"] == "published"
    assert lab.reader.read("balance")["deficits"] == []


def test_transfer(lab):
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
    params = {"from": u(3), "to": u(9), "units": 1, "decision": lab.decision}
    out = lab.reviewer.command("transfer", "phase", 0, **params)
    assert out == lab.reviewer.command("transfer", "phase", 0, **params)
    with pytest.raises(psycopg.errors.CheckViolation):
        lab.reviewer.command("transfer", "excess", 1, **params)
    assert [r["remaining"] for r in lab.reader.read("balance")["funds"]] == [0, 1]


def test_upgrade_preserves_published_0017_catalog(legacy):
    _upgrade(legacy.migrator_dsn, legacy.database, "0017_temporal_basis")
    with ExitStack() as stack:
        before = Lab(legacy, stack)
        j = manifest(before.org)
        prov, raw = before.evidence(j)
        item = catalog_item(j, raw, prov["observation_id"], prov["decision_id"])
        before.writer.write([item])
        rel = before.publish("ext_adm_catalog", "before-upgrade")
        token = before.reader.token
        previous = pub.read_release(before.reader.connection, token, rel, exact=True)
    _upgrade(legacy.migrator_dsn, legacy.database, "head")
    _upgrade(legacy.migrator_dsn, legacy.database, "head")
    with (
        legacy.connect("reader", autocommit=True) as rd,
        legacy.connect("reviewer", autocommit=True) as reviewer,
    ):
        assert pub.read_release(rd, token, rel, exact=True) == previous
        assert pub.verify_release(rd, token, rel)["valid"]
        service = Admission(reviewer, before.reviewer.token, before.owner, u(1))
        assert (
            service.command(
                "catalog",
                "after-upgrade",
                -1,
                decision=prov["decision_id"],
                observation=prov["observation_id"],
                release=rel,
            )["revision"]
            == 0
        )


def test_dump_restore(lab, template_cluster, tmp_path):
    import subprocess

    from test_m6_recovery import _bin, _db_conninfo_with_db

    from andromeda_db2.adm import choose

    lab.ready()
    e = lab.editor
    sent = e.commit("issued", *e.prepare())
    cert = e.read("certificate", sent["certificate"])
    events = e.read("outbox")
    cluster = template_cluster["cluster"]
    new = "andromeda_db2_test_restore_" + uuid4().hex[:12]
    archive = str(tmp_path / "adm.dump")
    subprocess.run(
        [_bin("pg_dump"), "-Fc", "-f", archive, "-d", lab.db.admin_dsn],
        check=True,
        capture_output=True,
        timeout=120,
    )
    with psycopg.connect(cluster.admin_dsn("postgres"), autocommit=True) as c:
        c.execute(f'CREATE DATABASE "{new}" TEMPLATE template0')
        try:
            subprocess.run(
                [
                    _bin("pg_restore"),
                    "--exit-on-error",
                    "-d",
                    cluster.admin_dsn(new),
                    archive,
                ],
                check=True,
                capture_output=True,
                timeout=120,
            )
            with psycopg.connect(cluster.admin_dsn(new)) as audit:
                audit.execute("SET ROLE andromeda_db2_owner")
                audit.execute(
                    "UPDATE db2_meta.environment SET database_name=current_database()"
                )
                assert not audit.execute("""select from adm.resource r where used<>
                   (select coalesce(sum(delta),0) from adm.movement m where m.resource=r.id)""").fetchall()
            with psycopg.connect(
                _db_conninfo_with_db(lab.db.role_dsns["editor"], new), autocommit=True
            ) as ed:
                restored = Admission(ed, e.token, e.owner, e.campaign)
                assert restored.read("outbox") == events
                assert restored.read("certificate", sent["certificate"]) == cert
                assert (
                    choose({"stamp": "replay", "input": cert["snapshot"]})["plan"]
                    == cert["plan"]
                )
        finally:
            c.execute(f'DROP DATABASE "{new}" WITH (FORCE)')
