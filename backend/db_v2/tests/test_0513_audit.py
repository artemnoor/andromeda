"""Stage 05.1.3 review regressions using ordinary application connections."""

import psycopg
import pytest
from remediation_helpers import _facts, add_full_dataset, make_org, publish_release
from test_0512_legacy import _upgrade
from test_0512_legacy import legacy as legacy  # noqa: PLC0414 - re-export the fixture
from test_remediation_publication import _grant_all

from andromeda_db2 import operations_publication as pub


def _sealed(reader, token, release):
    proof = pub.verify_release(reader, token, release)
    assert proof["valid"] and proof["snapshot_verified"], proof["errors"]
    return pub.read_release(reader, token, release)["entries"]


def test_retraction_preserves_published_relation(db):
    org = make_org(db, "retro")
    ds = add_full_dataset(db, org, label="full")
    rid = publish_release(db, org, ds["components"], key="rel")["release_id"]
    with (
        db.connect("editor", autocommit=True) as ec,
        db.connect("reader", autocommit=True) as rc,
    ):
        tok = org["roles"]["reader"]["token"]
        old = _sealed(rc, tok, rid)
        ec.execute(
            "select core.retract_org_relation(%s,%s,%s)",
            (org["roles"]["editor"]["token"], org["org_id"], ds["org_relation_id"]),
        )
        assert old == _sealed(rc, tok, rid)


def _joint(db, start=None, end=None):
    a, b = make_org(db, "lead"), make_org(db, "partner")
    lead = add_full_dataset(db, a, label="lead")
    for role, permission in (("editor", "edit"), ("importer", "ingest")):
        _grant_all(db, b["org_id"], a["roles"][role]["actor_id"], permission)
    prov = a["prov"]
    with db.connect("editor", autocommit=True) as ec:
        capture = ec.execute("select clock_timestamp()").fetchone()[0]
        joint = ec.execute(
            """SELECT prg.create_joint_program(
                p_token=>%s,p_organization_id=>%s::uuid,p_direction_id=>%s::uuid,
                p_name=>'Shared',p_partner_organization_ids=>ARRAY[%s::uuid],
                p_agreement_title=>'Shared agreement',p_document_edition_id=>%s::uuid,
                p_valid_from=>%s, p_valid_to=>%s,
                p_first_admission_year=>2026,p_description=>'fixture',
                p_observation_id=>%s::uuid,p_decision_id=>%s::uuid,p_idempotency_key=>'joint')""",
            (
                a["roles"]["editor"]["token"],
                a["org_id"],
                lead["direction"]["entity_id"],
                b["org_id"],
                prov["edition_id"],
                start,
                end,
                prov["observation_id"],
                prov["decision_id"],
            ),
        ).fetchone()[0]

    return a, b, joint, capture


def test_missing_partner_diagnostics_require_authority(db):
    a, b, _, _ = _joint(db)
    for org in (a, b):
        with (
            db.connect("editor", autocommit=True) as ec,
            db.connect("reviewer", autocommit=True) as rc,
        ):
            tok = org["roles"]["editor"]["token"]
            rev = org["roles"]["reviewer"]["token"]
            rid = pub.create_release(ec, tok, org["org_id"], "academic", "diagnostics")
            dec = pub.create_decision(
                rc, rev, org["org_id"], "publish", "scope", ["diagnostics"]
            )
            with pytest.raises(psycopg.errors.InsufficientPrivilege):
                pub.validate_release(rc, rev, rid, dec)
            if org is b:
                with pytest.raises(psycopg.errors.InsufficientPrivilege):
                    pub.plan_full_release(ec, tok, rid)
            with db.admin() as c:
                assert not c.execute(
                    "select 1 from pub.release_validation where release_id=%s", (rid,)
                ).fetchone()


def test_late_role_preserves_published_agreement(db):
    a, b, joint, capture = _joint(db)
    for role, permission in (
        ("editor", "edit"),
        ("editor", "publish"),
        ("reviewer", "decide"),
        ("reader", "read"),
    ):
        _grant_all(db, a["org_id"], b["roles"][role]["actor_id"], permission)
    prov = a["prov"]
    with (
        db.connect("editor", autocommit=True) as ec,
        db.connect("importer", autocommit=True) as ic,
    ):
        _facts(
            ic,
            ec,
            a["org_id"],
            a["roles"],
            prov,
            "program",
            joint["entity_id"],
            joint["version_id"],
            {
                "name": "Shared",
                "program_kind": "joint",
                "first_admission_year": 2026,
                "status": "active",
            },
            "shared",
        )
    add_full_dataset(db, b, label="partner")
    with db.admin() as c:
        refs = [
            (k, str(v))
            for k, v in c.execute(
                "select * from pub._required_full_snapshot(%s,clock_timestamp())",
                (b["org_id"],),
            )
        ]
    assert ("joint_agreement", str(joint["agreement_version_id"])) in refs
    release = publish_release(db, b, refs, key="joint")
    assert release["activation"], release["validation"]["errors"]
    tok = b["roles"]["reader"]["token"]
    with (
        db.connect("reader", autocommit=True) as rc,
        db.connect("editor", autocommit=True) as ec,
    ):
        old = _sealed(rc, tok, release["release_id"])
        ec.execute(
            """select core.add_joint_agreement_participant(%s,%s,%s,%s,'awarding','certificate',NULL,NULL,false,false,%s,%s,'late',%s)""",
            (
                a["roles"]["editor"]["token"],
                a["org_id"],
                joint["agreement_id"],
                b["org_id"],
                prov["observation_id"],
                prov["decision_id"],
                capture,
            ),
        )
        assert old == _sealed(rc, tok, release["release_id"])


def test_unrelated_direction_cannot_invalidate_implementation(db):
    org = make_org(db, "time")
    ds = add_full_dataset(db, org, label="full")
    oid = org["org_id"]
    roles = org["roles"]
    prov = org["prov"]
    with (
        db.connect("editor", autocommit=True) as ec,
        db.connect("importer", autocommit=True) as ic,
        db.connect("reviewer", autocommit=True) as rc,
    ):
        tok = roles["editor"]["token"]
        rev = roles["reviewer"]["token"]
        d = ec.execute(
            """SELECT prg.create_direction(%s,%s::uuid,'bachelor','02.03.02','Second Direction',
                  NULL,NULL,'active','2023-01-01','2025-01-01',false,false,%s::uuid,%s::uuid,'extra')""",
            (tok, oid, prov["observation_id"], prov["decision_id"]),
        ).fetchone()[0]
        _facts(
            ic,
            ec,
            oid,
            roles,
            prov,
            "direction",
            d["entity_id"],
            d["version_id"],
            {
                "official_code": "02.03.02",
                "name": "Second Direction",
                "status": "active",
            },
            "second",
        )
        release = pub.create_release(ec, tok, oid, "academic", "past")
        ec.execute(
            """select pub.set_release_coverage(%s,%s,'full','{"valid_on":"2024-06-01"}')""",
            (tok, release),
        )
        pub.add_manifest_entries(
            ec, tok, release, ds["components"] + [("direction", d["version_id"])]
        )
        dec = pub.create_decision(rc, rev, oid, "publish", "time", ["past"])
        result = pub.validate_release(rc, rev, release, dec)
        assert result["status"] == "passed", result["errors"]


def test_0008_taxonomy_original_writer_zone(legacy):
    _upgrade(legacy.migrator_dsn, legacy.database, "0008_quarantine")
    org = make_org(legacy, "tz")
    ds = add_full_dataset(legacy, org, label="tz")
    tok = org["roles"]["editor"]["token"]
    read = org["roles"]["reader"]["token"]
    rev = org["roles"]["reviewer"]["token"]
    with (
        legacy.connect("editor", autocommit=True) as ec,
        legacy.connect("reviewer", autocommit=True) as rc,
        legacy.connect("reader", autocommit=True) as rd,
    ):
        for c in (ec, rc, rd):
            c.execute("set timezone='Pacific/Honolulu'")
        release = pub.create_release(ec, tok, org["org_id"], "academic", "past")
        pub.add_manifest_entries(ec, tok, release, ds["components"])
        dec = pub.create_decision(rc, rev, org["org_id"], "publish", "time", ["past"])
        val = pub.validate_release(rc, rev, release, dec)
        assert val["status"] == "passed"
        assert pub.verify_release(rd, read, release)["valid"]
    _upgrade(legacy.migrator_dsn, legacy.database, "head")
    with legacy.connect("reader", autocommit=True) as rd:
        rd.execute("set timezone='Pacific/Honolulu'")
        result = pub.verify_release(rd, read, release)
        assert result["valid"] and not result["snapshot_verified"]
        assert val["manifest_digest"] == result["manifest_digest"]
        rd.execute("set timezone='UTC'")
        with rd.transaction():
            check = pub.verify_in_writer_zone(rd, read, release, "Pacific/Honolulu")
            assert check["verification"] == result
            assert not pub.verify_in_writer_zone(rd, read, release, "UTC")[
                "verification"
            ]["valid"]
            with pytest.raises(ValueError):
                pub.verify_in_writer_zone(rd, read, release, "Unknown/Zone")
            assert rd.execute("show timezone").fetchone()[0] == "UTC"


def test_sealed_evidence_contract(db):
    org = make_org(db, "basis")
    ds = add_full_dataset(db, org, label="full")
    rid = publish_release(db, org, ds["components"], key="proof")["release_id"]
    with db.admin() as c:
        report = c.execute(
            "SELECT coverage_report FROM pub.release_validation WHERE release_id=%s",
            (rid,),
        ).fetchone()[0]
        proof = report["evidence"]
        assert (
            proof["row_fields"]
            and proof["predicate_fields"]
            and proof["structural_rows"]
        )
        assert proof["unclassified"] == 0
        assert report["participation"] == "business-window-v1"
        assert c.execute("SELECT pub._basis_proof(%s)", (rid,)).fetchone()[0] == proof
        # A later scalar rule changes current checks, never the past classification.
        c.execute("""INSERT INTO prv.predicate(code,value_type,applicable_kinds,field_key)
                     VALUES ('organization.kind','text',ARRAY['organization'],'organization_kind')""")
        assert c.execute("SELECT pub._basis_proof(%s)", (rid,)).fetchone()[0] != proof
        assert (
            c.execute(
                "SELECT pub._proof_errors(v) FROM pub.release_validation v WHERE release_id=%s",
                (rid,),
            ).fetchone()[0]
            == []
        )
        # Simulate field policy drift without editing the sealed release.
        c.execute("""CREATE OR REPLACE FUNCTION pub._row_fields(kind text) RETURNS text[]
                     LANGUAGE sql IMMUTABLE AS $$ SELECT '{}'::text[] $$""")
        try:
            assert c.execute(
                "SELECT pub._proof_errors(v) FROM pub.release_validation v WHERE release_id=%s",
                (rid,),
            ).fetchone()[0] == ["snapshot_proof_mismatch"]
        finally:
            c.rollback()


def test_grouped_designation_owners_match_per_entry_on_a_joint_program(db):
    org, partner, joint, _ = _joint(db)
    oid = org["org_id"]
    token = org["roles"]["editor"]["token"]
    prov = org["prov"]
    with db.connect("editor", autocommit=True) as ec:
        rid = pub.create_release(ec, token, oid, "academic", "owners")
        refs = []
        for n in range(25):
            subject = (
                ("program", joint["entity_id"]) if n % 2 else ("organization", oid)
            )
            ref = ec.execute(
                """SELECT core.add_designation(%s,%s,%s,%s,%s,'official','en',
                    NULL,NULL,false,false,'active',NULL,%s,%s,%s)""",
                (
                    token,
                    oid,
                    *subject,
                    f"Label {n}",
                    prov["observation_id"],
                    prov["decision_id"],
                    f"label-{n}",
                ),
            ).fetchone()[0]
            refs.append(("designation", str(ref)))
        pub.add_manifest_entries(ec, token, rid, refs)
    with db.admin() as c:
        actual, expected, contributors = c.execute(
            """SELECT pub._manifest_orgs(r.id), ARRAY(
                  SELECT r.scope_org_id UNION
                  SELECT unnest(pub.entry_owner_orgs(e.component_kind,e.row_version_ref))
                    FROM pub.release_manifest_entry e WHERE e.release_id=r.id ORDER BY 1
                ), pub._draft_orgs(r)
                FROM pub.release r WHERE r.id=%s""",
            (rid,),
        ).fetchone()
        assert actual == expected
        assert set(map(str, actual)) == {oid, partner["org_id"]}
        assert list(map(str, contributors)) == [partner["org_id"]]
