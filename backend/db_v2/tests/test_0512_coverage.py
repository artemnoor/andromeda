"""Acceptance tests for bounded selection, partner closure and validation retries."""
from __future__ import annotations

import psycopg
import pytest
from psycopg.types.json import Jsonb
from remediation_helpers import _facts, add_full_dataset, make_org, publish_release
from test_remediation_publication import _decision, _grant_all

from andromeda_db2 import operations_publication as ops


def _set(conn, org, rid, criteria, kind="bounded"):
    return conn.execute(
        "SELECT pub.set_release_coverage(%s,%s::uuid,%s,%s::jsonb)",
        (org["roles"]["editor"]["token"], rid, kind, Jsonb(criteria)),
    ).fetchone()[0]


def _snapshot(db, rid):
    with db.admin() as c:
        return c.execute(
            """SELECT to_jsonb(r), pub.compute_manifest_digest(r.id),
                      (SELECT count(*) FROM pub.release_validation WHERE release_id = r.id)
                 FROM pub.release r WHERE r.id = %s::uuid""",
            (rid,),
        ).fetchone()


def test_nf01_invalid_criteria_are_atomic(db):
    org = make_org(db, "invalid")
    orgs = [org["org_id"]]
    spec = ops.exact_coverage(orgs, [("organization", org["org_version_id"])])
    with db.connect("editor", autocommit=True) as c:
        rid = ops.create_release(c, org["roles"]["editor"]["token"], orgs[0], "academic", "invalid")
        before = _snapshot(db, rid)
        for invalid in (
            {}, None, [], "free text", {"scope_org_ids": orgs, "criteria": "only Program Two"},
            {**spec, "selection": "unknown"}, {**spec, "exclude": spec["entries"]},
            {**spec, "as_of": "infinity"}, {**spec, "scope_org_ids": []},
            {**spec, "scope_org_ids": orgs * 2}, {**spec, "scope_org_ids": [None]},
            {**spec, "entries": spec["entries"] * 2}, {**spec, "entries": {}},
            {**spec, "entries": []}, {**spec, "entries": [None]},
            {**spec, "entries": [{"kind": "organization"}]},
            {**spec, "entries": [{"kind": "organization", "ref": "invalid"}]},
            {**spec, "entries": [{"kind": "program_owner", "ref": org["org_version_id"]}]},
            {**spec, "entries": [{"kind": "unknown", "ref": org["org_version_id"]}]},
        ):
            with pytest.raises((psycopg.errors.CheckViolation, psycopg.errors.ForeignKeyViolation)):
                _set(c, org, rid, invalid)
            assert _snapshot(db, rid) == before
        with pytest.raises(psycopg.errors.CheckViolation):
            _set(c, org, rid, spec, "full")
        assert _snapshot(db, rid) == before
        assert _set(c, org, rid, spec)["coverage_criteria"] == spec


def test_nf01_nf08_exact_set_difference_replay_and_conflict(db):
    org = make_org(db, "exact")
    ds = add_full_dataset(db, org, label="exact", with_extra_program=True)
    desired = [pair for pair in ds["components"] if pair not in ds["components2"]]
    orgs = [org["org_id"]]
    # A complete, independently publishable slice, but not the slice declared.
    wrong = ops.exact_coverage(orgs, ds["components"])
    result = publish_release(db, org, desired, key="different", bounded_criteria=wrong)
    failed = result["validation"]
    assert failed["status"] == "failed" and result["activation"] is None
    assert {f"bounded_coverage_missing:{k}:{v}" for k, v in ds["components2"]} == set(failed["errors"])
    rid = result["release_id"]
    token = org["roles"]["reviewer"]["token"]
    with db.connect("editor", autocommit=True) as ec, db.connect("reviewer", autocommit=True) as rc:
        def validate(key):
            return ops.validate_release(rc, token, rid, result["decision_id"], idempotency_key=key)

        equivalent = ops.exact_coverage(orgs, reversed(ds["components"]))
        equivalent["entries"][0]["ref"] = equivalent["entries"][0]["ref"].upper()
        _set(ec, org, rid, equivalent)
        assert validate("val:different") == failed
        assert _snapshot(db, rid)[2] == 1
        _set(ec, org, rid, ops.exact_coverage(orgs, desired))
        before = _snapshot(db, rid)
        with pytest.raises(psycopg.errors.CheckViolation, match="idempotency_conflict"):
            validate("val:different")
        assert _snapshot(db, rid) == before
        # A new command key cannot extend a prior editorial authorization
        # to a different coverage definition, even when the entries match.
        with pytest.raises(psycopg.errors.CheckViolation, match="release_decision_stale"):
            validate("corrected")
        assert _snapshot(db, rid) == before
        result["decision_id"] = ops.create_decision(
            rc, token, org["org_id"], "publish", "Approve the revised criteria", [rid],
            idempotency_key="approve:corrected",
        )
        passed = validate("corrected")
        assert passed["status"] == "passed"
        assert validate("corrected") == passed
        assert _snapshot(db, rid)[2] == 2
        ops.activate_release(ec, org["roles"]["editor"]["token"], rid, "verified slice")
    other = publish_release(db, org, ds["components"], key="extra",
                            bounded_criteria=ops.exact_coverage(orgs, desired))
    assert other["validation"]["status"] == "failed" and other["activation"] is None
    assert {f"bounded_coverage_unexpected:{k}:{v}" for k, v in ds["components2"]} == set(
        other["validation"]["errors"]
    )


def test_nf03_all_existing_and_declared_organizations_must_authorize(db):
    a, b = make_org(db, "coverage-a"), make_org(db, "coverage-b")
    _grant_all(db, a["org_id"], b["roles"]["editor"]["actor_id"], "edit")
    refs = [("organization", o["org_version_id"]) for o in (a, b)]
    selection = ops.exact_coverage([o["org_id"] for o in (a, b)], refs)
    with db.connect("editor", autocommit=True) as ec:
        rid = ops.create_release(ec, a["roles"]["editor"]["token"], a["org_id"], "academic", "scope")
        before = _snapshot(db, rid)
        with pytest.raises(psycopg.errors.InsufficientPrivilege):
            _set(ec, a, rid, selection)
        assert _snapshot(db, rid) == before
        _set(ec, b, rid, selection)
        before = _snapshot(db, rid)
        with pytest.raises(psycopg.errors.InsufficientPrivilege):
            _set(ec, a, rid, {}, "full")
        decision = _decision(db, a, "publish", "draft-authorization")
        with (
            db.connect("reviewer", autocommit=True) as rc,
            pytest.raises(psycopg.errors.InsufficientPrivilege),
        ):
            ops.validate_release(rc, a["roles"]["reviewer"]["token"], rid, decision)
        assert _snapshot(db, rid) == before
        _set(ec, b, rid, {}, "full")
        ops.add_manifest_entries(ec, b["roles"]["editor"]["token"], rid, refs[1:])
        before = _snapshot(db, rid)
        with pytest.raises(psycopg.errors.InsufficientPrivilege):
            ops.add_manifest_entries(ec, a["roles"]["editor"]["token"], rid, refs[:1])
        assert _snapshot(db, rid) == before
        ops.add_manifest_entries(ec, b["roles"]["editor"]["token"], rid, refs[:1])
        before = _snapshot(db, rid)
        for kind, criteria in (("bounded", selection), ("full", {})):
            with pytest.raises(psycopg.errors.InsufficientPrivilege):
                _set(ec, a, rid, criteria, kind)
            assert _snapshot(db, rid) == before
            assert _set(ec, b, rid, criteria, kind)["coverage_kind"] == kind
            before = _snapshot(db, rid)


def test_nf02_partner_closure_and_sealed_policy(db):
    a, b = make_org(db, "lead"), make_org(db, "partner")
    lead = add_full_dataset(db, a, label="lead")
    for role, permission in (("editor", "edit"), ("importer", "ingest")):
        _grant_all(db, b["org_id"], a["roles"][role]["actor_id"], permission)
    for role, permission in (("editor", "edit"), ("editor", "publish"),
                             ("reviewer", "decide"), ("reader", "read")):
        _grant_all(db, a["org_id"], b["roles"][role]["actor_id"], permission)
    prov = a["prov"]
    with db.connect("editor", autocommit=True) as ec, db.connect("importer", autocommit=True) as ic:
        joint = ec.execute(
            """SELECT prg.create_joint_program(
                p_token=>%s,p_organization_id=>%s::uuid,p_direction_id=>%s::uuid,
                p_name=>'Shared',p_partner_organization_ids=>ARRAY[%s::uuid],
                p_agreement_title=>'Shared agreement',p_document_edition_id=>%s::uuid,
                p_first_admission_year=>2026,p_description=>'fixture',
                p_observation_id=>%s::uuid,p_decision_id=>%s::uuid,p_idempotency_key=>'joint')""",
            (a["roles"]["editor"]["token"], a["org_id"], lead["direction"]["entity_id"],
             b["org_id"], prov["edition_id"], prov["observation_id"], prov["decision_id"]),
        ).fetchone()[0]
        _facts(ic, ec, a["org_id"], a["roles"], prov, "program", joint["entity_id"], joint["version_id"],
               {"name": "Shared", "program_kind": "joint", "first_admission_year": 2026,
                "status": "active"}, "shared")

        tok = a["roles"]["editor"]["token"]
        profile = ec.execute(
            """SELECT prg.create_profile(%s,%s::uuid,%s::uuid,'Joint Profile','JP','known',
                'profile','active',NULL,NULL,false,false,%s::uuid,%s::uuid,'shared-profile')""",
            (tok, a["org_id"], joint["entity_id"], prov["observation_id"], prov["decision_id"]),
        ).fetchone()[0]
        _facts(ic, ec, a["org_id"], a["roles"], prov, "profile", profile["entity_id"],
               profile["version_id"], {"name": "Joint Profile", "profile_code": "JP"}, "profile")
        impl = ec.execute(
            """SELECT prg.create_implementation(%s,%s::uuid,%s::uuid,2026,%s::uuid,
                'очная','known','ru','known',NULL,NULL,NULL,'known',NULL,'unknown',%s::uuid,
                'active',NULL,NULL,false,false,%s::uuid,%s::uuid,'shared-impl')""",
            (tok, a["org_id"], joint["entity_id"], profile["entity_id"], joint["agreement_id"],
             prov["observation_id"], prov["decision_id"]),
        ).fetchone()[0]
        _facts(ic, ec, a["org_id"], a["roles"], prov, "implementation", impl["entity_id"],
               impl["version_id"], {"study_form": "очная", "language": "ru", "admission_year": 2026,
                                    "status": "active"}, "implementation")
        for fn, key in (("add_implementation_unit", "unit"), ("add_implementation_campus", "campus")):
            ec.execute(
                f"""SELECT prg.{fn}(%s,%s::uuid,%s::uuid,%s::uuid,'delivery',NULL,NULL,
                                    false,false,%s::uuid,%s::uuid,%s)""",
                (tok, a["org_id"], impl["entity_id"], lead[key]["entity_id"],
                 prov["observation_id"], prov["decision_id"], fn),
            )

    def snapshot():
        with db.admin() as c:
            refs = [(k, str(v)) for k, v in c.execute(
                "SELECT * FROM pub._required_full_snapshot(%s::uuid,clock_timestamp())", (b["org_id"],)
            )]
        assert len(refs) == len(set(refs))
        assert ("direction", str(lead["direction"]["version_id"])) in refs
        assert ("program", str(lead["program"]["version_id"])) not in refs
        assert ("program", str(joint["version_id"])) in refs
        assert ("profile", str(profile["version_id"])) in refs
        assert ("implementation", str(impl["version_id"])) in refs
        assert ("org_unit", lead["unit"]["version_id"]) in refs
        assert ("campus", lead["campus"]["version_id"]) in refs
        assert ("joint_agreement", str(joint["agreement_version_id"])) in refs
        return refs

    # A policy still requires a university's independent academic data even
    # when all references of the joint program are already closed.
    sparse = publish_release(db, b, snapshot(), key="sparse")
    assert sparse["validation"]["status"] == "failed"
    assert sparse["validation"]["errors"]
    assert all(e.startswith("manifest_incomplete:") for e in sparse["validation"]["errors"])
    add_full_dataset(db, b, label="partner")
    complete = publish_release(db, b, snapshot(), key="partner-full")
    assert complete["validation"]["status"] == "passed", complete["validation"]
    assert complete["activation"]["release_id"] == complete["release_id"]
    with db.connect("reader", autocommit=True) as rc:
        verified = ops.verify_release(rc, b["roles"]["reader"]["token"], complete["release_id"])
        assert verified["valid"] and verified["coverage_verified"]
