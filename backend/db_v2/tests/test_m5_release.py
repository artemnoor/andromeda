"""M5/M6 publication tests on real BMSTU data and controlled second release."""
from __future__ import annotations

import secrets
import uuid
from concurrent.futures import ThreadPoolExecutor
from threading import Barrier

import psycopg
import pytest

from andromeda_db2 import operations_publication as ops


def _configured_org(imported_base):
    return imported_base["organization_id"], imported_base["roles"]


def test_first_and_second_release_controlled_change_historical_reproduction(imported_db, imported_base):
    org_id, roles = _configured_org(imported_base)
    report = imported_base["report"]
    editor_token = roles["editor"]["token"]
    reviewer_token = roles["reviewer"]["token"]
    reader_token = roles["reader"]["token"]
    refs = [(c["kind"], c["ref"]) for c in report["components"]]
    with imported_db.connect("editor", autocommit=True) as editor_conn, \
         imported_db.connect("reviewer", autocommit=True) as reviewer_conn, \
         imported_db.connect("reader", autocommit=True) as reader_conn, \
         imported_db.connect("importer", autocommit=True) as importer_conn:
        v1 = ops.publish_release(
            editor_conn, editor_token, reviewer_conn, reviewer_token, org_id,
            "academic", "bmstu-academic-core-v1", refs,
            source_bundle_digest=report["bundle_digest"], activate=True,
            reason="first physical academic release from real BMSTU public bundle",
        )
        assert v1["validation"]["status"] == "passed", v1["validation"]
        assert v1["validation"]["entry_count"] == len(refs)
        assert sum(v1["entry_counts"].values()) == len(refs)
        assert "activation" in v1
        v1_id = v1["release_id"]
        v1_digest = v1["validation"]["manifest_digest"]
        v1_read_before = ops.read_release(reader_conn, reader_token, v1_id)
        assert v1_read_before["id"] == v1_id
        assert len(v1_read_before["entries"]) == len(refs)
        active_v1 = ops.read_active_release(reader_conn, reader_token, org_id, "academic")
        assert active_v1["id"] == v1_id and active_v1["status"] == "validated"
        verify_v1 = ops.verify_release(reader_conn, reader_token, v1_id)
        assert verify_v1["valid"] is True and verify_v1["manifest_digest"] == v1_digest
        assert verify_v1["entries_checked"] == len(refs)
        # Keep a timestamp between v1 activation and v2 activation for historical read.
        with imported_db.admin() as admin:
            between = admin.execute("SELECT clock_timestamp()").fetchone()[0]

        # Controlled changes for second release: program name, unit version, implementation version.
        programs = report["mappings"]["programs"]
        implementations = report["mappings"]["implementations"]
        impl_key = next(k for k, v in implementations.items() if v["row"].get("study_form") == "очная")
        impl = implementations[impl_key]
        program = programs[impl["program_key"]]
        unit_key = program["row"]["department_key"]
        unit = report["mappings"]["org_units"][unit_key]
        new_program_name = program["row"]["name"] + " [v2 editorial control]"
        new_unit_name = unit["row"]["name"] + " [v2 editorial control]"
        new_form = "очно-заочная"
        rename_dec = ops.create_decision(
            reviewer_conn, reviewer_token, org_id, "rename",
            "Controlled v2 program rename for Stage 05.1 acceptance",
            [program["entity_id"]], idempotency_key="m5-v2-rename-decision",
        )
        correct_dec = ops.create_decision(
            reviewer_conn, reviewer_token, org_id, "correct",
            "Controlled v2 unit and implementation update for Stage 05.1 acceptance",
            [unit["entity_id"], impl["entity_id"]], idempotency_key="m5-v2-correct-decision",
        )
        renamed = editor_conn.execute(
            """SELECT prg.rename_program(p_token=>%s, p_organization_id=>%s::uuid,
                p_program_id=>%s::uuid, p_new_name=>%s, p_decision_id=>%s::uuid,
                p_observation_id=>%s::uuid, p_idempotency_key=>%s)""",
            (editor_token, org_id, program["entity_id"], new_program_name, rename_dec,
             program["obs"], "m5-v2-rename-op"),
        ).fetchone()[0]
        unit_v2 = editor_conn.execute(
            """SELECT core.add_org_unit_version(p_token=>%s, p_organization_id=>%s::uuid,
                p_entity_id=>%s::uuid, p_unit_type_code=>'department', p_name=>%s,
                p_official_code=>%s, p_official_code_status=>%s, p_status=>'unknown',
                p_branch_status=>'unknown', p_description=>%s,
                p_valid_from=>NULL::date, p_valid_to=>NULL::date, p_valid_from_open=>false,
                p_valid_to_open=>false, p_supersedes_version_id=>%s::uuid,
                p_observation_id=>%s::uuid, p_decision_id=>%s::uuid, p_idempotency_key=>%s)""",
            (
                editor_token, org_id, unit["entity_id"], new_unit_name,
                unit["row"].get("code") or None,
                "known" if unit["row"].get("code") else "not_stated",
                unit["row"].get("description"), unit["version_id"], unit["obs"],
                correct_dec, "m5-v2-unit-op",
            ),
        ).fetchone()[0]
        impl_v2 = editor_conn.execute(
            """SELECT prg.add_implementation_version(p_token=>%s, p_organization_id=>%s::uuid,
                p_implementation_id=>%s::uuid, p_admission_year=>%s, p_profile_id=>%s::uuid,
                p_study_form=>%s, p_study_form_status=>'known', p_language=>NULL,
                p_language_status=>'not_stated', p_duration_months=>NULL,
                p_duration_text=>%s, p_campus_state=>'known', p_standard_id=>NULL::uuid,
                p_standard_state=>'unverified', p_joint_agreement_id=>NULL::uuid,
                p_status=>'unknown', p_supersedes_version_id=>%s::uuid,
                p_valid_from=>NULL::date, p_valid_to=>NULL::date, p_valid_from_open=>false,
                p_valid_to_open=>false, p_observation_id=>%s::uuid, p_decision_id=>%s::uuid,
                p_idempotency_key=>%s)""",
            (
                editor_token, org_id, impl["entity_id"], int(impl["row"]["campaign_year"]),
                impl["profile_id"], new_form, impl["row"].get("study_duration_label"),
                impl["version_id"], impl["obs"], correct_dec, "m5-v2-impl-op",
            ),
        ).fetchone()[0]
        # Controlled v2 changes require their own provenance receipts for the new versions.
        from andromeda_db2.adapters.bmstu import _record_version_facts

        _record_version_facts(
            importer_conn=importer_conn, importer_token=roles["importer"]["token"],
            editor_conn=editor_conn, editor_token=editor_token, org_id=org_id,
            decision_id=rename_dec, observation_id=program["obs"], kind="program",
            entity_id=program["entity_id"], version_id=str(renamed["version_id"]),
            fields={"name": new_program_name, "program_kind": "main", "status": "unknown",
                    "first_admission_year": None},
            key="m5-v2-fact-program",
        )
        _record_version_facts(
            importer_conn=importer_conn, importer_token=roles["importer"]["token"],
            editor_conn=editor_conn, editor_token=editor_token, org_id=org_id,
            decision_id=correct_dec, observation_id=unit["obs"], kind="org_unit",
            entity_id=unit["entity_id"], version_id=str(unit_v2["version_id"]),
            fields={"name": new_unit_name, "official_code": unit["row"].get("code") or None,
                    "status": "unknown"},
            key="m5-v2-fact-unit",
        )
        _record_version_facts(
            importer_conn=importer_conn, importer_token=roles["importer"]["token"],
            editor_conn=editor_conn, editor_token=editor_token, org_id=org_id,
            decision_id=correct_dec, observation_id=impl["obs"], kind="implementation",
            entity_id=impl["entity_id"], version_id=str(impl_v2["version_id"]),
            fields={"study_form": new_form, "language": None,
                    "admission_year": int(impl["row"]["campaign_year"]), "status": "unknown"},
            key="m5-v2-fact-impl",
        )
        # Build v2 component list replacing the three changed versions and adding new designation.
        changed_refs = [(k, r) for (k, r) in refs if not (
            (k == "program" and r == program["version_id"])
            or (k == "org_unit" and r == unit["version_id"])
            or (k == "implementation" and r == impl["version_id"])
        )]
        changed_refs.extend([
            ("program", renamed["version_id"]),
            ("org_unit", unit_v2["version_id"]),
            ("implementation", impl_v2["version_id"]),
            ("designation", renamed["designation_id"]),
        ])
        v2 = ops.publish_release(
            editor_conn, editor_token, reviewer_conn, reviewer_token, org_id,
            "academic", "bmstu-academic-core-v2", changed_refs,
            source_bundle_digest=report["bundle_digest"], supersedes_release_id=v1_id,
            activate=True, reason="second release with controlled editorial changes",
        )
        assert v2["validation"]["status"] == "passed", v2["validation"]
        assert v2["validation"]["manifest_digest"] != v1_digest
        v2_id = v2["release_id"]
        active_v2 = ops.read_active_release(reader_conn, reader_token, org_id, "academic")
        assert active_v2["id"] == v2_id
        # Verify v2 values are the controlled changes.
        by_kind = {}
        for entry in active_v2["entries"]:
            by_kind.setdefault(entry["component_kind"], []).append(entry)
        prog_entry = next(e for e in by_kind["program"] if e["entity_id"] == program["entity_id"])
        unit_entry = next(e for e in by_kind["org_unit"] if e["entity_id"] == unit["entity_id"])
        impl_entry = next(e for e in by_kind["implementation"] if e["entity_id"] == impl["entity_id"])
        assert prog_entry["canonical"]["fields"]["name"] == new_program_name
        assert unit_entry["canonical"]["fields"]["name"] == new_unit_name
        assert impl_entry["canonical"]["fields"]["study_form"] == new_form
        # v1 remains reproducible and immutable after v2 activation.
        v1_read_after = ops.read_release(reader_conn, reader_token, v1_id)
        assert v1_read_after == v1_read_before
        verify_v1_again = ops.verify_release(reader_conn, reader_token, v1_id)
        assert verify_v1_again["valid"] is True
        assert verify_v1_again["manifest_digest"] == v1_digest
        verify_v2 = ops.verify_release(reader_conn, reader_token, v2_id)
        assert verify_v2["valid"] is True
        assert verify_v2["manifest_digest"] == v2["validation"]["manifest_digest"]
        # Historical activation read at time between v1 and v2 returns v1.
        hist = ops.read_release_at(reader_conn, reader_token, org_id, "academic", between)
        assert hist["id"] == v1_id

        # Concurrent activation of v1 and v2 serializes and leaves one active release.
        barrier = Barrier(2)

        def race(release_id, key):
            with imported_db.connect("editor", autocommit=True) as conn:
                barrier.wait(timeout=10)
                res = ops.activate_release(conn, editor_token, release_id, "concurrent activation", key)
                return res

        with ThreadPoolExecutor(max_workers=2) as pool:
            outcomes = list(pool.map(race, [v1_id, v2_id], ["race-v1", "race-v2"]))
        assert all("activation_id" in o for o in outcomes), outcomes
        with imported_db.admin() as admin:
            active_rows = admin.execute(
                "SELECT release_id, status FROM pub.release_activation WHERE channel='academic' AND scope_org_id=%s::uuid AND status='active'",
                (org_id,),
            ).fetchall()
            assert len(active_rows) == 1
            assert str(active_rows[0][0]) in (v1_id, v2_id)
            events_after_race = admin.execute(
                "SELECT count(*) FROM pub.publication_event WHERE scope_org_id=%s::uuid",
                (org_id,),
            ).fetchone()[0]
            assert events_after_race >= 4
            outbox_after_race = admin.execute(
                "SELECT count(*) FROM pub.outbox_event", ()
            ).fetchone()[0]
            assert outbox_after_race == events_after_race
        # Rollback to previous release v1 as a new activation; history retained.
        rollback = ops.activate_release(editor_conn, editor_token, v1_id, "rollback to v1", "rollback-v1")
        assert rollback["release_id"] == v1_id
        assert ops.read_active_release(reader_conn, reader_token, org_id, "academic")["id"] == v1_id
        # Reactivate v2 then retract it; retraction preserves release content and history.
        ops.activate_release(editor_conn, editor_token, v2_id, "reactivate v2", "reactivate-v2")
        assert ops.read_active_release(reader_conn, reader_token, org_id, "academic")["id"] == v2_id
        retract_dec = ops.create_decision(
            reviewer_conn, reviewer_token, org_id, "retract",
            "Controlled retraction test for v2", [v2_id], idempotency_key="m5-v2-retract-decision",
        )
        retracted = ops.retract_release(editor_conn, editor_token, v2_id, "controlled retraction test", retract_dec, "retract-v2")
        assert retracted["status"] == "retracted"
        no_active = ops.read_active_release(reader_conn, reader_token, org_id, "academic")
        assert no_active["status"] == "no_active_release"
        v2_after_retract = ops.read_release(reader_conn, reader_token, v2_id)
        assert v2_after_retract["status"] == "retracted"
        assert len(v2_after_retract["entries"]) == len(changed_refs)
        # Return to previous release v1 after retraction.
        ops.activate_release(editor_conn, editor_token, v1_id, "restore previous release", "restore-v1")
        restored = ops.read_active_release(reader_conn, reader_token, org_id, "academic")
        assert restored["id"] == v1_id
        assert restored["entries"] == v1_read_before["entries"]


def test_incomplete_release_fails_validation_and_tamper_is_blocked(imported_db, imported_base):
    org_id, roles = _configured_org(imported_base)
    report = imported_base["report"]
    editor_token = roles["editor"]["token"]
    reviewer_token = roles["reviewer"]["token"]
    reader_token = roles["reader"]["token"]
    refs = [(c["kind"], c["ref"]) for c in report["components"]]
    with imported_db.connect("editor", autocommit=True) as editor_conn, \
         imported_db.connect("reviewer", autocommit=True) as reviewer_conn, \
         imported_db.connect("reader", autocommit=True) as reader_conn:
        # Incomplete release: missing required policy components and closure.
        draft = ops.create_release(editor_conn, editor_token, org_id, "academic", "incomplete-draft",
                                   source_bundle_digest=report["bundle_digest"], idempotency_key="incomplete-create")
        org_entry = next((k, r) for k, r in refs if k == "organization")
        editor_conn.execute("SELECT pub.add_release_entry(%s,%s::uuid,%s,%s::uuid)",
                            (editor_token, draft, org_entry[0], org_entry[1]))
        dec = ops.create_decision(reviewer_conn, reviewer_token, org_id, "publish",
                                  "Attempt validation of incomplete release", ["incomplete-draft"],
                                  idempotency_key="incomplete-decision")
        result = ops.validate_release(reviewer_conn, reviewer_token, draft, dec,
                                      idempotency_key="incomplete-validate")
        assert result["status"] == "failed"
        errors = result["errors"]
        assert any("manifest_incomplete:" in e for e in errors), errors
        with imported_db.admin() as admin:
            rows = admin.execute(
                "SELECT validation_status, errors FROM pub.release_validation WHERE release_id=%s::uuid ORDER BY validated_at",
                (draft,),
            ).fetchall()
            assert rows[-1][0] == "failed" and rows[-1][1]
            assert admin.execute("SELECT status FROM pub.release WHERE id=%s::uuid", (draft,)).fetchone()[0] == "draft"
        with pytest.raises(psycopg.Error) as exc:
            ops.activate_release(editor_conn, editor_token, draft, "should fail", "activate-incomplete")
        assert "invalid_release_state" in exc.value.diag.message_primary
        with pytest.raises(psycopg.Error) as exc:
            ops.read_release(reader_conn, reader_token, draft)
        assert "release_not_published" in exc.value.diag.message_primary
        # Complete release validation, then attempt post-validation tampering.
        rel = ops.publish_release(
            editor_conn, editor_token, reviewer_conn, reviewer_token, org_id,
            "academic", "tamper-controlled", refs,
            source_bundle_digest=report["bundle_digest"], activate=False,
            reason="validation-only release for tamper checks",
        )
        assert rel["validation"]["status"] == "passed", rel["validation"]
        release_id = rel["release_id"]
        with pytest.raises(psycopg.Error) as exc:
            editor_conn.execute("SELECT pub.add_release_entry(%s,%s::uuid,'organization',%s::uuid)",
                                (editor_token, release_id, org_entry[1]))
        assert "release_immutable" in exc.value.diag.message_primary
        with imported_db.admin() as admin:
            with pytest.raises(psycopg.Error) as exc:
                admin.execute("UPDATE pub.release_manifest_entry SET content_digest=%s WHERE release_id=%s::uuid",
                              ("0" * 64, release_id))
            assert "manifest_immutable" in exc.value.diag.message_primary
            admin.rollback()
            with pytest.raises(psycopg.Error) as exc:
                admin.execute("DELETE FROM pub.release_manifest_entry WHERE release_id=%s::uuid", (release_id,))
            assert "manifest_immutable" in exc.value.diag.message_primary
            admin.rollback()
            with pytest.raises(psycopg.Error) as exc:
                admin.execute("UPDATE pub.release SET status='draft' WHERE id=%s::uuid", (release_id,))
            assert "invalid_release_transition" in exc.value.diag.message_primary or "release_immutable" in exc.value.diag.message_primary
            admin.rollback()
            with pytest.raises(psycopg.Error) as exc:
                admin.execute("DELETE FROM pub.release WHERE id=%s::uuid", (release_id,))
            assert "release_immutable_delete" in exc.value.diag.message_primary
            admin.rollback()
            # Canonical program version is immutable too.
            prog_ref = next(r for k, r in refs if k == "program")
            with pytest.raises(psycopg.Error) as exc:
                admin.execute("UPDATE prg.program_version SET name='tampered' WHERE version_id=%s::uuid", (prog_ref,))
            assert "immutable_record" in exc.value.diag.message_primary
            admin.rollback()
        # Validation survived and activation still works.
        activated = ops.activate_release(editor_conn, editor_token, release_id, "activate validated release", "tamper-activate")
        assert activated["release_id"] == release_id
