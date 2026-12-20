-- Call only after reserving the full namespace and checking the mutation epoch.
-- The two commands differ in policy (only a separate editorial resolution
-- can authorize an overlap), never in the definition of a temporal match.
CREATE FUNCTION idn._code_match(
    p_scheme text, p_issuer text, p_publisher_kind text, p_publisher_id uuid,
    p_organization_scope_id uuid, p_entity_type text, p_value text, p_subject_id uuid,
    p_valid_from date, p_valid_to date, p_valid_from_open boolean, p_valid_to_open boolean,
    OUT exact_id uuid, OUT classification text
) LANGUAGE plpgsql STABLE SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    e idn.external_identifier%ROWTYPE;
    same_subject boolean;
    same_disjoint boolean := false;
    other_disjoint boolean := false;
    same_overlap boolean := false;
    other_overlap boolean := false;
    input_unknown boolean := idn.period_unknown(
        p_valid_from,p_valid_to,p_valid_from_open,p_valid_to_open);
    needs_review boolean := input_unknown;
BEGIN
    FOR e IN
        SELECT * FROM idn.external_identifier i
        WHERE i.scheme=p_scheme AND i.issuer=p_issuer AND i.publisher_kind=p_publisher_kind
          AND i.publisher_id IS NOT DISTINCT FROM p_publisher_id
          AND i.organization_scope_id=p_organization_scope_id
          AND i.entity_type=p_entity_type AND i.value=p_value AND i.retracted_at IS NULL
        ORDER BY i.recorded_at,i.id
    LOOP
        same_subject := e.subject_kind=p_entity_type AND e.subject_id=p_subject_id;
        IF same_subject AND e.valid_from IS NOT DISTINCT FROM p_valid_from
            AND e.valid_to IS NOT DISTINCT FROM p_valid_to
            AND e.valid_from_open=p_valid_from_open AND e.valid_to_open=p_valid_to_open THEN
            exact_id := e.id;
        ELSIF input_unknown OR idn.period_unknown(
                e.valid_from,e.valid_to,e.valid_from_open,e.valid_to_open) THEN
            needs_review := true;
        ELSIF idn.period_disjoint(p_valid_from,p_valid_to,p_valid_from_open,p_valid_to_open,
                                   e.valid_from,e.valid_to,e.valid_from_open,e.valid_to_open) THEN
            IF same_subject THEN same_disjoint := true; ELSE other_disjoint := true; END IF;
        ELSE
            IF same_subject THEN same_overlap := true; ELSE other_overlap := true; END IF;
        END IF;
    END LOOP;
    classification := CASE
        WHEN exact_id IS NOT NULL THEN 'idempotent_duplicate'
        WHEN same_overlap THEN 'overlap_conflict'
        WHEN other_overlap THEN 'overlap_different_entity_conflict'
        WHEN needs_review THEN 'review_required_unknown_period'
        WHEN other_disjoint THEN 'reuse_after_period'
        WHEN same_disjoint THEN 'disjoint_new'
        ELSE 'new_scope'
    END;
END $$;
REVOKE ALL ON FUNCTION idn._code_match FROM PUBLIC;

CREATE OR REPLACE FUNCTION idn.register_external_identifier(
    p_token text, p_organization_id uuid, p_scheme text, p_issuer text,
    p_publisher_kind text, p_publisher_id uuid, p_organization_scope_id uuid,
    p_entity_type text, p_value text, p_subject_kind text, p_subject_id uuid,
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_verification_status text DEFAULT 'unverified',
    p_observation_id uuid DEFAULT NULL,
    p_resolution_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_module text := idn._identity_module(p_subject_kind);
    v_scope text := 'idn.register_external_identifier:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_exact_id uuid;
    v_outcome text;
    v_verification text := p_verification_status;
    v_new_id uuid;
    v_result jsonb;
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, v_module,
        'external_identifier', p_scheme || ':' || p_value, 'not_applicable', 'canonical');
    IF p_organization_scope_id IS NULL OR NOT EXISTS (SELECT 1 FROM core.organization WHERE id = p_organization_scope_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'organization_scope_not_found', ERRCODE = '23503';
    END IF;
    IF p_scheme IS NULL OR p_issuer IS NULL OR p_value IS NULL OR p_entity_type IS NULL
       OR p_subject_kind IS NULL OR p_entity_type <> p_subject_kind THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_external_identifier_scope', ERRCODE = '23514';
    END IF;
    IF p_publisher_kind = 'unknown' AND p_publisher_id IS NOT NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_external_identifier_scope', ERRCODE = '23514';
    END IF;
    PERFORM idn._linked_edit(p_token,v_module,
        ARRAY[p_organization_id, p_organization_scope_id]
        || prv.linked_orgs('observation',p_observation_id)
        || idn._edit_orgs(p_token,v_module,p_subject_kind, p_subject_id)
        || CASE WHEN p_publisher_kind = 'unknown' THEN ARRAY[]::uuid[]
                ELSE prv.linked_orgs(p_publisher_kind, p_publisher_id) END,
        'external_identifier', p_scheme || ':' || p_value);
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := idn._mutation_digest(v_scope,p_idempotency_key,jsonb_build_object(
            'org', p_organization_id, 'scheme', p_scheme, 'issuer', p_issuer,
            'pub_kind', p_publisher_kind, 'pub_id', p_publisher_id,
            'org_scope', p_organization_scope_id, 'etype', p_entity_type, 'value', p_value,
            'sk', p_subject_kind, 'sid', p_subject_id, 'vf', p_valid_from, 'vt', p_valid_to,
            'vfo', p_valid_from_open, 'vto', p_valid_to_open, 'ver', p_verification_status,
            'obs', p_observation_id, 'decision', p_resolution_decision_id, 'rec', p_recorded_at,
            'dec_org', p_organization_id),p_recorded_at,'rec');
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    IF btrim(p_value)='' OR btrim(p_scheme)='' OR btrim(p_issuer)='' THEN
        RAISE EXCEPTION 'invalid_external_identifier_scope' USING ERRCODE='23514';
    END IF;
    PERFORM pg_advisory_xact_lock_shared(hashtextextended('idn:identity:mutation',0));
    PERFORM idn._check_lineage_snapshot();
    PERFORM idn._reserve_code(p_scheme,p_issuer,p_publisher_kind,p_publisher_id,
                              p_organization_scope_id,p_entity_type,p_value);
    SELECT exact_id,classification INTO v_exact_id,v_outcome FROM idn._code_match(
        p_scheme,p_issuer,p_publisher_kind,p_publisher_id,p_organization_scope_id,
        p_entity_type,p_value,p_subject_id,p_valid_from,p_valid_to,
        coalesce(p_valid_from_open,false),coalesce(p_valid_to_open,false));
    IF v_exact_id IS NOT NULL THEN
        -- A natural duplicate is a verified reuse even without a command key.
        PERFORM ing._reuse_returned('idn.external_identifier',jsonb_build_object('id',v_exact_id));
        v_result := jsonb_build_object('id', v_exact_id, 'outcome', 'idempotent_duplicate');
        IF p_idempotency_key IS NOT NULL THEN
            PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
        END IF;
        RETURN v_result;
    END IF;
    IF v_outcome IN ('overlap_conflict','overlap_different_entity_conflict') THEN
        IF p_resolution_decision_id IS NULL THEN
            RAISE EXCEPTION USING MESSAGE = v_outcome, ERRCODE = '23514';
        END IF;
        IF NOT EXISTS (SELECT 1 FROM gov.editorial_decision d
                       WHERE d.id = p_resolution_decision_id AND d.status = 'effective'
                         AND d.organization_id = p_organization_id
                         AND d.decision_kind IN ('resolve','other','correct','accept')) THEN
            RAISE EXCEPTION USING MESSAGE = 'invalid_overlap_decision', ERRCODE = '23503';
        END IF;
        v_outcome := 'editorial_overlap_allowed';
    ELSIF v_outcome='review_required_unknown_period' THEN
        v_verification := 'unverified';
    END IF;
    INSERT INTO idn.external_identifier(
        organization_id, scheme, issuer, publisher_kind, publisher_id, organization_scope_id,
        entity_type, value, subject_kind, subject_id, valid_from, valid_to,
        valid_from_open, valid_to_open, verification_status, resolution_kind,
        resolution_decision_id, observation_id, recorded_at)
    VALUES (p_organization_id, p_scheme, p_issuer, p_publisher_kind, p_publisher_id,
        p_organization_scope_id, p_entity_type, p_value, p_subject_kind, p_subject_id,
        p_valid_from, p_valid_to, COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        v_verification, v_outcome,
        CASE WHEN v_outcome = 'editorial_overlap_allowed' THEN p_resolution_decision_id ELSE NULL END,
        p_observation_id, COALESCE(p_recorded_at, clock_timestamp()))
    RETURNING id INTO v_new_id;
    v_result := jsonb_build_object('id', v_new_id, 'outcome', v_outcome);
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;

CREATE OR REPLACE FUNCTION idn.recode_external_identifier(
    p_token text, p_organization_id uuid, p_identifier_id uuid, p_new_value text,
    p_decision_id uuid, p_observation_id uuid, p_idempotency_key text DEFAULT NULL,
    p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_module text := idn._identity_module((
        SELECT subject_kind FROM idn.external_identifier
         WHERE id=p_identifier_id AND organization_id=p_organization_id));
    v_scope text := 'idn.recode_external_identifier:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_old idn.external_identifier%ROWTYPE;
    v_exact_id uuid;
    v_change uuid;
    v_new_id uuid;
    v_actor uuid;
    v_result jsonb;
    v_before jsonb;
    v_after jsonb;
    v_resolution text := 'new_scope';
    v_verification text;
BEGIN
    v_actor := gov.require_permission(p_token, 'edit', p_organization_id, v_module,
        'external_identifier', p_identifier_id::text, 'not_applicable', 'canonical');
    IF NOT EXISTS (SELECT 1 FROM gov.editorial_decision d
                   WHERE d.id = p_decision_id AND d.organization_id = p_organization_id
                     AND d.decision_kind = 'recode' AND d.status = 'effective') THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_recode_decision', ERRCODE = '23503';
    END IF;
    PERFORM idn._linked_edit(p_token,v_module,
        idn._edit_orgs(p_token,v_module,'external_identifier', p_identifier_id)
        || prv.linked_orgs('observation',p_observation_id),
        'external_identifier', p_identifier_id::text);
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := idn._mutation_digest(v_scope,p_idempotency_key,jsonb_build_object('org', p_organization_id, 'id', p_identifier_id,
            'value', p_new_value, 'dec', p_decision_id, 'obs', p_observation_id, 'rec', p_recorded_at),p_recorded_at,'rec');
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    PERFORM idn._advance_lineage(clock_timestamp());
    SELECT * INTO v_old FROM idn.external_identifier WHERE id = p_identifier_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'external_identifier_not_found', ERRCODE = '23503';
    END IF;
    IF v_old.organization_id <> p_organization_id THEN
        RAISE EXCEPTION USING MESSAGE = 'scope_mismatch', ERRCODE = '23514';
    END IF;
    IF v_old.retracted_at IS NOT NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'external_identifier_retracted', ERRCODE = '23514';
    END IF;
    IF p_new_value IS NULL OR btrim(p_new_value) = '' THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_external_identifier_scope', ERRCODE = '23514';
    END IF;
    IF p_new_value=v_old.value OR EXISTS (
        SELECT FROM idn.external_identifier WHERE supersedes_id=v_old.id AND retracted_at IS NULL
    ) THEN RAISE EXCEPTION 'external_identifier_superseded_or_unchanged' USING ERRCODE='23514'; END IF;
    PERFORM idn._reserve_code(v_old.scheme,v_old.issuer,v_old.publisher_kind,v_old.publisher_id,
                              v_old.organization_scope_id,v_old.entity_type,p_new_value);
    SELECT exact_id,classification INTO v_exact_id,v_resolution FROM idn._code_match(
        v_old.scheme,v_old.issuer,v_old.publisher_kind,v_old.publisher_id,
        v_old.organization_scope_id,v_old.entity_type,p_new_value,v_old.subject_id,
        v_old.valid_from,v_old.valid_to,v_old.valid_from_open,v_old.valid_to_open);
    IF v_exact_id IS NOT NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'external_identifier_conflict', ERRCODE = '23514';
    ELSIF v_resolution IN ('overlap_conflict','overlap_different_entity_conflict') THEN
        RAISE EXCEPTION USING MESSAGE = v_resolution, ERRCODE = '23514';
    END IF;
    v_verification := CASE WHEN v_resolution='review_required_unknown_period'
                           THEN 'unverified' ELSE v_old.verification_status END;
    v_before := to_jsonb(v_old);
    INSERT INTO idn.external_identifier(
        organization_id, scheme, issuer, publisher_kind, publisher_id, organization_scope_id,
        entity_type, value, subject_kind, subject_id, valid_from, valid_to,
        valid_from_open, valid_to_open, verification_status, resolution_kind,
        resolution_decision_id, supersedes_id, observation_id, recorded_at)
    VALUES (v_old.organization_id, v_old.scheme, v_old.issuer, v_old.publisher_kind,
        v_old.publisher_id, v_old.organization_scope_id, v_old.entity_type, p_new_value,
        v_old.subject_kind, v_old.subject_id, v_old.valid_from, v_old.valid_to,
        v_old.valid_from_open, v_old.valid_to_open, v_verification, v_resolution,
        NULL, v_old.id, p_observation_id, COALESCE(p_recorded_at, clock_timestamp()))
    RETURNING id INTO v_new_id;
    SELECT to_jsonb(e) INTO v_after FROM idn.external_identifier e WHERE e.id = v_new_id;
    INSERT INTO idn.identity_change(organization_id, change_kind, effective_at, decision_id,
        before_snapshot, after_snapshot, before_digest, after_digest, status, actor_id)
    VALUES (p_organization_id, 'recode', clock_timestamp(), p_decision_id,
        v_before, v_after, '0', '0', 'applied', v_actor)
    RETURNING id INTO v_change;
    INSERT INTO idn.identity_change_source(change_id, entity_kind, entity_id)
    VALUES (v_change, v_old.subject_kind, v_old.subject_id);
    INSERT INTO idn.identity_change_target(change_id, entity_kind, entity_id)
    VALUES (v_change, v_old.subject_kind, v_old.subject_id);
    v_result := jsonb_build_object('change_id', v_change, 'identifier_id', v_new_id,
        'subject_kind', v_old.subject_kind, 'subject_id', v_old.subject_id,
        'resolution_kind', v_resolution);
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;
