"""An effective decision cannot approve evidence observed later, even on the same day."""

from copy import deepcopy
from dataclasses import replace
from datetime import timedelta, timezone
from uuid import uuid4

import psycopg
import pytest
from auth_helpers import seed_provenance
from helpers import run_migrations
from psycopg.types.json import Jsonb
from remediation_helpers import make_org
from test_0512_legacy import _upgrade
from test_0512_legacy import legacy as legacy  # noqa: PLC0414
from test_curriculum_career import ControlAdapter, source
from test_m4_identity_provenance import make_decision
from test_portal import Lab, error
from test_receipt_serialization import accept, snapshot

from andromeda_db2.curriculum import CurriculumClient


def split_basis(db, offset_us=1):
    org = make_org(db, "temporal")
    oid = org["org_id"]
    early = make_decision(db, oid, org["roles"], "accept", "prior")
    with db.admin() as root:
        before = root.execute(
            "SELECT decided_at FROM gov.editorial_decision WHERE id=%s", (early,)
        ).fetchone()[0]
        # Never construct an observation in the database's future.
        root.execute("SELECT pg_sleep(0.005)")
    stamp = (before + timedelta(microseconds=offset_us)).astimezone(
        timezone(timedelta(hours=5, minutes=45))
    )
    prov = seed_provenance(
        db, oid, org["roles"], label="newer", observed_at=stamp.isoformat()
    )
    later = dict(org, prov=prov)
    raw, claim, on_time = snapshot(db, later, "reviewed")
    with db.admin() as root:
        observed, decided = root.execute(
            """SELECT o.observed_at, d.decided_at
                 FROM prv.observation o JOIN gov.editorial_decision d ON d.id=%s
                WHERE o.id=%s""",
            (on_time, prov["observation_id"]),
        ).fetchone()
    assert observed == stamp and observed <= decided
    return later, (raw, claim, early), (raw, claim, on_time)


def designate(db, org, decision):
    oid = org["org_id"]
    with db.connect("editor", autocommit=True) as conn:
        return conn.execute(
            """SELECT core.add_designation(
                  %s,%s,'organization',%s,'Observed name','short','ru',
                  NULL,NULL,false,false,'active',NULL,%s,%s,%s)""",
            (
                org["roles"]["editor"]["token"],
                oid,
                oid,
                org["prov"]["observation_id"],
                decision,
                "time-designation",
            ),
        ).fetchone()[0]


def count_facts(db):
    with db.admin() as conn:
        return conn.execute(
            """SELECT (SELECT count(*) FROM prv.accepted_fact),
                      (SELECT count(*) FROM prv.accepted_fact_claim),
                      (SELECT count(*) FROM core.entity_designation)"""
        ).fetchone()


@pytest.mark.parametrize("route", ["designation", "receipt"])
def test_decision_cannot_approve_later_observation(db, route):
    org, early, valid = split_basis(db)
    before = count_facts(db)

    def perform(basis):
        if route == "designation":
            return designate(db, org, basis[2])
        return accept(db, org, basis, "time-receipt")

    for _ in range(2):
        with pytest.raises(
            psycopg.errors.CheckViolation, match="temporal_order_violation"
        ):
            perform(early)
        assert count_facts(db) == before
    result = perform(valid)
    assert result and perform(valid) == result


@pytest.mark.parametrize("offset_us", [-1, 0])
def test_equal_instant_with_other_offset_is_valid(db, offset_us):
    org, prior, _ = split_basis(db, offset_us)
    assert accept(db, org, prior, "aligned")
    assert designate(db, org, prior[2])


@pytest.mark.parametrize("reverse", [False, True])
def test_every_claim_requires_its_own_chronology(db, reverse):
    org, early, valid = split_basis(db)
    oid = org["org_id"]
    past = seed_provenance(db, oid, org["roles"], label="historical")
    _, other, _ = snapshot(db, dict(org, prov=past), "historical-review")
    claims = [other, early[1]]
    if reverse:
        claims.reverse()

    def attempt(decision):
        with db.connect("editor", autocommit=True) as editor:
            return editor.execute(
                """SELECT prv.accept_fact(
                     %s,%s,'organization',%s,%s,'canonical.snapshot',
                     %s::uuid[],'organization',%s,%s,
                     p_valid_from_open=>true,p_valid_to_open=>true,p_idempotency_key=>'both')""",
                (
                    org["roles"]["editor"]["token"],
                    oid,
                    oid,
                    org["org_version_id"],
                    claims,
                    oid,
                    decision,
                ),
            ).fetchone()[0]

    before = count_facts(db)
    with pytest.raises(psycopg.errors.CheckViolation, match="temporal_order_violation"):
        attempt(early[2])
    assert count_facts(db) == before
    receipt = attempt(valid[2])
    assert attempt(valid[2]) == receipt
    assert count_facts(db) == (before[0] + 1, before[1] + 2, before[2])


@pytest.mark.parametrize("route", ["designation", "receipt"])
def test_upgrade_preserves_inconsistent_0036_for_manual_review(legacy, route):
    _upgrade(legacy.migrator_dsn, legacy.database, "0036_receipt_contract")
    org, early, _ = split_basis(legacy)
    if route == "designation":
        assert designate(legacy, org, early[2])
    else:
        assert accept(legacy, org, early, "old")
    before = count_facts(legacy)
    outcome = run_migrations(legacy.migrator_dsn, legacy.database, "test")
    assert outcome.returncode != 0
    assert "temporal_order_violation" in outcome.stderr
    with legacy.admin() as root:
        assert root.execute(
            "SELECT version_num FROM db2_meta.alembic_version_db2"
        ).fetchone() == ("0036_receipt_contract",)
    assert count_facts(legacy) == before


def test_future_plan_source_rolls_back_without_consuming_command(
    imported_db, imported_base
):
    org = imported_base["organization_id"]
    token = imported_base["roles"]["importer"]["token"]
    with imported_db.admin() as root:
        version, cohort = root.execute(
            "SELECT version_id, admission_year FROM prg.implementation_version "
            "WHERE organization_id=%s LIMIT 1",
            (org,),
        ).fetchone()
        future = root.execute("SELECT clock_timestamp() + interval '1 day'").fetchone()[
            0
        ]
    adapter = ControlAdapter(version, cohort)
    original = source("future")
    with imported_db.connect("importer", autocommit=True) as conn:
        client = CurriculumClient(conn, token, org)
        with pytest.raises(
            psycopg.errors.CheckViolation, match="temporal_order_violation"
        ):
            client.deliver("future", replace(original, observed_at=future), adapter)
        with imported_db.admin() as root:
            assert not root.execute(
                "SELECT 1 FROM cur.document WHERE organization_id=%s", (org,)
            ).fetchone()
        assert client.deliver("future", original, adapter)["status"] == "accepted"


def test_portal_cannot_install_a_source_not_yet_observed(db):
    lab = Lab(db)
    with db.admin() as root:
        future = root.execute("SELECT clock_timestamp() + interval '1 day'").fetchone()[
            0
        ]
    invalid = deepcopy(lab.bound)
    for card in invalid:
        card["source"]["observed_at"] = future.isoformat()
    key = uuid4()
    rejection = lab.importer.stage(lab.org, key, invalid)
    assert rejection["issue"]
    assert lab.importer.stage(lab.org, key, invalid) == dict(rejection, replayed=True)
    error(
        422,
        lab.reviewer.review,
        lab.org,
        key,
        rejection["sha256"],
        "Missing observation",
    )
    error(503, lab.reader.catalog)
    with db.admin() as root:
        assert root.execute("SELECT count(*) FROM portal.card").fetchone() == (0,)
    assert lab.install()


def test_clock_guard_registry_matches_deployed_evidence_pairs(db):
    # A new owner table carrying both links must also enforce their order.
    with db.admin() as root:
        direct = {
            k[0]
            for k in root.execute(
                """SELECT attrelid::regclass::text FROM pg_attribute a
                    JOIN pg_class c ON c.oid=a.attrelid
                    WHERE c.relkind='r' AND NOT a.attisdropped
                      AND a.attname IN ('observation_id','decision_id')
                    GROUP BY attrelid HAVING count(*)=2"""
            )
        }
        active = {
            k[0]
            for k in root.execute(
                """SELECT tgrelid::regclass::text FROM pg_trigger
                    WHERE tgname='evidence_order' AND tgenabled='O'
                      AND tgfoid='prv._check_evidence_order()'::regprocedure"""
            )
        }
        assert len(direct) == 26
        assert active == direct | {
            "prv.accepted_fact_claim",
            "idn.external_identifier",
            "portal.card",
        }
        assert {
            k[0]
            for k in root.execute(
                """SELECT tgrelid::regclass::text FROM pg_trigger
                    WHERE tgname='event_order' AND tgenabled='O'
                      AND tgfoid='prv._check_event_order()'::regprocedure"""
            )
        } == {"pub.publication_event", "portal.release", "cur.document"}


def test_repeat_document_checks_clock_before_deduplicating(db):
    org = make_org(db, "repeat-doc")
    original = source("repeat")
    with db.admin() as root:
        future = root.execute("SELECT clock_timestamp() + interval '1 day'").fetchone()[
            0
        ]
    with db.connect("importer", autocommit=True) as conn:
        client = CurriculumClient(
            conn, org["roles"]["importer"]["token"], org["org_id"]
        )
        initial = client.deliver("first", original)
        assert initial["status"] == "accepted"
        with pytest.raises(
            psycopg.errors.CheckViolation, match="temporal_order_violation"
        ):
            client.deliver("second", replace(original, observed_at=future))
        past = replace(original, observed_at=original.observed_at + timedelta(days=1))
        second = client.deliver("second", past)
        assert (
            second["status"] == "accepted" and second["document"] == initial["document"]
        )
        assert client.deliver("second", past) == dict(second, replayed=True)
    with db.admin() as root:
        assert root.execute("SELECT observed_at FROM cur.document").fetchall() == [
            (original.observed_at,)
        ]
        assert root.execute("SELECT count(*) FROM cur.delivery").fetchone() == (2,)


@pytest.mark.parametrize("zone", ["UTC", "Asia/Kathmandu"])
def test_direct_delivery_requires_zone(db, zone):
    org = make_org(db, "direct")
    original = source("offset")
    with db.connect("importer", autocommit=True) as conn:
        conn.execute("SELECT set_config('TimeZone',%s,false)", (zone,))

        def deliver(key, stamp):
            return conn.execute(
                """SELECT cur.receive(%s,%s,%s,%s,%s,%s)""",
                (
                    org["roles"]["importer"]["token"],
                    org["org_id"],
                    key,
                    Jsonb({**original.metadata(), "observed_at": stamp}),
                    original.payload,
                    Jsonb({"adapter": "evidence-v1", "editions": []}),
                ),
            ).fetchone()[0]

        for date in ("2026-01-01T10:00:00", "2026-01-01", "now", "-infinity", None):
            with pytest.raises(
                psycopg.errors.InvalidParameterValue, match="invalid_observation_time"
            ):
                deliver("direct", date)
        receipt = deliver("direct", "2026-01-01T05:45:00+05:45")
        assert receipt["status"] == "accepted"
        with pytest.raises(
            psycopg.errors.InvalidParameterValue, match="invalid_observation_time"
        ):
            deliver("same", "2026-01-01T00:00:00")
        assert (
            deliver("same", "2026-01-01T00:00:00Z")["document"] == receipt["document"]
        )
    with db.admin() as root:
        assert root.execute("SELECT observed_at FROM cur.document").fetchall() == [
            (original.observed_at,)
        ]


def test_upgrade_preserves_prior_postgres_clock_formats_on_exact_replay(legacy):
    _upgrade(legacy.migrator_dsn, legacy.database, "0036_receipt_contract")
    org = make_org(legacy, "historical-input")

    def submit(stamp, prefix="old-"):
        source_file = source("seen")
        with legacy.connect("importer", autocommit=True) as conn:
            return conn.execute(
                "SELECT cur.receive(%s,%s,%s,%s,%s,%s)",
                (
                    org["roles"]["importer"]["token"],
                    org["org_id"],
                    prefix + stamp,
                    Jsonb({**source_file.metadata(), "observed_at": stamp}),
                    source_file.payload,
                    Jsonb({"adapter": "evidence-v1", "editions": []}),
                ),
            ).fetchone()[0]

    stamps = [
        "2026-01-01 00:00:00+00",
        "2026-01-01 05:45:00+0545",
        "2026-01-01 00:00:00 UTC",
    ]
    legacy_local = "2026-01-01 00:00:00"
    old_commands = [*stamps, legacy_local]
    before = [submit(stamp) for stamp in old_commands]
    assert all(x["status"] == "accepted" and not x["replayed"] for x in before)
    _upgrade(legacy.migrator_dsn, legacy.database, "head")
    assert [submit(stamp) for stamp in old_commands] == [
        dict(x, replayed=True) for x in before
    ]
    with legacy.admin() as root:
        assert root.execute("SELECT count(*) FROM cur.delivery").fetchone() == (
            len(old_commands),
        )
        assert root.execute("SELECT count(*) FROM cur.document").fetchone() == (1,)
    assert all(submit(x, "new-")["document"] == before[0]["document"] for x in stamps)
    with pytest.raises(
        psycopg.errors.InvalidParameterValue, match="invalid_observation_time"
    ):
        submit(legacy_local, "new-")
