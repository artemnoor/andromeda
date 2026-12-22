"""Exercise contract 1.0 known-time queries and reviewed IDN through real roles."""

from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
from dataclasses import replace
from datetime import UTC, date, datetime
from time import monotonic, sleep
from uuid import uuid4

import psycopg
import pytest
from auth_helpers import seed_provenance
from test_0512_legacy import _upgrade
from test_0512_legacy import legacy as legacy  # noqa: PLC0414
from test_adm import Lab, application, manifest, u
from test_adm import lab as lab  # noqa: PLC0414
from test_adm_0019 import (
    CUT,
    END,
    START,
    attest,
    bind,
    delivery,
    load_stream,
    mandate,
    record,
)

from andromeda_db2.adm import catalog_item


def now(lab):
    return lab.editor.connection.execute("SELECT clock_timestamp()").fetchone()[0]


def scenario_identity(lab, *, overlap=False):
    catalog = manifest(lab.org)
    catalog["resources"][0]["capacity"] = catalog["allocations"][0]["quantity"] = 2
    catalog["quotas"][0].update(lo=1, hi=2)
    catalog["bases"][1]["effect"] = "standard"
    lab.setup(catalog)
    mandate(lab)
    first, second = application(501, 6, 90), application(502, 6, 80)
    if not overlap:
        second["preferences"][0].update(pool=u(7), basis=u(27), priority=2)
    entries = []
    for index, row in enumerate((first, second), 1):
        person = row["person"]
        record(lab, "person", person=person)
        values = {**delivery(row), "seq": str(index), "version": str(index),
                  "application": "A" + str(index), "event": "E" + str(index)}
        bind(lab, "application", values["application"], person)
        bind(lab, "event", values["event"], row["event"])
        entries.append(values)
    for index, row in enumerate((first, second), 1):
        rev = lab.reader.read("balance")["revision"]
        assert lab.packet(row, index, rev)["status"] == "accepted"
        link(lab, row, u(600 + index))
    rev = lab.reader.read("balance")["revision"]
    lab.seal(40, 2, rev)
    lab.seal(41, 0, rev + 1)
    attest(lab, 40, entries)
    attest(lab, 41, [])
    return first, second


def link(lab, row, app, *, person=None, predecessor=None):
    return record(
        lab, "application_link", event=row["event"], application=app,
        person=person or row["person"], valid_from=START, valid_to=END, predecessor=predecessor,
    )


def idn(lab, operation, *params):
    decision = seed_provenance(
        lab.db, lab.owner, lab.org["roles"], decision_kind=operation
    )["decision_id"]
    args = (lab.editor.token, lab.owner, *params, decision, datetime.fromisoformat(START), uuid4().hex)
    sql = {
        "merge": "SELECT idn.merge_identity(%s,%s,%s,%s,%s,%s,%s,%s,%s)",
        "split": "SELECT idn.split_identity(%s,%s,%s,%s,%s::uuid[],%s,%s,%s)",
        "unmerge": "SELECT idn.unmerge_identity(%s,%s,%s,%s,%s,%s)",
    }
    return lab.editor.connection.execute(sql[operation], args).fetchone()[0]


def test_catalog_bitemporal_and_release(lab):
    catalog = manifest(lab.org)
    lab.setup(catalog)
    initial_k = now(lab)
    first = lab.editor.query("catalog", valid_on=date(2026, 8, 1), known_at=initial_k)
    assert first["status"] == "ready" and first["value"] == catalog
    assert lab.editor.query("catalog", valid_on=date(2026, 8, 2), known_at=initial_k)["status"] == "unknown"
    with pytest.raises(psycopg.errors.InsufficientPrivilege):
        lab.reader.query("catalog", valid_on=date(2026, 8, 1), known_at=initial_k)
    revised = {"offerings": [], "links": [], "relations": [], **catalog,
               "title": "Amended", "valid_from": "2026-07-01", "valid_to": "2026-09-01"}
    revised["prices"] = [{**catalog["prices"][0], "state": "known", "amount": 425_000.50}]
    prov, raw = lab.evidence(revised)
    altered = catalog_item(revised, raw, prov["observation_id"], prov["decision_id"])
    # The fixture publishes a fresh typed entry. The catalog observation and
    # accepted digest must occur in the same activation as that entry.
    altered = replace(altered, key=altered.key + "-updated")
    lab.writer.write([altered])
    release = lab.publish("ext_adm_catalog", "catalog-new")
    keys = {"observation": prov["observation_id"], "decision": prov["decision_id"]}
    accepted = lab.reviewer.command("catalog_version", "amend", 0, **keys)
    assert accepted["ref"] == str(release)
    assert lab.reviewer.command("catalog_version", "amend", 0, **keys) == accepted
    latest = lab.editor.query("catalog", valid_on=date(2026, 8, 24))
    assert latest["status"] == "ready" and latest["value"]["title"] == "Amended"
    latest_price = lab.reader.query("tuition", u(6), valid_on=date(2026, 8, 24))
    assert latest_price["value"][0]["amount"] == "425000.5"
    old_price = lab.reader.query("tuition", u(6), valid_on=date(2026, 8, 1), known_at=initial_k)
    assert old_price["value"][0]["state"] == "unknown"
    assert lab.editor.query("catalog", valid_on=date(2026, 9, 1))["status"] == "unknown"
    replayed = lab.editor.query("catalog", valid_on=date(2026, 8, 1), known_at=initial_k)
    assert replayed.pop("computed_at") and first.pop("computed_at") and replayed == first
    assert lab.editor.query("catalog", valid_on=date(2026, 8, 1), release=first["release_ref"])["status"] == "stale"
    assert lab.editor.prepare()[1]["status"] == "source_changed"


def test_idn_merge_multiple_applications_and_unmerge(lab):
    first, second = scenario_identity(lab)
    cut = datetime.fromisoformat(CUT)
    before_k = now(lab)
    before = lab.editor.identity(first["event"], valid_at=cut, known_at=before_k)
    assert before["person"] == first["person"]
    kind = "adm_person"
    merged = idn(lab, "merge", kind, first["person"], kind, second["person"])
    merge_k = now(lab)
    current = lab.editor.identity(first["event"], valid_at=cut, known_at=merge_k)
    assert current["person"] == second["person"] and current["application"] == before["application"]
    rev, proposal = lab.editor.prepare()
    assert proposal["status"] == "candidate" and len(proposal["projection"]) == 2
    assert {row[0] for row in proposal["projection"]} == {second["person"]}
    assert len(proposal["plan"]) == 1
    assert lab.editor.certify(proposal)["status"] == "certified"
    dec = seed_provenance(
        lab.db, lab.owner, lab.org["roles"], decision_kind="unmerge"
    )["decision_id"]
    payload = {field: proposal[field] for field in ("projection", "plan", "stamp")}
    pid = lab.editor.connection.info.backend_pid
    with ThreadPoolExecutor(max_workers=1) as pool, lab.db.connect("editor") as changing:
        changing.execute("SELECT pg_advisory_xact_lock(hashtextextended('idn:identity:mutation',0))")
        waiting = pool.submit(lab.editor.command, "commit", "outdated", rev, **payload)
        try:
            until = monotonic() + 8
            while not lab.reader.connection.execute(
                "SELECT EXISTS(SELECT FROM pg_locks WHERE locktype='advisory' AND NOT granted AND pid=%s)",
                (pid,),
            ).fetchone()[0]:
                assert monotonic() < until, "commit did not wait for IDN"
                sleep(0.01)
            changing.execute("SELECT idn.unmerge_identity(%s,%s,%s,%s,%s,%s)", (
                lab.editor.token, lab.owner, merged["change_id"], dec,
                datetime(2026, 7, 1, tzinfo=UTC), "reverse",
            ))
            changing.commit()
        finally:
            changing.rollback()
        assert waiting.result(timeout=10)["status"] == "stale"
    assert lab.editor.identity(first["event"], valid_at=cut, known_at=merge_k) == current
    assert lab.editor.identity(first["event"], valid_at=cut, known_at=now(lab))["person"] == first["person"]
    rev, proposal = lab.editor.prepare()
    issued = lab.editor.commit("current", rev, proposal)
    assert issued["status"] == "published" and len(proposal["plan"]) == 2
    assert lab.editor.read("certificate", issued["certificate"])["snapshot"]["identity"]


def test_idn_split_requires_application_decision(lab):
    first, second = scenario_identity(lab, overlap=True)
    kind = "adm_person"
    idn(lab, "merge", kind, first["person"], kind, second["person"])
    assert lab.editor.prepare()[1]["status"] == "identity_review"
    # Separate scope with an unresolved split on an unrelated source.
    source = u(503)
    record(lab, "person", person=source)
    moved = link(lab, first, u(601), person=source,
                 predecessor=lab.editor.identity(first["event"], valid_at=datetime.fromisoformat(CUT),
                                                 known_at=now(lab))["version"])
    idn(lab, "split", kind, source, [u(504), u(505)])
    current = lab.editor.identity(first["event"], valid_at=datetime.fromisoformat(CUT), known_at=now(lab))
    assert current["status"] == "identity_review" and current["targets"] == [u(504), u(505)]
    assert lab.editor.prepare()[1]["status"] == "identity_review"
    link(lab, first, u(601), person=u(504), predecessor=moved["revision"])
    assert lab.editor.prepare()[1]["status"] == "candidate"


def test_combined_right_agrees_with_sql(lab):
    lab.setup()
    mandate(lab)
    statement = application(101, 7, 90)
    statement["preferences"][0]["bonus"] = 0
    statement["scores"] = [s for s in statement["scores"] if s["exam"] != u(10)]
    attrs = {"right_id": u(4), "pool": u(7), "basis": u(27), "valid_from": START, "valid_to": END}
    with pytest.raises(psycopg.errors.InvalidParameterValue, match="incompatible_slot_effects"):
        record(lab, "benefit_bundle", **attrs, effects=[
            {"effect": "exempt", "slot": 2}, {"effect": "hundred", "slot": 2},
        ])
    assert record(lab, "benefit_bundle", **attrs, effects=[
        {"effect": "exempt", "slot": 2}, {"effect": "hundred", "slot": 1},
        {"effect": "bonus", "points": 7}, {"effect": "bonus", "points": 5},
    ])["status"] == "accepted"
    load_stream(lab, statement)
    rev, plan = lab.editor.prepare()
    assert plan["status"] == "candidate"
    assert plan["objective"] == [1, 200, -1]
    assert lab.editor.certify(plan)["status"] == "certified"
    assert lab.editor.commit("bundle", rev, plan)["status"] == "published"


def test_upgrade_preserves_0019_release_and_registry(legacy):
    _upgrade(legacy.migrator_dsn, legacy.database, "0019_adm_contract")
    with ExitStack() as stack:
        seed = Lab(legacy, stack)
        seed.ready()
        rev, plan = seed.editor.prepare()
        result = seed.editor.commit("previous", rev, plan)
        saved = seed.editor.read("certificate", result["certificate"])
        historical_k = now(seed)
    _upgrade(legacy.migrator_dsn, legacy.database, "head")
    with legacy.connect("editor", autocommit=True) as conn:
        editor = replace(seed.editor, connection=conn)
        assert editor.query("catalog", valid_on=date(2026, 8, 1), known_at=historical_k)["status"] == "ready"
        assert editor.read("certificate", result["certificate"]) == saved
        assert editor.commit("previous", rev, plan) == result
