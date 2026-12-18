-- One key identifies one attempt, including negative terminal results.
-- A NULL intake_version denotes a pre-0009 run: no reconstructed receipt.
ALTER TABLE ing.ingestion_run ADD COLUMN input_artifacts uuid[],
    ADD COLUMN intake_version bigint;

CREATE FUNCTION ing._guard_run() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF OLD.status NOT IN ('running','received') OR TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'ingestion_run_sealed' USING ERRCODE='55000';
    END IF;
    IF (NEW.id, NEW.organization_id, NEW.run_key, NEW.source_revision, NEW.payload_digest, NEW.started_at)
       IS DISTINCT FROM
       (OLD.id, OLD.organization_id, OLD.run_key, OLD.source_revision, OLD.payload_digest, OLD.started_at)
       OR (OLD.input_artifacts IS NOT NULL AND NEW.input_artifacts IS DISTINCT FROM OLD.input_artifacts)
    THEN
        RAISE EXCEPTION 'ingestion_identity_immutable' USING ERRCODE='55000';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER immutable_terminal_run BEFORE UPDATE OR DELETE ON ing.ingestion_run
    FOR EACH ROW EXECUTE FUNCTION ing._guard_run();

-- 0008 already locks the run and returns identical replays before INSERT.
-- A physical parent update also makes stale RR writers abort with 40001.
CREATE FUNCTION ing._guard_quarantine() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    r ing.ingestion_run;
    artifact uuid;
BEGIN
    SELECT * INTO STRICT r FROM ing.ingestion_run WHERE id=NEW.run_id FOR UPDATE;
    IF r.status <> 'running' THEN
        RAISE EXCEPTION 'ingestion_run_sealed' USING ERRCODE='55000';
    END IF;
    IF NEW.observation_id IS NOT NULL THEN
        SELECT artifact_id INTO artifact FROM prv.observation
         WHERE id=NEW.observation_id AND organization_id=r.organization_id;
        IF artifact IS NULL OR (r.input_artifacts IS NOT NULL AND NOT artifact=ANY(r.input_artifacts)) THEN
            RAISE EXCEPTION 'quarantine_artifact_mismatch' USING ERRCODE='23514';
        END IF;
    ELSIF r.input_artifacts IS NOT NULL THEN
        RAISE EXCEPTION 'bound_run_requires_observation' USING ERRCODE='23514';
    END IF;
    UPDATE ing.ingestion_run SET intake_version=intake_version+1 WHERE id=r.id;
    RETURN NEW;
END $$;
CREATE TRIGGER running_quarantine BEFORE INSERT ON ing.quarantine_item
    FOR EACH ROW EXECUTE FUNCTION ing._guard_quarantine();
CREATE TRIGGER immutable_quarantine BEFORE UPDATE OR DELETE ON ing.quarantine_item
    FOR EACH ROW EXECUTE FUNCTION prv.immutable_row();

-- A typed membership list for adapters with known source artifacts.
CREATE FUNCTION ing.bind_run_artifacts(p_token text, p_organization_id uuid, p_run_id uuid, p_ids uuid[])
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    r ing.ingestion_run;
    ids uuid[];
BEGIN
    PERFORM gov.require_permission(p_token,'ingest',p_organization_id,'ingestion',
        'run',p_run_id::text,'not_applicable','raw');
    SELECT * INTO r FROM ing.ingestion_run
     WHERE id=p_run_id AND organization_id=p_organization_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'run_not_found' USING ERRCODE='23503'; END IF;
    SELECT array_agg(id ORDER BY id) INTO ids FROM prv.source_artifact
     WHERE id=ANY(p_ids) AND organization_id=p_organization_id AND sha256 IS NOT NULL;
    IF ids IS NULL OR cardinality(ids)<>cardinality(p_ids) THEN
        RAISE EXCEPTION 'artifact_set_invalid' USING ERRCODE='23514';
    END IF;
    IF ids=r.input_artifacts THEN RETURN; END IF;
    IF r.status<>'running' OR r.input_artifacts IS NOT NULL OR r.intake_version IS DISTINCT FROM 0 THEN
        RAISE EXCEPTION 'artifact_set_closed' USING ERRCODE='55000';
    END IF;
    UPDATE ing.ingestion_run SET input_artifacts=ids WHERE id=r.id;
END $$;
REVOKE ALL ON FUNCTION ing.bind_run_artifacts(text,uuid,uuid,uuid[]) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION ing.bind_run_artifacts(text,uuid,uuid,uuid[]) TO andromeda_db2_importer;

-- Count quarantine items (a row may have several reasons). Other domain
-- metrics remain adapter assertions. Do not silently add keys to counts.
CREATE FUNCTION ing._queue_proof(r ing.ingestion_run, counts jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    n bigint;
    reasons jsonb;
    families jsonb;
    digest text;
BEGIN
    SELECT count(*), prv.json_digest(COALESCE(jsonb_agg(jsonb_build_array(
          q.id,q.family,q.source_line,q.external_key,q.reason,q.raw_payload,q.observation_id)
          ORDER BY q.id),'[]'::jsonb)) INTO n,digest
      FROM ing.quarantine_item q WHERE q.run_id=r.id;
    SELECT COALESCE(jsonb_object_agg(reason,num),'{}') INTO reasons
      FROM (SELECT reason,count(*) num FROM ing.quarantine_item WHERE run_id=r.id GROUP BY reason) x;
    SELECT COALESCE(jsonb_object_agg(family,num),'{}') INTO families
      FROM (SELECT family,count(*) num FROM ing.quarantine_item WHERE run_id=r.id GROUP BY family) x;
    IF jsonb_typeof(counts) IS DISTINCT FROM 'object'
        OR (counts ? 'source_revision' AND counts->>'source_revision' IS DISTINCT FROM r.source_revision)
        OR (counts ? 'quarantine' AND counts->'quarantine' IS DISTINCT FROM to_jsonb(n))
        OR (counts ? 'quarantined_total' AND counts->'quarantined_total' IS DISTINCT FROM to_jsonb(n))
        OR (counts ? 'quarantine_by_reason' AND counts->'quarantine_by_reason' IS DISTINCT FROM reasons)
        OR (counts ? 'quarantine_by_family' AND counts->'quarantine_by_family' IS DISTINCT FROM families)
        OR (counts ? 'families' AND jsonb_typeof(counts->'families')<>'object')
    THEN
        RAISE EXCEPTION 'ingestion_count_mismatch' USING ERRCODE='23514';
    END IF;
    IF counts ? 'families' AND (EXISTS (
        SELECT FROM jsonb_each(counts->'families') f WHERE
            f.value->'quarantined' IS DISTINCT FROM COALESCE(families->f.key,'0'::jsonb))
        OR EXISTS (SELECT FROM jsonb_object_keys(families) k WHERE NOT (counts->'families' ? k)))
    THEN RAISE EXCEPTION 'ingestion_family_mismatch' USING ERRCODE='23514'; END IF;
    IF EXISTS (SELECT FROM ing.quarantine_item q LEFT JOIN prv.observation o ON o.id=q.observation_id
                WHERE q.run_id=r.id AND q.observation_id IS NOT NULL
                  AND o.organization_id IS DISTINCT FROM r.organization_id)
    THEN RAISE EXCEPTION 'legacy_quarantine_scope_mismatch' USING ERRCODE='23514'; END IF;
    RETURN jsonb_build_object('items',n,'by_reason',reasons,'by_family',families,
        'digest',digest,'input_artifacts',r.input_artifacts,'source_revision',r.source_revision,
        'payload_digest',r.payload_digest,'contract','queue-v1');
END $$;

CREATE FUNCTION ing._checked_result(r ing.ingestion_run) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    IF r.result IS DISTINCT FROM (SELECT result_json FROM ing.idempotency_record
          WHERE scope='ingestion_run:'||r.organization_id::text AND idempotency_key=r.run_key
            AND payload_digest=r.payload_digest AND result_ref=r.id::text AND state IN ('completed','failed'))
       OR r.result IS NULL OR r.result->'counts' IS DISTINCT FROM r.counts
       OR r.result->>'status' IS DISTINCT FROM r.status
       OR r.result->>'run_id' IS DISTINCT FROM r.id::text
       OR r.result->>'run_key' IS DISTINCT FROM r.run_key
       OR r.result->'errors' IS DISTINCT FROM to_jsonb(r.errors)
    THEN RAISE EXCEPTION 'ingestion_result_inconsistent' USING ERRCODE='23514'; END IF;
    IF r.result ? 'receipt' THEN
        RETURN r.result;
    END IF;
    -- Reject known drift, never overwrite or certify an old result.
    PERFORM ing._queue_proof(r,r.counts);
    RETURN r.result;
END $$;

CREATE OR REPLACE FUNCTION ing.begin_ingestion_run(
    p_token text, p_organization_id uuid, p_run_key text,
    p_source_revision text, p_payload_digest text
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    r ing.ingestion_run;
BEGIN
    PERFORM gov.require_permission(p_token,'ingest',p_organization_id,'ingestion',
        'run',p_run_key,'not_applicable','raw');
    IF p_run_key IS NULL OR btrim(p_run_key)='' THEN
        RAISE EXCEPTION 'invalid_run_key' USING ERRCODE='23514';
    END IF;
    IF p_payload_digest IS NULL OR p_payload_digest !~ '^[0-9a-f]{64}$' THEN
        RAISE EXCEPTION 'invalid_digest' USING ERRCODE='22023';
    END IF;
    INSERT INTO ing.ingestion_run(run_key,organization_id,source_revision,payload_digest,status,intake_version)
      VALUES (p_run_key,p_organization_id,p_source_revision,p_payload_digest,'running',0)
      ON CONFLICT (organization_id,run_key) DO NOTHING RETURNING * INTO r;
    IF FOUND THEN
        INSERT INTO ing.idempotency_record(scope,idempotency_key,payload_digest,state,result_ref)
        VALUES ('ingestion_run:'||p_organization_id::text,p_run_key,p_payload_digest,'in_progress',r.id::text);
        RETURN jsonb_build_object('run_id',r.id,'run_key',p_run_key,'replayed',false);
    END IF;
    SELECT * INTO STRICT r FROM ing.ingestion_run
     WHERE organization_id=p_organization_id AND run_key=p_run_key FOR UPDATE;
    IF r.payload_digest<>p_payload_digest OR r.source_revision IS DISTINCT FROM p_source_revision THEN
        RAISE EXCEPTION 'idempotency_conflict' USING ERRCODE='23514';
    END IF;
    IF r.status IN ('running','received') THEN
        RAISE EXCEPTION 'idempotency_in_progress' USING ERRCODE='40001';
    END IF;
    RETURN ing._checked_result(r) || jsonb_build_object('replayed',true);
END $$;

CREATE OR REPLACE FUNCTION ing.finish_ingestion_run(
    p_token text,p_organization_id uuid,p_run_id uuid,p_status text,p_counts jsonb,p_errors text[] DEFAULT '{}'
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    r ing.ingestion_run;
    v_result jsonb;
    v_counts jsonb := COALESCE(p_counts,'{}');
    v_errors text[] := COALESCE(p_errors,'{}');
BEGIN
    PERFORM gov.require_permission(p_token,'edit',p_organization_id,'ingestion',
        'run',p_run_id::text,'not_applicable','canonical');
    IF p_status IS NULL OR p_status NOT IN ('succeeded','partial','failed','conflict') THEN
        RAISE EXCEPTION 'invalid_run_status' USING ERRCODE='23514';
    END IF;
    SELECT * INTO r FROM ing.ingestion_run
     WHERE id=p_run_id AND organization_id=p_organization_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'run_not_found' USING ERRCODE='23503'; END IF;
    IF r.status<>'running' THEN
        IF (r.status,r.counts,r.errors) IS DISTINCT FROM (p_status,v_counts,v_errors) THEN
            RAISE EXCEPTION 'idempotency_conflict' USING ERRCODE='23514';
        END IF;
        RETURN ing._checked_result(r);
    END IF;
    v_result := jsonb_build_object('run_id',r.id,'run_key',r.run_key,'status',p_status,
        'counts',v_counts,'errors',v_errors,'receipt',ing._queue_proof(r,v_counts));
    UPDATE ing.ingestion_run SET status=p_status,counts=v_counts,errors=v_errors,
        finished_at=clock_timestamp(),result=v_result WHERE id=r.id;
    UPDATE ing.idempotency_record SET state='completed',result_json=v_result,completed_at=clock_timestamp()
     WHERE scope='ingestion_run:'||r.organization_id::text AND idempotency_key=r.run_key
       AND result_ref=r.id::text AND payload_digest=r.payload_digest AND state='in_progress';
    IF NOT FOUND THEN RAISE EXCEPTION 'ingestion_reservation_missing' USING ERRCODE='23514'; END IF;
    RETURN v_result;
END $$;
REVOKE ALL ON FUNCTION ing._guard_run(), ing._guard_quarantine(),
    ing._queue_proof(ing.ingestion_run,jsonb), ing._checked_result(ing.ingestion_run) FROM PUBLIC;
