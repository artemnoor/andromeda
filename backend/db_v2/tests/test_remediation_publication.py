"""Remediation regressions for publication security, completeness and joint scope.

Covers fixes for F-01, F-02, F-03, F-04 and F-18.
"""
from __future__ import annotations

import secrets

import psycopg
from remediation_helpers import add_full_dataset, make_org, publish_release
from test_m1_foundation import insert_grant

from andromeda_db2.operations_publication import exact_coverage


def _grant_all(db, org_id: str, actor_id: str, permission: str = "edit"):
    with db.admin() as admin:
        insert_grant(
            admin, organization_id=org_id, actor_id=actor_id, permission=permission,
            module_scope="unrestricted", object_scope="unrestricted",
            operation_scope=f"explicit:{permission}", release_scope="unrestricted",
            data_status_scope="unrestricted", organization_scope=f"explicit:{org_id}",
        )
        admin.commit()


def _error(fn):
    try:
        fn()
    except psycopg.Error as exc:
        return exc
    return None


def _decision(db, org, kind, label):
    with db.connect("reviewer", autocommit=True) as rc:
        return str(rc.execute(
            """SELECT gov.create_decision(%s,%s::uuid,%s,ARRAY[%s]::text[],
                'remediation decision','{}'::text[],NULL,NULL,%s)""",
            (org["roles"]["reviewer"]["token"], org["org_id"], kind, label,
             f"rem-dec-{kind}-{label}-{secrets.token_hex(3)}"),
        ).fetchone()[0])


def test_remediation_f01_foreign_components_rejected_from_release(db):
    a = make_org(db, "f01-a")
    b = make_org(db, "f01-b")
    dsa = add_full_dataset(db, a, label="f01-a")
    dsb = add_full_dataset(db, b, label="f01-b")
    foreign = [
        ("organization", b["org_version_id"]),
        ("campus", dsb["campus"]["version_id"]),
        ("org_unit", dsb["unit"]["version_id"]),
        ("direction", dsb["direction"]["version_id"]),
        ("program", dsb["program"]["version_id"]),
        ("program_owner", dsb["program"]["owner_id"]),
        ("program_unit", dsb["program_unit_id"]),
        ("profile", dsb["profile"]["version_id"]),
        ("implementation", dsb["implementation"]["version_id"]),
        ("implementation_unit", dsb["implementation_unit_id"]),
        ("implementation_campus", dsb["implementation_campus_id"]),
        ("designation", dsb["designation_id"]),
        ("org_relation", dsb["org_relation_id"]),
        ("taxonomy_version", dsb["taxonomy"]["version_id"]),
        ("taxonomy_category", dsb["taxonomy"]["category_id"]),
    ]
    with db.connect("editor", autocommit=True) as ec:
        rid = str(ec.execute(
            "SELECT pub.create_release(%s,%s::uuid,'academic','f01',NULL,NULL,NULL)",
            (a["roles"]["editor"]["token"], a["org_id"]),
        ).fetchone()[0])
        for kind, ref in foreign:
            exc = _error(lambda k=kind, r=ref: ec.execute(
                "SELECT pub.add_release_entry(%s,%s::uuid,%s,%s::uuid)",
                (a["roles"]["editor"]["token"], rid, k, r),
            ))
            assert exc is not None, (kind, ref)
            assert "permission_denied" in exc.diag.message_primary or "scope_denied" in exc.diag.message_primary, (kind, exc.diag.message_primary)
    with db.admin() as admin:
        count = admin.execute(
            "SELECT count(*) FROM pub.release_manifest_entry WHERE release_id=%s::uuid", (rid,)
        ).fetchone()[0]
        assert count == 0

    # A full legitimate release of A still works (no regression of positive path).
    positive = publish_release(db, a, dsa["components"], key="f01-positive", activate=True)
    assert positive["validation"]["status"] == "passed", positive["validation"]
    assert positive["activation"]["release_id"] == positive["release_id"]


def test_remediation_f02_required_orgs_is_complete_and_authorizes_all_routes(db):
    a = make_org(db, "f02-a")
    b = make_org(db, "f02-b")
    dsa = add_full_dataset(db, a, label="f02-a")
    dsb = add_full_dataset(db, b, label="f02-b")
    with db.connect("editor", autocommit=True) as ec:
        rid = str(ec.execute(
            "SELECT pub.create_release(%s,%s::uuid,'academic','f02-forced',NULL,NULL,NULL)",
            (a["roles"]["editor"]["token"], a["org_id"]),
        ).fetchone()[0])
        for kind, ref in dsa["components"]:
            ec.execute("SELECT pub.add_release_entry(%s,%s::uuid,%s,%s::uuid)",
                       (a["roles"]["editor"]["token"], rid, kind, ref))
    # Authoritative admin simulates a manifest containing foreign B components
    # to prove scope aggregation and route authorization do not rely only on add API.
    with db.admin() as admin:
        for kind, ref in dsb["components"]:
            digest = admin.execute(
                "SELECT prv.json_digest(pub.manifest_content(%s,%s::uuid))", (kind, ref)
            ).fetchone()[0]
            entry_id = admin.execute(
                """INSERT INTO pub.release_manifest_entry(release_id, component_kind, row_version_ref,
                    scope_org_id, content_digest) VALUES (%s::uuid,%s,%s::uuid,%s::uuid,%s) RETURNING id""",
                (rid, kind, ref, b["org_id"], digest),
            ).fetchone()[0]
            admin.execute(
                """INSERT INTO pub.release_manifest_reference(entry_id, referenced_kind, referenced_ref)
                   SELECT %s::uuid, ref_kind, ref_id FROM pub.entry_references(%s,%s::uuid)
                   ON CONFLICT DO NOTHING""",
                (entry_id, kind, ref),
            )
        admin.commit()
        required = admin.execute("SELECT pub.release_required_orgs(%s::uuid)", (rid,)).fetchone()[0]
        assert {str(x) for x in required} == {a["org_id"], b["org_id"]}
    # A-only reviewer/edit/read cannot validate or read the mixed scope release.
    with db.connect("reviewer", autocommit=True) as rc:
        dec = str(rc.execute(
            """SELECT gov.create_decision(%s,%s::uuid,'publish',ARRAY['f02-forced']::text[],
                'A-only reviewer','{}'::text[],NULL,NULL,%s)""",
            (a["roles"]["reviewer"]["token"], a["org_id"], "f02-dec-" + secrets.token_hex(3)),
        ).fetchone()[0])
        exc = _error(lambda: rc.execute(
            "SELECT pub.validate_release(%s,%s::uuid,'academic-core-05.1','1',%s::uuid,NULL)",
            (a["roles"]["reviewer"]["token"], rid, dec),
        ))
        assert exc is not None and "permission_denied" in exc.diag.message_primary
    # The fixture needs an actual approval for the mixed scope. Keep every
    # A-only actor unchanged, including the reviewer denied above.
    mixed = b["roles"]["reviewer"]
    _grant_all(db, a["org_id"], mixed["actor_id"], "decide")
    with db.connect("reviewer", autocommit=True) as rc:
        dec = rc.execute(
            """SELECT gov.create_decision(%s,%s::uuid,'publish',ARRAY[%s]::text[],
                'Both organizations','{}'::text[],NULL,NULL,'mixed-approval')""",
            (mixed["token"], a["org_id"], rid),
        ).fetchone()[0]
    with db.admin() as admin:
        # Force a validated state to test read/verify/activate authorization.
        digest = admin.execute("SELECT pub.compute_manifest_digest(%s::uuid)", (rid,)).fetchone()[0]
        admin.execute("UPDATE pub.release SET status='validated', manifest_digest=%s, validated_at=clock_timestamp() WHERE id=%s::uuid", (digest, rid))
        admin.execute(
            """INSERT INTO pub.release_validation(release_id, manifest_digest, validation_status,
                validator_version, policy_key, policy_version, manifest_entry_count,
                required_component_count, checks, errors, actor_id, decision_id,
                coverage_kind, coverage_criteria, coverage_report, required_orgs, evaluated_at)
               SELECT %s::uuid,%s,'passed','stage05.1-v1','academic-core-05.1','1',count(*),count(*),
                      '[]'::jsonb,'{}',%s::uuid,%s::uuid,r.coverage_kind,r.coverage_criteria,
                      '{"status":"passed"}'::jsonb,pub.release_required_orgs(r.id),clock_timestamp()
                 FROM pub.release_manifest_entry e, pub.release r WHERE r.id=%s::uuid AND e.release_id=r.id GROUP BY r.id
               """,
            (rid, digest, mixed["actor_id"], dec, rid),
        )
        admin.execute(
            """INSERT INTO pub.release_activation(release_id, validation_id, channel, scope_org_id,
                actor_id, reason, status, manifest_digest)
               SELECT r.id, v.id, r.channel, r.scope_org_id, r.created_by, 'forced', 'active',
                      r.manifest_digest
                 FROM pub.release r
                 JOIN pub.release_validation v ON v.release_id = r.id
                WHERE r.id = %s::uuid
               """,
            (rid,),
        )
        activation_at = admin.execute(
            "SELECT activated_at FROM pub.release_activation WHERE release_id=%s::uuid",
            (rid,),
        ).fetchone()[0]
        admin.commit()
    with db.connect("reader", autocommit=True) as r:
        exc = _error(lambda: r.execute("SELECT pub.read_release(%s,%s::uuid)", (a["roles"]["reader"]["token"], rid)))
        assert exc is not None and "permission_denied" in exc.diag.message_primary
        exc = _error(lambda: r.execute("SELECT pub.verify_release(%s,%s::uuid)", (a["roles"]["reader"]["token"], rid)))
        assert exc is not None and "permission_denied" in exc.diag.message_primary
        exc = _error(lambda: r.execute(
            "SELECT pub.read_active_release(%s,%s::uuid,'academic')",
            (a["roles"]["reader"]["token"], a["org_id"]),
        ))
        assert exc is not None and "permission_denied" in exc.diag.message_primary
        exc = _error(lambda: r.execute(
            "SELECT pub.read_release_at(%s,%s::uuid,'academic',%s)",
            (a["roles"]["reader"]["token"], a["org_id"], activation_at),
        ))
        assert exc is not None and "permission_denied" in exc.diag.message_primary
        epoch = r.execute("SELECT gov.current_epoch(%s::uuid)", (a["org_id"],)).fetchone()[0]
        exc = _error(lambda: r.execute(
            "SELECT gov.emit_gate(%s,%s,'read',%s::uuid,'publication','release',%s,'f02-forced','published')",
            (a["roles"]["reader"]["token"], epoch, a["org_id"], rid),
        ))
        assert exc is not None and "emit_denied" in exc.diag.message_primary
    with db.connect("editor", autocommit=True) as ec:
        exc = _error(lambda: ec.execute(
            "SELECT pub.activate_release(%s,%s::uuid,'cross-org',NULL)",
            (a["roles"]["editor"]["token"], rid),
        ))
        assert exc is not None and "permission_denied" in exc.diag.message_primary
        retract_dec = _decision(db, a, "retract", "f02-retract")
        exc = _error(lambda: ec.execute(
            "SELECT pub.retract_release(%s,%s::uuid,'cross-org retract',%s::uuid,NULL)",
            (a["roles"]["editor"]["token"], rid, retract_dec),
        ))
        assert exc is not None and "permission_denied" in exc.diag.message_primary


def test_remediation_f03_full_manifest_completeness_and_bounded_slice(db):
    org = make_org(db, "f03")
    ds = add_full_dataset(db, org, label="f03", with_extra_program=True, with_second_unit=True)
    base = list(ds["components"])
    p2 = ds["program2"]

    baseline = publish_release(db, org, base, key="f03-full", activate=True)
    assert baseline["validation"]["status"] == "passed", baseline["validation"]
    assert baseline["validation"]["coverage_kind"] == "full"
    assert baseline["activation"]["release_id"] == baseline["release_id"]

    missing_cases = {
        "program": [c for c in base if c not in set(ds["components2"])],
        "unit": [c for c in base if c not in set(ds["components_unit2"])],
        "profile": [c for c in base if c != ("profile", p2["profile_version_id"])],
        "implementation": [c for c in base if c not in {
            ("implementation", p2["implementation_version_id"]),
            ("implementation_unit", p2["implementation_unit_id"]),
            ("implementation_campus", p2["implementation_campus_id"]),
        }],
        "owner": [c for c in base if c != ("program_owner", p2["program_owner_id"])],
    }
    for label, refs in missing_cases.items():
        res = publish_release(db, org, refs, key=f"f03-missing-{label}", activate=False)
        assert res["validation"]["status"] == "failed", (label, res["validation"])
        assert any(e.startswith("full_coverage_missing:") for e in res["validation"]["errors"]), (label, res["validation"]["errors"][:5])

    # A bounded slice with explicit criteria is accepted and marked as bounded, not full.
    slice_refs = [c for c in base if c not in set(ds["components2"])]
    bounded = publish_release(
        db, org, slice_refs, key="f03-bounded", activate=True,
        bounded_criteria=exact_coverage([org["org_id"]], slice_refs),
    )
    assert bounded["validation"]["status"] == "passed", bounded["validation"]
    assert bounded["validation"]["coverage_kind"] == "bounded"
    with db.connect("reader", autocommit=True) as rc:
        payload = rc.execute(
            "SELECT pub.read_release(%s,%s::uuid)",
            (org["roles"]["reader"]["token"], bounded["release_id"]),
        ).fetchone()[0]
        assert payload["coverage"]["kind"] == "bounded"
        assert payload["coverage"]["declared"] is True
    # A bounded slice with no explicit scope/criteria is rejected.
    no_marker = publish_release(db, org, slice_refs, key="f03-bounded-undeclared", activate=False)
    assert no_marker["validation"]["status"] == "failed"
    assert any(e.startswith("full_coverage_missing:") for e in no_marker["validation"]["errors"])

    # Duplicate entity version is rejected globally at add time.
    with db.connect("editor", autocommit=True) as ec:
        rid = str(ec.execute(
            "SELECT pub.create_release(%s,%s::uuid,'academic','f03-duplicate',NULL,NULL,NULL)",
            (org["roles"]["editor"]["token"], org["org_id"]),
        ).fetchone()[0])
        for kind, ref in base:
            ec.execute("SELECT pub.add_release_entry(%s,%s::uuid,%s,%s::uuid)",
                       (org["roles"]["editor"]["token"], rid, kind, ref))
        newver = str(ec.execute(
            """SELECT (prg.add_program_version(p_token=>%s,p_organization_id=>%s::uuid,
                p_program_id=>%s::uuid,p_name=>'Audit Program Two v2',p_program_kind=>'main',
                p_status=>'active',p_first_admission_year=>2026,p_description=>'v2',
                p_supersedes_version_id=>%s::uuid,p_observation_id=>%s::uuid,
                p_decision_id=>%s::uuid,p_idempotency_key=>%s)->>'version_id')""",
            (org["roles"]["editor"]["token"], org["org_id"], p2["program_entity_id"],
             p2["program_version_id"], org["prov"]["observation_id"], org["prov"]["decision_id"],
             "f03-p2-v2-" + secrets.token_hex(3)),
        ).fetchone()[0])
        exc = _error(lambda: ec.execute(
            "SELECT pub.add_release_entry(%s,%s::uuid,'program',%s::uuid)",
            (org["roles"]["editor"]["token"], rid, newver),
        ))
        assert exc is not None and "manifest_duplicate_entity_version" in exc.diag.message_primary

    # A superseded profile version in the manifest fails full coverage (current version required).
    with db.connect("editor", autocommit=True) as ec:
        new_profile = str(ec.execute(
            """SELECT (prg.add_profile_version(p_token=>%s,p_organization_id=>%s::uuid,
                p_profile_id=>%s::uuid,p_name=>'Audit Profile v2',p_profile_code=>'P-01B',
                p_profile_code_status=>'known',p_profile_kind=>'profile',p_status=>'closed',
                p_supersedes_version_id=>%s::uuid,p_observation_id=>%s::uuid,
                p_decision_id=>%s::uuid,p_idempotency_key=>%s)->>'version_id')""",
            (org["roles"]["editor"]["token"], org["org_id"], ds["profile"]["entity_id"],
             ds["profile"]["version_id"], org["prov"]["observation_id"], org["prov"]["decision_id"],
             "f03-prof-v2-" + secrets.token_hex(3)),
        ).fetchone()[0])
        assert new_profile not in ("None", str(ds["profile"]["version_id"]))
    stale_refs = [c for c in base if c != ("profile", ds["profile"]["version_id"])]
    stale_refs.append(("profile", ds["profile"]["version_id"]))
    res_stale = publish_release(db, org, stale_refs, key="f03-stale", activate=False)
    assert res_stale["validation"]["status"] == "failed"
    assert any(e.startswith("full_coverage_missing:profile:") for e in res_stale["validation"]["errors"])
    assert any(e.startswith("full_coverage_unexpected:profile:") for e in res_stale["validation"]["errors"])

    # Temporal incompatibility: closed historical direction version with active 2026 program.
    from andromeda_db2.adapters.bmstu import _record_version_facts
    with db.connect("editor", autocommit=True) as ec, db.connect("importer", autocommit=True) as ic:
        old_dir = ec.execute(
            """SELECT prg.add_direction_version(p_token=>%s,p_organization_id=>%s::uuid,
                p_entity_id=>%s::uuid,p_level_code=>'bachelor',p_official_code=>'02.03.01',
                p_name=>'Audit Direction 2020-2021',p_status=>'closed',
                p_supersedes_version_id=>%s::uuid,p_valid_from=>'2020-01-01'::date,
                p_valid_to=>'2021-01-01'::date,p_observation_id=>%s::uuid,
                p_decision_id=>%s::uuid,p_idempotency_key=>%s)""",
            (org["roles"]["editor"]["token"], org["org_id"], ds["direction"]["entity_id"],
             ds["direction"]["version_id"], org["prov"]["observation_id"],
             org["prov"]["decision_id"], "f03-dir-old-" + secrets.token_hex(3)),
        ).fetchone()[0]
        _record_version_facts(
            importer_conn=ic, importer_token=org["roles"]["importer"]["token"],
            editor_conn=ec, editor_token=org["roles"]["editor"]["token"], org_id=org["org_id"],
            decision_id=org["prov"]["decision_id"], observation_id=org["prov"]["observation_id"],
            kind="direction", entity_id=ds["direction"]["entity_id"],
            version_id=old_dir["version_id"],
            fields={"official_code": "02.03.01", "name": "Audit Direction 2020-2021", "status": "closed"},
            key="f03-old-direction-fact",
        )
    temporal_refs = [c for c in base if c != ("direction", ds["direction"]["version_id"])]
    temporal_refs.append(("direction", str(old_dir["version_id"])))
    res_temporal = publish_release(db, org, temporal_refs, key="f03-temporal", activate=False)
    assert res_temporal["validation"]["status"] == "failed"
    assert any(e.startswith("manifest_temporal_incompatibility:") for e in res_temporal["validation"]["errors"]), res_temporal["validation"]["errors"]


def test_remediation_f04_f18_joint_agreement_manifest_and_scope(db):
    a = make_org(db, "f04-a")
    b = make_org(db, "f04-b")
    c = make_org(db, "f04-c")
    dsa = add_full_dataset(db, a, label="f04-a")
    # Cross-organization rights for joint objects and publication.
    for actor_id, perm in ((a["roles"]["editor"]["actor_id"], "edit"),
                           (a["roles"]["reviewer"]["actor_id"], "decide")):
        _grant_all(db, b["org_id"], actor_id, perm)
    _grant_all(db, b["org_id"], a["roles"]["editor"]["actor_id"], "publish")
    _grant_all(db, b["org_id"], a["roles"]["importer"]["actor_id"], "ingest")
    _grant_all(db, c["org_id"], a["roles"]["editor"]["actor_id"], "edit")
    with db.connect("editor", autocommit=True) as ec:
        joint = ec.execute(
            """SELECT prg.create_joint_program(
                p_token=>%s,p_organization_id=>%s::uuid,p_direction_id=>%s::uuid,
                p_name=>'Joint Program AB',p_partner_organization_ids=>ARRAY[%s::uuid],
                p_agreement_title=>'A-B synthetic agreement',p_document_edition_id=>%s::uuid,
                p_first_admission_year=>2026,p_description=>'joint fixture',
                p_observation_id=>%s::uuid,p_decision_id=>%s::uuid,p_idempotency_key=>%s)""",
            (a["roles"]["editor"]["token"], a["org_id"], dsa["direction"]["entity_id"],
             b["org_id"], a["prov"]["edition_id"], a["prov"]["observation_id"],
             a["prov"]["decision_id"], "f04-joint-program-" + secrets.token_hex(3)),
        ).fetchone()[0]
    with db.admin() as admin:
        refs = admin.execute(
            """SELECT ref_kind, ref_id FROM pub.entry_references('joint_agreement',%s::uuid)""",
            (joint["agreement_version_id"],),
        ).fetchall()
        pairs = [(r[0], str(r[1])) for r in refs]
        assert len(pairs) == len(set(pairs)), pairs
        assert pairs.count(("organization", a["org_id"])) == 1
        assert ("organization", b["org_id"]) in pairs
        assert ("program", joint["entity_id"]) in pairs

    # Full snapshot of A now includes B organization identity + joint program/agreement.
    with db.admin() as admin:
        owners = admin.execute(
            "SELECT id, organization_id FROM prg.program_owner WHERE program_id=%s::uuid ORDER BY organization_id",
            (joint["entity_id"],),
        ).fetchall()
        assert {str(r[1]) for r in owners} == {a["org_id"], b["org_id"]}
        # Include a fact receipt for the joint program and B organization.
        from andromeda_db2.adapters.bmstu import _record_version_facts
        with db.connect("importer", autocommit=True) as ic, db.connect("editor", autocommit=True) as ec:
            _record_version_facts(
                importer_conn=ic, importer_token=a["roles"]["importer"]["token"],
                editor_conn=ec, editor_token=a["roles"]["editor"]["token"], org_id=a["org_id"],
                decision_id=a["prov"]["decision_id"], observation_id=a["prov"]["observation_id"],
                kind="program", entity_id=joint["entity_id"], version_id=joint["version_id"],
                fields={"name": "Joint Program AB", "program_kind": "joint", "status": "active",
                        "first_admission_year": 2026},
                key="f04-joint-program-fact",
            )
    joint_refs = list(dsa["components"]) + [
        ("program", str(joint["version_id"])),
        ("joint_agreement", str(joint["agreement_version_id"])),
        ("organization", b["org_version_id"]),
    ] + [("program_owner", str(r[0])) for r in owners]
    published = publish_release(db, a, joint_refs, key="f04-joint-full", activate=True)
    assert published["validation"]["status"] == "passed", published["validation"]

    # F-18: implementation with joint agreement, then C is added as agreement party.
    with db.connect("editor", autocommit=True) as ec:
        prof = ec.execute(
            """SELECT prg.create_profile(%s,%s::uuid,%s::uuid,'Joint Profile','JP-1','known',
                'profile','active',NULL,NULL,false,false,%s::uuid,%s::uuid,%s)""",
            (a["roles"]["editor"]["token"], a["org_id"], joint["entity_id"],
             a["prov"]["observation_id"], a["prov"]["decision_id"],
             "f18-prof-" + secrets.token_hex(3)),
        ).fetchone()[0]
        impl = ec.execute(
            """SELECT prg.create_implementation(%s,%s::uuid,%s::uuid,2026,%s::uuid,
                'очная','known','ru','known',NULL,NULL,NULL,'known',NULL,'unknown',%s::uuid,
                'active',NULL,NULL,false,false,%s::uuid,%s::uuid,%s)""",
            (a["roles"]["editor"]["token"], a["org_id"], joint["entity_id"], prof["entity_id"],
             joint["agreement_id"], a["prov"]["observation_id"], a["prov"]["decision_id"],
             "f18-impl-" + secrets.token_hex(3)),
        ).fetchone()[0]
        ec.execute(
            """SELECT core.add_joint_agreement_participant(%s,%s::uuid,%s::uuid,%s::uuid,
                'participant','audit',NULL,NULL,false,false,%s::uuid,%s::uuid,%s)""",
            (a["roles"]["editor"]["token"], a["org_id"], joint["agreement_id"], c["org_id"],
             a["prov"]["observation_id"], a["prov"]["decision_id"],
             "f18-part-c-" + secrets.token_hex(3)),
        )
    # Reader with read only A and B cannot read joint implementation (C is an agreement party).
    with db.admin() as admin:
        reader_actor = db.create_actor(admin, "f18-reader", "user")
        for org_id in (a["org_id"], b["org_id"]):
            insert_grant(
                admin, organization_id=org_id, actor_id=reader_actor, permission="read",
                module_scope="unrestricted", object_scope="unrestricted",
                operation_scope="explicit:read", release_scope="unrestricted",
                data_status_scope="unrestricted", organization_scope=f"explicit:{org_id}",
            )
        admin.commit()
    reader_token = db.issue_token_for("reader", reader_actor, ["reader"], a["org_id"])
    with db.connect("reader", autocommit=True) as rc:
        exc = _error(lambda: rc.execute(
            "SELECT prg.read_joint_implementation(%s,%s::uuid)",
            (reader_token, impl["entity_id"]),
        ))
        assert exc is not None and "permission_denied" in exc.diag.message_primary
    with db.admin() as admin:
        insert_grant(
            admin, organization_id=c["org_id"], actor_id=reader_actor, permission="read",
            module_scope="unrestricted", object_scope="unrestricted",
            operation_scope="explicit:read", release_scope="unrestricted",
            data_status_scope="unrestricted", organization_scope=f"explicit:{c['org_id']}",
        )
        admin.commit()
    reader_token_all = db.issue_token_for("reader", reader_actor, ["reader"], a["org_id"])
    with db.connect("reader", autocommit=True) as rc:
        payload = rc.execute(
            "SELECT prg.read_joint_implementation(%s,%s::uuid)",
            (reader_token_all, impl["entity_id"]),
        ).fetchone()[0]
        assert c["org_id"] in {str(x) for x in payload["organizations"]}
