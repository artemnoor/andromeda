-- A caller can use the general evidence APIs for bespoke decisions. These two
-- commands cover the common case of one observation per full revision. They
-- deliberately require separate importer and editor permissions. Each phase
-- is atomic and independently replayable after losing a client connection.
CREATE FUNCTION ext.record_fields(p_token text,p_organization_id uuid,p_version_id uuid,
                                  p_observation_id uuid,p_fields jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp
 SET TimeZone='UTC' SET DateStyle='ISO, YMD' AS $$
DECLARE
    r ext.revision;
    cfg ext.contract;
    typed jsonb;
    field record;
    result jsonb:='{}';
    value jsonb;
    claim_id uuid;
BEGIN
    PERFORM gov._resolve_session(p_token);
    SELECT * INTO r FROM ext.revision WHERE version_id=p_version_id
        AND organization_id=p_organization_id AND observation_id=p_observation_id;
    IF NOT FOUND THEN RAISE EXCEPTION 'permission_denied' USING ERRCODE='42501'; END IF;
    PERFORM gov.authorize_joint(p_token,'ingest',ext.owner_orgs(r.kind,r.entity_id),'ingestion',
        'claim',r.kind,'not_applicable','raw');
    SELECT * INTO STRICT cfg FROM ext.contract WHERE kind=r.kind AND schema_version=r.schema_version;
    PERFORM ext._checked_edges(cfg.fields,p_fields);
    typed:=ext._typed(cfg,p_fields);
    IF typed IS DISTINCT FROM (SELECT p.fields FROM ext.payload p WHERE p.version_id=p_version_id) THEN
        RAISE EXCEPTION 'evidence_input_mismatch' USING ERRCODE='23514';
    END IF;
    FOR field IN SELECT * FROM prv.predicate p
                  WHERE r.kind=ANY(p.applicable_kinds) AND typed?p.field_key ORDER BY code LOOP
        value:=typed->field.field_key;
        claim_id:=prv.ensure_primary_claim(p_token,p_organization_id,r.kind,r.entity_id,field.code,
             CASE WHEN field.value_type='text' THEN value#>>'{}' END,
             CASE WHEN field.value_type='number' THEN (value#>>'{}')::numeric END,
             CASE WHEN field.value_type='boolean' THEN (value#>>'{}')::boolean END,
             CASE WHEN field.value_type='date' THEN (value#>>'{}')::date END,
             CASE WHEN field.value_type='json' THEN value END,
             p_observation_id,'v'||r.schema_version::text,'ext.value:'||r.version_id::text||':'||field.code);
        result:=result||jsonb_build_object(field.code,claim_id);
    END LOOP;
    RETURN result;
END $$;

CREATE FUNCTION ext.accept_fields(p_token text,p_organization_id uuid,p_version_id uuid,
                                  p_decision_id uuid,p_claims jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp
 SET TimeZone='UTC' SET DateStyle='ISO, YMD' AS $$
DECLARE
    r ext.revision;
    field record;
    typed jsonb;
    remaining jsonb:=p_claims;
    result jsonb:='{}';
    receipt jsonb;
    previous uuid;
    claim_id uuid;
BEGIN
    PERFORM gov._resolve_session(p_token);
    SELECT * INTO r FROM ext.revision WHERE version_id=p_version_id
        AND organization_id=p_organization_id AND decision_id=p_decision_id;
    IF NOT FOUND THEN RAISE EXCEPTION 'permission_denied' USING ERRCODE='42501'; END IF;
    PERFORM gov.authorize_joint(p_token,'edit',ext.owner_orgs(r.kind,r.entity_id),ext._module(r.kind),
        r.kind,r.entity_id::text,'not_applicable','canonical');
    SELECT p.fields INTO STRICT typed FROM ext.payload p WHERE p.version_id=p_version_id;
    IF jsonb_typeof(p_claims) IS DISTINCT FROM 'object' THEN
        RAISE EXCEPTION 'invalid_claim_map' USING ERRCODE='23514';
    END IF;
    FOR field IN SELECT * FROM prv.predicate p
                  WHERE r.kind=ANY(p.applicable_kinds) AND typed?p.field_key ORDER BY code LOOP
        claim_id:=(p_claims->>field.code)::uuid;
        IF NOT EXISTS (SELECT FROM prv.claim c WHERE c.id=claim_id AND c.predicate=field.code
                       AND c.subject_kind=r.kind AND c.subject_id=r.entity_id
                       AND c.observation_id=r.observation_id AND c.organization_id=r.organization_id) THEN
            RAISE EXCEPTION 'missing_claim: %',field.code USING ERRCODE='23514';
        END IF;
        -- A retry must use the previous pointer of the original receipt.
        -- An older receipt arriving after a correction cannot alter its key.
        SELECT f.supersedes_id INTO previous FROM ing.idempotency_record i
          JOIN prv.accepted_fact f ON f.id=(i.result_json->>'id')::uuid
         WHERE i.scope='prv.accept_fact:'||p_organization_id::text
           AND i.idempotency_key='ext.value:'||r.version_id::text||':'||field.code
           AND i.state='completed';
        IF NOT FOUND AND r.supersedes_version_id IS NOT NULL THEN
            SELECT a.id INTO previous FROM prv.accepted_fact a WHERE a.canonical_target_kind=r.kind
               AND a.canonical_version_id=r.supersedes_version_id AND a.predicate=field.code AND a.status='accepted'
               ORDER BY a.recorded_at DESC,a.id LIMIT 1;
        END IF;
        receipt:=prv.accept_fact(p_token,p_organization_id,r.kind,r.entity_id,r.version_id,field.code,
            ARRAY[claim_id],'organization',p_organization_id,p_decision_id,r.kind||':v'||r.schema_version::text,
            r.valid_from,r.valid_to,r.valid_from_open,r.valid_to_open,previous,
            'ext.value:'||r.version_id::text||':'||field.code);
        result:=result||jsonb_build_object(field.code,receipt->'id');
        remaining:=remaining-field.code;
    END LOOP;
    IF remaining<>'{}' THEN RAISE EXCEPTION 'extra_claim' USING ERRCODE='23514'; END IF;
    RETURN result;
END $$;
REVOKE ALL ON FUNCTION ext.record_fields,ext.accept_fields FROM PUBLIC;
GRANT EXECUTE ON FUNCTION ext.record_fields TO andromeda_db2_importer;
GRANT EXECUTE ON FUNCTION ext.accept_fields TO andromeda_db2_editor;

CREATE OR REPLACE FUNCTION prv.accepted_fact_at(
    p_predicate text, p_canonical_target_kind text, p_canonical_target_id uuid,
    p_valid_on date, p_known_at timestamptz
) RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_row record;
    v_count int := 0;
    v_distinct int := 0;
    v_any_unknown boolean := false;
    v_candidates jsonb := '[]'::jsonb;
    v_value jsonb;
    v_expected char(64);
BEGIN
    IF p_valid_on IS NULL OR p_known_at IS NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'both_temporal_axes_required', ERRCODE = '22023';
    END IF;
    FOR v_row IN
        SELECT af.* FROM prv.accepted_fact af
         WHERE af.predicate = p_predicate
           AND af.canonical_target_kind = p_canonical_target_kind
           AND af.canonical_target_id = p_canonical_target_id
           AND af.recorded_at <= p_known_at
           -- Removing an optional field on correction must not resurrect
           -- a receipt belonging to the superseded typed payload.
           AND (left(af.canonical_target_kind,4)<>'ext_' OR af.canonical_version_id IN (
               SELECT version_id FROM pub._visible_versions(
                    p_valid_on,p_known_at,true,p_canonical_target_kind,p_canonical_target_id)
           ))
           AND (af.retracted_at IS NULL OR af.retracted_at > p_known_at)
           AND NOT EXISTS (
               SELECT 1 FROM prv.accepted_fact newer
                WHERE newer.supersedes_id = af.id AND newer.recorded_at <= p_known_at
                  AND pub._period_state(newer.valid_from,newer.valid_to,
                       newer.valid_from_open,newer.valid_to_open,p_valid_on)<>'outside'
           )
         ORDER BY af.recorded_at, af.id
    LOOP
        DECLARE
            v_status text;
        BEGIN
            v_status := prv._period_contains(v_row.valid_from, v_row.valid_to,
                v_row.valid_from_open, v_row.valid_to_open, p_valid_on);
            IF v_status = 'unknown' THEN
                v_any_unknown := true;
            ELSIF v_status = 'yes' THEN
                v_count := v_count + 1;
                v_candidates := v_candidates || jsonb_build_array(jsonb_build_object(
                    'receipt_id', v_row.id, 'version_id', v_row.canonical_version_id,
                    'digest', v_row.value_digest, 'recorded_at', v_row.recorded_at));
            END IF;
        END;
    END LOOP;
    IF v_count = 0 THEN
        IF v_any_unknown THEN
            RETURN jsonb_build_object('status','unknown','reason','valid_period_unknown');
        END IF;
        RETURN jsonb_build_object('status','unknown','reason','no_known_valid_assertion');
    END IF;
    SELECT count(DISTINCT (c ->> 'digest')) INTO v_distinct FROM jsonb_array_elements(v_candidates) c;
    IF v_distinct > 1 THEN
        RETURN jsonb_build_object('status','contradictory','reason','conflicting_receipts',
            'candidates', v_candidates);
    END IF;
    v_value := prv.canonical_value(p_canonical_target_kind,
        (v_candidates -> 0 ->> 'version_id')::uuid, p_predicate);
    v_expected := prv.json_digest(v_value);
    IF v_expected <> (v_candidates -> 0 ->> 'digest') THEN
        RETURN jsonb_build_object('status','contradictory','reason','value_digest_mismatch');
    END IF;
    RETURN jsonb_build_object('status','known','reason',NULL,'value', v_value,
        'digest', v_expected, 'receipt_id', v_candidates -> 0 ->> 'receipt_id',
        'canonical_version_id', v_candidates -> 0 ->> 'version_id',
        'recorded_at', v_candidates -> 0 ->> 'recorded_at');
END $$;
