"""Business time, visibility and historical evidence use different clocks."""

from datetime import date
from uuid import uuid4

import psycopg
import pytest
from remediation_helpers import (
    _facts,
    add_full_dataset,
    make_org,
    publish_release,
)

from andromeda_db2 import operations_publication as pub


def revision(conn, org, ds, kind, prev, year=None):
    oid = org["org_id"]
    eid = oid if kind == "organization" else ds[kind]["entity_id"]
    template = {
        "organization": "core.add_organization_version(%s,%s,%s,%s,'university',null,null,",
        "campus": "core.add_campus_version(%s,%s,%s,%s,'known',null,null,null,null,",
    }[kind]
    return conn.execute(
        "select " + template + "'active',%s,%s,false,false,%s,%s,%s,null)",
        (
            org["roles"]["editor"]["token"],
            oid,
            eid,
            f"term-{year}",
            date(year, 1, 1) if year else None,
            date(year + 1, 1, 1) if year else None,
            prev,
            org["prov"]["observation_id"],
            org["prov"]["decision_id"],
        ),
    ).fetchone()[0]["version_id"]


@pytest.mark.parametrize("kind", ["organization", "campus"])
def test_adjacent_validity_full_and_exact(db, kind):
    org = make_org(db, "terms")
    ds = add_full_dataset(db, org)
    et, rt, reader = (
        org["roles"][role]["token"] for role in ("editor", "reviewer", "reader")
    )
    oid = org["org_id"]
    with (
        db.connect("editor", autocommit=True) as ec,
        db.connect("reviewer", autocommit=True) as rc,
        db.connect("reader") as rd,
    ):
        ec.execute("set time zone 'Pacific/Honolulu'")
        rd.execute("set time zone 'Asia/Tokyo'")
        prev = dict(ds["components"])[kind]
        first = revision(ec, org, ds, kind, prev, 2025)
        second = revision(ec, org, ds, kind, None, 2026)
        with db.connect("importer", autocommit=True) as ic:
            for year, ref in [(2025, first), (2026, second)]:
                name = "official_name" if kind == "organization" else "name"
                _facts(
                    ic,
                    ec,
                    oid,
                    org["roles"],
                    org["prov"],
                    kind,
                    oid if kind == "organization" else ds[kind]["entity_id"],
                    ref,
                    {name: f"term-{year}", "status": "active"},
                    f"receipt-{year}",
                )
        for day, chosen in [(date(2025, 12, 31), first), (date(2026, 1, 1), second)]:
            refs = [(k, chosen if k == kind else v) for k, v in ds["components"]]
            draft = pub.create_release(ec, et, oid, "academic", f"preview-{day}")
            pub.declare_coverage(ec, et, draft, valid_on=day)
            plan = pub.plan_full_release(ec, et, draft)
            assert [(ref, state) for k, ref, state in plan if k == kind] == [
                (chosen, "active")
            ]
            assert {(k, v) for k, v, _ in plan} == set(refs)
            release = pub.publish_release(
                ec, et, rc, rt, oid, "academic", f"term-{day}", refs, valid_on=day
            )
            assert release["validation"]["status"] == "passed", release["validation"][
                "errors"
            ]
            rid = release["release_id"]
            proof = pub.verify_release(rd, reader, rid)
            assert proof["valid"] and proof["snapshot_verified"]
            with db.admin() as c:
                report = c.execute(
                    "select coverage_report from pub.release_validation where release_id=%s",
                    (rid,),
                ).fetchone()[0]
                assert report["valid_on"] == day.isoformat()
                assert (
                    report["unknown_periods"]
                    == sum(state == "unknown" for _, _, state in plan)
                    > 0
                )
        wrong = pub.publish_release(
            ec,
            et,
            rc,
            rt,
            oid,
            "academic",
            "past",
            refs,
            bounded=pub.exact_coverage([oid], refs, valid_on=date(2025, 12, 31)),
        )
        assert any(
            err.startswith(f"bounded_coverage_not_current:{kind}:")
            for err in wrong["validation"]["errors"]
        )


def test_late_commit_and_proof(db):
    org = make_org(db)
    ds = add_full_dataset(db, org)
    with db.connect("editor") as pending:
        revision(pending, org, ds, "organization", org["org_version_id"])
        release = publish_release(db, org, ds["components"], key="pending")
        assert release["activation"]
        rid = release["release_id"]
    with db.admin() as c, db.connect("reader", autocommit=True) as reader:
        token = org["roles"]["reader"]["token"]
        live, sealed = c.execute(
            """select pub._evaluate(r,v.evaluated_at)->'errors',
                    pub._collect_coverage_errors(r.id,v.policy_key,v.policy_version,v.evaluated_at)
                    from pub.release_validation v join pub.release r on r.id=v.release_id
                    where r.id=%s""",
            (rid,),
        ).fetchone()
        assert live and not sealed
        assert pub.verify_release(reader, token, rid)["snapshot_verified"]
        # Simulate storage damage in a disposable clone only.
        with c.transaction():
            c.execute("alter table pub.release_validation disable trigger user")
            c.execute(
                """update pub.release_validation set coverage_report=coverage_report-'selection_digest'
                         where release_id=%s""",
                (rid,),
            )
            c.execute("alter table pub.release_validation enable trigger user")
        c.commit()
        check = pub.verify_release(reader, token, rid)
        assert (
            not check["valid"]
            and not check["snapshot_verified"]
            and "snapshot_proof_mismatch" in check["errors"]
        )


def test_atomic_upload_and_invalid_date(db):
    org = make_org(db)
    token = org["roles"]["editor"]["token"]
    with db.connect("editor", autocommit=True) as ec, db.admin() as c:
        rid = pub.create_release(ec, token, org["org_id"], "academic", "batch")
        with pytest.raises(psycopg.errors.CheckViolation):
            ec.execute(
                """select pub.set_release_coverage(%s,%s,'full','{"valid_on":"2025-02-29"}')""",
                (token, rid),
            )
        with pytest.raises(psycopg.Error):
            pub.add_manifest_entries(
                ec,
                token,
                rid,
                [("organization", org["org_version_id"]), ("campus", str(uuid4()))],
            )
        assert (
            c.execute(
                "select count(*) from pub.release_manifest_entry where release_id=%s",
                (rid,),
            ).fetchone()[0]
            == 0
        )
