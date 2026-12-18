-- A reservation may be empty. It is not evidence that any source was read.
-- The original guard still enforces observation ownership, file membership,
-- immutability and serialization. Reject even the first unbound insert.
CREATE FUNCTION ing._require_input() RETURNS trigger
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    r ing.ingestion_run;
BEGIN
    SELECT * INTO STRICT r FROM ing.ingestion_run WHERE id=NEW.run_id FOR UPDATE;
    IF r.status='running' AND r.input_artifacts IS NULL THEN
        RAISE EXCEPTION 'input_artifacts_required' USING ERRCODE='23514';
    END IF;
    IF r.status='running' AND NOT pg_try_advisory_xact_lock(
        hashtextextended('ing.run:'||r.id::text,0)) THEN
        RAISE EXCEPTION 'ingestion_worker_active' USING ERRCODE='55P03';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER require_input BEFORE INSERT ON ing.quarantine_item
    FOR EACH ROW EXECUTE FUNCTION ing._require_input();

-- An empty reservation can be closed without inventing evidence. A pre-0011
-- unbound queue may only be retired as failed. Its original rows survive.
CREATE FUNCTION ing._check_run_finish() RETURNS trigger
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    IF NOT pg_try_advisory_xact_lock(hashtextextended('ing.run:'||NEW.id::text,0)) THEN
        RAISE EXCEPTION 'ingestion_worker_active' USING ERRCODE='55P03';
    END IF;
    IF NEW.input_artifacts IS NULL AND (
        NEW.counts - ARRAY['rows','source_rows_total','quarantine','quarantined_total','quarantine_by_family',
                             'quarantine_by_reason','source_revision'] <> '{}'::jsonb
        OR COALESCE(NEW.counts->'rows','0') <> '0'::jsonb
        OR COALESCE(NEW.counts->'source_rows_total','0') <> '0'::jsonb
        OR (NEW.status <> 'failed' AND EXISTS (
            SELECT FROM ing.quarantine_item WHERE run_id=NEW.id))
    ) THEN
        RAISE EXCEPTION 'input_artifacts_required' USING ERRCODE='23514';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER check_run_finish BEFORE UPDATE OF status ON ing.ingestion_run
    FOR EACH ROW EXECUTE FUNCTION ing._check_run_finish();

-- The lock namespace is DB-local. Hash collisions only cause contention.
-- Use a dedicated importer session in autocommit. The caller must release
-- the returned session lock in finally (or disconnect). A dead session
-- releases it automatically. Never time out and steal a live worker's lock.
CREATE FUNCTION ing.claim_bound_run(
    p_token text, p_organization_id uuid, p_run_key text,
    p_source_revision text, p_payload_digest text, p_ids uuid[]
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    r ing.ingestion_run;
    answer jsonb;
    lock_key bigint;
BEGIN
    PERFORM gov.require_permission(p_token,'ingest',p_organization_id,'ingestion',
        'run',p_run_key,'not_applicable','raw');
    SELECT * INTO r FROM ing.ingestion_run
     WHERE organization_id=p_organization_id AND run_key=p_run_key FOR UPDATE;
    IF FOUND AND r.status='running' THEN
        IF (r.source_revision,r.payload_digest::text) IS DISTINCT FROM
           (p_source_revision,p_payload_digest) OR r.input_artifacts IS NULL
           OR NOT EXISTS (SELECT FROM ing.idempotency_record
              WHERE scope='ingestion_run:'||p_organization_id::text AND idempotency_key=p_run_key
                AND payload_digest=r.payload_digest AND state='in_progress' AND result_ref=r.id::text)
        THEN RAISE EXCEPTION 'incompatible_recovery' USING ERRCODE='23514'; END IF;
        answer := jsonb_build_object('run_id',r.id,'run_key',p_run_key,
                                     'replayed',false,'resumed',true);
    ELSE
        answer := ing.begin_ingestion_run(p_token,p_organization_id,p_run_key,
                                          p_source_revision,p_payload_digest);
    END IF;
    -- The exact old terminal result remains replayable without retrofitting
    -- a file association. All other paths use 0009's canonical binder.
    IF NOT (answer->>'replayed')::boolean OR EXISTS (
        SELECT FROM ing.ingestion_run WHERE id=(answer->>'run_id')::uuid
          AND input_artifacts IS NOT NULL
    ) THEN
        PERFORM ing.bind_run_artifacts(p_token,p_organization_id,(answer->>'run_id')::uuid,p_ids);
    END IF;
    IF (answer->>'replayed')::boolean THEN RETURN answer; END IF;
    lock_key := hashtextextended('ing.run:'||(answer->>'run_id'),0);
    answer := answer || jsonb_build_object('lock_key',lock_key);
    -- Session advisory locks stack. Reject a second claim on the same connection.
    IF EXISTS (SELECT FROM pg_locks WHERE locktype='advisory' AND pid=pg_backend_pid()
               AND objsubid=1 AND classid=((lock_key>>32)&4294967295)::oid
               AND objid=(lock_key&4294967295)::oid)
       OR NOT pg_try_advisory_lock(lock_key) THEN
        RAISE EXCEPTION 'ingestion_worker_active' USING ERRCODE='55P03';
    END IF;
    RETURN answer;
END $$;
REVOKE ALL ON FUNCTION ing._check_run_finish(), ing._require_input(),
    ing.claim_bound_run(text,uuid,text,text,text,uuid[]) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION ing.claim_bound_run(text,uuid,text,text,text,uuid[])
    TO andromeda_db2_importer;

-- Hand off the running attempt without an interval in which a third worker
-- could enter. Editor starts a transaction and locks this row, importer
-- unlocks its session, then editor calls finish in the same transaction.
CREATE FUNCTION ing.prepare_finish(p_token text, p_organization_id uuid, p_run_id uuid)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    PERFORM gov.require_permission(p_token,'edit',p_organization_id,'ingestion',
        'run',p_run_id::text,'not_applicable','canonical');
    PERFORM FROM ing.ingestion_run WHERE id=p_run_id
        AND organization_id=p_organization_id AND status='running' FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'run_not_running' USING ERRCODE='55000'; END IF;
END $$;
REVOKE ALL ON FUNCTION ing.prepare_finish(text,uuid,uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION ing.prepare_finish(text,uuid,uuid) TO andromeda_db2_editor;

-- A resumable adapter must reuse the claim UUID passed to accept_fact.
-- Preserve separate candidate claims in the general API. This narrower API
-- atomically records one known value and one direct primary source.
CREATE FUNCTION prv.ensure_primary_claim(
    p_token text, p_organization_id uuid, p_subject_kind text, p_subject_id uuid,
    p_predicate text, p_value_text text, p_value_number numeric, p_value_boolean boolean,
    p_value_date date, p_value_json jsonb, p_observation_id uuid, p_version text,
    p_idempotency_key text
) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    scope_key text := 'primary_claim:'||p_organization_id::text;
    stored jsonb;
    cid uuid;
    receipt uuid;
    owners uuid[];
BEGIN
    PERFORM gov.require_permission(p_token,'ingest',p_organization_id,'ingestion',
        'claim',p_predicate,'not_applicable','raw');
    owners := prv.canonical_owner_orgs(p_subject_kind,p_subject_id);
    IF (p_organization_id=ANY(owners)) IS NOT TRUE THEN
        RAISE EXCEPTION 'permission_denied' USING ERRCODE='42501';
    END IF;
    PERFORM gov.authorize_joint(p_token,'ingest',owners,'ingestion',
        'claim',p_predicate,'not_applicable','raw');
    IF p_observation_id IS NULL OR NULLIF(btrim(p_idempotency_key),'') IS NULL THEN
        RAISE EXCEPTION 'missing_primary_input' USING ERRCODE='23514';
    END IF;
    stored := ing.idempotent_lookup(scope_key,p_idempotency_key,
        prv.json_digest(jsonb_build_array(p_subject_kind,p_subject_id,p_predicate,p_value_text,
            p_value_number,p_value_boolean,p_value_date,p_value_json,p_value_json IS NULL,p_observation_id,p_version)));
    IF stored IS NOT NULL THEN
        cid := (stored->>'id')::uuid;
    ELSE
        -- Prefer the exact claim already committed under this acceptance
        -- key, even if a separate identical candidate predates the receipt.
        SELECT (result_json->>'id')::uuid INTO receipt FROM ing.idempotency_record
         WHERE scope='prv.accept_fact:'||p_organization_id::text
           AND idempotency_key=p_idempotency_key AND state='completed';
        SELECT c.id INTO cid FROM prv.claim c
         WHERE c.organization_id=p_organization_id AND c.observation_id=p_observation_id
           AND c.subject_kind=p_subject_kind AND c.subject_id=p_subject_id AND c.predicate=p_predicate
           AND c.version=p_version AND c.epistemic_status='known' AND c.claim_status IN ('candidate','accepted')
           AND (c.value_text,c.value_number,c.value_boolean,c.value_date,c.value_json)
             IS NOT DISTINCT FROM (p_value_text,p_value_number,p_value_boolean,p_value_date,p_value_json)
           AND c.valid_from IS NULL AND c.valid_to IS NULL AND NOT c.valid_from_open AND NOT c.valid_to_open
           AND c.asserted_at IS NULL AND c.supersedes_id IS NULL AND c.retracted_at IS NULL
           AND (receipt IS NULL OR EXISTS (SELECT FROM prv.accepted_fact_claim f
                WHERE f.accepted_fact_id=receipt AND f.claim_id=c.id))
         ORDER BY c.recorded_at,c.id LIMIT 1;
        IF receipt IS NOT NULL AND cid IS NULL THEN
            RAISE EXCEPTION 'incompatible_claim_receipt' USING ERRCODE='23514';
        END IF;
        IF cid IS NULL THEN
            cid := prv.record_claim(p_token,p_organization_id,p_subject_kind,p_subject_id,p_predicate,
                p_value_text,p_value_number,p_value_boolean,p_value_date,p_value_json,'known',
                p_observation_id,p_version);
        END IF;
    END IF;
    PERFORM gov.require_permission(p_token,'ingest',p_organization_id,'ingestion',
        'evidence_link',cid::text,'not_applicable','raw');
    IF stored IS NULL THEN
        IF NOT EXISTS (SELECT FROM prv.evidence_link WHERE claim_id=cid
             AND observation_id=p_observation_id AND organization_id=p_organization_id
             AND fragment_id IS NULL AND evidence_role='supports' AND strength='primary'
             AND quoted_text IS NULL AND availability_status='available') THEN
            PERFORM prv.link_evidence(p_token,p_organization_id,cid,p_observation_id,NULL,
                                      'supports','primary',NULL,'available');
        END IF;
        PERFORM ing.idempotent_finish(scope_key,p_idempotency_key,jsonb_build_object('id',cid));
    END IF;
    RETURN cid;
END $$;
REVOKE ALL ON FUNCTION prv.ensure_primary_claim(text,uuid,text,uuid,text,text,numeric,boolean,date,jsonb,uuid,text,text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION prv.ensure_primary_claim(text,uuid,text,uuid,text,text,numeric,boolean,date,jsonb,uuid,text,text)
    TO andromeda_db2_importer;
