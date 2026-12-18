"""M4 identity, lineage, canonical receipts and temporal semantics tests."""
from __future__ import annotations

import hashlib
import secrets
import uuid
from concurrent.futures import ThreadPoolExecutor
from datetime import date
from threading import Barrier

import psycopg
import pytest

from auth_helpers import create_org_with_provenance, seed_provenance, setup_org_roles
from test_m1_foundation import insert_grant


def make_decision(db, org_id, roles, kind, label=None, rationale="test decision"):
    label = label or secrets.token_hex(4)
    with db.connect("reviewer", autocommit=True) as conn:
        return conn.execute(
            "SELECT gov.create_decision(%s,%s::uuid,%s,ARRAY[%s]::text[],%s,'{}'::text[],NULL,NULL,%s)",
            (roles["reviewer"]["token"], org_id, kind, label, rationale, f"dec-{kind}-{label}"),
        ).fetchone()[0]


def register_ext(db, org, prov, *, subject_id, entity_type, value, scheme="okso", issuer="minobrnauki",
                 valid_from=None, valid_to=None, vfo=False, vto=False, verification="verified",
                 decision_id=None, key=None, org_scope=None, publisher_id=None):
    with db.connect("editor", autocommit=True) as conn:
        return conn.execute(
            """SELECT idn.register_external_identifier(
                p_token => %s, p_organization_id => %s::uuid, p_scheme => %s, p_issuer => %s,
                p_publisher_kind => 'organization', p_publisher_id => %s::uuid,
                p_organization_scope_id => %s::uuid, p_entity_type => %s, p_value => %s,
                p_subject_kind => %s, p_subject_id => %s::uuid,
                p_valid_from => %s::date, p_valid_to => %s::date,
                p_valid_from_open => %s, p_valid_to_open => %s,
                p_verification_status => %s, p_observation_id => %s::uuid,
                p_resolution_decision_id => %s::uuid, p_idempotency_key => %s)""",
            (org["roles"]["editor"]["token"], org["org_id"], scheme, issuer,
             publisher_id or org["org_id"], org_scope or org["org_id"], entity_type, value,
             entity_type, subject_id, valid_from, valid_to, vfo, vto, verification,
             prov["observation_id"], decision_id, key or f"ext-{secrets.token_hex(4)}"),
        ).fetchone()[0]


def test_external_identifier_classification_reuse_overlap_unknown(db):
    a = create_org_with_provenance(db, label="id-a")
    b = create_org_with_provenance(db, label="id-b")
    org, prov = a, a["prov"]
    # new scope
    first = register_ext(db, org, prov, subject_id=a["org_id"], entity_type="organization",
                         value="CODE-1", valid_from="2024-01-01", valid_to="2025-01-01",
                         key="ext-first")
    assert first["outcome"] == "new_scope"
    rid = first["id"]
    # exact duplicate returns the same identifier id
    dup = register_ext(db, org, prov, subject_id=a["org_id"], entity_type="organization",
                       value="CODE-1", valid_from="2024-01-01", valid_to="2025-01-01",
                       key="ext-dup")
    assert dup["outcome"] == "idempotent_duplicate" and dup["id"] == rid
    # same key + payload replay / conflict
    replay = register_ext(db, org, prov, subject_id=a["org_id"], entity_type="organization",
                          value="CODE-1", valid_from="2024-01-01", valid_to="2025-01-01",
                          key="ext-first")
    assert replay == first
    with pytest.raises(psycopg.Error) as exc:
        register_ext(db, org, prov, subject_id=a["org_id"], entity_type="organization",
                     value="CODE-2", valid_from="2024-01-01", valid_to="2025-01-01", key="ext-first")
    assert "idempotency_conflict" in exc.value.diag.message_primary
    # NF-06: the second subject belongs to B, independently of namespace A.
    with db.admin() as admin:
        insert_grant(admin, organization_id=b["org_id"],
                     actor_id=a["roles"]["editor"]["actor_id"], permission="edit")
        admin.commit()
    # disjoint reuse by another entity -> reuse_after_period, no auto-merge
    reuse = register_ext(db, org, prov, subject_id=b["org_id"], entity_type="organization",
                         value="CODE-1", valid_from="2025-01-01", valid_to="2026-01-01",
                         key="ext-reuse")
    assert reuse["outcome"] == "reuse_after_period" and reuse["id"] != rid
    with db.admin() as admin:
        statuses = admin.execute(
            "SELECT entity_id, status, merged_into_id FROM idn.identity WHERE entity_id = ANY(%s::uuid[])",
            ([a["org_id"], b["org_id"]],),
        ).fetchall()
        assert all(r[1] == "active" and r[2] is None for r in statuses)
    # overlap without decision is rejected
    with pytest.raises(psycopg.Error) as exc:
        register_ext(db, org, prov, subject_id=a["org_id"], entity_type="organization",
                     value="CODE-1", valid_from="2024-06-01", valid_to="2025-06-01",
                     key="ext-overlap")
    assert "overlap_conflict" in exc.value.diag.message_primary
    # overlap with editorial decision is allowed and recorded
    decision = make_decision(db, org["org_id"], org["roles"], "resolve")
    allowed = register_ext(db, org, prov, subject_id=a["org_id"], entity_type="organization",
                           value="CODE-1", valid_from="2024-06-01", valid_to="2025-06-01",
                           decision_id=decision, key="ext-overlap-allowed")
    assert allowed["outcome"] == "editorial_overlap_allowed"
    with db.admin() as admin:
        row = admin.execute(
            "SELECT resolution_kind, resolution_decision_id FROM idn.external_identifier WHERE id=%s::uuid",
            (allowed["id"],),
        ).fetchone()
        assert row[0] == "editorial_overlap_allowed" and str(row[1]) == str(decision)
    # different entity overlapping same code -> conflict
    with pytest.raises(psycopg.Error) as exc:
        register_ext(db, org, prov, subject_id=b["org_id"], entity_type="organization",
                     value="CODE-1", valid_from="2024-03-01", valid_to="2024-09-01",
                     key="ext-diff-overlap")
    assert "overlap_conflict" in exc.value.diag.message_primary or "overlap_different_entity_conflict" in exc.value.diag.message_primary
    # unknown period -> explicit review_required, unverified (not treated as open/infinity)
    unknown = register_ext(db, org, prov, subject_id=a["org_id"], entity_type="organization",
                           value="CODE-UNKNOWN", valid_from=None, valid_to=None,
                           verification="verified", key="ext-unknown")
    assert unknown["outcome"] == "review_required_unknown_period"
    with db.admin() as admin:
        row = admin.execute(
            "SELECT resolution_kind, verification_status FROM idn.external_identifier WHERE id=%s::uuid",
            (unknown["id"],),
        ).fetchone()
        assert row == ("review_required_unknown_period", "unverified")
    # same value in different issuer/scheme is a distinct scope, not global UNIQUE
    other = register_ext(db, org, prov, subject_id=a["org_id"], entity_type="organization",
                         value="CODE-1", scheme="other-scheme", issuer="other-issuer",
                         valid_from="2024-01-01", valid_to="2025-01-01", key="ext-other")
    assert other["outcome"] == "new_scope" and other["id"] != rid


def test_match_merge_unmerge_split_rename_recode_and_concurrency(db):
    a = create_org_with_provenance(db, label="m-a")
    b = create_org_with_provenance(db, label="m-b")
    c = create_org_with_provenance(db, label="m-c")
    org_id, roles, prov = a["org_id"], a["roles"], a["prov"]
    # Cross-organization identity merge requires authority in both affected organizations.
    with db.admin() as admin:
        insert_grant(
            admin, organization_id=b["org_id"], actor_id=roles["editor"]["actor_id"],
            permission="edit", module_scope="unrestricted", object_scope="unrestricted",
            operation_scope="explicit:edit", release_scope="unrestricted",
            data_status_scope="unrestricted", organization_scope=f"explicit:{b['org_id']}",
        )
        admin.commit()
    # Proposed match is only a candidate; confirmation needs evidence + decision and does not merge.
    with db.connect("editor", autocommit=True) as conn:
        match_id = conn.execute(
            """SELECT idn.propose_match(%s,%s::uuid,'organization',%s::uuid,'organization',%s::uuid,
                'exact_code',99.0,'observation',%s::uuid,%s)""",
            (roles["editor"]["token"], org_id, b["org_id"], a["org_id"],
             prov["observation_id"], "match-1"),
        ).fetchone()[0]
        assert match_id
    with db.admin() as admin:
        assert admin.execute("SELECT match_status FROM idn.identity_match WHERE id=%s::uuid", (match_id,)).fetchone()[0] == "proposed"
        assert admin.execute("SELECT status FROM idn.identity WHERE entity_kind='organization' AND entity_id=%s::uuid", (b["org_id"],)).fetchone()[0] == "active"
    accept_dec = make_decision(db, org_id, roles, "accept", label="match-accept")
    with db.connect("editor", autocommit=True) as conn:
        assert conn.execute("SELECT idn.confirm_match(%s,%s::uuid,%s::uuid,%s::uuid)",
                            (roles["editor"]["token"], org_id, match_id, accept_dec)).fetchone()[0] == match_id
    with db.admin() as admin:
        assert admin.execute("SELECT match_status FROM idn.identity_match WHERE id=%s::uuid", (match_id,)).fetchone()[0] == "confirmed"
        assert admin.execute("SELECT status, merged_into_id FROM idn.identity WHERE entity_kind='organization' AND entity_id=%s::uuid", (b["org_id"],)).fetchone() == ("active", None)
    # merge errors: nonexistent object, self merge, type mismatch
    merge_dec = make_decision(db, org_id, roles, "merge", label="merge-b")
    with db.connect("editor", autocommit=True) as conn:
        with pytest.raises(psycopg.Error) as exc:
            conn.execute(
                """SELECT idn.merge_identity(p_token=>%s,p_organization_id=>%s::uuid,
                    p_source_kind=>'organization',p_source_id=>%s::uuid,p_target_kind=>'organization',
                    p_target_id=>%s::uuid,p_decision_id=>%s::uuid,
                    p_effective_at=>'2026-12-15T00:00:00+00:00'::timestamptz)""",
                (roles["editor"]["token"], org_id, str(uuid.uuid4()), a["org_id"], merge_dec),
            )
        assert "entity_not_found" in exc.value.diag.message_primary
        with pytest.raises(psycopg.Error) as exc:
            conn.execute(
                """SELECT idn.merge_identity(p_token=>%s,p_organization_id=>%s::uuid,
                    p_source_kind=>'organization',p_source_id=>%s::uuid,p_target_kind=>'organization',
                    p_target_id=>%s::uuid,p_decision_id=>%s::uuid,
                    p_effective_at=>'2026-12-15T00:00:00+00:00'::timestamptz)""",
                (roles["editor"]["token"], org_id, a["org_id"], a["org_id"], merge_dec),
            )
        assert "self_merge" in exc.value.diag.message_primary
        with pytest.raises(psycopg.Error) as exc:
            conn.execute(
                """SELECT idn.merge_identity(p_token=>%s,p_organization_id=>%s::uuid,
                    p_source_kind=>'organization',p_source_id=>%s::uuid,p_target_kind=>'org_unit',
                    p_target_id=>%s::uuid,p_decision_id=>%s::uuid,
                    p_effective_at=>'2026-12-15T00:00:00+00:00'::timestamptz)""",
                (roles["editor"]["token"], org_id, b["org_id"], a["org_id"], merge_dec),
            )
        assert "type_mismatch" in exc.value.diag.message_primary
    # perform merge b -> a
    with db.connect("editor", autocommit=True) as conn:
        merged = conn.execute(
            """SELECT idn.merge_identity(p_token=>%s,p_organization_id=>%s::uuid,
                p_source_kind=>'organization',p_source_id=>%s::uuid,p_target_kind=>'organization',
                p_target_id=>%s::uuid,p_decision_id=>%s::uuid,
                p_effective_at=>'2026-12-15T00:00:00+00:00'::timestamptz,
                p_idempotency_key=>%s)""",
            (roles["editor"]["token"], org_id, b["org_id"], a["org_id"], merge_dec, "merge-b-a"),
        ).fetchone()[0]
    merge_change = merged["change_id"]
    with db.admin() as admin:
        sv = admin.execute(
            "SELECT status, merged_into_id FROM idn.identity WHERE entity_kind='organization' AND entity_id=%s::uuid",
            (b["org_id"],),
        ).fetchone()
        assert sv == ("merged", uuid.UUID(a["org_id"]))
        ch = admin.execute("SELECT before_digest, after_digest FROM idn.identity_change WHERE id=%s::uuid", (merge_change,)).fetchone()
        assert len(ch[0]) == 64 and len(ch[1]) == 64
    # duplicate merge rejected
    with db.connect("editor", autocommit=True) as conn:
        with pytest.raises(psycopg.Error) as exc:
            conn.execute(
                """SELECT idn.merge_identity(p_token=>%s,p_organization_id=>%s::uuid,
                    p_source_kind=>'organization',p_source_id=>%s::uuid,p_target_kind=>'organization',
                    p_target_id=>%s::uuid,p_decision_id=>%s::uuid,
                    p_effective_at=>'2026-12-15T00:00:00+00:00'::timestamptz)""",
                (roles["editor"]["token"], org_id, b["org_id"], a["org_id"], merge_dec),
            )
        assert "already_merged" in exc.value.diag.message_primary
    # independent edit of target after merge must survive unmerge
    with db.connect("editor", autocommit=True) as conn:
        conn.execute(
            """SELECT core.add_designation(p_token=>%s,p_organization_id=>%s::uuid,
                p_subject_kind=>'organization',p_subject_id=>%s::uuid,p_designation_value=>%s,
                p_designation_kind=>'alternative',p_language=>'ru',p_valid_from=>NULL,
                p_valid_to=>NULL,p_valid_from_open=>false,p_valid_to_open=>false,
                p_status=>'active',p_supersedes_id=>NULL,p_observation_id=>%s::uuid,
                p_decision_id=>%s::uuid,p_idempotency_key=>%s)""",
            (roles["editor"]["token"], org_id, a["org_id"], "Target edit after merge",
             prov["observation_id"], accept_dec, "target-edit"),
        ).fetchone()
    unmerge_dec = make_decision(db, org_id, roles, "unmerge", label="unmerge-b")
    with db.connect("editor", autocommit=True) as conn:
        unmerged = conn.execute(
            """SELECT idn.unmerge_identity(p_token=>%s,p_organization_id=>%s::uuid,
                p_merge_change_id=>%s::uuid,p_decision_id=>%s::uuid,
                p_effective_at=>'2026-12-16T00:00:00+00:00'::timestamptz,p_idempotency_key=>%s)""",
            (roles["editor"]["token"], org_id, merge_change, unmerge_dec, "unmerge-b-a"),
        ).fetchone()[0]
    with db.admin() as admin:
        assert admin.execute(
            "SELECT status, merged_into_id FROM idn.identity WHERE entity_kind='organization' AND entity_id=%s::uuid",
            (b["org_id"],),
        ).fetchone() == ("active", None)
        assert admin.execute(
            "SELECT status, reverted_by_change_id FROM idn.identity_change WHERE id=%s::uuid", (merge_change,)
        ).fetchone() == ("reverted", uuid.UUID(unmerged["change_id"]))
        assert admin.execute(
            "SELECT count(*) FROM core.entity_designation WHERE subject_id=%s::uuid AND designation_value=%s",
            (a["org_id"], "Target edit after merge"),
        ).fetchone()[0] == 1
        # Historical redirect preserved with valid_to; historical reference resolves to target at old time.
        redirect = admin.execute(
            "SELECT valid_from, valid_to, active FROM idn.identity_redirect WHERE change_id=%s::uuid",
            (merge_change,),
        ).fetchone()
        assert redirect[0] is not None and redirect[1] is not None and redirect[2] is False
    with db.admin() as admin:
        reader_actor = db.create_actor(admin, "identity-reader", "user")
        for target_org in (a["org_id"], b["org_id"]):
            insert_grant(
                admin, organization_id=target_org, actor_id=reader_actor, permission="read",
                module_scope="unrestricted", object_scope="unrestricted",
                operation_scope="explicit:read", release_scope="unrestricted",
                data_status_scope="unrestricted", organization_scope=f"explicit:{target_org}",
            )
        admin.commit()
    identity_reader_token = db.issue_token_for("reader", reader_actor, ["reader"], a["org_id"])
    with db.connect("reader", autocommit=True) as conn:
        assert conn.execute(
            "SELECT idn.canonical_identity_checked(%s,'organization',%s::uuid)",
            (identity_reader_token, b["org_id"]),
        ).fetchone()[0] == uuid.UUID(b["org_id"])
        assert conn.execute(
            "SELECT idn.resolve_identity_at_checked(%s,'organization',%s::uuid,'2026-12-15T12:00:00+00:00'::timestamptz)",
            (identity_reader_token, b["org_id"]),
        ).fetchone()[0] == uuid.UUID(a["org_id"])
    with db.connect("editor", autocommit=True) as conn:
        with pytest.raises(psycopg.Error) as exc:
            conn.execute(
                """SELECT idn.unmerge_identity(p_token=>%s,p_organization_id=>%s::uuid,
                    p_merge_change_id=>%s::uuid,p_decision_id=>%s::uuid,
                    p_effective_at=>'2026-12-16T01:00:00+00:00'::timestamptz)""",
                (roles["editor"]["token"], org_id, merge_change, unmerge_dec),
            )
        assert "unmerge_without_merge" in exc.value.diag.message_primary
    # rename keeps subject id and computes snapshot digests
    rename_dec = make_decision(db, b["org_id"], b["roles"], "rename", label="rename-b")
    with db.connect("editor", autocommit=True) as conn:
        renamed = conn.execute(
            """SELECT idn.rename_entity(p_token=>%s,p_organization_id=>%s::uuid,
                p_subject_kind=>'organization',p_subject_id=>%s::uuid,
                p_designation_value=>%s,p_designation_kind=>'official',p_language=>'ru',
                p_decision_id=>%s::uuid,p_observation_id=>%s::uuid,p_idempotency_key=>%s)""",
            (b["roles"]["editor"]["token"], b["org_id"], b["org_id"], "Renamed B", rename_dec,
             b["prov"]["observation_id"], "rename-b"),
        ).fetchone()[0]
    with db.admin() as admin:
        assert admin.execute("SELECT entity_kind, entity_id FROM idn.identity WHERE entity_id=%s::uuid", (b["org_id"],)).fetchone() == ("organization", uuid.UUID(b["org_id"]))
        row = admin.execute(
            "SELECT before_digest, after_digest, before_snapshot, after_snapshot FROM idn.identity_change WHERE id=%s::uuid",
            (renamed["change_id"],),
        ).fetchone()
        assert "Renamed B" in row[3].__str__()
    # split requires multiple active targets and records lineage; second split rejected globally
    f = create_org_with_provenance(db, label="split-f")
    split_dec = make_decision(db, f["org_id"], f["roles"], "split", label="split-f")
    split_targets = [str(uuid.uuid4()), str(uuid.uuid4())]
    with db.connect("editor", autocommit=True) as conn:
        with pytest.raises(psycopg.Error) as exc:
            conn.execute("SELECT idn.split_identity(%s,%s::uuid,'organization',%s::uuid,ARRAY[%s::uuid],%s::uuid,'2026-12-15T00:00:00+00:00'::timestamptz)",
                         (f["roles"]["editor"]["token"], f["org_id"], f["org_id"], split_targets[0], split_dec))
        assert "split_requires_multiple_targets" in exc.value.diag.message_primary
    # re-run split under the source organization; new target identities are created.
    with db.connect("editor", autocommit=True) as conn:
        split_res = conn.execute(
            """SELECT idn.split_identity(p_token=>%s,p_organization_id=>%s::uuid,
                p_source_kind=>'organization',p_source_id=>%s::uuid,p_target_ids=>ARRAY[%s::uuid,%s::uuid],
                p_decision_id=>%s::uuid,p_effective_at=>'2026-12-15T00:00:00+00:00'::timestamptz,p_idempotency_key=>%s)""",
            (f["roles"]["editor"]["token"], f["org_id"], f["org_id"],
             split_targets[0], split_targets[1], split_dec, "split-f"),
        ).fetchone()[0]
        assert len(split_res["target_ids"]) == 2
        with db.admin() as admin:
            created_targets = admin.execute(
                "SELECT entity_id FROM idn.identity WHERE entity_kind='organization' AND entity_id = ANY(%s::uuid[])",
                (split_targets,),
            ).fetchall()
            assert len(created_targets) == 2
        with pytest.raises(psycopg.Error) as exc:
            conn.execute(
                """SELECT idn.split_identity(p_token=>%s,p_organization_id=>%s::uuid,
                    p_source_kind=>'organization',p_source_id=>%s::uuid,p_target_ids=>ARRAY[%s::uuid,%s::uuid],
                    p_decision_id=>%s::uuid,p_effective_at=>'2026-12-15T00:00:00+00:00'::timestamptz)""",
                (f["roles"]["editor"]["token"], f["org_id"], f["org_id"],
                 split_targets[0], split_targets[1], split_dec),
            )
        assert "already_split" in exc.value.diag.message_primary
    # recode keeps subject and old external identifier, adds lineage change
    code_old = register_ext(db, a, prov, subject_id=a["org_id"], entity_type="organization",
                            value="RECODE-1", scheme="recode-scheme", valid_from="2024-01-01",
                            valid_to="2025-01-01", key="recode-old")
    recode_dec = make_decision(db, org_id, roles, "recode", label="recode-a")
    with db.connect("editor", autocommit=True) as conn:
        recoded = conn.execute(
            """SELECT idn.recode_external_identifier(%s,%s::uuid,%s::uuid,%s,%s::uuid,%s::uuid,%s)""",
            (roles["editor"]["token"], org_id, code_old["id"], "RECODE-2", recode_dec,
             prov["observation_id"], "recode-new"),
        ).fetchone()[0]
    with db.admin() as admin:
        old = admin.execute("SELECT value, supersedes_id FROM idn.external_identifier WHERE id=%s::uuid", (code_old["id"],)).fetchone()
        new = admin.execute("SELECT value, supersedes_id, subject_id FROM idn.external_identifier WHERE id=%s::uuid", (recoded["identifier_id"],)).fetchone()
        assert old == ("RECODE-1", None)
        assert new[0] == "RECODE-2" and str(new[1]) == code_old["id"] and str(new[2]) == a["org_id"]
        assert admin.execute("SELECT change_kind FROM idn.identity_change WHERE id=%s::uuid", (recoded["change_id"],)).fetchone()[0] == "recode"

    # Concurrent reciprocal merges: serialize; one succeeds, the other rejects cycle/already_merged; no cycle.
    d = create_org_with_provenance(db, label="merge-race-d")
    e = create_org_with_provenance(db, label="merge-race-e")
    with db.admin() as admin:
        insert_grant(
            admin, organization_id=e["org_id"], actor_id=d["roles"]["editor"]["actor_id"],
            permission="edit", module_scope="unrestricted", object_scope="unrestricted",
            operation_scope="explicit:edit", release_scope="unrestricted",
            data_status_scope="unrestricted", organization_scope=f"explicit:{e['org_id']}",
        )
        insert_grant(
            admin, organization_id=d["org_id"], actor_id=e["roles"]["editor"]["actor_id"],
            permission="edit", module_scope="unrestricted", object_scope="unrestricted",
            operation_scope="explicit:edit", release_scope="unrestricted",
            data_status_scope="unrestricted", organization_scope=f"explicit:{d['org_id']}",
        )
        admin.commit()
    d_decision = make_decision(db, d["org_id"], d["roles"], "merge", label="merge-race-d")
    e_decision = make_decision(db, e["org_id"], e["roles"], "merge", label="merge-race-e")
    barrier = Barrier(2)

    def race(job):
        source_org, target_id, decision_id = job
        with db.connect("editor") as conn:
            barrier.wait(timeout=10)
            try:
                conn.execute(
                    """SELECT idn.merge_identity(p_token=>%s,p_organization_id=>%s::uuid,
                        p_source_kind=>'organization',p_source_id=>%s::uuid,p_target_kind=>'organization',
                        p_target_id=>%s::uuid,p_decision_id=>%s::uuid,
                        p_effective_at=>'2026-12-15T00:00:00+00:00'::timestamptz)""",
                    (source_org["roles"]["editor"]["token"], source_org["org_id"],
                     source_org["org_id"], target_id, decision_id),
                )
                conn.commit()
                return "committed"
            except psycopg.Error as exc:
                conn.rollback()
                return f"rejected:{exc.diag.message_primary}"

    with ThreadPoolExecutor(max_workers=2) as pool:
        outcomes = list(pool.map(race, [(d, e["org_id"], d_decision), (e, d["org_id"], e_decision)]))
    committed = [o for o in outcomes if o == "committed"]
    rejected = [o for o in outcomes if o.startswith("rejected:")]
    assert len(committed) == 1 and len(rejected) == 1, outcomes
    assert any(x in rejected[0] for x in ("cycle_detected", "already_merged")), outcomes
    with db.admin() as admin:
        rows = admin.execute(
            "SELECT entity_id, status, merged_into_id FROM idn.identity WHERE entity_id = ANY(%s::uuid[])",
            ([d["org_id"], e["org_id"]],),
        ).fetchall()
        assert sum(1 for r in rows if r[1] == "merged") == 1
        assert not any(r[0] == r[2] for r in rows)


def test_receipt_digest_claims_temporal_and_retro_correction(db):
    org = create_org_with_provenance(db, label="receipt-org")
    org_id, roles, prov = org["org_id"], org["roles"], org["prov"]
    # Create a direction/program/profile/implementation chain with explicit temporal versions.
    with db.connect("editor", autocommit=True) as conn:
        direction = conn.execute(
            """SELECT prg.create_direction(p_token=>%s,p_organization_id=>%s::uuid,
                p_level_code=>'bachelor',p_official_code=>'01.03.02',p_name=>'Direction',
                p_observation_id=>%s::uuid,p_decision_id=>%s::uuid)""",
            (roles["editor"]["token"], org_id, prov["observation_id"], prov["decision_id"]),
        ).fetchone()[0]
        t0 = conn.execute("SELECT clock_timestamp()").fetchone()[0]
        program1 = conn.execute(
            """SELECT prg.create_program(p_token=>%s,p_organization_id=>%s::uuid,
                p_direction_id=>%s::uuid,p_name=>'Program old',p_valid_from=>'2026-01-01'::date,
                p_valid_to=>'2027-01-01'::date,p_observation_id=>%s::uuid,p_decision_id=>%s::uuid,
                p_recorded_at=>%s)""",
            (roles["editor"]["token"], org_id, direction["entity_id"], prov["observation_id"],
             prov["decision_id"], t0),
        ).fetchone()[0]
    program_id = program1["entity_id"]
    # Claim matching actual canonical value for receipt predicate program.name.
    with db.connect("importer", autocommit=True) as conn:
        claim_sql = """SELECT prv.record_claim(%s,%s::uuid,'program'::text,%s::uuid,
            'program.name'::text,%s::text,NULL::numeric,NULL::boolean,NULL::date,NULL::jsonb,
            'known'::text,%s::uuid,'v1'::text)"""
        claim_ok = conn.execute(claim_sql, (roles["importer"]["token"], org_id, program_id,
                                             "Program old", prov["observation_id"])).fetchone()[0]
        conn.execute(
            """SELECT prv.link_evidence(%s,%s::uuid,%s::uuid,%s::uuid,NULL,'supports','primary',NULL,'available')""",
            (roles["importer"]["token"], org_id, claim_ok, prov["observation_id"]),
        )
        claim_wrong = conn.execute(claim_sql, (roles["importer"]["token"], org_id, program_id,
                                               "Wrong name", prov["observation_id"])).fetchone()[0]
        claim_no_evidence = conn.execute(claim_sql, (roles["importer"]["token"], org_id, program_id,
                                                     "Program old", None)).fetchone()[0]
    accept_dec = make_decision(db, org_id, roles, "accept", label="receipt-accept")
    # No accepted_value column exists.
    with db.admin() as admin:
        cols = {r[0] for r in admin.execute(
            "SELECT column_name FROM information_schema.columns WHERE table_schema='prv' AND table_name='accepted_fact'"
        ).fetchall()}
        assert "accepted_value" not in cols
    # Missing claim / wrong claim value / missing evidence are rejected.
    with db.connect("editor", autocommit=True) as conn:
        with pytest.raises(psycopg.Error) as exc:
            conn.execute(
                """SELECT prv.accept_fact(p_token=>%s,p_organization_id=>%s::uuid,
                    p_canonical_target_kind=>'program',p_canonical_target_id=>%s::uuid,
                    p_canonical_version_id=>%s::uuid,p_predicate=>'program.name',
                    p_claim_ids=>ARRAY[]::uuid[],p_scope_kind=>'organization',p_scope_id=>%s::uuid,
                    p_decision_id=>%s::uuid,p_valid_from=>'2026-01-01'::date,p_valid_to=>'2027-01-01'::date)""",
                (roles["editor"]["token"], org_id, program_id, program1["version_id"], org_id, accept_dec),
            )
        assert "missing_basis" in exc.value.diag.message_primary
        with pytest.raises(psycopg.Error) as exc:
            conn.execute(
                """SELECT prv.accept_fact(p_token=>%s,p_organization_id=>%s::uuid,
                    p_canonical_target_kind=>'program',p_canonical_target_id=>%s::uuid,
                    p_canonical_version_id=>%s::uuid,p_predicate=>'program.name',
                    p_claim_ids=>ARRAY[%s::uuid],p_scope_kind=>'organization',p_scope_id=>%s::uuid,
                    p_decision_id=>%s::uuid,p_valid_from=>'2026-01-01'::date,p_valid_to=>'2027-01-01'::date)""",
                (roles["editor"]["token"], org_id, program_id, program1["version_id"], claim_wrong,
                 org_id, accept_dec),
            )
        assert "claim_value_mismatch" in exc.value.diag.message_primary
        with pytest.raises(psycopg.Error) as exc:
            conn.execute(
                """SELECT prv.accept_fact(p_token=>%s,p_organization_id=>%s::uuid,
                    p_canonical_target_kind=>'program',p_canonical_target_id=>%s::uuid,
                    p_canonical_version_id=>%s::uuid,p_predicate=>'program.name',
                    p_claim_ids=>ARRAY[%s::uuid],p_scope_kind=>'organization',p_scope_id=>%s::uuid,
                    p_decision_id=>%s::uuid,p_valid_from=>'2026-01-01'::date,p_valid_to=>'2027-01-01'::date)""",
                (roles["editor"]["token"], org_id, program_id, program1["version_id"], claim_no_evidence,
                 org_id, accept_dec),
            )
        assert "missing_evidence" in exc.value.diag.message_primary
        with pytest.raises(psycopg.Error) as exc:
            conn.execute(
                """SELECT prv.accept_fact(p_token=>%s,p_organization_id=>%s::uuid,
                    p_canonical_target_kind=>'program',p_canonical_target_id=>%s::uuid,
                    p_canonical_version_id=>%s::uuid,p_predicate=>'org_unit.name',
                    p_claim_ids=>ARRAY[%s::uuid],p_scope_kind=>'organization',p_scope_id=>%s::uuid,
                    p_decision_id=>%s::uuid)""",
                (roles["editor"]["token"], org_id, program_id, program1["version_id"], claim_ok,
                 org_id, accept_dec),
            )
        assert "predicate_scope_mismatch" in exc.value.diag.message_primary
        with pytest.raises(psycopg.Error) as exc:
            conn.execute(
                """SELECT prv.accept_fact(p_token=>%s,p_organization_id=>%s::uuid,
                    p_canonical_target_kind=>'program',p_canonical_target_id=>%s::uuid,
                    p_canonical_version_id=>%s::uuid,p_predicate=>'program.name',
                    p_claim_ids=>ARRAY[%s::uuid],p_scope_kind=>'organization',p_scope_id=>%s::uuid,
                    p_decision_id=>%s::uuid,p_valid_from=>'2026-01-01'::date,p_valid_to=>'2027-01-01'::date)""",
                (roles["editor"]["token"], org_id, program_id, str(uuid.uuid4()), claim_ok,
                 org_id, accept_dec),
            )
        assert "canonical_version_missing" in exc.value.diag.message_primary
    # Successful receipt computes digest from canonical stored version, and replays idempotently.
    with db.connect("editor", autocommit=True) as conn:
        receipt = conn.execute(
            """SELECT prv.accept_fact(p_token=>%s,p_organization_id=>%s::uuid,
                p_canonical_target_kind=>'program',p_canonical_target_id=>%s::uuid,
                p_canonical_version_id=>%s::uuid,p_predicate=>'program.name',
                p_claim_ids=>ARRAY[%s::uuid],p_scope_kind=>'organization',p_scope_id=>%s::uuid,
                p_decision_id=>%s::uuid,p_valid_from=>'2026-01-01'::date,p_valid_to=>'2027-01-01'::date,
                p_idempotency_key=>%s)""",
            (roles["editor"]["token"], org_id, program_id, program1["version_id"], claim_ok,
             org_id, accept_dec, "receipt-v1"),
        ).fetchone()[0]
        replay = conn.execute(
            """SELECT prv.accept_fact(p_token=>%s,p_organization_id=>%s::uuid,
                p_canonical_target_kind=>'program',p_canonical_target_id=>%s::uuid,
                p_canonical_version_id=>%s::uuid,p_predicate=>'program.name',
                p_claim_ids=>ARRAY[%s::uuid],p_scope_kind=>'organization',p_scope_id=>%s::uuid,
                p_decision_id=>%s::uuid,p_valid_from=>'2026-01-01'::date,p_valid_to=>'2027-01-01'::date,
                p_idempotency_key=>%s)""",
            (roles["editor"]["token"], org_id, program_id, program1["version_id"], claim_ok,
             org_id, accept_dec, "receipt-v1"),
        ).fetchone()[0]
        assert replay == receipt
    with db.admin() as admin:
        expected_digest = admin.execute(
            "SELECT prv.canonical_value_digest('program',%s::uuid,'program.name')", (program1["version_id"],)
        ).fetchone()[0]
        assert receipt["value_digest"] == expected_digest
        # Direct forged digest is rejected by trigger from stored canonical data.
        with pytest.raises(psycopg.Error) as exc:
            admin.execute(
                """INSERT INTO prv.accepted_fact(organization_id,subject_kind,subject_id,
                    canonical_target_kind,canonical_target_id,canonical_version_id,predicate,
                    value_type,value_digest,decision_id,valid_from,valid_to)
                    VALUES (%s::uuid,'program',%s::uuid,'program',%s::uuid,%s::uuid,'program.name',
                    'text',%s,%s::uuid,'2026-01-01','2027-01-01')""",
                (org_id, program_id, program_id, program1["version_id"], "0" * 64,
                 accept_dec),
            )
        assert "value_digest_mismatch" in exc.value.diag.message_primary
        admin.rollback()
        # accepted_fact_at works on valid/known axes.
        admin_known = admin.execute("SELECT clock_timestamp()").fetchone()[0]
    with db.admin() as admin:
        known = admin.execute(
            "SELECT prv.accepted_fact_at('program.name','program',%s::uuid,'2026-06-01'::date,%s)",
            (program_id, admin_known),
        ).fetchone()[0]
        assert known["status"] == "known" and known["value"] == "Program old"
        outside = admin.execute(
            "SELECT prv.accepted_fact_at('program.name','program',%s::uuid,'2027-01-01'::date,%s)",
            (program_id, admin_known),
        ).fetchone()[0]
        assert outside["status"] == "unknown"
    # Retro correction: new canonical version + new receipt supersedes old; old value visible before correction recorded_at.
    correction_dec = make_decision(db, org_id, roles, "correct", label="receipt-correct")
    with db.connect("editor", autocommit=True) as conn:
        t1 = conn.execute("SELECT clock_timestamp()").fetchone()[0]
        program2 = conn.execute(
            """SELECT prg.add_program_version(p_token=>%s,p_organization_id=>%s::uuid,
                p_program_id=>%s::uuid,p_name=>'Program corrected',p_status=>'active',
                p_supersedes_version_id=>%s::uuid,p_valid_from=>'2026-01-01'::date,
                p_valid_to=>'2027-01-01'::date,p_observation_id=>%s::uuid,p_decision_id=>%s::uuid,
                p_recorded_at=>%s)""",
            (roles["editor"]["token"], org_id, program_id, program1["version_id"],
             prov["observation_id"], correction_dec, t1),
        ).fetchone()[0]
    with db.connect("importer", autocommit=True) as conn:
        claim2 = conn.execute(
            """SELECT prv.record_claim(%s,%s::uuid,'program'::text,%s::uuid,
                'program.name'::text,'Program corrected',NULL::numeric,NULL::boolean,NULL::date,
                NULL::jsonb,'known'::text,%s::uuid,'v2'::text)""",
            (roles["importer"]["token"], org_id, program_id, prov["observation_id"]),
        ).fetchone()[0]
        conn.execute(
            """SELECT prv.link_evidence(%s,%s::uuid,%s::uuid,%s::uuid,NULL,'supports','primary',NULL,'available')""",
            (roles["importer"]["token"], org_id, claim2, prov["observation_id"]),
        )
    with db.connect("editor", autocommit=True) as conn:
        receipt2 = conn.execute(
            """SELECT prv.accept_fact(p_token=>%s,p_organization_id=>%s::uuid,
                p_canonical_target_kind=>'program',p_canonical_target_id=>%s::uuid,
                p_canonical_version_id=>%s::uuid,p_predicate=>'program.name',
                p_claim_ids=>ARRAY[%s::uuid],p_scope_kind=>'organization',p_scope_id=>%s::uuid,
                p_decision_id=>%s::uuid,p_valid_from=>'2026-01-01'::date,p_valid_to=>'2027-01-01'::date,
                p_supersedes_id=>%s::uuid,p_idempotency_key=>%s,p_recorded_at=>%s)""",
            (roles["editor"]["token"], org_id, program_id, program2["version_id"], claim2,
             org_id, correction_dec, receipt["id"], "receipt-v2", t1),
        ).fetchone()[0]
        assert receipt2["value_digest"] != receipt["value_digest"]
    with db.admin() as admin:
        before_correction = admin.execute(
            "SELECT prv.canonical_version_at('program',%s::uuid,'2026-06-01'::date,%s)",
            (program_id, t1 - __import__("datetime").timedelta(microseconds=1)),
        ).fetchone()[0]
        after_correction = admin.execute(
            "SELECT prv.canonical_version_at('program',%s::uuid,'2026-06-01'::date,clock_timestamp())",
            (program_id,),
        ).fetchone()[0]
        assert before_correction["status"] == "known"
        assert after_correction["status"] == "known"
        assert before_correction["canonical_json"]["fields"]["name"] == "Program old"
        assert after_correction["canonical_json"]["fields"]["name"] == "Program corrected"
        old_receipt = admin.execute(
            "SELECT prv.accepted_fact_at('program.name','program',%s::uuid,'2026-06-01'::date,%s)",
            (program_id, t1 - __import__("datetime").timedelta(microseconds=1)),
        ).fetchone()[0]
        new_receipt = admin.execute(
            "SELECT prv.accepted_fact_at('program.name','program',%s::uuid,'2026-06-01'::date,clock_timestamp())",
            (program_id,),
        ).fetchone()[0]
        assert old_receipt["value"] == "Program old"
        assert new_receipt["value"] == "Program corrected"
        # explicit open end works and unknown boundary is not infinity
    with db.connect("editor", autocommit=True) as conn:
        open_prog = conn.execute(
            """SELECT prg.create_program(p_token=>%s,p_organization_id=>%s::uuid,
                p_direction_id=>%s::uuid,p_name=>'Open ended program',p_valid_from=>'2026-01-01'::date,
                p_valid_to=>NULL::date,p_valid_from_open=>false,p_valid_to_open=>true,
                p_observation_id=>%s::uuid,p_decision_id=>%s::uuid)""",
            (roles["editor"]["token"], org_id, direction["entity_id"], prov["observation_id"], accept_dec),
        ).fetchone()[0]
        unknown_prog = conn.execute(
            """SELECT prg.create_program(p_token=>%s,p_organization_id=>%s::uuid,
                p_direction_id=>%s::uuid,p_name=>'Unknown period program',p_valid_from=>NULL::date,
                p_valid_to=>NULL::date,p_valid_from_open=>false,p_valid_to_open=>false,
                p_observation_id=>%s::uuid,p_decision_id=>%s::uuid)""",
            (roles["editor"]["token"], org_id, direction["entity_id"], prov["observation_id"], accept_dec),
        ).fetchone()[0]
    with db.admin() as admin:
        open_res = admin.execute(
            "SELECT prv.canonical_version_at('program',%s::uuid,'2099-01-01'::date,clock_timestamp())",
            (open_prog["entity_id"],),
        ).fetchone()[0]
        assert open_res["status"] == "known" and open_res["canonical_json"]["fields"]["name"] == "Open ended program"
        unknown_res = admin.execute(
            "SELECT prv.canonical_version_at('program',%s::uuid,'2026-06-01'::date,clock_timestamp())",
            (unknown_prog["entity_id"],),
        ).fetchone()[0]
        assert unknown_res["status"] == "unknown" and unknown_res["reason"] == "valid_period_unknown"
        boundary = admin.execute(
            "SELECT prv.canonical_version_at('program',%s::uuid,'2027-01-01'::date,%s)",
            (program_id, t1),
        ).fetchone()[0]
        assert boundary["status"] == "unknown"
    # Retraction preserves history; known_at after retraction sees no accepted receipt.
    retract_dec = make_decision(db, org_id, roles, "retract", label="receipt-retract")
    with db.connect("editor", autocommit=True) as conn:
        before_retract = conn.execute("SELECT clock_timestamp()").fetchone()[0]
        retracted_at = conn.execute("SELECT prv.retract_fact(%s,%s::uuid,%s::uuid,%s::uuid)",
                                    (roles["editor"]["token"], org_id, receipt2["id"], retract_dec)).fetchone()[0]
    with db.admin() as admin:
        before = admin.execute(
            "SELECT prv.accepted_fact_at('program.name','program',%s::uuid,'2026-06-01'::date,%s)",
            (program_id, before_retract),
        ).fetchone()[0]
        after = admin.execute(
            "SELECT prv.accepted_fact_at('program.name','program',%s::uuid,'2026-06-01'::date,%s)",
            (program_id, retracted_at + __import__("datetime").timedelta(seconds=1)),
        ).fetchone()[0]
        assert before["value"] == "Program corrected"
        assert after["status"] == "unknown"
        assert admin.execute("SELECT status, retracted_at FROM prv.accepted_fact WHERE id=%s::uuid", (receipt2["id"],)).fetchone()[0] == "retracted"
