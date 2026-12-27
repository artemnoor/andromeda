"""M3 academic core tests."""
from __future__ import annotations

import secrets
import uuid
from contextlib import nullcontext

import psycopg
import pytest
from auth_helpers import create_org_with_provenance
from test_m1_foundation import insert_grant


def create_taxonomy(db, org_id, roles, prov, *, key="tax-16", name="Taxonomy 16", status="active"):
    with db.connect("editor", autocommit=True) as conn:
        return conn.execute(
            """SELECT cls.create_taxonomy(
                p_token => %s, p_organization_id => %s::uuid, p_taxonomy_key => %s,
                p_name => %s, p_purpose => 'classification fixture', p_publisher_ref => 'fixture',
                p_status => %s, p_observation_id => %s::uuid, p_decision_id => %s::uuid,
                p_idempotency_key => %s)""",
            (roles["editor"]["token"], org_id, key, name, status,
             prov["observation_id"], prov["decision_id"], f"tax-{key}-{secrets.token_hex(3)}"),
        ).fetchone()[0]


def create_taxonomy_version(db, org_id, roles, prov, *, taxonomy_id, label="v1",
                            digest=None, status="published", connection=None):
    with (nullcontext(connection) if connection is not None else db.connect("editor", autocommit=True)) as conn:
        return conn.execute(
            """SELECT cls.create_taxonomy_version(
                p_token => %s, p_organization_id => %s::uuid, p_taxonomy_id => %s::uuid,
                p_version_label => %s, p_definition_digest => %s, p_status => %s,
                p_observation_id => %s::uuid, p_decision_id => %s::uuid,
                p_idempotency_key => %s)""",
            (roles["editor"]["token"], org_id, taxonomy_id, label, digest, status,
             prov["observation_id"], prov["decision_id"], f"taxv-{label}-{secrets.token_hex(3)}"),
        ).fetchone()[0]


def create_category(db, org_id, roles, prov, *, version_id, code, name=None, ordinal=1,
                    definition="Definition", parent_id=None, connection=None):
    with (nullcontext(connection) if connection is not None else db.connect("editor", autocommit=True)) as conn:
        return conn.execute(
            """SELECT cls.create_taxonomy_category(
                p_token => %s, p_organization_id => %s::uuid, p_taxonomy_version_id => %s::uuid,
                p_code => %s, p_name => %s, p_definition => %s, p_ordinal => %s,
                p_parent_category_id => %s::uuid, p_observation_id => %s::uuid,
                p_decision_id => %s::uuid, p_idempotency_key => %s)""",
            (roles["editor"]["token"], org_id, version_id, code, name or f"Category {code}",
             definition, ordinal, parent_id, prov["observation_id"], prov["decision_id"],
             f"cat-{code}-{secrets.token_hex(4)}"),
        ).fetchone()[0]


def create_direction(db, org_id, roles, prov, *, code="01.03.02", name="Direction", level="not_stated",
                     classifier_id=None, qualification=None):
    with db.connect("editor", autocommit=True) as conn:
        return conn.execute(
            """SELECT prg.create_direction(
                p_token => %s, p_organization_id => %s::uuid, p_level_code => %s,
                p_official_code => %s, p_name => %s, p_classifier_entry_id => %s::uuid,
                p_qualification_label_observed => %s, p_observation_id => %s::uuid,
                p_decision_id => %s::uuid, p_idempotency_key => %s)""",
            (roles["editor"]["token"], org_id, level, code, name, classifier_id, qualification,
             prov["observation_id"], prov["decision_id"], f"dir-{code}-{secrets.token_hex(4)}"),
        ).fetchone()[0]


def create_program(db, org_id, roles, prov, *, direction_id, name="Program", kind="main",
                   year=2026, status="active"):
    with db.connect("editor", autocommit=True) as conn:
        return conn.execute(
            """SELECT prg.create_program(
                p_token => %s, p_organization_id => %s::uuid, p_direction_id => %s::uuid,
                p_name => %s, p_program_kind => %s, p_status => %s,
                p_first_admission_year => %s, p_description => NULL,
                p_observation_id => %s::uuid, p_decision_id => %s::uuid,
                p_idempotency_key => %s)""",
            (roles["editor"]["token"], org_id, direction_id, name, kind, status, year,
             prov["observation_id"], prov["decision_id"], f"prog-{secrets.token_hex(4)}"),
        ).fetchone()[0]


def create_profile(db, org_id, roles, prov, *, program_id, name="Profile", code="P1",
                   code_status="known", kind="profile", status="active"):
    with db.connect("editor", autocommit=True) as conn:
        return conn.execute(
            """SELECT prg.create_profile(
                p_token => %s, p_organization_id => %s::uuid, p_program_id => %s::uuid,
                p_name => %s, p_profile_code => %s, p_profile_code_status => %s,
                p_profile_kind => %s, p_status => %s, p_observation_id => %s::uuid,
                p_decision_id => %s::uuid, p_idempotency_key => %s)""",
            (roles["editor"]["token"], org_id, program_id, name, code, code_status, kind, status,
             prov["observation_id"], prov["decision_id"], f"profile-{secrets.token_hex(4)}"),
        ).fetchone()[0]


def create_implementation(db, org_id, roles, prov, *, program_id, profile_id=None, year=2026,
                          form="очная", form_status="known", language="ru", language_status="known",
                          duration_months=48, duration_text="4 года", campus_state="known",
                          standard_id=None, standard_state="unknown", agreement_id=None,
                          status="active", supersedes=None, implementation_id=None, idem=None):
    if implementation_id is None:
        sql = """SELECT prg.create_implementation(
            p_token => %s, p_organization_id => %s::uuid, p_program_id => %s::uuid,
            p_admission_year => %s, p_profile_id => %s::uuid, p_study_form => %s,
            p_study_form_status => %s, p_language => %s, p_language_status => %s,
            p_duration_months => %s, p_duration_text => %s, p_campus_state => %s,
            p_standard_id => %s::uuid, p_standard_state => %s, p_joint_agreement_id => %s::uuid,
            p_status => %s, p_observation_id => %s::uuid, p_decision_id => %s::uuid,
            p_idempotency_key => %s)"""
        params = (roles["editor"]["token"], org_id, program_id, year, profile_id, form, form_status,
                  language, language_status, duration_months, duration_text, campus_state,
                  standard_id, standard_state, agreement_id, status,
                  prov["observation_id"], prov["decision_id"], idem or f"impl-{secrets.token_hex(4)}")
    else:
        sql = """SELECT prg.add_implementation_version(
            p_token => %s, p_organization_id => %s::uuid, p_implementation_id => %s::uuid,
            p_admission_year => %s, p_profile_id => %s::uuid, p_study_form => %s,
            p_study_form_status => %s, p_language => %s, p_language_status => %s,
            p_duration_months => %s, p_duration_text => %s, p_campus_state => %s,
            p_standard_id => %s::uuid, p_standard_state => %s, p_joint_agreement_id => %s::uuid,
            p_status => %s, p_supersedes_version_id => %s::uuid,
            p_observation_id => %s::uuid, p_decision_id => %s::uuid,
            p_idempotency_key => %s)"""
        params = (roles["editor"]["token"], org_id, implementation_id, year, profile_id, form, form_status,
                  language, language_status, duration_months, duration_text, campus_state,
                  standard_id, standard_state, agreement_id, status, supersedes,
                  prov["observation_id"], prov["decision_id"], idem or f"implv-{secrets.token_hex(4)}")
    with db.connect("editor", autocommit=True) as conn:
        return conn.execute(sql, params).fetchone()[0]


def test_taxonomy_classifier_and_unknown_education_values(db):
    org = create_org_with_provenance(db, label="tax-org")
    org_id, roles, prov = org["org_id"], org["roles"], org["prov"]
    with db.admin() as admin:
        artifact_sha = admin.execute(
            "SELECT sha256 FROM prv.source_artifact WHERE id=%s::uuid", (prov["artifact_id"],)
        ).fetchone()[0]
    # Two taxonomies remain separate even when category codes overlap.
    t16 = create_taxonomy(db, org_id, roles, prov, key="bmstu-subject-domain-16", name="BMSTU 16")
    t22 = create_taxonomy(db, org_id, roles, prov, key="taxonomy-22", name="Taxonomy 22")
    with db.connect("editor", autocommit=False) as conn:
        v16 = create_taxonomy_version(db, org_id, roles, prov, connection=conn, taxonomy_id=t16, label="v1", digest=artifact_sha)
        v22 = create_taxonomy_version(db, org_id, roles, prov, connection=conn, taxonomy_id=t22, label="taxonomy-22.v1", digest=artifact_sha)
        parent = create_category(db, org_id, roles, prov, connection=conn, version_id=v16, code="01", ordinal=1)
        child = create_category(db, org_id, roles, prov, connection=conn, version_id=v16, code="01.1", ordinal=2, parent_id=parent)
        c22 = create_category(db, org_id, roles, prov, connection=conn, version_id=v22, code="01", ordinal=1)
        assert parent != c22
        assert child not in (parent, c22)
        # Category parent from another version is rejected; self-parent is rejected.
        with pytest.raises(psycopg.Error) as exc, conn.transaction():
            conn.execute(
                """SELECT cls.create_taxonomy_category(
                    p_token => %s, p_organization_id => %s::uuid, p_taxonomy_version_id => %s::uuid,
                    p_code => 'bad-cross', p_name => 'Bad', p_definition => 'Bad', p_ordinal => 3,
                    p_parent_category_id => %s::uuid, p_observation_id => %s::uuid,
                    p_decision_id => %s::uuid)""",
                (roles["editor"]["token"], org_id, v16, c22, prov["observation_id"], prov["decision_id"]),
            )
        assert exc.value.sqlstate == "23503"
        assert exc.value.diag.message_primary == "category_parent_version_mismatch"
    # Definition digest must match the stored source artifact, not a caller-supplied fake.
    with db.connect("editor", autocommit=True) as conn:
        with pytest.raises(psycopg.Error) as exc:
            conn.execute(
                """SELECT cls.create_taxonomy_version(
                    p_token => %s, p_organization_id => %s::uuid, p_taxonomy_id => %s::uuid,
                    p_version_label => 'fake-digest', p_definition_digest => %s,
                    p_observation_id => %s::uuid, p_decision_id => %s::uuid)""",
                (roles["editor"]["token"], org_id, t16, "0" * 64,
                 prov["observation_id"], prov["decision_id"]),
            )
        assert "definition_digest_mismatch" in exc.value.diag.message_primary
    # Classifier entry and unknown education level handling.
    with db.connect("editor", autocommit=True) as conn:
        entry = conn.execute(
            """SELECT prg.create_classifier_entry(
                p_token => %s, p_organization_id => %s::uuid, p_classifier_key => 'okso',
                p_classifier_version => '2026', p_code => '01.03.02', p_name => 'Applied math',
                p_level_code => 'bachelor', p_observation_id => %s::uuid,
                p_decision_id => %s::uuid)""",
            (roles["editor"]["token"], org_id, prov["observation_id"], prov["decision_id"]),
        ).fetchone()[0]
        assert entry
        with pytest.raises(psycopg.Error) as exc:
            conn.execute(
                """SELECT prg.create_direction(
                    p_token => %s, p_organization_id => %s::uuid, p_level_code => 'bogus',
                    p_official_code => '99.99.99', p_name => 'Bad level',
                    p_observation_id => %s::uuid, p_decision_id => %s::uuid)""",
                (roles["editor"]["token"], org_id, prov["observation_id"], prov["decision_id"]),
            )
        assert "unknown_education_level" in exc.value.diag.message_primary


def test_programs_codes_unknowns_multiple_implementations_and_relations(db):
    org = create_org_with_provenance(db, label="academic-org")
    org2 = create_org_with_provenance(db, label="academic-org2")
    org_id, roles, prov = org["org_id"], org["roles"], org["prov"]
    # Two organizations may use the same direction code; both remain distinct.
    d1 = create_direction(db, org_id, roles, prov, code="01.03.02", name="Applied Math",
                          qualification="бакалавр")
    d2 = create_direction(db, org2["org_id"], org2["roles"], org2["prov"], code="01.03.02",
                          name="Applied Math other university")
    assert d1["entity_id"] != d2["entity_id"]
    # Direction -> program -> profile -> implementation chain.
    p1 = create_program(db, org_id, roles, prov, direction_id=d1["entity_id"], name="Program A",
                        year=2026)
    p2 = create_program(db, org_id, roles, prov, direction_id=d1["entity_id"], name="Program B",
                        year=2026)
    assert p1["entity_id"] != p2["entity_id"]
    # Duplicate codes across programs are allowed (code is not a global ID).
    prof1 = create_profile(db, org_id, roles, prov, program_id=p1["entity_id"], name="Profile A",
                           code="01.03.02-01", code_status="known")
    prof2 = create_profile(db, org_id, roles, prov, program_id=p2["entity_id"], name="Profile B",
                           code="01.03.02-01", code_status="known")
    assert prof1["entity_id"] != prof2["entity_id"]
    # Explicit unknown profile code.
    prof_unknown = create_profile(db, org_id, roles, prov, program_id=p1["entity_id"],
                                  name="Unknown code profile", code=None, code_status="unknown")
    # Program owned by creator automatically.
    impl1 = create_implementation(db, org_id, roles, prov, program_id=p1["entity_id"],
                                  profile_id=prof1["entity_id"], year=2026, form="очная",
                                  language="ru", duration_months=48, duration_text="4 года",
                                  campus_state="known", standard_state="unverified")
    # Second implementation of the same program (another year/form).
    impl2 = create_implementation(db, org_id, roles, prov, program_id=p1["entity_id"],
                                  profile_id=prof_unknown["entity_id"], year=2025,
                                  form="заочная", language="ru", duration_months=60,
                                  duration_text="5 лет", campus_state="unknown",
                                  standard_state="unknown")
    assert impl1["entity_id"] != impl2["entity_id"]
    # Explicit unknowns preserved; no zero/false substitution.
    with db.admin() as admin:
        rows = admin.execute(
            "SELECT entity_id, study_form, language, standard_state, standard_id, campus_state "
            "FROM prg.implementation_version WHERE entity_id = ANY(%s::uuid[])",
            ([impl1["entity_id"], impl2["entity_id"]],),
        ).fetchall()
        assert len(rows) == 2
        unknown_impl = next(r for r in rows if str(r[0]) == impl2["entity_id"])
        assert unknown_impl[1] == "заочная" and unknown_impl[4] is None and unknown_impl[3] == "unknown"
    # Missing form / language explicit not_stated (real BMSTU-like).
    impl3 = create_implementation(db, org_id, roles, prov, program_id=p2["entity_id"],
                                  profile_id=prof2["entity_id"], year=2026, form=None,
                                  form_status="not_stated", language=None, language_status="not_stated",
                                  duration_months=None, duration_text=None, campus_state="unverified",
                                  standard_state="unverified")
    assert impl3["entity_id"] not in (impl1["entity_id"], impl2["entity_id"])
    with db.connect("editor", autocommit=True) as conn:
        with pytest.raises(psycopg.Error) as exc:
            conn.execute(
                """SELECT prg.create_implementation(
                    p_token => %s, p_organization_id => %s::uuid, p_program_id => %s::uuid,
                    p_admission_year => 2026, p_study_form => NULL, p_study_form_status => 'known',
                    p_observation_id => %s::uuid, p_decision_id => %s::uuid)""",
                (roles["editor"]["token"], org_id, p1["entity_id"], prov["observation_id"], prov["decision_id"]),
            )
        assert "study_form_status_mismatch" in exc.value.diag.message_primary or exc.value.sqlstate == "23514"
    # Profile from another program is rejected.
    with db.connect("editor", autocommit=True) as conn:
        with pytest.raises(psycopg.Error) as exc:
            conn.execute(
                """SELECT prg.create_implementation(
                    p_token => %s, p_organization_id => %s::uuid, p_program_id => %s::uuid,
                    p_admission_year => 2026, p_profile_id => %s::uuid,
                    p_observation_id => %s::uuid, p_decision_id => %s::uuid)""",
                (roles["editor"]["token"], org_id, p1["entity_id"], prof2["entity_id"],
                 prov["observation_id"], prov["decision_id"]),
            )
        assert "profile_program_mismatch" in exc.value.diag.message_primary
    # Program in direction of another organization is rejected.
    with db.connect("editor", autocommit=True) as conn:
        with pytest.raises(psycopg.Error) as exc:
            conn.execute(
                """SELECT prg.create_program(
                    p_token => %s, p_organization_id => %s::uuid, p_direction_id => %s::uuid,
                    p_name => 'Wrong org', p_observation_id => %s::uuid,
                    p_decision_id => %s::uuid)""",
                (roles["editor"]["token"], org_id, d2["entity_id"],
                 prov["observation_id"], prov["decision_id"]),
            )
        assert "direction_scope_mismatch" in exc.value.diag.message_primary
    # Version change preserves program and implementation identities.
    with db.connect("editor", autocommit=True) as conn:
        p1v2 = conn.execute(
            """SELECT prg.add_program_version(
                p_token => %s, p_organization_id => %s::uuid, p_program_id => %s::uuid,
                p_name => 'Program A renamed', p_status => 'active',
                p_supersedes_version_id => %s::uuid, p_observation_id => %s::uuid,
                p_decision_id => %s::uuid, p_idempotency_key => %s)""",
            (roles["editor"]["token"], org_id, p1["entity_id"], p1["version_id"],
             prov["observation_id"], prov["decision_id"], "p1-v2"),
        ).fetchone()[0]
        impl1v2 = create_implementation(
            db, org_id, roles, prov, program_id=p1["entity_id"], implementation_id=impl1["entity_id"],
            profile_id=prof1["entity_id"], year=2026, form="очно-заочная", language="ru",
            duration_months=54, duration_text="4.5 года", campus_state="known",
            standard_state="unverified", supersedes=impl1["version_id"],
        )
        assert p1v2["entity_id"] == p1["entity_id"]
        assert impl1v2["entity_id"] == impl1["entity_id"]
        assert impl1v2["version_id"] != impl1["version_id"]
    with db.admin() as admin:
        assert admin.execute(
            "SELECT count(*) FROM prg.program_version WHERE entity_id=%s::uuid", (p1["entity_id"],)
        ).fetchone()[0] == 2
        assert admin.execute(
            "SELECT count(*) FROM prg.implementation_version WHERE entity_id=%s::uuid", (impl1["entity_id"],)
        ).fetchone()[0] == 2
    # Program-unit / implementation-unit / implementation-campus relations.
    with db.connect("editor", autocommit=True) as conn:
        u = conn.execute(
            """SELECT core.create_org_unit(
                p_token => %s, p_organization_id => %s::uuid, p_unit_type_code => 'department',
                p_name => 'Department', p_official_code => 'D1', p_official_code_status => 'known',
                p_status => 'active', p_branch_status => 'main_unit', p_description => NULL,
                p_observation_id => %s::uuid, p_decision_id => %s::uuid)""",
            (roles["editor"]["token"], org_id, prov["observation_id"], prov["decision_id"]),
        ).fetchone()[0]
        c = conn.execute(
            """SELECT core.create_campus(
                p_token => %s, p_organization_id => %s::uuid, p_name => 'Campus',
                p_name_status => 'known', p_address => NULL, p_city => NULL,
                p_region => NULL, p_coordinates => NULL, p_status => 'active',
                p_observation_id => %s::uuid, p_decision_id => %s::uuid)""",
            (roles["editor"]["token"], org_id, prov["observation_id"], prov["decision_id"]),
        ).fetchone()[0]
        pu = conn.execute(
            """SELECT prg.add_program_unit(
                p_token => %s, p_organization_id => %s::uuid, p_program_id => %s::uuid,
                p_org_unit_id => %s::uuid, p_relation_type => 'delivery',
                p_observation_id => %s::uuid, p_decision_id => %s::uuid)""",
            (roles["editor"]["token"], org_id, p1["entity_id"], u["entity_id"],
             prov["observation_id"], prov["decision_id"]),
        ).fetchone()[0]
        iu = conn.execute(
            """SELECT prg.add_implementation_unit(
                p_token => %s, p_organization_id => %s::uuid, p_implementation_id => %s::uuid,
                p_org_unit_id => %s::uuid, p_observation_id => %s::uuid,
                p_decision_id => %s::uuid)""",
            (roles["editor"]["token"], org_id, impl1["entity_id"], u["entity_id"],
             prov["observation_id"], prov["decision_id"]),
        ).fetchone()[0]
        ic = conn.execute(
            """SELECT prg.add_implementation_campus(
                p_token => %s, p_organization_id => %s::uuid, p_implementation_id => %s::uuid,
                p_campus_id => %s::uuid, p_observation_id => %s::uuid,
                p_decision_id => %s::uuid)""",
            (roles["editor"]["token"], org_id, impl1["entity_id"], c["entity_id"],
             prov["observation_id"], prov["decision_id"]),
        ).fetchone()[0]
        assert pu and iu and ic
    # Program relations: self forbidden, overlapping successor cycle rejected, disjoint allowed.
    with db.connect("editor", autocommit=True) as conn:
        with pytest.raises(psycopg.Error) as exc:
            conn.execute(
                """SELECT prg.create_program_relation(
                    p_token => %s, p_organization_id => %s::uuid, p_source_program_id => %s::uuid,
                    p_target_program_id => %s::uuid, p_relation_type => 'successor',
                    p_observation_id => %s::uuid, p_decision_id => %s::uuid)""",
                (roles["editor"]["token"], org_id, p1["entity_id"], p1["entity_id"],
                 prov["observation_id"], prov["decision_id"]),
            )
        assert exc.value.sqlstate == "23514"
        conn.execute(
            """SELECT prg.create_program_relation(
                p_token => %s, p_organization_id => %s::uuid, p_source_program_id => %s::uuid,
                p_target_program_id => %s::uuid, p_relation_type => 'successor',
                p_valid_from => '2024-01-01'::date, p_valid_to => '2025-01-01'::date,
                p_observation_id => %s::uuid, p_decision_id => %s::uuid)""",
            (roles["editor"]["token"], org_id, p1["entity_id"], p2["entity_id"],
             prov["observation_id"], prov["decision_id"]),
        )
        with pytest.raises(psycopg.Error) as exc:
            conn.execute(
                """SELECT prg.create_program_relation(
                    p_token => %s, p_organization_id => %s::uuid, p_source_program_id => %s::uuid,
                    p_target_program_id => %s::uuid, p_relation_type => 'successor',
                    p_valid_from => '2024-06-01'::date, p_valid_to => '2025-06-01'::date,
                    p_observation_id => %s::uuid, p_decision_id => %s::uuid)""",
                (roles["editor"]["token"], org_id, p2["entity_id"], p1["entity_id"],
                 prov["observation_id"], prov["decision_id"]),
            )
        assert "program_relation_cycle" in exc.value.diag.message_primary
        conn.execute(
            """SELECT prg.create_program_relation(
                p_token => %s, p_organization_id => %s::uuid, p_source_program_id => %s::uuid,
                p_target_program_id => %s::uuid, p_relation_type => 'successor',
                p_valid_from => '2025-01-01'::date, p_valid_to => '2026-01-01'::date,
                p_observation_id => %s::uuid, p_decision_id => %s::uuid)""",
            (roles["editor"]["token"], org_id, p2["entity_id"], p1["entity_id"],
             prov["observation_id"], prov["decision_id"]),
        )
    # Versions immutable and no direct SQL for app roles.
    with db.admin() as admin:
        with pytest.raises(psycopg.Error) as exc:
            admin.execute("UPDATE prg.program_version SET name='tamper' WHERE entity_id=%s::uuid", (p1["entity_id"],))
        assert "immutable_record" in exc.value.diag.message_primary
        admin.rollback()
    with db.connect("editor") as conn:
        with pytest.raises(psycopg.Error) as exc:
            conn.execute("SELECT count(*) FROM prg.program_version")
        assert exc.value.sqlstate == "42501"


def test_known_standard_and_joint_program_implementation(db):
    org = create_org_with_provenance(db, label="joint-lead")
    partner = create_org_with_provenance(db, label="joint-partner")
    org_id, roles, prov = org["org_id"], org["roles"], org["prov"]
    # Joint objects require explicit authority from every participating organization.
    with db.admin() as admin:
        insert_grant(
            admin, organization_id=partner["org_id"], actor_id=roles["editor"]["actor_id"],
            permission="edit", module_scope="unrestricted", object_scope="unrestricted",
            operation_scope="explicit:edit", release_scope="unrestricted",
            data_status_scope="unrestricted", organization_scope=f"explicit:{partner['org_id']}",
        )
        admin.commit()
    d = create_direction(db, org_id, roles, prov, code="09.03.01", name="Informatics", level="bachelor")
    p = create_program(db, org_id, roles, prov, direction_id=d["entity_id"], name="Main program")
    prof = create_profile(db, org_id, roles, prov, program_id=p["entity_id"], name="Main profile",
                          code="09.03.01-01")
    # Known education standard references a real document edition.
    with db.connect("editor", autocommit=True) as conn:
        std = conn.execute(
            """SELECT prg.create_education_standard(
                p_token => %s, p_organization_id => %s::uuid, p_standard_code => 'FGOS-09.03.01',
                p_version_label => '2024', p_standard_name => 'Federal standard fixture',
                p_level_code => 'bachelor', p_document_edition_id => %s::uuid,
                p_observation_id => %s::uuid, p_decision_id => %s::uuid)""",
            (roles["editor"]["token"], org_id, prov["edition_id"],
             prov["observation_id"], prov["decision_id"]),
        ).fetchone()[0]
    impl = create_implementation(db, org_id, roles, prov, program_id=p["entity_id"],
                                profile_id=prof["entity_id"], year=2026, standard_id=std["entity_id"],
                                standard_state="known")
    with db.admin() as admin:
        row = admin.execute(
            "SELECT standard_id, standard_state FROM prg.implementation_version WHERE entity_id=%s::uuid",
            (impl["entity_id"],),
        ).fetchone()
        assert str(row[0]) == std["entity_id"] and row[1] == "known"
    # Direct joint kind without agreement rejected.
    with db.connect("editor", autocommit=True) as conn:
        with pytest.raises(psycopg.Error) as exc:
            conn.execute(
                """SELECT prg.create_program(
                    p_token => %s, p_organization_id => %s::uuid, p_direction_id => %s::uuid,
                    p_name => 'Joint by accident', p_program_kind => 'joint',
                    p_observation_id => %s::uuid, p_decision_id => %s::uuid)""",
                (roles["editor"]["token"], org_id, d["entity_id"], prov["observation_id"], prov["decision_id"]),
            )
        assert "joint_program_requires_agreement" in exc.value.diag.message_primary
    # Joint program with missing document edition rejected.
    with db.connect("editor", autocommit=True) as conn:
        with pytest.raises(psycopg.Error) as exc:
            conn.execute(
                """SELECT prg.create_joint_program(
                    p_token => %s, p_organization_id => %s::uuid, p_direction_id => %s::uuid,
                    p_name => 'Joint program', p_partner_organization_ids => ARRAY[%s::uuid],
                    p_agreement_title => 'Agreement', p_document_edition_id => %s::uuid,
                    p_observation_id => %s::uuid, p_decision_id => %s::uuid)""",
                (roles["editor"]["token"], org_id, d["entity_id"], partner["org_id"],
                 str(uuid.uuid4()), prov["observation_id"], prov["decision_id"]),
            )
        assert "document_edition_not_found" in exc.value.diag.message_primary
    # Complete joint program atomically creates owners, agreement, document edition and participants.
    with db.connect("editor", autocommit=True) as conn:
        joint = conn.execute(
            """SELECT prg.create_joint_program(
                p_token => %s, p_organization_id => %s::uuid, p_direction_id => %s::uuid,
                p_name => 'Joint program', p_partner_organization_ids => ARRAY[%s::uuid],
                p_agreement_title => 'Joint agreement fixture',
                p_document_edition_id => %s::uuid, p_observation_id => %s::uuid,
                p_decision_id => %s::uuid, p_idempotency_key => %s)""",
            (roles["editor"]["token"], org_id, d["entity_id"], partner["org_id"],
             prov["edition_id"], prov["observation_id"], prov["decision_id"], "joint-prog"),
        ).fetchone()[0]
    with db.admin() as admin:
        owners = admin.execute(
            "SELECT count(DISTINCT organization_id) FROM prg.program_owner WHERE program_id=%s::uuid",
            (joint["entity_id"],),
        ).fetchone()[0]
        participants = admin.execute(
            "SELECT count(DISTINCT participant_organization_id) FROM core.joint_agreement_participant "
            "WHERE agreement_id=%s::uuid", (joint["agreement_id"],),
        ).fetchone()[0]
        assert owners == 2 and participants == 2
    # Joint implementation requires agreement; with agreement it copies participants.
    with db.connect("editor", autocommit=True) as conn:
        with pytest.raises(psycopg.Error) as exc:
            conn.execute(
                """SELECT prg.create_implementation(
                    p_token => %s, p_organization_id => %s::uuid, p_program_id => %s::uuid,
                    p_admission_year => 2026, p_observation_id => %s::uuid,
                    p_decision_id => %s::uuid)""",
                (roles["editor"]["token"], org_id, joint["entity_id"],
                 prov["observation_id"], prov["decision_id"]),
            )
        assert "joint_implementation_requires_agreement" in exc.value.diag.message_primary
    jprof = create_profile(db, org_id, roles, prov, program_id=joint["entity_id"], name="Joint profile",
                           code="joint-01")
    jimpl = create_implementation(db, org_id, roles, prov, program_id=joint["entity_id"],
                                   profile_id=jprof["entity_id"], year=2026,
                                   agreement_id=joint["agreement_id"])
    with db.admin() as admin:
        parts = admin.execute(
            "SELECT organization_id, role FROM prg.implementation_participant WHERE implementation_id=%s::uuid ORDER BY role",
            (jimpl["entity_id"],),
        ).fetchall()
        assert len(parts) == 2
        assert {str(p[0]) for p in parts} == {org_id, partner["org_id"]}
        assert {p[1] for p in parts} == {"awarding", "partner"}
