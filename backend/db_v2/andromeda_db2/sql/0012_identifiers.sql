-- Registrations and recodes share a physical row per destination namespace.
-- A stale REPEATABLE READ transaction cannot classify the same scope twice.
-- No operation infers identity or permissions from the namespace digest.
CREATE FUNCTION idn._reserve_code(
    scheme text, issuer text, publisher_kind text, publisher_id uuid,
    org_scope uuid, entity_type text, value text
) RETURNS void LANGUAGE sql SET search_path=pg_catalog,pg_temp AS $$
    INSERT INTO gov.mutation_epoch(scope,epoch)
     VALUES ('identifier:'||prv.json_digest(jsonb_build_array(
                  scheme,issuer,publisher_kind,publisher_id,org_scope,entity_type,value)),1)
    ON CONFLICT (scope) DO UPDATE SET epoch=gov.mutation_epoch.epoch+1
$$;

-- Proposals and recodes can reference a registered subject indirectly.
-- Never teach the academic-only writers a new kind by widening linked_orgs.
CREATE FUNCTION idn._edit_orgs(tok text, module_name text, k text, ref uuid)
RETURNS uuid[] LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    code idn.external_identifier;
    owners uuid[];
    other_module text;
BEGIN
    IF k='external_identifier' THEN
        SELECT * INTO code FROM idn.external_identifier WHERE id=ref;
        IF NOT FOUND OR (code.publisher_kind='unknown' AND code.publisher_id IS NOT NULL) THEN
            RAISE EXCEPTION 'permission_denied' USING ERRCODE='42501';
        END IF;
        owners:=ARRAY[code.organization_id,code.organization_scope_id]
                || idn._edit_orgs(tok,module_name,code.subject_kind,code.subject_id);
        IF code.publisher_kind<>'unknown' THEN
            owners:=owners||prv.linked_orgs(code.publisher_kind,code.publisher_id);
        END IF;
        other_module:=idn._identity_module(code.subject_kind);
    ELSIF left(k,4)='ext_' THEN
        other_module:=idn._identity_module(k);
        owners:=ext.owner_orgs(k,ref);
    ELSE
        owners:=prv.linked_orgs(k,ref);
        other_module:=CASE WHEN k IN ('source','observation','claim','document_edition')
                           THEN module_name ELSE 'academic' END;
    END IF;
    IF coalesce(cardinality(owners),0)=0 OR array_position(owners,NULL) IS NOT NULL THEN
        RAISE EXCEPTION 'permission_denied' USING ERRCODE='42501';
    END IF;
    IF module_name IS DISTINCT FROM other_module THEN
        PERFORM gov.authorize_joint(tok,'edit',owners,other_module,k,ref::text,'not_applicable','canonical');
    END IF;
    RETURN owners;
END $$;

CREATE FUNCTION idn._linked_edit(tok text, module_name text, orgs uuid[], k text, ref text)
RETURNS uuid LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    IF coalesce(cardinality(orgs),0)=0 OR array_position(orgs,NULL) IS NOT NULL THEN
        RAISE EXCEPTION 'permission_denied' USING ERRCODE='42501';
    END IF;
    RETURN gov.authorize_joint(tok,'edit',ARRAY(SELECT DISTINCT x FROM unnest(orgs) x ORDER BY x),
                               module_name,k,ref,'not_applicable','canonical');
END $$;

REVOKE ALL ON FUNCTION idn._reserve_code,idn._edit_orgs,idn._linked_edit FROM PUBLIC;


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
    v_existing idn.external_identifier%ROWTYPE;
    v_found_existing boolean := false;
    v_exact_id uuid;
    v_any_overlap boolean := false;
    v_any_unknown boolean := false;
    v_any_diff_subject boolean := false;
    v_any_same_subject boolean := false;
    v_outcome text;
    v_resolution text;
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
    IF idn.period_unknown(p_valid_from, p_valid_to, p_valid_from_open, p_valid_to_open) THEN
        v_any_unknown := true;
    END IF;
    FOR v_existing IN
        SELECT * FROM idn.external_identifier e
         WHERE e.scheme = p_scheme AND e.issuer = p_issuer
           AND e.publisher_kind = p_publisher_kind
           AND e.publisher_id IS NOT DISTINCT FROM p_publisher_id
           AND e.organization_scope_id = p_organization_scope_id
           AND e.entity_type = p_entity_type AND e.value = p_value
           AND e.retracted_at IS NULL
         ORDER BY e.recorded_at, e.id
    LOOP
        v_found_existing := true;
        IF v_existing.subject_kind = p_subject_kind AND v_existing.subject_id = p_subject_id
           AND v_existing.valid_from IS NOT DISTINCT FROM p_valid_from
           AND v_existing.valid_to IS NOT DISTINCT FROM p_valid_to
           AND v_existing.valid_from_open = p_valid_from_open
           AND v_existing.valid_to_open = p_valid_to_open THEN
            v_exact_id := v_existing.id;
        ELSIF idn.period_unknown(p_valid_from, p_valid_to, p_valid_from_open, p_valid_to_open)
              OR idn.period_unknown(v_existing.valid_from, v_existing.valid_to, v_existing.valid_from_open, v_existing.valid_to_open) THEN
            v_any_unknown := true;
        ELSIF idn.period_disjoint(p_valid_from, p_valid_to, p_valid_from_open, p_valid_to_open,
                                  v_existing.valid_from, v_existing.valid_to, v_existing.valid_from_open, v_existing.valid_to_open) THEN
            IF v_existing.subject_kind = p_subject_kind AND v_existing.subject_id = p_subject_id THEN
                v_any_same_subject := true;
            ELSE
                v_any_diff_subject := true;
            END IF;
        ELSE
            v_any_overlap := true;
        END IF;
    END LOOP;
    IF v_exact_id IS NOT NULL THEN
        -- A natural duplicate is a verified reuse even without a command key.
        PERFORM ing._reuse_returned('idn.external_identifier',jsonb_build_object('id',v_exact_id));
        v_result := jsonb_build_object('id', v_exact_id, 'outcome', 'idempotent_duplicate');
        IF p_idempotency_key IS NOT NULL THEN
            PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
        END IF;
        RETURN v_result;
    END IF;
    IF v_any_overlap THEN
        IF p_resolution_decision_id IS NULL THEN
            RAISE EXCEPTION USING MESSAGE = CASE WHEN v_any_diff_subject AND NOT v_any_same_subject
                THEN 'overlap_different_entity_conflict' ELSE 'overlap_conflict' END,
                ERRCODE = '23514';
        END IF;
        IF NOT EXISTS (SELECT 1 FROM gov.editorial_decision d
                       WHERE d.id = p_resolution_decision_id AND d.status = 'effective'
                         AND d.organization_id = p_organization_id
                         AND d.decision_kind IN ('resolve','other','correct','accept')) THEN
            RAISE EXCEPTION USING MESSAGE = 'invalid_overlap_decision', ERRCODE = '23503';
        END IF;
        v_outcome := 'editorial_overlap_allowed';
        v_resolution := 'editorial_overlap_allowed';
    ELSIF v_any_unknown THEN
        v_outcome := 'review_required_unknown_period';
        v_resolution := 'review_required_unknown_period';
        v_verification := 'unverified';
    ELSIF NOT v_found_existing THEN
        v_outcome := 'new_scope';
        v_resolution := 'new_scope';
    ELSIF v_any_diff_subject THEN
        v_outcome := 'reuse_after_period';
        v_resolution := 'reuse_after_period';
    ELSIF v_any_same_subject THEN
        v_outcome := 'disjoint_new';
        v_resolution := 'disjoint_new';
    ELSE
        v_outcome := 'new_scope';
        v_resolution := 'new_scope';
    END IF;
    INSERT INTO idn.external_identifier(
        organization_id, scheme, issuer, publisher_kind, publisher_id, organization_scope_id,
        entity_type, value, subject_kind, subject_id, valid_from, valid_to,
        valid_from_open, valid_to_open, verification_status, resolution_kind,
        resolution_decision_id, observation_id, recorded_at)
    VALUES (p_organization_id, p_scheme, p_issuer, p_publisher_kind, p_publisher_id,
        p_organization_scope_id, p_entity_type, p_value, p_subject_kind, p_subject_id,
        p_valid_from, p_valid_to, COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        v_verification, v_resolution,
        CASE WHEN v_resolution = 'editorial_overlap_allowed' THEN p_resolution_decision_id ELSE NULL END,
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
    v_existing idn.external_identifier%ROWTYPE;
    v_change uuid;
    v_new_id uuid;
    v_actor uuid;
    v_result jsonb;
    v_before jsonb;
    v_after jsonb;
    v_resolution text := 'new_scope';
    v_verification text;
    v_any_disjoint boolean := false;
    v_any_unknown boolean := false;
    v_any_overlap boolean := false;
    v_any_same boolean := false;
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
    IF idn.period_unknown(v_old.valid_from, v_old.valid_to, v_old.valid_from_open, v_old.valid_to_open) THEN
        v_any_unknown := true;
    END IF;
    FOR v_existing IN
        SELECT * FROM idn.external_identifier e
         WHERE e.scheme = v_old.scheme AND e.issuer = v_old.issuer
           AND e.publisher_kind = v_old.publisher_kind
           AND e.publisher_id IS NOT DISTINCT FROM v_old.publisher_id
           AND e.organization_scope_id = v_old.organization_scope_id
           AND e.entity_type = v_old.entity_type AND e.value = p_new_value
           AND e.retracted_at IS NULL AND e.id <> v_old.id
    LOOP
        IF v_existing.subject_kind = v_old.subject_kind AND v_existing.subject_id = v_old.subject_id
           AND v_existing.valid_from IS NOT DISTINCT FROM v_old.valid_from
           AND v_existing.valid_to IS NOT DISTINCT FROM v_old.valid_to
           AND v_existing.valid_from_open = v_old.valid_from_open
           AND v_existing.valid_to_open = v_old.valid_to_open THEN
            RAISE EXCEPTION USING MESSAGE = 'external_identifier_conflict', ERRCODE = '23514';
        ELSIF idn.period_unknown(v_existing.valid_from, v_existing.valid_to,
                                 v_existing.valid_from_open, v_existing.valid_to_open) THEN
            v_any_unknown := true;
        ELSIF idn.period_disjoint(v_old.valid_from, v_old.valid_to, v_old.valid_from_open, v_old.valid_to_open,
                                  v_existing.valid_from, v_existing.valid_to, v_existing.valid_from_open, v_existing.valid_to_open) THEN
            v_any_disjoint := true;
            IF v_existing.subject_kind = v_old.subject_kind AND v_existing.subject_id = v_old.subject_id THEN
                v_any_same := true;
            END IF;
        ELSE
            v_any_overlap := true;
        END IF;
    END LOOP;
    IF v_any_overlap THEN
        RAISE EXCEPTION USING MESSAGE = 'overlap_conflict', ERRCODE = '23514';
    END IF;
    v_verification := v_old.verification_status;
    IF v_any_unknown THEN
        v_resolution := 'review_required_unknown_period';
        v_verification := 'unverified';
    ELSIF v_any_disjoint AND NOT v_any_same THEN
        v_resolution := 'reuse_after_period';
    ELSIF v_any_disjoint AND v_any_same THEN
        v_resolution := 'disjoint_new';
    ELSE
        v_resolution := 'new_scope';
    END IF;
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

CREATE OR REPLACE FUNCTION idn.propose_match(
    p_token text, p_organization_id uuid, p_target_kind text, p_target_id uuid,
    p_candidate_kind text, p_candidate_id uuid, p_method text, p_confidence numeric,
    p_evidence_kind text, p_evidence_id uuid,
    p_idempotency_key text DEFAULT NULL
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_module text := idn._identity_module(p_target_kind);
    v_scope text := 'idn.propose_match:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_id uuid;
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, v_module,
        'identity_match', p_target_kind || ':' || p_target_id::text, 'not_applicable', 'canonical');
    PERFORM idn._linked_edit(p_token,v_module,
        idn._edit_orgs(p_token,v_module,p_target_kind, p_target_id)
        || idn._edit_orgs(p_token,v_module,p_candidate_kind, p_candidate_id)
        || idn._edit_orgs(p_token,v_module,p_evidence_kind, p_evidence_id),
        'identity_match', p_target_kind || ':' || p_target_id::text);
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id,
            'tk', p_target_kind, 'tid', p_target_id, 'ck', p_candidate_kind, 'cid', p_candidate_id,
            'method', p_method, 'conf', p_confidence, 'ek', p_evidence_kind, 'eid', p_evidence_id));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN (v_stored ->> 'id')::uuid; END IF;
    END IF;
    INSERT INTO idn.identity_match(organization_id, target_kind, target_id, candidate_kind,
        candidate_id, match_status, confidence, method)
    VALUES (p_organization_id, p_target_kind, p_target_id, p_candidate_kind, p_candidate_id,
        'proposed', p_confidence, p_method)
    RETURNING id INTO v_id;
    INSERT INTO idn.identity_match_evidence(match_id, evidence_kind, evidence_id)
    VALUES (v_id, p_evidence_kind, p_evidence_id);
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, jsonb_build_object('id', v_id));
    END IF;
    RETURN v_id;
END $$;

-- Both resolutions lock the same proposal and re-evaluate all participants.
CREATE FUNCTION idn._resolve_match(
    p_token text,p_organization_id uuid,p_match_id uuid,p_decision_id uuid,accepted boolean
) RETURNS uuid LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    v_match idn.identity_match;
    v_module text:=idn._identity_module((
        SELECT target_kind FROM idn.identity_match
         WHERE id=p_match_id AND organization_id=p_organization_id));
BEGIN
    PERFORM gov.require_permission(p_token,'edit',p_organization_id,v_module,
        'identity_match',p_match_id::text,'not_applicable','canonical');
    SELECT * INTO v_match FROM idn.identity_match WHERE id=p_match_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'match_not_found' USING ERRCODE='23503'; END IF;
    IF v_match.organization_id IS DISTINCT FROM p_organization_id THEN
        RAISE EXCEPTION 'scope_mismatch' USING ERRCODE='23514';
    END IF;
    IF v_match.match_status<>'proposed' THEN
        RAISE EXCEPTION 'invalid_match_transition' USING ERRCODE='23514';
    END IF;
    PERFORM idn._linked_edit(p_token,v_module,
        idn._edit_orgs(p_token,v_module,v_match.target_kind,v_match.target_id)
        || idn._edit_orgs(p_token,v_module,v_match.candidate_kind,v_match.candidate_id)
        || ARRAY(SELECT unnest(idn._edit_orgs(p_token,v_module,e.evidence_kind,e.evidence_id))
                   FROM idn.identity_match_evidence e WHERE e.match_id=p_match_id),
        'identity_match',p_match_id::text);
    IF NOT EXISTS (SELECT FROM gov.editorial_decision d
                   WHERE d.id=p_decision_id AND d.organization_id=p_organization_id
                     AND d.status='effective' AND CASE WHEN accepted
                         THEN d.decision_kind IN ('accept','resolve','other','correct')
                         ELSE d.decision_kind IN ('reject','other') END) THEN
        RAISE EXCEPTION 'invalid_decision' USING ERRCODE='23503';
    END IF;
    IF NOT EXISTS (SELECT FROM idn.identity_match_evidence WHERE match_id=p_match_id) THEN
        RAISE EXCEPTION 'missing_evidence' USING ERRCODE='23514';
    END IF;
    UPDATE idn.identity_match SET match_status=CASE WHEN accepted THEN 'confirmed' ELSE 'rejected' END,
           decision_id=p_decision_id WHERE id=p_match_id;
    RETURN p_match_id;
END $$;
REVOKE ALL ON FUNCTION idn._resolve_match FROM PUBLIC;

CREATE OR REPLACE FUNCTION idn.confirm_match(
    p_token text,p_organization_id uuid,p_match_id uuid,p_decision_id uuid
) RETURNS uuid LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
    SELECT idn._resolve_match($1,$2,$3,$4,true)
$$;

CREATE OR REPLACE FUNCTION idn.reject_match(
    p_token text,p_organization_id uuid,p_match_id uuid,p_decision_id uuid
) RETURNS uuid LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
    SELECT idn._resolve_match($1,$2,$3,$4,false)
$$;
