"""M6 E: security, fail-closed access, revocation, direct SQL, joint programs, pooling."""
from __future__ import annotations

import secrets
import uuid
from datetime import UTC, datetime, timedelta

import psycopg
import pytest
from auth_helpers import create_org_with_provenance
from test_m1_foundation import insert_grant

from andromeda_db2 import operations_publication as ops


def test_access_matrix_full_fail_closed_and_direct_sql(db):
    org_id = str(uuid.uuid4())
    other_org = str(uuid.uuid4())
    with db.admin() as admin:
        actor_id = db.create_actor(admin, "matrix-actor")
        decision = admin.execute(
            "INSERT INTO gov.editorial_decision(organization_id, decision_kind, actor_id, rationale) "
            "VALUES (%s,'accept',%s,'matrix bootstrap') RETURNING id",
            (org_id, actor_id),
        ).fetchone()[0]
        admin.commit()
    # grants covering distinct dimensions: allow explicit read on academic/program/global/release-x/published
    def add_grant(**kwargs):
        defaults = {
            "organization_id": org_id, "actor_id": actor_id, "permission": "read",
            "module_scope": "explicit:academic", "object_scope": "unrestricted",
            "operation_scope": "explicit:read", "release_scope": "explicit:release-x",
            "data_status_scope": "explicit:published", "decision_id": str(decision),
        }
        defaults.update(kwargs)
        with db.admin() as admin:
            gid = insert_grant(admin, **defaults)
            admin.commit()
        return gid

    allow_grant = add_grant()
    assert allow_grant is not None
    token = db.issue_token_for("reader", actor_id, ["reader"], org_id)
    with db.connect("reader") as conn:
        assert conn.execute(
            "SELECT gov.access_decision(%s,'read',%s::uuid,'academic','program','p1','release-x','published')",
            (token, org_id),
        ).fetchone()[0] == "allowed"
        for args, expected in (
            ((token, "read", other_org, "academic", "program", "p1", "release-x", "published"), "scope_denied"),
            ((token, "edit", org_id, "academic", "program", "p1", "release-x", "published"), "permission_denied"),
            ((token, "read", org_id, "publication", "program", "p1", "release-x", "published"), "scope_denied"),
            ((token, "read", org_id, "academic", "program", "p2", "release-x", "published"), "allowed"),
            ((token, "read", org_id, "academic", "program", "p1", "release-y", "published"), "scope_denied"),
            ((token, "read", org_id, "academic", "program", "p1", "release-x", "draft"), "scope_denied"),
            ((token, "read", org_id, "academic", "program", "p1", "release-x", "unknown"), "missing_context_or_unknown_scope"),
            ((token, "read", org_id, "academic", "program", "p1", "release-x", "omitted"), "missing_context_or_unknown_scope"),
            ((token, "read", org_id, "academic", "program", "", "release-x", "published"), "missing_context_or_unknown_scope"),
            (("bogus-token", "read", org_id, "academic", "program", "p1", "release-x", "published"), "invalid_server_identity"),
            ((None, "read", org_id, "academic", "program", "p1", "release-x", "published"), "invalid_server_identity"),
        ):
            got = conn.execute("SELECT gov.access_decision(%s,%s,%s::uuid,%s,%s,%s,%s,%s)", args).fetchone()[0]
            assert got == expected, (args, got, expected)
        # unrestricted object scope still denies unknown/omitted request values (checked above).
    # actor/login mismatch: token bound to reader login role can't be used from importer login role.
    with db.connect("importer") as conn:
        assert conn.execute(
            "SELECT gov.access_decision(%s,'read',%s::uuid,'academic','program','p1','release-x','published')",
            (token, org_id),
        ).fetchone()[0] == "invalid_server_identity"
    # not_applicable semantics: grant not_applicable on release matches only explicit not_applicable.
    with db.admin() as admin:
        actor_na = db.create_actor(admin, "na-actor")
        decision_na = admin.execute(
            "INSERT INTO gov.editorial_decision(organization_id, decision_kind, actor_id, rationale) "
            "VALUES (%s,'accept',%s,'na bootstrap') RETURNING id",
            (org_id, actor_na),
        ).fetchone()[0]
        insert_grant(
            admin, organization_id=org_id, actor_id=actor_na, permission="read",
            module_scope="unrestricted", object_scope="unrestricted",
            operation_scope="explicit:read", release_scope="not_applicable",
            data_status_scope="unrestricted", decision_id=str(decision_na),
            organization_scope="unrestricted",
        )
        admin.commit()
    token2 = db.issue_token_for("reader", actor_na, ["reader"], org_id)
    with db.connect("reader") as conn:
        assert conn.execute(
            "SELECT gov.access_decision(%s,'read',%s::uuid,'academic','program','p1','not_applicable','published')",
            (token2, org_id),
        ).fetchone()[0] == "allowed"
        assert conn.execute(
            "SELECT gov.access_decision(%s,'read',%s::uuid,'academic','program','p1','release-x','published')",
            (token2, org_id),
        ).fetchone()[0] == "scope_denied"
    # expired/future/revoked/unknown period grants deny writes at the operation boundary.
    # Leave a full day of margin if the assertions cross midnight UTC.
    today = datetime.now(UTC).date()
    for valid_from, valid_to, vfo, vto, expected in (
        (today - timedelta(days=10), today - timedelta(days=1), False, False, "grant_expired"),
        (today + timedelta(days=2), None, False, True, "grant_not_yet_valid"),
        (None, None, False, False, "grant_period_unknown"),
    ):
        with db.admin() as admin:
            exp_actor = db.create_actor(admin, f"exp-{secrets.token_hex(2)}")
            insert_grant(
                admin, organization_id=org_id, actor_id=exp_actor, permission="edit",
                module_scope="unrestricted", object_scope="unrestricted",
                operation_scope="explicit:edit", release_scope="unrestricted",
                data_status_scope="unrestricted", valid_from=valid_from, valid_to=valid_to,
                valid_from_open=vfo, valid_to_open=vto,
            )
            admin.commit()
        tok = db.issue_token_for("editor", exp_actor, ["editor"], org_id)
        with db.connect("editor") as conn:
            with pytest.raises(psycopg.Error) as exc:
                conn.execute(
                    """SELECT core.create_organization(p_token=>%s,p_organization_id=>%s::uuid,
                        p_official_name=>'x',p_organization_kind=>'university',p_legal_form=>NULL,
                        p_official_site=>NULL,p_status=>'unknown')""",
                    (tok, str(uuid.uuid4())),
                )
            assert "permission_denied" in exc.value.diag.message_primary
            assert expected in str(exc.value.diag.message_detail or "") or expected in str(exc.value)

    # Direct SQL from every application login role is denied on representative tables.
    statements = [
        "SELECT count(*) FROM core.organization_version",
        "INSERT INTO prv.source(source_key,name,source_type,authority_level) VALUES ('x','x','other','unknown')",
        "UPDATE prv.claim SET value_text='x'",
        "DELETE FROM ing.quarantine_item",
        "SELECT count(*) FROM pub.release",
        "INSERT INTO pub.release(scope_org_id,channel,release_key,created_by) VALUES (gen_random_uuid(),'x','x',gen_random_uuid())",
        "SELECT count(*) FROM prv.version_catalog",
        "SELECT count(*) FROM prv.accepted_fact",
    ]
    for role_key in ("importer", "editor", "reviewer", "reader", "service"):
        with db.connect(role_key) as conn:
            for sql in statements:
                with pytest.raises(psycopg.Error) as exc:
                    conn.execute(sql)
                assert exc.value.sqlstate == "42501", (role_key, sql, exc.value)
                conn.rollback()
            # Internal SECURITY DEFINER helpers are also not callable by application roles.
            with pytest.raises(psycopg.Error) as exc:
                conn.execute("SELECT gov._resolve_session('x')")
            assert exc.value.sqlstate == "42501"
            conn.rollback()
            with pytest.raises(psycopg.Error) as exc:
                conn.execute("SELECT prv.require_provenance(gen_random_uuid(),gen_random_uuid(),gen_random_uuid(),now())")
            assert exc.value.sqlstate == "42501"
            conn.rollback()
    # service role can execute revoke_grant only through checked API; other mutations remain denied.
    with db.connect("service") as conn:
        assert conn.execute("SELECT count(*) FROM pg_proc WHERE proname='revoke_grant'").fetchone()[0] >= 1
        with pytest.raises(psycopg.Error) as exc:
            conn.execute(
                "SELECT pub.create_release(NULL::text, gen_random_uuid(), 'academic', 'x', NULL::text, NULL::uuid, NULL::text)"
            )
        assert exc.value.sqlstate == "42501"
        conn.rollback()
    # pooled connection: transaction-local client claims cannot forge actor/org; server token remains authoritative.
    with db.connect("reader", autocommit=True) as conn:
        conn.execute("SET andromeda.actor_id = 'forged'; SET andromeda.organization_id = 'forged'")
        decision = conn.execute(
            "SELECT gov.access_decision(%s,'read',%s::uuid,'academic','program','p1','not_applicable','published')",
            (token2, org_id),
        ).fetchone()[0]
        assert decision == "allowed"
        # Same pool connection can serve another server-issued session for another actor in the same login role.
        with db.admin() as admin:
            actor2 = db.create_actor(admin, "matrix-actor-2")
            insert_grant(admin, organization_id=org_id, actor_id=actor2, permission="read",
                         module_scope="unrestricted", object_scope="unrestricted",
                         operation_scope="explicit:read", release_scope="unrestricted",
                         data_status_scope="unrestricted", organization_scope="unrestricted")
            admin.commit()
            tok_actor2 = db.issue_token_for("reader", actor2, ["reader"], org_id)
        assert conn.execute(
            "SELECT gov.access_decision(%s,'read',%s::uuid,'academic','program','p1','not_applicable','published')",
            (tok_actor2, org_id),
        ).fetchone()[0] == "allowed"
        # Client-provided token for another login role fails even on the same pooled connection.
        with db.admin() as admin:
            tok_wrong_role = db.issue_token_for("editor", actor2, ["editor"], org_id)
        assert conn.execute(
            "SELECT gov.access_decision(%s,'read',%s::uuid,'academic','program','p1','not_applicable','published')",
            (tok_wrong_role, org_id),
        ).fetchone()[0] == "invalid_server_identity"


def test_interorganization_isolation_revocation_historical_and_joint_program(imported_db, imported_base):
    # Real BMSTU release for historical read after revoke.
    org_id, roles = imported_base["organization_id"], imported_base["roles"]
    report = imported_base["report"]
    refs = [(c["kind"], c["ref"]) for c in report["components"]]
    with imported_db.connect("editor", autocommit=True) as editor_conn, \
         imported_db.connect("reviewer", autocommit=True) as reviewer_conn, \
         imported_db.connect("reader", autocommit=True) as reader_conn:
        release = ops.publish_release(
            editor_conn, roles["editor"]["token"], reviewer_conn, roles["reviewer"]["token"],
            org_id, "academic", "security-release-v1", refs,
            source_bundle_digest=report["bundle_digest"], activate=True,
            reason="release for security revocation test",
        )
        assert release["validation"]["status"] == "passed", release["validation"]
        release_id = release["release_id"]
        reader_token = roles["reader"]["token"]
        assert ops.read_active_release(reader_conn, reader_token, org_id, "academic")["id"] == release_id
    # Grant ids for reader actor.
    with imported_db.admin() as admin:
        reader_actor = roles["reader"]["actor_id"]
        grants = admin.execute(
            "SELECT id, permission_code FROM gov.permission_grant WHERE actor_id=%s::uuid ORDER BY permission_code",
            (reader_actor,),
        ).fetchall()
        assert any(g[1] == "read" for g in grants)
        read_grant = next(g[0] for g in grants if g[1] == "read")
    service_token = imported_base["roles"].get("service", {}).get("token")
    # imported_base was created without administer service; use admin to insert revoke via function with a
    # dedicated service actor granted administer on the organization.
    with imported_db.admin() as admin:
        service_actor = imported_db.create_actor(admin, "security-service", "service")
        admin.commit()
    with imported_db.admin() as admin:
        insert_grant(admin, organization_id=org_id, actor_id=service_actor, permission="administer",
                     module_scope="unrestricted", object_scope="unrestricted",
                     operation_scope="explicit:administer", release_scope="unrestricted",
                     data_status_scope="unrestricted")
        admin.commit()
    service_token = imported_db.issue_token_for("service", service_actor, ["service"], org_id)
    with imported_db.connect("service", autocommit=True) as service_conn:
        epoch_after = service_conn.execute(
            "SELECT gov.revoke_grant(%s,%s::uuid,%s::uuid,'security test revoke')",
            (service_token, org_id, str(read_grant)),
        ).fetchone()[0]
        assert epoch_after is not None
    # New reader token has current epoch but grant is revoked; old token is stale.
    new_reader_token = imported_db.issue_token_for("reader", reader_actor, ["reader"], org_id)
    with imported_db.connect("reader") as conn:
        with pytest.raises(psycopg.Error) as exc:
            conn.execute("SELECT pub.read_release(%s,%s::uuid)", (reader_token, release_id))
        assert "permission_denied" in exc.value.diag.message_primary
        conn.rollback()
        with pytest.raises(psycopg.Error) as exc:
            conn.execute("SELECT pub.read_release(%s,%s::uuid)", (new_reader_token, release_id))
        assert "permission_denied" in exc.value.diag.message_primary
        conn.rollback()
    # Historical release remains in DB and admin can verify evidence unchanged.
    with imported_db.admin() as admin:
        assert admin.execute("SELECT status FROM pub.release WHERE id=%s::uuid", (release_id,)).fetchone()[0] == "validated"
        assert admin.execute("SELECT count(*) FROM pub.release_manifest_entry WHERE release_id=%s::uuid", (release_id,)).fetchone()[0] == len(refs)

    # Inter-organization isolation and joint program permissions on a fresh database.
    create_org_with_provenance(imported_db, label="iso-a")
    # Use a clean fresh db fixture? imported_db has real BMSTU data; create separate orgs on it is fine.
    a = create_org_with_provenance(imported_db, label="joint-a")
    b = create_org_with_provenance(imported_db, label="joint-b")
    a_id, b_id = a["org_id"], b["org_id"]
    # Actor with edit only on A cannot write/create under B.
    with imported_db.connect("editor") as conn:
        with pytest.raises(psycopg.Error) as exc:
            conn.execute(
                """SELECT core.create_org_unit(p_token=>%s,p_organization_id=>%s::uuid,
                    p_unit_type_code=>'department',p_name=>'Forbidden',p_official_code=>NULL,
                    p_official_code_status=>'unknown',p_status=>'unknown',p_branch_status=>'unknown',
                    p_description=>NULL,p_observation_id=>%s::uuid,p_decision_id=>%s::uuid)""",
                (a["roles"]["editor"]["token"], b_id, b["prov"]["observation_id"], b["prov"]["decision_id"]),
            )
        assert "permission_denied" in exc.value.diag.message_primary
        conn.rollback()
    # Importer A cannot register raw source under B.
    with imported_db.connect("importer") as conn:
        with pytest.raises(psycopg.Error) as exc:
            conn.execute(
                "SELECT prv.register_source(%s,%s::uuid,%s,'x','other','unknown')",
                (a["roles"]["importer"]["token"], b_id, "forged-" + secrets.token_hex(3)),
            )
        assert "permission_denied" in exc.value.diag.message_primary
        conn.rollback()
    # Joint program creation requires explicit edit authority on every partner organization.
    with imported_db.admin() as admin:
        insert_grant(
            admin, organization_id=b_id, actor_id=a["roles"]["editor"]["actor_id"],
            permission="edit", module_scope="unrestricted", object_scope="unrestricted",
            operation_scope="explicit:edit", release_scope="unrestricted",
            data_status_scope="unrestricted", organization_scope=f"explicit:{b_id}",
        )
        admin.commit()
    # Joint program: create direction/program with partner B; reader with read only on A denied; granting B allows.
    with imported_db.connect("editor", autocommit=True) as conn:
        d = conn.execute(
            """SELECT prg.create_direction(p_token=>%s,p_organization_id=>%s::uuid,
                p_level_code=>'bachelor',p_official_code=>'77.77.77',p_name=>'Joint direction',
                p_observation_id=>%s::uuid,p_decision_id=>%s::uuid)""",
            (a["roles"]["editor"]["token"], a_id, a["prov"]["observation_id"], a["prov"]["decision_id"]),
        ).fetchone()[0]
        joint = conn.execute(
            """SELECT prg.create_joint_program(p_token=>%s,p_organization_id=>%s::uuid,
                p_direction_id=>%s::uuid,p_name=>'Joint program synthetic',
                p_partner_organization_ids=>ARRAY[%s::uuid],p_agreement_title=>'Synthetic joint agreement',
                p_document_edition_id=>%s::uuid,p_observation_id=>%s::uuid,
                p_decision_id=>%s::uuid,p_idempotency_key=>%s)""",
            (a["roles"]["editor"]["token"], a_id, d["entity_id"], b_id,
             a["prov"]["edition_id"], a["prov"]["observation_id"], a["prov"]["decision_id"],
             "joint-security-program"),
        ).fetchone()[0]
        prof = conn.execute(
            """SELECT prg.create_profile(p_token=>%s,p_organization_id=>%s::uuid,
                p_program_id=>%s::uuid,p_name=>'Joint profile',p_profile_code=>'JP-1',
                p_profile_code_status=>'known',
                p_observation_id=>%s::uuid,p_decision_id=>%s::uuid)""",
            (a["roles"]["editor"]["token"], a_id, joint["entity_id"],
             a["prov"]["observation_id"], a["prov"]["decision_id"]),
        ).fetchone()[0]
        impl = conn.execute(
            """SELECT prg.create_implementation(p_token=>%s,p_organization_id=>%s::uuid,
                p_program_id=>%s::uuid,p_admission_year=>2026,p_profile_id=>%s::uuid,
                p_study_form=>'очная',p_study_form_status=>'known',p_language=>'ru',
                p_language_status=>'known',p_campus_state=>'unknown',
                p_standard_state=>'unknown',p_joint_agreement_id=>%s::uuid,
                p_status=>'active',p_observation_id=>%s::uuid,p_decision_id=>%s::uuid)""",
            (a["roles"]["editor"]["token"], a_id, joint["entity_id"], prof["entity_id"],
             joint["agreement_id"], a["prov"]["observation_id"], a["prov"]["decision_id"]),
        ).fetchone()[0]
    # reader_actor from BMSTU roles has no read grant on A or B -> denied.
    with imported_db.connect("reader") as conn:
        with pytest.raises(psycopg.Error) as exc:
            conn.execute("SELECT prg.read_joint_implementation(%s,%s::uuid)",
                         (new_reader_token, impl["entity_id"]))
        assert "permission_denied" in exc.value.diag.message_primary
        conn.rollback()
    # Set up a reader actor with read on A only (fresh actor/session).
    with imported_db.admin() as admin:
        joint_actor = imported_db.create_actor(admin, "joint-reader", "user")
        admin.commit()
    with imported_db.admin() as admin:
        insert_grant(admin, organization_id=a_id, actor_id=joint_actor, permission="read",
                     module_scope="unrestricted", object_scope="unrestricted",
                     operation_scope="explicit:read", release_scope="unrestricted",
                     data_status_scope="unrestricted", organization_scope=f"explicit:{a_id}")
        admin.commit()
    tok_a_only = imported_db.issue_token_for("reader", joint_actor, ["reader"], a_id)
    with imported_db.connect("reader") as conn:
        with pytest.raises(psycopg.Error) as exc:
            conn.execute("SELECT prg.read_joint_implementation(%s,%s::uuid)",
                         (tok_a_only, impl["entity_id"]))
        assert "permission_denied" in exc.value.diag.message_primary
        conn.rollback()
    # Grant read on B and reissue session; both sides authorized -> allowed.
    with imported_db.admin() as admin:
        insert_grant(admin, organization_id=b_id, actor_id=joint_actor, permission="read",
                     module_scope="unrestricted", object_scope="unrestricted",
                     operation_scope="explicit:read", release_scope="unrestricted",
                     data_status_scope="unrestricted", organization_scope=f"explicit:{b_id}")
        admin.commit()
    tok_both = imported_db.issue_token_for("reader", joint_actor, ["reader"], a_id)
    with imported_db.connect("reader", autocommit=True) as conn:
        payload = conn.execute("SELECT prg.read_joint_implementation(%s,%s::uuid)",
                               (tok_both, impl["entity_id"])).fetchone()[0]
        assert {str(x) for x in payload["organizations"]} == {a_id, b_id}
        assert len(payload["participants"]) == 2
    # Publish authorization for joint program: editor token with publish on A only is denied joint array.
    with imported_db.connect("editor") as conn:
        with pytest.raises(psycopg.Error) as exc:
            conn.execute("SELECT gov.authorize_joint(%s,'publish',ARRAY[%s::uuid,%s::uuid],'publication','release','joint','not_applicable','published')",
                         (a["roles"]["editor"]["token"], a_id, b_id))
        assert "permission_denied" in exc.value.diag.message_primary
        conn.rollback()
    # Add publish grant for same editor actor on B; reissue token; authorize_joint succeeds.
    with imported_db.admin() as admin:
        editor_actor = a["roles"]["editor"]["actor_id"]
        insert_grant(admin, organization_id=b_id, actor_id=editor_actor, permission="publish",
                     module_scope="unrestricted", object_scope="unrestricted",
                     operation_scope="explicit:publish", release_scope="unrestricted",
                     data_status_scope="unrestricted", organization_scope="unrestricted")
        admin.commit()
    tok_both_editor = imported_db.issue_token_for("editor", editor_actor, ["editor"], a_id)
    with imported_db.connect("editor", autocommit=True) as conn:
        actor_id = conn.execute(
            "SELECT gov.authorize_joint(%s,'publish',ARRAY[%s::uuid,%s::uuid],'publication','release','joint','not_applicable','published')",
            (tok_both_editor, a_id, b_id),
        ).fetchone()[0]
        assert str(actor_id) == editor_actor
