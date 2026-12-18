-- A quarantine row belongs to one source run. Even a multi-org importer
-- cannot attach another organization's observation to that run.
CREATE OR REPLACE FUNCTION ing.quarantine_row(
    p_token text, p_organization_id uuid, p_run_id uuid, p_family text,
    p_source_line integer, p_external_key text, p_reason text,
    p_raw_payload jsonb, p_observation_id uuid DEFAULT NULL
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    item ing.quarantine_item%ROWTYPE;
BEGIN
    PERFORM gov.require_permission(p_token, 'ingest', p_organization_id, 'ingestion',
        'quarantine', p_family || ':' || p_source_line::text, 'not_applicable', 'raw');
    PERFORM 1 FROM ing.ingestion_run WHERE id = p_run_id
        AND organization_id = p_organization_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'run_not_found', ERRCODE = '23503';
    END IF;
    IF p_reason IS NULL OR btrim(p_reason) = '' THEN
        RAISE EXCEPTION USING MESSAGE = 'missing_quarantine_reason', ERRCODE = '23514';
    END IF;
    IF p_observation_id IS NOT NULL AND NOT EXISTS (
        SELECT FROM prv.observation WHERE id = p_observation_id AND organization_id = p_organization_id
    ) THEN
        RAISE EXCEPTION USING MESSAGE = 'scope_mismatch', ERRCODE = '23514';
    END IF;
    SELECT * INTO item FROM ing.quarantine_item
     WHERE run_id = p_run_id AND family = p_family AND source_line = p_source_line AND reason = p_reason;
    IF FOUND THEN
        IF item.observation_id IS DISTINCT FROM p_observation_id
           OR item.external_key IS DISTINCT FROM p_external_key
           OR item.raw_payload IS DISTINCT FROM p_raw_payload THEN
            RAISE EXCEPTION USING MESSAGE = 'quarantine_conflict', ERRCODE = '23514';
        END IF;
        RETURN item.id;
    END IF;
    INSERT INTO ing.quarantine_item(run_id, family, source_line, external_key, reason, raw_payload, observation_id)
    VALUES (p_run_id, p_family, p_source_line, p_external_key, p_reason, p_raw_payload, p_observation_id)
    RETURNING * INTO item;
    RETURN item.id;
END $$;
