"""Remediation regressions for access control, receipts, identity and static risks.

Covers F-05, F-06, F-07, F-15, F-16, F-17.
"""
from __future__ import annotations

import secrets
import time
import uuid
from concurrent.futures import ThreadPoolExecutor

import psycopg
import pytest

from andromeda_db2.adapters.bmstu import _record_version_facts
from remediation_helpers import add_full_dataset, make_org
from test_m1_foundation import insert_grant


def _grant(db, org_id, actor_id, permission, *, module="unrestricted", org_scope=None):
    with db.admin() as admin:
        insert_grant(
            admin, organization_id=org_id, actor_id=actor_id, permission=permission,
            module_scope=module, object_scope="unrestricted",
            operation_scope=f"explicit:{permission}", release_scope="unrestricted",
            data_status_scope="unrestricted",
            organization_scope=org_scope or f"explicit:{org_id}",
        )
        admin.commit()


def _error(fn):
    try:
        fn()
    except psycopg.Error as exc:
        return exc
    return None


def _decision(db, org, kind, label="dec"):
    with db.connect("reviewer", autocommit=True) as rc:
        return str(rc.execute(
            """SELECT gov.create_decision(%s,%s::uuid,%s,ARRAY[%s]::text[],
                'remediation decision','{}'::text[],NULL,NULL,%s)""",
            (org["roles"]["reviewer"]["token"], org["org_id"], kind, label,
             f"rem-dec-{kind}-{label}-{secrets.token_hex(3)}"),
        ).fetchone()[0])


def test_remediation_f05_cross_org_writes_blocked_and_authorized_joint_allowed(db):
    a = make_org(db, "sec-a")
    b = make_org(db, "sec-b")
    c = make_org(db, "sec-c")
    dsa = add_full_dataset(db, a, label="sec-a")
    dsb = add_full_dataset(db, b, label="sec-b")
    a_tok = a["roles"]["editor"]["token"]
    a_org = a["org_id"]
    b_prov = b["prov"]

    with db.connect("editor", autocommit=True) as ec:
        # add_designation on foreign B organization
        exc = _error(lambda: ec.execute(
            """SELECT core.add_designation(%s,%s::uuid,'organization',%s::uuid,'FORGED',
                'official','ru',NULL,NULL,false,false,'active',NULL,%s::uuid,%s::uuid,%s)""",
            (a_tok, a_org, b["org_id"], a["prov"]["observation_id"], a["prov"]["decision_id"],
             "sec-desig-" + secrets.token_hex(3)),
        ))
        assert exc is not None and exc.diag.message_primary == "permission_denied"
        # rename foreign B entity
        b_rename_dec = _decision(db, a, "rename", "foreign-rename")
        exc = _error(lambda: ec.execute(
            """SELECT idn.rename_entity(%s,%s::uuid,'organization',%s::uuid,'B forged',
                'official','ru',NULL,NULL,false,false,NULL,%s::uuid,%s::uuid,%s)""",
            (a_tok, a_org, b["org_id"], b_rename_dec, a["prov"]["observation_id"],
             "sec-rename-" + secrets.token_hex(3)),
        ))
        assert exc is not None and exc.diag.message_primary == "permission_denied"
        # external identifier in B scope with A editor
        exc = _error(lambda: ec.execute(
            """SELECT idn.register_external_identifier(%s,%s::uuid,'scheme','issuer',
                'organization',%s::uuid,%s::uuid,'organization',%s,'organization',%s::uuid,
                NULL,NULL,false,false,'unverified',%s::uuid,NULL,%s,clock_timestamp())""",
            (a_tok, a_org, b["org_id"], b["org_id"], "POISON-" + secrets.token_hex(3),
             b["org_id"], b_prov["observation_id"], "sec-ext-" + secrets.token_hex(3)),
        ))
        assert exc is not None and exc.diag.message_primary in ("permission_denied", "scope_mismatch")
        # joint program claiming B as partner without B authority
        exc = _error(lambda: ec.execute(
            """SELECT prg.create_joint_program(p_token=>%s,p_organization_id=>%s::uuid,
                p_direction_id=>%s::uuid,p_name=>'Unilateral joint',
                p_partner_organization_ids=>ARRAY[%s::uuid],p_agreement_title=>'Unilateral',
                p_document_edition_id=>%s::uuid,p_observation_id=>%s::uuid,
                p_decision_id=>%s::uuid,p_idempotency_key=>%s)""",
            (a_tok, a_org, dsa["direction"]["entity_id"], b["org_id"],
             a["prov"]["edition_id"], a["prov"]["observation_id"], a["prov"]["decision_id"],
             "sec-joint-" + secrets.token_hex(3)),
        ))
        assert exc is not None and exc.diag.message_primary == "permission_denied"
        # add A as co-owner to B program
        exc = _error(lambda: ec.execute(
            """SELECT prg.add_program_owner(%s,%s::uuid,%s::uuid,%s::uuid,'partner',
                %s::uuid,%s::uuid,%s)""",
            (a_tok, a_org, dsb["program"]["entity_id"], a_org,
             a["prov"]["observation_id"], a["prov"]["decision_id"],
             "sec-owner-" + secrets.token_hex(3)),
        ))
        assert exc is not None and exc.diag.message_primary == "permission_denied"
        # add A as participant to B implementation
        exc = _error(lambda: ec.execute(
            """SELECT prg.add_implementation_participant(%s,%s::uuid,%s::uuid,%s::uuid,
                'partner','audit',%s::uuid,%s::uuid,%s)""",
            (a_tok, a_org, dsb["implementation"]["entity_id"], a_org,
             a["prov"]["observation_id"], a["prov"]["decision_id"],
             "sec-part-" + secrets.token_hex(3)),
        ))
        assert exc is not None and exc.diag.message_primary == "permission_denied"
        # append foreign implementation version to B implementation
        exc = _error(lambda: ec.execute(
            """SELECT prg.add_implementation_version(%s,%s::uuid,%s::uuid,2026,%s::uuid,
                'очная','known','ru','known',NULL,NULL,NULL,'known',NULL,'unknown',NULL,'active',
                %s::uuid,NULL,NULL,false,false,%s::uuid,%s::uuid,%s)""",
            (a_tok, a_org, dsb["implementation"]["entity_id"], dsb["profile"]["entity_id"],
             dsb["implementation"]["version_id"], a["prov"]["observation_id"],
             a["prov"]["decision_id"], "sec-implv-" + secrets.token_hex(3)),
        ))
        assert exc is not None and exc.diag.message_primary == "permission_denied"
        # merge B organization into A without authority on B
        merge_dec = _decision(db, a, "merge", "b-merge")
        exc = _error(lambda: ec.execute(
            """SELECT idn.merge_identity(%s,%s::uuid,'organization',%s::uuid,'organization',
                %s::uuid,%s::uuid,clock_timestamp(),%s)""",
            (a_tok, a_org, b["org_id"], a_org, merge_dec, "sec-merge-" + secrets.token_hex(3)),
        ))
        assert exc is not None and exc.diag.message_primary == "permission_denied"
        # cross-org campus sharing without authority on campus owner
        exc = _error(lambda: ec.execute(
            """SELECT core.add_campus_organization(%s,%s::uuid,%s::uuid,%s::uuid,'user',
                NULL,NULL,false,false,%s::uuid,%s::uuid,%s)""",
            (a_tok, a_org, dsb["campus"]["entity_id"], a_org,
             a["prov"]["observation_id"], a["prov"]["decision_id"],
             "sec-campus-" + secrets.token_hex(3)),
        ))
        assert exc is not None and exc.diag.message_primary == "permission_denied"
        # cross-organization program relation without authority on B
        exc = _error(lambda: ec.execute(
            """SELECT prg.create_program_relation(%s,%s::uuid,%s::uuid,%s::uuid,'joint',
                NULL,NULL,false,false,'active',NULL,%s::uuid,%s::uuid,%s)""",
            (a_tok, a_org, dsa["program"]["entity_id"], dsb["program"]["entity_id"],
             a["prov"]["observation_id"], a["prov"]["decision_id"],
             "sec-progrel-" + secrets.token_hex(3)),
        ))
        assert exc is not None and exc.diag.message_primary == "permission_denied"
    with db.admin() as admin:
        row = admin.execute(
            "SELECT status, merged_into_id FROM idn.identity WHERE entity_kind='organization' AND entity_id=%s::uuid",
            (b["org_id"],),
        ).fetchone()
        assert row == ("active", None)
        assert admin.execute(
            "SELECT count(*) FROM core.entity_designation WHERE subject_id=%s::uuid AND designation_value='FORGED'",
            (b["org_id"],),
        ).fetchone()[0] == 0

    # Positive joint path with explicit authority on all parties.
    _grant(db, b["org_id"], a["roles"]["editor"]["actor_id"], "edit")
    _grant(db, b["org_id"], a["roles"]["importer"]["actor_id"], "ingest")
    with db.connect("editor", autocommit=True) as ec:
        joint = ec.execute(
            """SELECT prg.create_joint_program(p_token=>%s,p_organization_id=>%s::uuid,
                p_direction_id=>%s::uuid,p_name=>'Authorized joint',
                p_partner_organization_ids=>ARRAY[%s::uuid],p_agreement_title=>'Authorized agreement',
                p_document_edition_id=>%s::uuid,p_observation_id=>%s::uuid,
                p_decision_id=>%s::uuid,p_idempotency_key=>%s)""",
            (a_tok, a_org, dsa["direction"]["entity_id"], b["org_id"],
             a["prov"]["edition_id"], a["prov"]["observation_id"], a["prov"]["decision_id"],
             "sec-joint-ok-" + secrets.token_hex(3)),
        ).fetchone()[0]
        assert joint["agreement_id"]
        # Adding C to the authorized agreement still requires C's authority.
        exc = _error(lambda: ec.execute(
            """SELECT core.add_joint_agreement_participant(%s,%s::uuid,%s::uuid,%s::uuid,
                'participant','audit',NULL,NULL,false,false,%s::uuid,%s::uuid,%s)""",
            (a_tok, a_org, joint["agreement_id"], c["org_id"],
             a["prov"]["observation_id"], a["prov"]["decision_id"],
             "sec-part-c-" + secrets.token_hex(3)),
        ))
        assert exc is not None and exc.diag.message_primary == "permission_denied"
    _grant(db, c["org_id"], a["roles"]["editor"]["actor_id"], "edit")
    with db.connect("editor", autocommit=True) as ec:
        ec.execute(
            """SELECT core.add_joint_agreement_participant(%s,%s::uuid,%s::uuid,%s::uuid,
                'participant','audit',NULL,NULL,false,false,%s::uuid,%s::uuid,%s)""",
            (a_tok, a_org, joint["agreement_id"], c["org_id"],
             a["prov"]["observation_id"], a["prov"]["decision_id"],
             "sec-part-c-ok-" + secrets.token_hex(3)),
        )


def test_remediation_f06_grant_scope_boundaries(db):
    a = make_org(db, "grant-a")
    b = make_org(db, "grant-b")
    with db.admin() as admin:
        service_actor = db.create_actor(admin, "grant-service-a", "service")
        target_actor = db.create_actor(admin, "grant-target", "editor")
        decision_a = str(admin.execute(
            """INSERT INTO gov.editorial_decision(organization_id, decision_kind, actor_id, rationale)
               VALUES (%s::uuid,'accept',%s,'grant decision in A') RETURNING id""",
            (a["org_id"], a["roles"]["editor"]["actor_id"]),
        ).fetchone()[0])
        admin.commit()
    _grant(db, a["org_id"], service_actor, "administer", module="explicit:access")
    service_token = db.issue_token_for("service", service_actor, ["service"], a["org_id"])
    with db.connect("service", autocommit=True) as sc:
        # Explicit foreign organization scope is rejected.
        exc = _error(lambda: sc.execute(
            """SELECT gov.create_grant(p_token=>%s,p_admin_organization_id=>%s::uuid,
                p_organization_scope=>%s,p_module_scope=>'unrestricted',p_object_scope=>'unrestricted',
                p_operation_scope=>'explicit:edit',p_release_scope=>'unrestricted',
                p_data_status_scope=>'unrestricted',p_actor_id=>%s::uuid,p_role_code=>NULL,
                p_permission_code=>'edit',p_valid_from=>current_date-1,p_valid_to=>NULL,
                p_valid_from_open=>false,p_valid_to_open=>true,p_decision_id=>%s::uuid)""",
            (service_token, a["org_id"], f"explicit:{b['org_id']}", target_actor, decision_a),
        ))
        assert exc is not None and exc.diag.message_primary == "permission_denied"
        # Unrestricted organization scope requires explicit global administer grant.
        exc = _error(lambda: sc.execute(
            """SELECT gov.create_grant(p_token=>%s,p_admin_organization_id=>%s::uuid,
                p_organization_scope=>'unrestricted',p_module_scope=>'unrestricted',p_object_scope=>'unrestricted',
                p_operation_scope=>'explicit:edit',p_release_scope=>'unrestricted',
                p_data_status_scope=>'unrestricted',p_actor_id=>%s::uuid,p_role_code=>NULL,
                p_permission_code=>'edit',p_valid_from=>current_date-1,p_valid_to=>NULL,
                p_valid_from_open=>false,p_valid_to_open=>true,p_decision_id=>%s::uuid)""",
            (service_token, a["org_id"], target_actor, decision_a),
        ))
        assert exc is not None and exc.diag.message_primary == "permission_denied"
        # Authorized grant in own administrative organization succeeds.
        own_grant = str(sc.execute(
            """SELECT gov.create_grant(p_token=>%s,p_admin_organization_id=>%s::uuid,
                p_organization_scope=>%s,p_module_scope=>'unrestricted',p_object_scope=>'unrestricted',
                p_operation_scope=>'explicit:read',p_release_scope=>'unrestricted',
                p_data_status_scope=>'unrestricted',p_actor_id=>%s::uuid,p_role_code=>NULL,
                p_permission_code=>'read',p_valid_from=>current_date-1,p_valid_to=>NULL,
                p_valid_from_open=>false,p_valid_to_open=>true,p_decision_id=>%s::uuid)""",
            (service_token, a["org_id"], f"explicit:{a['org_id']}", target_actor, decision_a),
        ).fetchone()[0])
        # Foreign B read grant cannot be revoked by A service admin.
        with db.admin() as admin:
            b_grant = str(admin.execute(
                "SELECT id FROM gov.permission_grant WHERE actor_id=%s::uuid AND permission_code='read' LIMIT 1",
                (b["roles"]["reader"]["actor_id"],),
            ).fetchone()[0])
        exc = _error(lambda: sc.execute(
            "SELECT gov.revoke_grant(%s,%s::uuid,%s::uuid,'cross-org revoke')",
            (service_token, a["org_id"], b_grant),
        ))
        assert exc is not None and exc.diag.message_primary == "permission_denied"
        sc.execute(
            "SELECT gov.revoke_grant(%s,%s::uuid,%s::uuid,'authorized revoke')",
            (service_token, a["org_id"], own_grant),
        )
    with db.admin() as admin:
        assert admin.execute("SELECT status FROM gov.permission_grant WHERE id=%s::uuid", (own_grant,)).fetchone()[0] == "revoked"
        assert admin.execute("SELECT status FROM gov.permission_grant WHERE id=%s::uuid", (b_grant,)).fetchone()[0] == "active"


def test_remediation_f07_receipt_integrity_and_checked_reads(db):
    a = make_org(db, "rec-a")
    b = make_org(db, "rec-b")
    dsa = add_full_dataset(db, a, label="rec-a")
    dsb = add_full_dataset(db, b, label="rec-b")
    a_org, b_org = a["org_id"], b["org_id"]
    # Valid and false claims for A program.
    with db.connect("importer", autocommit=True) as ic:
        def record_claim(subject_kind, subject_id, predicate, text, obs_id, org_obs):
            claim = ic.execute(
                """SELECT prv.record_claim(%s,%s::uuid,%s,%s::uuid,%s,%s,
                    NULL,NULL,NULL,NULL,'known',%s::uuid,'v1')""",
                (a["roles"]["importer"]["token"], org_obs, subject_kind, subject_id,
                 predicate, text, obs_id),
            ).fetchone()[0]
            ic.execute(
                """SELECT prv.link_evidence(%s,%s::uuid,%s::uuid,%s::uuid,NULL,'supports','primary',NULL,'available')""",
                (a["roles"]["importer"]["token"], org_obs, claim, obs_id),
            )
            return str(claim)
        valid_claim = record_claim("program", dsa["program"]["entity_id"], "program.name",
                                   "Audit Program", a["prov"]["observation_id"], a_org)
        false_claim = record_claim("program", dsa["program"]["entity_id"], "program.name",
                                   "False Name", a["prov"]["observation_id"], a_org)
    # Failed observation cannot be used for a new claim.
    with db.connect("importer", autocommit=True) as ic:
        failed_obs = str(ic.execute(
            """SELECT prv.record_observation(%s,%s::uuid,%s::uuid,%s::uuid,
                'line','failed-1','broken','bmstu-failed','import',clock_timestamp(),
                'failed','extraction_failed','test')""",
            (a["roles"]["importer"]["token"], a_org, a["prov"]["artifact_id"], a["prov"]["edition_id"]),
        ).fetchone()[0])
        exc = _error(lambda: ic.execute(
            """SELECT prv.record_claim(%s,%s::uuid,'program',%s::uuid,'program.name','X',
                NULL,NULL,NULL,NULL,'known',%s::uuid,'v1')""",
            (a["roles"]["importer"]["token"], a_org, dsa["program"]["entity_id"], failed_obs),
        ))
        assert exc is not None and exc.diag.message_primary == "observation_not_accepted"
        # Predicate applicable_kinds is enforced.
        exc = _error(lambda: ic.execute(
            """SELECT prv.record_claim(%s,%s::uuid,'organization',%s::uuid,'program.name','X',
                NULL,NULL,NULL,NULL,'known',%s::uuid,'v1')""",
            (a["roles"]["importer"]["token"], a_org, a_org, a["prov"]["observation_id"]),
        ))
        assert exc is not None and exc.diag.message_primary == "predicate_scope_mismatch"
    reject_decision = _decision(db, a, "reject", "reject")
    valid_decision = _decision(db, a, "accept", "accept2")
    with db.connect("editor", autocommit=True) as ec:
        def accept(claims, decision):
            return ec.execute(
                """SELECT prv.accept_fact(p_token=>%s,p_organization_id=>%s::uuid,
                    p_canonical_target_kind=>'program',p_canonical_target_id=>%s::uuid,
                    p_canonical_version_id=>%s::uuid,p_predicate=>'program.name',
                    p_claim_ids=>%s::uuid[],p_scope_kind=>'organization',p_scope_id=>%s::uuid,
                    p_decision_id=>%s::uuid,p_valid_from=>'2026-01-01'::date,
                    p_valid_to=>'2027-01-01'::date,p_idempotency_key=>%s)""",
                (a["roles"]["editor"]["token"], a_org, dsa["program"]["entity_id"],
                 dsa["program"]["version_id"], claims, a_org, decision,
                 "rem-receipt-" + secrets.token_hex(4)),
            ).fetchone()[0]
        # Contradictory/false claim in receipt is rejected (all claims must match canonical value).
        exc = _error(lambda: accept(f"{{{valid_claim},{false_claim}}}", valid_decision))
        assert exc is not None and exc.diag.message_primary == "claim_value_mismatch"
        # Reject decision does not authorize acceptance.
        exc = _error(lambda: accept(f"{{{valid_claim}}}", reject_decision))
        assert exc is not None and exc.diag.message_primary == "invalid_decision"
        # Reject decision does not authorize ordinary canonical writes.
        exc = _error(lambda: ec.execute(
            """SELECT core.create_org_unit(%s,%s::uuid,'department','Rejected decision unit',
                'RJ','known','active','unknown',NULL,NULL,NULL,false,false,%s::uuid,%s::uuid,%s)""",
            (a["roles"]["editor"]["token"], a_org, a["prov"]["observation_id"], reject_decision,
             "reject-unit-" + secrets.token_hex(3)),
        ))
        assert exc is not None and exc.diag.message_primary == "decision_kind_not_allowed"
        # Foreign canonical target with A receipt organization is rejected.
        exc = _error(lambda: ec.execute(
            """SELECT prv.accept_fact(p_token=>%s,p_organization_id=>%s::uuid,
                p_canonical_target_kind=>'program',p_canonical_target_id=>%s::uuid,
                p_canonical_version_id=>%s::uuid,p_predicate=>'program.name',
                p_claim_ids=>ARRAY[%s::uuid],p_scope_kind=>'organization',p_scope_id=>%s::uuid,
                p_decision_id=>%s::uuid)""",
            (a["roles"]["editor"]["token"], a_org, dsb["program"]["entity_id"],
             dsb["program"]["version_id"], valid_claim, b_org, valid_decision),
        ))
        assert exc is not None and exc.diag.message_primary in ("permission_denied", "invalid_scope")
        # Positive receipt.
        receipt = accept(f"{{{valid_claim}}}", valid_decision)
        assert receipt["value_digest"]
    with db.admin() as admin:
        scopes = admin.execute(
            "SELECT scope_kind, scope_id FROM prv.accepted_fact_scope WHERE accepted_fact_id=%s::uuid",
            (receipt["id"],),
        ).fetchall()
        assert any(str(r[1]) == a_org for r in scopes)
    # Checked temporal/receipt read API enforces scope and grants.
    reader_actor_a = db.issue_token_for("reader", a["roles"]["reader"]["actor_id"], ["reader"], a_org)
    with db.connect("reader", autocommit=True) as rc:
        known = rc.execute(
            """SELECT prv.accepted_fact_at_checked(%s,'program.name','program',%s::uuid,
                '2026-06-01'::date,clock_timestamp())""",
            (reader_actor_a, dsa["program"]["entity_id"]),
        ).fetchone()[0]
        assert known["status"] == "known" and known["value"] == "Audit Program"
        history = rc.execute(
            "SELECT prv.canonical_history_checked(%s,'program',%s::uuid)",
            (reader_actor_a, dsa["program"]["entity_id"]),
        ).fetchone()[0]
        assert len(history) >= 1 and history[0]["version_id"] == dsa["program"]["version_id"]
    # Reader B cannot read A canonical target.
    reader_b_token = db.issue_token_for("reader", b["roles"]["reader"]["actor_id"], ["reader"], b_org)
    with db.connect("reader", autocommit=True) as rc:
        exc = _error(lambda: rc.execute(
            "SELECT prv.canonical_version_at_checked(%s,'program',%s::uuid,'2026-06-01'::date,clock_timestamp())",
            (reader_b_token, dsa["program"]["entity_id"]),
        ))
        assert exc is not None and exc.diag.message_primary == "permission_denied"


def test_remediation_f15_f16_f17_static_risks(db):
    org = make_org(db, "risk-a")
    other = make_org(db, "risk-b")
    ds = add_full_dataset(db, org, label="risk-a")
    ds_other = add_full_dataset(db, other, label="risk-b")
    org_id = org["org_id"]
    tok = org["roles"]["editor"]["token"]
    # F-15: split creates new identities; resolve_identity_at rejects ambiguous split;
    # targets resolver exposes the set; internal read helpers are not granted to app roles.
    split_dec = _decision(db, org, "split", "risk-split")
    targets = [str(uuid.uuid4()), str(uuid.uuid4())]
    with db.connect("editor", autocommit=True) as ec:
        res = ec.execute(
            """SELECT idn.split_identity(%s,%s::uuid,'organization',%s::uuid,ARRAY[%s::uuid,%s::uuid],
                %s::uuid,'2026-12-15T00:00:00+00:00'::timestamptz,%s)""",
            (tok, org_id, org_id, targets[0], targets[1], split_dec,
             "risk-split-" + secrets.token_hex(3)),
        ).fetchone()[0]
        assert len(res["target_ids"]) == 2
    with db.admin() as admin:
        resolved_targets = admin.execute(
            "SELECT idn.resolve_identity_targets_at('organization',%s::uuid,'2026-12-16T00:00:00+00:00'::timestamptz)",
            (org_id,),
        ).fetchone()[0]
        assert {str(x) for x in resolved_targets} == set(targets)
        exc = _error(lambda: admin.execute(
            "SELECT idn.resolve_identity_at('organization',%s::uuid,'2026-12-16T00:00:00+00:00'::timestamptz)",
            (org_id,),
        ))
        assert exc is not None and exc.diag.message_primary == "ambiguous_identity_split"
    with db.connect("reader", autocommit=True) as rc:
        exc = _error(lambda: rc.execute(
            "SELECT idn.canonical_identity('organization',%s::uuid)", (org_id,)
        ))
        assert exc is not None and exc.sqlstate == "42501"
        exc = _error(lambda: rc.execute(
            "SELECT prv.canonical_version_at('program',%s::uuid,'2026-06-01'::date,clock_timestamp())",
            (ds["program"]["entity_id"],),
        ))
        assert exc is not None and exc.sqlstate == "42501"

    # F-15: recode uses overlap classification instead of forced new_scope bypass.
    with db.connect("editor", autocommit=True) as ec:
        def reg(value, vf, vt, key):
            return ec.execute(
                """SELECT idn.register_external_identifier(%s,%s::uuid,'rec-scheme','issuer',
                    'organization',%s::uuid,%s::uuid,'organization',%s,'organization',%s::uuid,
                    %s::date,%s::date,false,false,'unverified',%s::uuid,NULL,%s,clock_timestamp())""",
                (tok, org_id, org_id, org_id, value, org_id, vf, vt,
                 org["prov"]["observation_id"], key),
            ).fetchone()[0]
        first = reg("REC-1", "2024-01-01", "2025-01-01", "rec-1-" + secrets.token_hex(3))
        second = reg("REC-2", "2024-06-01", "2024-12-01", "rec-2-" + secrets.token_hex(3))
    recode_dec = _decision(db, org, "recode", "risk-recode")
    with db.connect("editor", autocommit=True) as ec:
        exc = _error(lambda: ec.execute(
            "SELECT idn.recode_external_identifier(%s,%s::uuid,%s::uuid,'REC-2',%s::uuid,%s::uuid,%s)",
            (tok, org_id, first["id"], recode_dec, org["prov"]["observation_id"],
             "recode-conflict-" + secrets.token_hex(3)),
        ))
        assert exc is not None and exc.diag.message_primary == "overlap_conflict"

    # F-17: cross-organization provenance reuse and scope contamination denied.
    with db.connect("importer", autocommit=True) as ic:
        exc = _error(lambda: ic.execute(
            """SELECT prv.record_claim(%s,%s::uuid,'program',%s::uuid,'program.name','Audit Program',
                NULL,NULL,NULL,NULL,'known',%s::uuid,'v1')""",
            (org["roles"]["importer"]["token"], org_id, ds_other["program"]["entity_id"],
             org["prov"]["observation_id"]),
        ))
        assert exc is not None and exc.diag.message_primary == "permission_denied"
        claim = ic.execute(
            """SELECT prv.record_claim(%s,%s::uuid,'program',%s::uuid,'program.name','Audit Program',
                NULL,NULL,NULL,NULL,'known',%s::uuid,'v1')""",
            (org["roles"]["importer"]["token"], org_id, ds["program"]["entity_id"],
             org["prov"]["observation_id"]),
        ).fetchone()[0]
        exc = _error(lambda: ic.execute(
            """SELECT prv.link_evidence(%s,%s::uuid,%s::uuid,%s::uuid,NULL,'supports','primary',NULL,'available')""",
            (org["roles"]["importer"]["token"], org_id, claim, other["prov"]["observation_id"]),
        ))
        assert exc is not None and exc.diag.message_primary == "scope_mismatch"
        exc = _error(lambda: ic.execute(
            """SELECT prv.record_observation(%s,%s::uuid,%s::uuid,%s::uuid,
                'line','x','x','cross','import',clock_timestamp(),'ok','known','test')""",
            (org["roles"]["importer"]["token"], org_id, other["prov"]["artifact_id"],
             other["prov"]["edition_id"]),
        ))
        assert exc is not None and exc.diag.message_primary == "scope_mismatch"
    with db.admin() as admin:
        missing = admin.execute(
            """SELECT count(*) FROM prv.observation o
               JOIN prv.source_artifact a ON a.id=o.artifact_id
               WHERE o.organization_id IS NULL OR a.organization_id IS NULL"""
        ).fetchone()[0]
        assert missing == 0

    # F-16: emit_gate serializes on the global access lock used for unrestricted/global revokes.
    actor = None
    with db.admin() as admin:
        actor = db.create_actor(admin, "unrestricted-reader", "user")
        admin.commit()
    _grant(db, org_id, actor, "read", org_scope="unrestricted")
    reader_token = db.issue_token_for("reader", actor, ["reader"], org_id)
    epoch = None
    with db.connect("reader", autocommit=True) as rc:
        epoch = rc.execute("SELECT gov.current_epoch(%s::uuid)", (org_id,)).fetchone()[0]
        assert rc.execute("SELECT gov.capture_lease(%s,%s::uuid)", (reader_token, org_id)).fetchone()[0] == epoch
    # Actor with no grant on org cannot capture lease for that organization.
    no_grant_token = db.issue_token_for("reader", other["roles"]["reader"]["actor_id"], ["reader"], other["org_id"])
    with db.connect("reader", autocommit=True) as rc:
        exc = _error(lambda: rc.execute("SELECT gov.capture_lease(%s,%s::uuid)", (no_grant_token, org_id)))
        assert exc is not None and exc.diag.message_primary == "permission_denied"
        exc = _error(lambda: rc.execute(
            "SELECT gov.capture_lease(%s,%s::uuid)", (no_grant_token, str(uuid.uuid4()))
        ))
        assert exc is not None and exc.diag.message_primary == "permission_denied"

    blocker = psycopg.connect(db.admin_dsn, autocommit=False)
    try:
        blocker.execute("SELECT pg_advisory_xact_lock(hashtextextended('gov:access:global',0))")
        with ThreadPoolExecutor(max_workers=1) as pool:
            def emit():
                with db.connect("reader", autocommit=True) as rc:
                    return rc.execute(
                        """SELECT gov.emit_gate(%s,%s,'read',%s::uuid,'academic','program','global',
                            'not_applicable','canonical')""",
                        (reader_token, epoch, org_id),
                    ).fetchone()[0]
            fut = pool.submit(emit)
            waited = False
            deadline = time.time() + 10
            while time.time() < deadline:
                with db.admin() as admin:
                    n = admin.execute(
                        """SELECT count(*) FROM pg_stat_activity
                           WHERE datname=current_database() AND pid<>pg_backend_pid()
                             AND wait_event_type='Lock' AND query ILIKE '%emit_gate%'"""
                    ).fetchone()[0]
                if n:
                    waited = True
                    break
                time.sleep(0.05)
            assert waited is True
            blocker.rollback()
            assert fut.result(timeout=15) is True
    finally:
        blocker.close()
