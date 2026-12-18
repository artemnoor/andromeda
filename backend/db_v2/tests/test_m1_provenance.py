"""M1 provenance chain, typing, observation preservation and idempotency tests."""
from __future__ import annotations

import hashlib
import uuid

import psycopg
from test_m1_foundation import setup_security_actor


def expect_error(conn, statement, params, contains=None):
    try:
        conn.execute(statement, params)
    except psycopg.Error as exc:
        if contains is not None:
            assert contains in exc.diag.message_primary, exc.diag.message_primary
        return exc
    raise AssertionError(f"expected error {contains or ''} but statement succeeded")


def test_provenance_chain_idempotency_and_rollback(db):
    imp = setup_security_actor(db, permissions=("ingest",), login_role="importer")
    org = imp["org_id"]
    ed = setup_security_actor(db, permissions=("edit",), login_role="editor", org=org)
    imp["token"] = db.issue_token_for("importer", imp["actor_id"], ["importer"], org)
    ed["token"] = db.issue_token_for("editor", ed["actor_id"], ["editor"], org)

    payload = b'{"row": 1}\n'
    digest_expected = hashlib.sha256(payload).hexdigest()
    with db.connect("importer", autocommit=True) as conn:
        source_sql = (
            "SELECT prv.register_source(%s,%s::uuid,'bmstu-bundle-test','BMSTU test bundle',"
            "'document_repository','official_primary','unknown',NULL)"
        )
        source_id = conn.execute(source_sql, (imp["token"], org)).fetchone()[0]
        assert conn.execute(source_sql, (imp["token"], org)).fetchone()[0] == source_id
        expect_error(
            conn,
            "SELECT prv.register_source(%s,%s::uuid,'bmstu-bundle-test','Changed name',"
            "'document_repository','official_primary','unknown',NULL)",
            (imp["token"], org),
            "source_conflict",
        )
        artifact_sql = """SELECT prv.ingest_artifact(%s,%s::uuid,%s::uuid,
            'https://example.test/bundle.jsonl','https://example.test/bundle.jsonl',
            '2026-12-12T09:02:52+00:00'::timestamptz,'application/x-ndjson',%s,'stored','jsonl')"""
        artifact_id = conn.execute(artifact_sql, (imp["token"], org, source_id, payload)).fetchone()[0]
        with db.admin() as admin:
            digest_actual = admin.execute(
                "SELECT sha256, byte_size FROM prv.source_artifact WHERE id=%s", (artifact_id,)
            ).fetchone()
        assert digest_actual == (digest_expected, len(payload))
        assert conn.execute(artifact_sql, (imp["token"], org, source_id, payload)).fetchone()[0] == artifact_id
        edition_sql = """SELECT prv.register_document_edition(%s,%s::uuid,%s::uuid,
            'source',NULL,'bmstu-2026 bundle','dataset','bundle-test',NULL,NULL,'r1','2026-12-12')"""
        edition_id = conn.execute(edition_sql, (imp["token"], org, artifact_id)).fetchone()[0]
        assert conn.execute(edition_sql, (imp["token"], org, artifact_id)).fetchone()[0] == edition_id
        artifact2 = conn.execute(artifact_sql, (imp["token"], org, source_id, b'{"row": 2}\n')).fetchone()[0]
        expect_error(
            conn,
            """SELECT prv.register_document_edition(%s,%s::uuid,%s::uuid,
                'source',NULL,'bmstu-2026 bundle','dataset','bundle-test',NULL,NULL,'r1','2026-12-12')""",
            (imp["token"], org, artifact2),
            "edition_conflict",
        )
        obs_sql = """SELECT prv.record_observation(%s,%s::uuid,%s::uuid,%s::uuid,
            'line',%s,%s,'bmstu-2026','import',
            '2026-12-12T09:02:52+00:00'::timestamptz,%s,%s,'test-adapter')"""
        obs_id = conn.execute(
            obs_sql, (imp["token"], org, artifact_id, edition_id, "1", '{"row": 1}', "ok", "known")
        ).fetchone()[0]
        assert conn.execute(
            obs_sql, (imp["token"], org, artifact_id, edition_id, "1", '{"row": 1}', "ok", "known")
        ).fetchone()[0] == obs_id
        failed_obs = conn.execute(
            obs_sql, (imp["token"], org, artifact_id, edition_id, "2", '{"row": "broken"}', "failed", "extraction_failed")
        ).fetchone()[0]
        with db.admin() as admin:
            assert admin.execute(
                "SELECT extraction_status, epistemic_status FROM prv.observation WHERE id=%s", (failed_obs,)
            ).fetchone() == ("failed", "extraction_failed")
        obs_diff = conn.execute(
            obs_sql, (imp["token"], org, artifact_id, edition_id, "1", '{"row": 99}', "ok", "known")
        ).fetchone()[0]
        assert obs_diff != obs_id
        expect_error(
            conn,
            """SELECT prv.record_observation(%s,%s::uuid,%s::uuid,%s::uuid,
                'line','3','x','bmstu-2026','import',
                clock_timestamp() + interval '1 day','ok','known','test-adapter')""",
            (imp["token"], org, artifact_id, edition_id),
            "temporal_order_violation",
        )

    with db.admin(autocommit=True) as admin:
        admin.execute(
            "INSERT INTO core.organization(id) VALUES (%s::uuid)", (org,)
        )
        admin.execute(
            "INSERT INTO idn.identity(entity_kind, entity_id) VALUES ('organization', %s::uuid)", (org,)
        )
    with db.connect("importer", autocommit=True) as conn:
        claim_sql = """SELECT prv.record_claim(%s,%s::uuid,'organization'::text,%s::uuid,
            'organization.official_name'::text,%s::text,%s::numeric,NULL::boolean,NULL::date,
            NULL::jsonb,%s::text,%s::uuid,%s::text)"""
        expect_error(
            conn, claim_sql,
            (imp["token"], org, org, None, 42, "known", obs_id, "v1"),
            "value_type_mismatch",
        )
        expect_error(
            conn, claim_sql,
            (imp["token"], org, org, "BMSTU", None, "unverified", obs_id, "v1"),
            "uncertain_value_forbidden",
        )
        # explicit unknown claim with no value is stored
        unknown_claim = conn.execute(
            claim_sql, (imp["token"], org, org, None, None, "unknown", obs_id, "v1")
        ).fetchone()[0]
        with db.admin() as admin:
            assert admin.execute(
                "SELECT epistemic_status, value_text FROM prv.claim WHERE id=%s", (unknown_claim,)
            ).fetchone() == ("unknown", None)
        claim_id = conn.execute(
            claim_sql, (imp["token"], org, org, "BMSTU", None, "known", obs_id, "v1")
        ).fetchone()[0]
        link = conn.execute(
            "SELECT prv.link_evidence(%s,%s::uuid,%s::uuid,%s::uuid,NULL::uuid,'supports'::text,'primary'::text,NULL::text,'available'::text)",
            (imp["token"], org, claim_id, obs_id),
        ).fetchone()[0]
        assert link
    with db.admin(autocommit=True) as admin:
        expect_error(
            admin,
            "SELECT prv.require_provenance(%s::uuid,%s::uuid,%s::uuid,clock_timestamp())",
            (failed_obs, str(uuid.uuid4()), org),
        )

    # Idempotent ingestion run: rollback removes reservation; replay returns stored result; conflict fails.
    run_key = "bmstu-academic-slice-v1"
    payload_digest = hashlib.sha256(b"run-payload-v1").hexdigest()
    with db.connect("importer") as conn:
        result = conn.execute(
            "SELECT ing.begin_ingestion_run(%s,%s::uuid,%s,'70d780f',%s)",
            (imp["token"], org, run_key, payload_digest),
        ).fetchone()[0]
        assert result["replayed"] is False
        conn.rollback()
    with db.admin() as admin:
        assert admin.execute("SELECT count(*) FROM ing.ingestion_run WHERE run_key=%s", (run_key,)).fetchone()[0] == 0
        assert admin.execute(
            "SELECT count(*) FROM ing.idempotency_record WHERE scope=%s AND idempotency_key=%s",
            ("ingestion_run:" + org, run_key),
        ).fetchone()[0] == 0
    with db.connect("importer", autocommit=True) as conn:
        result = conn.execute(
            "SELECT ing.begin_ingestion_run(%s,%s::uuid,%s,'70d780f',%s)",
            (imp["token"], org, run_key, payload_digest),
        ).fetchone()[0]
        run_id = result["run_id"]
        assert result["replayed"] is False
        expect_error(
            conn,
            "SELECT ing.begin_ingestion_run(%s,%s::uuid,%s,'70d780f',%s)",
            (imp["token"], org, run_key, hashlib.sha256(b"other").hexdigest()),
            "idempotency_conflict",
        )
        conn.execute("SELECT ing.bind_run_artifacts(%s,%s,%s,ARRAY[%s]::uuid[])",
                     (imp["token"], org, run_id, artifact_id))
        q1 = conn.execute(
            """SELECT ing.quarantine_row(%s,%s::uuid,%s::uuid,'program_offerings',7,'offer:x',
                'missing_program_reference','{"external_key":"offer:x"}'::jsonb,%s)""",
            (imp["token"], org, run_id, failed_obs),
        ).fetchone()[0]
        q2 = conn.execute(
            """SELECT ing.quarantine_row(%s,%s::uuid,%s::uuid,'program_offerings',7,'offer:x',
                'missing_program_reference','{"external_key":"offer:x"}'::jsonb,%s)""",
            (imp["token"], org, run_id, failed_obs),
        ).fetchone()[0]
        assert q1 == q2
    with db.connect("editor", autocommit=True) as conn:
        finished = conn.execute(
            "SELECT ing.finish_ingestion_run(%s,%s::uuid,%s::uuid,'succeeded',%s::jsonb,'{}')",
            (ed["token"], org, run_id, '{"rows": 1}'),
        ).fetchone()[0]
        assert finished["status"] == "succeeded"
    with db.connect("importer", autocommit=True) as conn:
        replay = conn.execute(
            "SELECT ing.begin_ingestion_run(%s,%s::uuid,%s,'70d780f',%s)",
            (imp["token"], org, run_key, payload_digest),
        ).fetchone()[0]
        assert replay["replayed"] is True
        assert replay["run_id"] == run_id
        assert replay["counts"] == {"rows": 1}
