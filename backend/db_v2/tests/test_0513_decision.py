"""Release decisions are issued by the reviewer for a specific immutable set."""

from datetime import date
from uuid import uuid4

import psycopg
import pytest
from remediation_helpers import add_full_dataset, make_org, publish_release
from test_0512_legacy import _upgrade
from test_0512_legacy import legacy as legacy  # noqa: PLC0414

from andromeda_db2 import operations_publication as pub


def test_decision_target_set_activation_and_retraction(db):
    org = make_org(db, "approval")
    oid = org["org_id"]
    et, rt, reader = (
        org["roles"][role]["token"] for role in ("editor", "reviewer", "reader")
    )
    refs = add_full_dataset(db, org, label="approval")["components"]
    with (
        db.connect("editor", autocommit=True) as ec,
        db.connect("reviewer", autocommit=True) as rc,
        db.connect("reader", autocommit=True) as rd,
    ):

        def approve(targets, kind="publish", key=None):
            return pub.create_decision(
                rc, rt, oid, kind, "decision", targets, idempotency_key=key
            )

        rid = pub.create_release(ec, et, oid, "academic", "approval")
        other = pub.create_release(ec, et, oid, "academic", "other")
        pub.add_manifest_entries(ec, et, rid, refs[:1])
        early = approve([rid], key="initial")
        assert pub.validate_release(rc, rt, rid, early)["status"] == "failed"
        pub.add_manifest_entries(ec, et, rid, refs[1:])
        assert approve([rid], key="initial") == early
        with pytest.raises(
            psycopg.errors.CheckViolation, match="release_decision_stale"
        ):
            pub.validate_release(rc, rt, rid, early)
        changed = approve([rid])
        pub.declare_coverage(ec, et, rid, valid_on=date(2030, 1, 1))
        with pytest.raises(
            psycopg.errors.CheckViolation, match="release_decision_stale"
        ):
            pub.validate_release(rc, rt, rid, changed)
        for targets in (
            [],
            [other],
            ["other"],
            [other, rid],
            ["unknown"],
            [str(uuid4())],
        ):
            with pytest.raises(psycopg.errors.CheckViolation):
                pub.validate_release(rc, rt, rid, approve(targets))
        with pytest.raises(psycopg.errors.CheckViolation):
            pub.validate_release(rc, rt, rid, approve([rid], "accept"))
        decision = approve([rid])
        assert pub.validate_release(rc, rt, rid, decision)["status"] == "passed"
        pub.activate_release(ec, et, rid, "publish")
        assert pub.verify_release(rd, reader, rid)["valid"]
        for targets in ([other], ["other"], [rid, other], []):
            with pytest.raises(
                psycopg.errors.CheckViolation, match="invalid_retraction_decision"
            ):
                pub.retract_release(
                    ec, et, rid, "withdraw", approve(targets, "retract")
                )
            assert pub.read_active_release(rd, reader, oid, "academic")["id"] == rid
        withdrawal = approve([rid], "retract")
        assert (
            pub.retract_release(ec, et, rid, "withdraw", withdrawal)["status"]
            == "retracted"
        )
        with db.admin() as c:
            assert c.execute(
                "SELECT event_type,decision_id::text FROM pub.publication_event WHERE release_id=%s ORDER BY occurred_at",
                (rid,),
            ).fetchall() == [("published", decision), ("retracted", withdrawal)]


def test_decision_resolution_does_not_cross_scope_or_channel(db):
    a = make_org(db, "issuer")
    b = make_org(db, "foreign")
    oid = a["org_id"]
    et = a["roles"]["editor"]["token"]
    rt = a["roles"]["reviewer"]["token"]
    with (
        db.connect("editor", autocommit=True) as ec,
        db.connect("reviewer", autocommit=True) as rc,
    ):
        foreign = pub.create_release(
            ec, b["roles"]["editor"]["token"], b["org_id"], "academic", "other"
        )
        rid = pub.create_release(ec, et, oid, "academic", "shared")
        pub.create_release(ec, et, oid, "lab", "shared")
        for target in (foreign, str(uuid4()), "shared", rid):
            decision = pub.create_decision(rc, rt, oid, "publish", "approval", [target])
            with db.admin() as c:
                bound = c.execute(
                    "SELECT release_proof IS NOT NULL FROM gov.editorial_decision WHERE id=%s",
                    (decision,),
                ).fetchone()[0]
            assert bound == (target == rid)


def test_decision_upgrade_0011_preserves_attested_release(legacy):
    _upgrade(legacy.migrator_dsn, legacy.database, "0011_hardening")
    org = make_org(legacy, "upgrade-approval")
    refs = add_full_dataset(legacy, org, label="approval")["components"]
    old = publish_release(legacy, org, refs, key="existing", activate=False)
    assert old["validation"]["status"] == "passed"
    oid = org["org_id"]
    et, rt = (org["roles"][role]["token"] for role in ("editor", "reviewer"))
    with (
        legacy.connect("editor", autocommit=True) as ec,
        legacy.connect("reviewer", autocommit=True) as rc,
    ):
        draft = pub.create_release(ec, et, oid, "academic", "draft")
        pub.add_manifest_entries(ec, et, draft, refs)
        legacy_decision = pub.create_decision(
            rc, rt, oid, "publish", "unbound", [draft]
        )
    _upgrade(legacy.migrator_dsn, legacy.database, "head")
    with (
        legacy.connect("editor", autocommit=True) as ec,
        legacy.connect("reviewer", autocommit=True) as rc,
    ):
        pub.activate_release(ec, et, old["release_id"], "preserve")
        with pytest.raises(
            psycopg.errors.CheckViolation, match="invalid_release_decision"
        ):
            pub.validate_release(rc, rt, draft, legacy_decision)
        fresh = pub.create_decision(rc, rt, oid, "publish", "reissue", [draft])
        assert pub.validate_release(rc, rt, draft, fresh)["status"] == "passed"


def test_period_rejects_empty_and_infinite_dates(db):
    org = make_org(db, "period")
    oid = org["org_id"]
    et = org["roles"]["editor"]["token"]
    obs = org["prov"]["observation_id"]
    dec = org["prov"]["decision_id"]
    with db.connect("editor", autocommit=True) as ec:

        def write(start, end):
            return ec.execute(
                """SELECT core.create_campus(%s,%s,'A','known',null,null,null,null,
                'active',%s,%s,false,false,%s,%s,null)""",
                (et, oid, start, end, obs, dec),
            ).fetchone()[0]

        for lo, hi in (
            ("2030-01-01", "2030-01-01"),
            ("-infinity", None),
            (None, "infinity"),
        ):
            with pytest.raises(psycopg.errors.CheckViolation, match="invalid_interval"):
                write(lo, hi)
        assert write("2030-01-01", "2030-01-02")["version_id"]
