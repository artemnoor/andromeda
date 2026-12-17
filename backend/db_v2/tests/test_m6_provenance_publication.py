"""M6 D/F extra checks: receipt scope/idempotency failures, corrupted manifest/version detection."""
from __future__ import annotations

import uuid

import psycopg
import pytest

from andromeda_db2 import operations_publication as ops
from auth_helpers import create_org_with_provenance, setup_org_roles
from test_m3_academic import create_direction, create_program
from test_m4_identity_provenance import make_decision


def test_receipt_scope_mismatch_and_idempotency_conflict(db):
    org = create_org_with_provenance(db, label="d-extra")
    org_id, roles, prov = org["org_id"], org["roles"], org["prov"]
    with db.connect("editor", autocommit=True) as conn:
        direction = conn.execute(
            """SELECT prg.create_direction(p_token=>%s,p_organization_id=>%s::uuid,
                p_level_code=>'bachelor',p_official_code=>'55.05.05',p_name=>'D extra',
                p_observation_id=>%s::uuid,p_decision_id=>%s::uuid)""",
            (roles["editor"]["token"], org_id, prov["observation_id"], prov["decision_id"]),
        ).fetchone()[0]
        program = conn.execute(
            """SELECT prg.create_program(p_token=>%s,p_organization_id=>%s::uuid,
                p_direction_id=>%s::uuid,p_name=>'Program extra',
                p_observation_id=>%s::uuid,p_decision_id=>%s::uuid)""",
            (roles["editor"]["token"], org_id, direction["entity_id"],
             prov["observation_id"], prov["decision_id"]),
        ).fetchone()[0]
    with db.connect("importer", autocommit=True) as conn:
        claim = conn.execute(
            """SELECT prv.record_claim(%s,%s::uuid,'program'::text,%s::uuid,'program.name'::text,
                'Program extra',NULL::numeric,NULL::boolean,NULL::date,NULL::jsonb,
                'known'::text,%s::uuid,'v1'::text)""",
            (roles["importer"]["token"], org_id, program["entity_id"], prov["observation_id"]),
        ).fetchone()[0]
        conn.execute(
            """SELECT prv.link_evidence(%s,%s::uuid,%s::uuid,%s::uuid,NULL,'supports','primary',NULL,'available')""",
            (roles["importer"]["token"], org_id, claim, prov["observation_id"]),
        )
    decision = make_decision(db, org_id, roles, "accept", label="d-extra-dec")
    foreign_org = str(uuid.uuid4())
    with db.connect("editor") as conn:
        # scope does not include canonical owner organization -> invalid_scope
        with pytest.raises(psycopg.Error) as exc:
            conn.execute(
                """SELECT prv.accept_fact(p_token=>%s,p_organization_id=>%s::uuid,
                    p_canonical_target_kind=>'program',p_canonical_target_id=>%s::uuid,
                    p_canonical_version_id=>%s::uuid,p_predicate=>'program.name',
                    p_claim_ids=>ARRAY[%s::uuid],p_scope_kind=>'organization',p_scope_id=>%s::uuid,
                    p_decision_id=>%s::uuid)""",
                (roles["editor"]["token"], org_id, program["entity_id"], program["version_id"],
                 claim, foreign_org, decision),
            )
        assert "invalid_scope" in exc.value.diag.message_primary
        conn.rollback()
        # wrong organization in call (even if grant exists) -> missing_decision/permission
        with pytest.raises(psycopg.Error) as exc:
            conn.execute(
                """SELECT prv.accept_fact(p_token=>%s,p_organization_id=>%s::uuid,
                    p_canonical_target_kind=>'program',p_canonical_target_id=>%s::uuid,
                    p_canonical_version_id=>%s::uuid,p_predicate=>'program.name',
                    p_claim_ids=>ARRAY[%s::uuid],p_scope_kind=>'organization',p_scope_id=>%s::uuid,
                    p_decision_id=>%s::uuid)""",
                (roles["editor"]["token"], foreign_org, program["entity_id"], program["version_id"],
                 claim, foreign_org, decision),
            )
        assert exc.value.sqlstate == "42501"
        conn.rollback()
    with db.connect("editor", autocommit=True) as conn:
        first = conn.execute(
            """SELECT prv.accept_fact(p_token=>%s,p_organization_id=>%s::uuid,
                p_canonical_target_kind=>'program',p_canonical_target_id=>%s::uuid,
                p_canonical_version_id=>%s::uuid,p_predicate=>'program.name',
                p_claim_ids=>ARRAY[%s::uuid],p_scope_kind=>'organization',p_scope_id=>%s::uuid,
                p_decision_id=>%s::uuid,p_idempotency_key=>%s)""",
            (roles["editor"]["token"], org_id, program["entity_id"], program["version_id"],
             claim, org_id, decision, "d-extra-receipt"),
        ).fetchone()[0]
        assert first["value_digest"]
        # same idempotency key with a different predicate/payload -> conflict, no extra receipt
        with pytest.raises(psycopg.Error) as exc:
            conn.execute(
                """SELECT prv.accept_fact(p_token=>%s,p_organization_id=>%s::uuid,
                    p_canonical_target_kind=>'program',p_canonical_target_id=>%s::uuid,
                    p_canonical_version_id=>%s::uuid,p_predicate=>'program.program_kind',
                    p_claim_ids=>ARRAY[%s::uuid],p_scope_kind=>'organization',p_scope_id=>%s::uuid,
                    p_decision_id=>%s::uuid,p_idempotency_key=>%s)""",
                (roles["editor"]["token"], org_id, program["entity_id"], program["version_id"],
                 claim, org_id, decision, "d-extra-receipt"),
            )
        assert "idempotency_conflict" in exc.value.diag.message_primary


def test_temporal_contradiction_invalid_intervals_and_no_universal_fact_store(db):
    org = create_org_with_provenance(db, label="temporal-extra")
    org_id, roles, prov = org["org_id"], org["roles"], org["prov"]
    d = create_direction(db, org_id, roles, prov, code="88.08.08", name="Temporal direction")
    p1 = create_program(db, org_id, roles, prov, direction_id=d["entity_id"], name="Overlap A")
    with db.connect("editor", autocommit=True) as conn:
        # overlap without supersedes is retained and reported as contradictory on a valid_at query
        p2 = conn.execute(
            """SELECT prg.add_program_version(p_token=>%s,p_organization_id=>%s::uuid,
                p_program_id=>%s::uuid,p_name=>'Overlap B',p_status=>'active',
                p_valid_from=>'2026-06-01'::date,p_valid_to=>'2027-01-01'::date,
                p_observation_id=>%s::uuid,p_decision_id=>%s::uuid)""",
            (roles["editor"]["token"], org_id, p1["entity_id"], prov["observation_id"], prov["decision_id"]),
        ).fetchone()[0]
        # need first version with valid period to overlap; create replacement base program with period
        p3 = conn.execute(
            """SELECT prg.create_program(p_token=>%s,p_organization_id=>%s::uuid,
                p_direction_id=>%s::uuid,p_name=>'Period base',p_valid_from=>'2026-01-01'::date,
                p_valid_to=>'2027-01-01'::date,p_observation_id=>%s::uuid,
                p_decision_id=>%s::uuid)""",
            (roles["editor"]["token"], org_id, d["entity_id"], prov["observation_id"], prov["decision_id"]),
        ).fetchone()[0]
        conn.execute(
            """SELECT prg.add_program_version(p_token=>%s,p_organization_id=>%s::uuid,
                p_program_id=>%s::uuid,p_name=>'Period overlapping',p_status=>'active',
                p_valid_from=>'2026-06-01'::date,p_valid_to=>'2027-01-01'::date,
                p_observation_id=>%s::uuid,p_decision_id=>%s::uuid)""",
            (roles["editor"]["token"], org_id, p3["entity_id"], prov["observation_id"], prov["decision_id"]),
        )
        # open flag with concrete date is invalid; reversed interval invalid
        with pytest.raises(psycopg.Error) as exc:
            conn.execute(
                """SELECT prg.create_program(p_token=>%s,p_organization_id=>%s::uuid,
                    p_direction_id=>%s::uuid,p_name=>'Bad open',p_valid_from=>'2026-01-01'::date,
                    p_valid_to=>NULL::date,p_valid_from_open=>true,p_valid_to_open=>false,
                    p_observation_id=>%s::uuid,p_decision_id=>%s::uuid)""",
                (roles["editor"]["token"], org_id, d["entity_id"], prov["observation_id"], prov["decision_id"]),
            )
        assert "open_with_value" in exc.value.diag.message_primary
        conn.rollback()
        with pytest.raises(psycopg.Error) as exc:
            conn.execute(
                """SELECT prg.create_program(p_token=>%s,p_organization_id=>%s::uuid,
                    p_direction_id=>%s::uuid,p_name=>'Reversed',p_valid_from=>'2027-01-01'::date,
                    p_valid_to=>'2026-01-01'::date,p_observation_id=>%s::uuid,
                    p_decision_id=>%s::uuid)""",
                (roles["editor"]["token"], org_id, d["entity_id"], prov["observation_id"], prov["decision_id"]),
            )
        assert "invalid_interval" in exc.value.diag.message_primary
    with db.admin() as admin:
        res = admin.execute(
            "SELECT prv.canonical_version_at('program',%s::uuid,'2026-07-01'::date,clock_timestamp())",
            (p3["entity_id"],),
        ).fetchone()[0]
        assert res["status"] == "contradictory"
        assert res["reason"] == "overlapping_accepted_versions"
        # No parallel universal canonical fact store exists.
        assert admin.execute("SELECT to_regclass('prv.fact_version') IS NULL").fetchone()[0] is True
        assert admin.execute("SELECT to_regclass('r041.fact_version') IS NULL").fetchone()[0] is True


def test_publication_reference_closure_failure_detected(imported_db, imported_base):
    org_id, roles = imported_base["organization_id"], imported_base["roles"]
    report = imported_base["report"]
    program_ref = next(c["ref"] for c in report["components"] if c["kind"] == "program")
    with imported_db.connect("editor", autocommit=True) as editor_conn, \
         imported_db.connect("reviewer", autocommit=True) as reviewer_conn:
        draft = ops.create_release(editor_conn, roles["editor"]["token"], org_id, "academic",
                                   "broken-reference-draft", source_bundle_digest=report["bundle_digest"])
        ops.add_manifest_entries(editor_conn, roles["editor"]["token"], draft, [("program", program_ref)])
        dec = ops.create_decision(reviewer_conn, roles["reviewer"]["token"], org_id, "publish",
                                  "Broken reference closure test", ["broken-reference-draft"],
                                  idempotency_key="broken-ref-decision")
        result = ops.validate_release(reviewer_conn, roles["reviewer"]["token"], draft, dec,
                                      idempotency_key="broken-ref-validate")
        assert result["status"] == "failed"
        assert any("manifest_reference_not_closed:program:" in e for e in result["errors"]), result["errors"]
        assert any("manifest_incomplete:" in e for e in result["errors"]), result["errors"]


def test_publication_corrupted_manifest_corrupted_version_and_policy_mismatch(imported_db, imported_base):
    org_id, roles = imported_base["organization_id"], imported_base["roles"]
    report = imported_base["report"]
    refs = [(c["kind"], c["ref"]) for c in report["components"]]
    with imported_db.connect("editor", autocommit=True) as editor_conn, \
         imported_db.connect("reviewer", autocommit=True) as reviewer_conn:
        # Validation with unknown policy version fails closed and leaves release draft.
        draft = ops.create_release(editor_conn, roles["editor"]["token"], org_id, "academic",
                                   "policy-mismatch-draft", source_bundle_digest=report["bundle_digest"])
        dec0 = ops.create_decision(reviewer_conn, roles["reviewer"]["token"], org_id, "publish",
                                   "Policy mismatch test", ["policy-mismatch-draft"], idempotency_key="pm-dec0")
        # add full manifest to avoid incomplete errors dominating, but use missing policy version
        ops.add_manifest_entries(editor_conn, roles["editor"]["token"], draft, refs[:5])
        with pytest.raises(psycopg.Error) as exc:
            ops.validate_release(reviewer_conn, roles["reviewer"]["token"], draft, dec0,
                                 policy_key="academic-core-05.1", policy_version="999", idempotency_key="pm-val")
        assert "policy_missing_or_inactive" in exc.value.diag.message_primary
    # Build a validated release, then simulate superuser/owner tampering bypassing triggers to prove
    # activation re-verifies manifest/entry digests and rejects stale/corrupted release.
    with imported_db.connect("editor", autocommit=True) as editor_conn, \
         imported_db.connect("reviewer", autocommit=True) as reviewer_conn:
        rel = ops.publish_release(
            editor_conn, roles["editor"]["token"], reviewer_conn, roles["reviewer"]["token"],
            org_id, "academic", "corruption-controlled", refs,
            source_bundle_digest=report["bundle_digest"], activate=False,
            reason="corruption detection test",
        )
        assert rel["validation"]["status"] == "passed", rel["validation"]
        release_id = rel["release_id"]
    with imported_db.admin(autocommit=True) as admin:
        # owner/superuser bypasses trigger by disabling it; activation must still detect corrupted digest.
        admin.execute("ALTER TABLE pub.release_manifest_entry DISABLE TRIGGER release_manifest_entry_mutation_guard")
        admin.execute(
            "UPDATE pub.release_manifest_entry SET content_digest=%s WHERE release_id=%s::uuid AND component_kind='organization'",
            ("0" * 64, release_id),
        )
        admin.execute("ALTER TABLE pub.release_manifest_entry ENABLE TRIGGER release_manifest_entry_mutation_guard")
        # Also corrupt a canonical version row while disabling its immutable trigger.
        prog_ref = next(r for k, r in refs if k == "program")
        admin.execute("ALTER TABLE prg.program_version DISABLE TRIGGER program_version_immutable")
        admin.execute("UPDATE prg.program_version SET name='CORRUPTED' WHERE version_id=%s::uuid", (prog_ref,))
        admin.execute("ALTER TABLE prg.program_version ENABLE TRIGGER program_version_immutable")
    with imported_db.connect("editor") as conn:
        with pytest.raises(psycopg.Error) as exc:
            ops.activate_release(conn, roles["editor"]["token"], release_id, "must reject corruption", "corrupt-act")
        assert any(x in exc.value.diag.message_primary for x in ("validation_superseded", "digest_mismatch"))
        conn.rollback()
    # verifier as reader with grant (reader still has read grant in imported_db clone) sees invalid
    with imported_db.connect("reader", autocommit=True) as rconn:
        ver = ops.verify_release(rconn, roles["reader"]["token"], release_id)
        assert ver["valid"] is False
        assert any("entry_digest_mismatch" in e or "manifest_digest_mismatch" in e for e in ver["errors"]), ver
