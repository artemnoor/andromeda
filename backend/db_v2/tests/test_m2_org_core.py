"""M2 organizational core tests: typed relations, temporal cycles, concurrency, provenance."""
from __future__ import annotations

import secrets
import uuid
from concurrent.futures import ThreadPoolExecutor
from threading import Barrier

import psycopg
import pytest
from auth_helpers import create_org_with_provenance
from test_m1_foundation import insert_grant


def create_unit(db, org_id, roles, prov, *, name="Unit", code="U1", unit_type="department",
                code_status="known", status="active", branch="main_unit", idem=None):
    with db.connect("editor", autocommit=True) as conn:
        return conn.execute(
            """SELECT core.create_org_unit(
                p_token => %s, p_organization_id => %s::uuid, p_unit_type_code => %s,
                p_name => %s, p_official_code => %s, p_official_code_status => %s,
                p_status => %s, p_branch_status => %s, p_description => NULL,
                p_observation_id => %s::uuid, p_decision_id => %s::uuid,
                p_idempotency_key => %s)""",
            (roles["editor"]["token"], org_id, unit_type, name, code, code_status, status,
             branch, prov["observation_id"], prov["decision_id"], idem or f"unit-{secrets.token_hex(4)}"),
        ).fetchone()[0]


def create_campus(db, org_id, roles, prov, *, name="Main", name_status="known", city="Москва",
                  status="active", idem=None):
    with db.connect("editor", autocommit=True) as conn:
        return conn.execute(
            """SELECT core.create_campus(
                p_token => %s, p_organization_id => %s::uuid, p_name => %s, p_name_status => %s,
                p_address => NULL, p_city => %s, p_region => NULL, p_coordinates => NULL,
                p_status => %s, p_observation_id => %s::uuid, p_decision_id => %s::uuid,
                p_idempotency_key => %s)""",
            (roles["editor"]["token"], org_id, name, name_status, city, status,
             prov["observation_id"], prov["decision_id"], idem or f"campus-{secrets.token_hex(4)}"),
        ).fetchone()[0]


def add_relation(db, org_id, roles, prov, *, kind, from_kind, from_id, to_kind=None, to_id=None,
                 target_unknown=False, vf="2024-01-01", vt="2025-01-01", vfo=False, vto=False,
                 verification="verified", note=None, idem=None):
    with db.connect("editor", autocommit=True) as conn:
        return conn.execute(
            """SELECT core.create_org_relation(
                p_token => %s, p_organization_id => %s::uuid, p_relation_kind => %s,
                p_from_kind => %s, p_from_id => %s::uuid, p_to_kind => %s, p_to_id => %s::uuid,
                p_target_unknown => %s, p_verification_status => %s,
                p_valid_from => %s::date, p_valid_to => %s::date,
                p_valid_from_open => %s, p_valid_to_open => %s, p_note => %s,
                p_supersedes_id => NULL, p_observation_id => %s::uuid, p_decision_id => %s::uuid,
                p_idempotency_key => %s)""",
            (roles["editor"]["token"], org_id, kind, from_kind, from_id, to_kind, to_id,
             target_unknown, verification, vf, vt, vfo, vto, note,
             prov["observation_id"], prov["decision_id"], idem or f"rel-{secrets.token_hex(4)}"),
        ).fetchone()[0]


def test_organization_identity_rename_and_versions(db):
    a = create_org_with_provenance(db, label="same-name")
    b = create_org_with_provenance(db, label="same-name")
    assert a["org_id"] != b["org_id"]
    with db.admin() as admin:
        names = admin.execute(
            "SELECT entity_id, official_name FROM core.organization_version WHERE entity_id = ANY(%s::uuid[])",
            ([a["org_id"], b["org_id"]],),
        ).fetchall()
        assert len(names) == 2
        # Same official name, different internal identity: no merge.
        assert len({n[1] for n in names}) == 1
        identities = admin.execute(
            "SELECT entity_id, entity_kind FROM idn.identity WHERE entity_id = ANY(%s::uuid[])",
            ([a["org_id"], b["org_id"]],),
        ).fetchall()
        assert {r[0] for r in identities} == {uuid.UUID(a["org_id"]), uuid.UUID(b["org_id"])}
    # Historical designations: rename keeps the same ID and preserves old name.
    with db.connect("editor", autocommit=True) as conn:
        d1 = conn.execute(
            """SELECT core.add_designation(
                p_token => %s, p_organization_id => %s::uuid, p_subject_kind => 'organization',
                p_subject_id => %s::uuid, p_designation_value => %s, p_designation_kind => 'official',
                p_language => 'ru', p_valid_from => '2020-01-01'::date, p_valid_to => '2021-01-01'::date,
                p_valid_from_open => false, p_valid_to_open => false, p_status => 'historical',
                p_supersedes_id => NULL::uuid, p_observation_id => %s::uuid, p_decision_id => %s::uuid,
                p_idempotency_key => %s)""",
            (a["roles"]["editor"]["token"], a["org_id"], a["org_id"], "Old official name",
             a["prov"]["observation_id"], a["prov"]["decision_id"], "desig-old"),
        ).fetchone()[0]
        d2 = conn.execute(
            """SELECT core.add_designation(
                p_token => %s, p_organization_id => %s::uuid, p_subject_kind => 'organization',
                p_subject_id => %s::uuid, p_designation_value => %s, p_designation_kind => 'official',
                p_language => 'ru', p_valid_from => '2021-01-01'::date, p_valid_to => NULL::date,
                p_valid_from_open => false, p_valid_to_open => true, p_status => 'active',
                p_supersedes_id => %s::uuid, p_observation_id => %s::uuid, p_decision_id => %s::uuid,
                p_idempotency_key => %s)""",
            (a["roles"]["editor"]["token"], a["org_id"], a["org_id"], "New official name",
             d1, a["prov"]["observation_id"], a["prov"]["decision_id"], "desig-new"),
        ).fetchone()[0]
        assert d2 != d1
        v2 = conn.execute(
            """SELECT core.add_organization_version(
                p_token => %s, p_organization_id => %s::uuid, p_entity_id => %s::uuid,
                p_official_name => %s, p_organization_kind => 'university', p_legal_form => 'ФГБОУ ВО',
                p_official_site => 'https://example.test', p_status => 'reorganizing',
                p_valid_from => NULL::date, p_valid_to => NULL::date,
                p_valid_from_open => false, p_valid_to_open => false,
                p_supersedes_version_id => %s::uuid, p_observation_id => %s::uuid,
                p_decision_id => %s::uuid, p_idempotency_key => %s)""",
            (a["roles"]["editor"]["token"], a["org_id"], a["org_id"], "New official name",
             a["organization"]["version_id"], a["prov"]["observation_id"], a["prov"]["decision_id"],
             "org-v2"),
        ).fetchone()[0]
    with db.admin() as admin:
        assert admin.execute("SELECT count(*) FROM core.entity_designation WHERE subject_id=%s::uuid",
                             (a["org_id"],)).fetchone()[0] == 2
        versions = admin.execute(
            "SELECT official_name, supersedes_version_id FROM core.organization_version WHERE entity_id=%s::uuid ORDER BY recorded_at",
            (a["org_id"],),
        ).fetchall()
        assert [v[0] for v in versions] == ["Organization same-name", "New official name"]
        assert versions[1][1] == uuid.UUID(a["organization"]["version_id"])
        assert v2["entity_id"] == a["org_id"]
        # Identity unchanged after rename.
        assert admin.execute("SELECT entity_id FROM idn.identity WHERE entity_id=%s::uuid", (a["org_id"],)).fetchone()[0] == uuid.UUID(a["org_id"])
        # Versions are append-only.
        with pytest.raises(psycopg.Error) as exc:
            admin.execute("UPDATE core.organization_version SET official_name='x' WHERE entity_id=%s::uuid", (a["org_id"],))
        assert "immutable_record" in exc.value.diag.message_primary
        admin.rollback()
        with pytest.raises(psycopg.Error) as exc:
            admin.execute("DELETE FROM core.organization_version WHERE entity_id=%s::uuid", (a["org_id"],))
        assert "immutable_record" in exc.value.diag.message_primary
        admin.rollback()
    # Supersedes a version of another entity is rejected.
    with db.connect("editor", autocommit=True) as conn:
        with pytest.raises(psycopg.Error) as exc:
            conn.execute(
                """SELECT core.add_organization_version(
                    p_token => %s, p_organization_id => %s::uuid, p_entity_id => %s::uuid,
                    p_official_name => 'Wrong supersedes', p_organization_kind => 'university',
                    p_legal_form => NULL, p_official_site => NULL, p_status => 'active',
                    p_valid_from => NULL::date, p_valid_to => NULL::date,
                    p_valid_from_open => false, p_valid_to_open => false,
                    p_supersedes_version_id => %s::uuid, p_observation_id => %s::uuid,
                    p_decision_id => %s::uuid)""",
                (b["roles"]["editor"]["token"], b["org_id"], b["org_id"],
                 a["organization"]["version_id"], b["prov"]["observation_id"], b["prov"]["decision_id"]),
            )
        assert "invalid_supersedes" in exc.value.diag.message_primary
    # Decision scope from another organization is rejected by provenance guard.
    with db.connect("editor", autocommit=True) as conn:
        with pytest.raises(psycopg.Error) as exc:
            conn.execute(
                """SELECT core.create_org_unit(
                    p_token => %s, p_organization_id => %s::uuid, p_unit_type_code => 'department',
                    p_name => 'Cross-scope', p_official_code => NULL, p_official_code_status => 'not_stated',
                    p_status => 'active', p_branch_status => 'unknown', p_description => NULL,
                    p_observation_id => %s::uuid, p_decision_id => %s::uuid)""",
                (b["roles"]["editor"]["token"], b["org_id"],
                 a["prov"]["observation_id"], a["prov"]["decision_id"]),
            )
        assert "decision_scope_mismatch" in exc.value.diag.message_primary


def test_units_campuses_typed_relations_unknown_and_retraction(db):
    org = create_org_with_provenance(db, label="org-main")
    org2 = create_org_with_provenance(db, label="org-partner")
    org_id, roles, prov = org["org_id"], org["roles"], org["prov"]
    # Multiple units with different types and branch statuses.
    u1 = create_unit(db, org_id, roles, prov, name="Department A", code="A1", unit_type="department")
    u2 = create_unit(db, org_id, roles, prov, name="Branch B", code="B1", unit_type="branch",
                     branch="branch")["entity_id"]
    with db.connect("editor", autocommit=True) as conn:
        with pytest.raises(psycopg.Error) as exc:
            conn.execute(
                """SELECT core.create_org_unit(
                    p_token => %s, p_organization_id => %s::uuid, p_unit_type_code => 'invalid_type',
                    p_name => 'Bad', p_official_code => NULL, p_official_code_status => 'not_stated',
                    p_status => 'active', p_branch_status => 'unknown', p_description => NULL,
                    p_observation_id => %s::uuid, p_decision_id => %s::uuid)""",
                (roles["editor"]["token"], org_id, prov["observation_id"], prov["decision_id"]),
            )
        assert "unknown_unit_type" in exc.value.diag.message_primary
        # Explicit unknown code (null code with unknown status) and known code consistency.
        unknown_unit = conn.execute(
            """SELECT core.create_org_unit(
                p_token => %s, p_organization_id => %s::uuid, p_unit_type_code => 'department',
                p_name => 'Unknown code unit', p_official_code => NULL,
                p_official_code_status => 'unknown', p_status => 'unknown',
                p_branch_status => 'unknown', p_description => NULL,
                p_observation_id => %s::uuid, p_decision_id => %s::uuid)""",
            (roles["editor"]["token"], org_id, prov["observation_id"], prov["decision_id"]),
        ).fetchone()[0]
        assert unknown_unit
        with pytest.raises(psycopg.Error) as exc:
            conn.execute(
                """SELECT core.create_org_unit(
                    p_token => %s, p_organization_id => %s::uuid, p_unit_type_code => 'department',
                    p_name => 'Bad code state', p_official_code => 'X',
                    p_official_code_status => 'unknown', p_status => 'active',
                    p_branch_status => 'unknown', p_description => NULL,
                    p_observation_id => %s::uuid, p_decision_id => %s::uuid)""",
                (roles["editor"]["token"], org_id, prov["observation_id"], prov["decision_id"]),
            )
        assert exc.value.sqlstate == "23514"
    # Two campuses, one shared with another organization; campus is not a branch.
    c1 = create_campus(db, org_id, roles, prov, name="head_moscow", name_status="unverified")["entity_id"]
    c2 = create_campus(db, org_id, roles, prov, name="Campus North", name_status="known", city="Санкт-Петербург")["entity_id"]
    # Cross-organization campus sharing requires authority in both organizations.
    with db.admin() as admin:
        insert_grant(
            admin, organization_id=org_id, actor_id=org2["roles"]["editor"]["actor_id"],
            permission="edit", module_scope="unrestricted", object_scope="unrestricted",
            operation_scope="explicit:edit", release_scope="unrestricted",
            data_status_scope="unrestricted", organization_scope=f"explicit:{org_id}",
        )
        admin.commit()
    with db.connect("editor", autocommit=True) as conn:
        co1 = conn.execute(
            """SELECT core.add_campus_organization(
                p_token => %s, p_organization_id => %s::uuid, p_campus_id => %s::uuid,
                p_target_organization_id => %s::uuid, p_role => 'operator',
                p_valid_from => '2024-01-01'::date, p_valid_to => NULL::date,
                p_valid_from_open => false, p_valid_to_open => true,
                p_observation_id => %s::uuid, p_decision_id => %s::uuid, p_idempotency_key => %s)""",
            (roles["editor"]["token"], org_id, c2, org_id, prov["observation_id"], prov["decision_id"], "co-1"),
        ).fetchone()[0]
        co2 = conn.execute(
            """SELECT core.add_campus_organization(
                p_token => %s, p_organization_id => %s::uuid, p_campus_id => %s::uuid,
                p_target_organization_id => %s::uuid, p_role => 'user',
                p_valid_from => '2024-06-01'::date, p_valid_to => '2026-01-01'::date,
                p_valid_from_open => false, p_valid_to_open => false,
                p_observation_id => %s::uuid, p_decision_id => %s::uuid, p_idempotency_key => %s)""",
            (org2["roles"]["editor"]["token"], org2["org_id"], c2, org2["org_id"],
             org2["prov"]["observation_id"], org2["prov"]["decision_id"], "co-2"),
        ).fetchone()[0]
        assert co1 and co2
    # Typed organization relations: distinct kinds, explicit unknown subordination.
    legal = add_relation(db, org_id, roles, prov, kind="legal_membership",
                         from_kind="org_unit", from_id=u1["entity_id"],
                         to_kind="organization", to_id=org_id)
    site = add_relation(db, org_id, roles, prov, kind="site_location",
                        from_kind="org_unit", from_id=u1["entity_id"],
                        to_kind="campus", to_id=c1)
    coop = add_relation(db, org_id, roles, prov, kind="cooperation",
                        from_kind="org_unit", from_id=u1["entity_id"],
                        to_kind="org_unit", to_id=u2)
    unknown_admin = add_relation(db, org_id, roles, prov, kind="administrative_subordination",
                                 from_kind="org_unit", from_id=u2, to_kind=None, to_id=None,
                                 target_unknown=True, verification="unverified")
    with db.admin() as admin:
        rows = admin.execute(
            "SELECT id, relation_kind, to_kind, to_id, target_unknown, verification_status, retracted_at "
            "FROM core.org_relation WHERE organization_id=%s::uuid ORDER BY relation_kind",
            (org_id,),
        ).fetchall()
        kinds = {r[1] for r in rows}
        assert {"legal_membership", "site_location", "cooperation", "administrative_subordination"} <= kinds
        assert len(kinds) == 4
        assert len({legal, site, coop, unknown_admin}) == 4
        unk = next(r for r in rows if r[1] == "administrative_subordination")
        assert unk[2] is None and unk[3] is None and unk[4] is True and unk[5] == "unverified"
    # target_unknown is forbidden for non-administrative relations.
    with db.connect("editor", autocommit=True) as conn:
        with pytest.raises(psycopg.Error) as exc:
            conn.execute(
                """SELECT core.create_org_relation(
                    p_token => %s, p_organization_id => %s::uuid, p_relation_kind => 'cooperation',
                    p_from_kind => 'org_unit', p_from_id => %s::uuid, p_to_kind => NULL,
                    p_to_id => NULL::uuid, p_target_unknown => true, p_verification_status => 'unverified',
                    p_valid_from => '2024-01-01'::date, p_valid_to => '2025-01-01'::date,
                    p_valid_from_open => false, p_valid_to_open => false, p_note => NULL,
                    p_supersedes_id => NULL::uuid,
                    p_observation_id => %s::uuid, p_decision_id => %s::uuid)""",
                (roles["editor"]["token"], org_id, u1["entity_id"], prov["observation_id"], prov["decision_id"]),
            )
        assert exc.value.sqlstate == "23514"
    # Retraction keeps history; other mutations are forbidden.
    with db.connect("editor", autocommit=True) as conn:
        ts = conn.execute("SELECT core.retract_org_relation(%s,%s::uuid,%s::uuid)",
                          (roles["editor"]["token"], org_id, legal)).fetchone()[0]
        assert ts is not None
        with pytest.raises(psycopg.Error) as exc:
            conn.execute("SELECT core.retract_org_relation(%s,%s::uuid,%s::uuid)",
                         (roles["editor"]["token"], org_id, legal))
        assert "relation_not_found_or_already_retracted" in exc.value.diag.message_primary
    with db.admin() as admin:
        with pytest.raises(psycopg.Error) as exc:
            admin.execute("UPDATE core.org_relation SET note='tamper' WHERE id=%s::uuid", (legal,))
        assert "immutable_record" in exc.value.diag.message_primary
        admin.rollback()
        with pytest.raises(psycopg.Error) as exc:
            admin.execute("DELETE FROM core.org_relation WHERE id=%s::uuid", (legal,))
        assert "immutable_record" in exc.value.diag.message_primary
        admin.rollback()
    # Application roles have no direct SQL access to core tables.
    with db.connect("editor") as conn:
        with pytest.raises(psycopg.Error) as exc:
            conn.execute("SELECT count(*) FROM core.org_relation")
        assert exc.value.sqlstate == "42501"


def test_administrative_cycles_temporal_and_concurrent(db):
    org = create_org_with_provenance(db, label="cycle-org")
    org_id, roles, prov = org["org_id"], org["roles"], org["prov"]
    a = create_unit(db, org_id, roles, prov, name="A", code="A")["entity_id"]
    b = create_unit(db, org_id, roles, prov, name="B", code="B")["entity_id"]
    c = create_unit(db, org_id, roles, prov, name="C", code="C")["entity_id"]
    assert len({a, b, c}) == 3
    # Self-loop rejected.
    with db.connect("editor", autocommit=True) as conn:
        with pytest.raises(psycopg.Error) as exc:
            conn.execute(
                """SELECT core.create_org_relation(
                    p_token => %s, p_organization_id => %s::uuid, p_relation_kind => 'administrative_subordination',
                    p_from_kind => 'org_unit', p_from_id => %s::uuid, p_to_kind => 'org_unit',
                    p_to_id => %s::uuid, p_target_unknown => false, p_verification_status => 'verified',
                    p_valid_from => '2024-01-01'::date, p_valid_to => '2025-01-01'::date,
                    p_valid_from_open => false, p_valid_to_open => false, p_note => NULL,
                    p_supersedes_id => NULL::uuid,
                    p_observation_id => %s::uuid, p_decision_id => %s::uuid)""",
                (roles["editor"]["token"], org_id, a, a, prov["observation_id"], prov["decision_id"]),
            )
        assert "self_loop" in exc.value.diag.message_primary or exc.value.sqlstate == "23514"
    add_relation(db, org_id, roles, prov, kind="administrative_subordination",
                 from_kind="org_unit", from_id=a, to_kind="org_unit", to_id=b,
                 vf="2024-01-01", vt="2025-01-01")
    # Overlapping reverse edge forms a cycle.
    with db.connect("editor", autocommit=True) as conn:
        with pytest.raises(psycopg.Error) as exc:
            conn.execute(
                """SELECT core.create_org_relation(
                    p_token => %s, p_organization_id => %s::uuid, p_relation_kind => 'administrative_subordination',
                    p_from_kind => 'org_unit', p_from_id => %s::uuid, p_to_kind => 'org_unit',
                    p_to_id => %s::uuid, p_target_unknown => false, p_verification_status => 'verified',
                    p_valid_from => '2024-06-01'::date, p_valid_to => '2025-06-01'::date,
                    p_valid_from_open => false, p_valid_to_open => false, p_note => NULL,
                    p_supersedes_id => NULL::uuid,
                    p_observation_id => %s::uuid, p_decision_id => %s::uuid)""",
                (roles["editor"]["token"], org_id, b, a, prov["observation_id"], prov["decision_id"]),
            )
        assert "administrative_cycle" in exc.value.diag.message_primary
    # Non-overlapping historical reverse edge is allowed (half-open boundaries).
    add_relation(db, org_id, roles, prov, kind="administrative_subordination",
                 from_kind="org_unit", from_id=b, to_kind="org_unit", to_id=a,
                 vf="2025-01-01", vt="2026-01-01")
    # Three-node cycle in overlapping periods is rejected; disjoint period edge is allowed.
    d = create_unit(db, org_id, roles, prov, name="D", code="D")["entity_id"]
    e = create_unit(db, org_id, roles, prov, name="E", code="E")["entity_id"]
    f = create_unit(db, org_id, roles, prov, name="F", code="F")["entity_id"]
    add_relation(db, org_id, roles, prov, kind="administrative_subordination",
                 from_kind="org_unit", from_id=d, to_kind="org_unit", to_id=e,
                 vf="2024-01-01", vt="2026-01-01")
    add_relation(db, org_id, roles, prov, kind="administrative_subordination",
                 from_kind="org_unit", from_id=e, to_kind="org_unit", to_id=f,
                 vf="2024-01-01", vt="2026-01-01")
    with db.connect("editor", autocommit=True) as conn:
        with pytest.raises(psycopg.Error) as exc:
            conn.execute(
                """SELECT core.create_org_relation(
                    p_token => %s, p_organization_id => %s::uuid, p_relation_kind => 'administrative_subordination',
                    p_from_kind => 'org_unit', p_from_id => %s::uuid, p_to_kind => 'org_unit',
                    p_to_id => %s::uuid, p_target_unknown => false, p_verification_status => 'verified',
                    p_valid_from => '2024-01-01'::date, p_valid_to => '2026-01-01'::date,
                    p_valid_from_open => false, p_valid_to_open => false, p_note => NULL,
                    p_supersedes_id => NULL::uuid,
                    p_observation_id => %s::uuid, p_decision_id => %s::uuid)""",
                (roles["editor"]["token"], org_id, f, d, prov["observation_id"], prov["decision_id"]),
            )
        assert "administrative_cycle" in exc.value.diag.message_primary
    add_relation(db, org_id, roles, prov, kind="administrative_subordination",
                 from_kind="org_unit", from_id=f, to_kind="org_unit", to_id=d,
                 vf="2026-01-01", vt="2027-01-01")

    # Concurrent reciprocal edges A->B and B->A on a separate pair/period: one commits, other rejects, no cycle.
    org2 = create_org_with_provenance(db, label="cycle-concurrent")
    oid2, roles2, prov2 = org2["org_id"], org2["roles"], org2["prov"]
    x = create_unit(db, oid2, roles2, prov2, name="X", code="X")["entity_id"]
    y = create_unit(db, oid2, roles2, prov2, name="Y", code="Y")["entity_id"]
    barrier = Barrier(2)

    def race(job):
        from_id, to_id, idem = job
        with db.connect("editor") as conn:
            barrier.wait(timeout=10)
            try:
                conn.execute(
                    """SELECT core.create_org_relation(
                        p_token => %s, p_organization_id => %s::uuid, p_relation_kind => 'administrative_subordination',
                        p_from_kind => 'org_unit', p_from_id => %s::uuid, p_to_kind => 'org_unit',
                        p_to_id => %s::uuid, p_target_unknown => false, p_verification_status => 'verified',
                        p_valid_from => '2026-01-01'::date, p_valid_to => '2027-01-01'::date,
                        p_valid_from_open => false, p_valid_to_open => false, p_note => NULL,
                        p_supersedes_id => NULL::uuid,
                        p_observation_id => %s::uuid, p_decision_id => %s::uuid,
                        p_idempotency_key => %s)""",
                    (roles2["editor"]["token"], oid2, from_id, to_id,
                     prov2["observation_id"], prov2["decision_id"], idem),
                )
                conn.commit()
                return "committed"
            except psycopg.Error as exc:
                conn.rollback()
                return f"rejected:{exc.diag.message_primary}"

    with ThreadPoolExecutor(max_workers=2) as pool:
        outcomes = list(pool.map(race, [(x, y, "race-xy"), (y, x, "race-yx")]))
    committed = [o for o in outcomes if o == "committed"]
    rejected = [o for o in outcomes if o.startswith("rejected:")]
    assert len(committed) == 1 and len(rejected) == 1, outcomes
    assert "administrative_cycle" in rejected[0], outcomes
    with db.admin() as admin:
        edges = admin.execute(
            "SELECT from_id, to_id FROM core.org_relation WHERE organization_id=%s::uuid "
            "AND relation_kind='administrative_subordination' AND from_id = ANY(%s::uuid[]) "
            "AND to_id = ANY(%s::uuid[])",
            (oid2, [x, y], [x, y]),
        ).fetchall()
        assert len(edges) == 1
