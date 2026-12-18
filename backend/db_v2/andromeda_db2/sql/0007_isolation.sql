-- 05.1.2 NF-06, NF-07. Run as the verified owner in migrations/env.py.
-- Replace existing entry points in place to preserve their grants and signatures.
-- A linked object contributes its own scope, even when it is neither the command
-- organization nor the owner of the newly created row. Never drop an unknown
-- scope through array concatenation or an empty SELECT.

CREATE FUNCTION prv.linked_orgs(p_kind text, p_id uuid) RETURNS uuid[]
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_orgs uuid[];
    v_ext idn.external_identifier%ROWTYPE;
BEGIN
    CASE p_kind
        WHEN 'source' THEN
            SELECT ARRAY[organization_id] INTO v_orgs FROM prv.source WHERE id = p_id;
        WHEN 'observation' THEN
            SELECT ARRAY[organization_id] INTO v_orgs FROM prv.observation WHERE id = p_id;
        WHEN 'claim' THEN
            SELECT ARRAY[organization_id] INTO v_orgs FROM prv.claim WHERE id = p_id;
        WHEN 'document_edition' THEN
            SELECT ARRAY[organization_id] INTO v_orgs FROM prv.document_edition WHERE id = p_id;
        WHEN 'external_identifier' THEN
            SELECT * INTO v_ext FROM idn.external_identifier WHERE id = p_id;
            IF FOUND THEN
                v_orgs := ARRAY[v_ext.organization_id, v_ext.organization_scope_id]
                    || prv.linked_orgs(v_ext.subject_kind, v_ext.subject_id);
                IF v_ext.publisher_kind = 'unknown' AND v_ext.publisher_id IS NOT NULL THEN
                    RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'ambiguous_publisher', ERRCODE = '42501';
                END IF;
                IF v_ext.publisher_kind <> 'unknown' THEN
                    v_orgs := v_orgs || prv.linked_orgs(v_ext.publisher_kind, v_ext.publisher_id);
                END IF;
            END IF;
        ELSE
            v_orgs := prv.canonical_owner_orgs(p_kind, p_id);
    END CASE;
    IF COALESCE(cardinality(v_orgs), 0) = 0 OR array_position(v_orgs, NULL) IS NOT NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'missing_link_scope', ERRCODE = '42501';
    END IF;
    RETURN v_orgs;
END $$;

CREATE FUNCTION prv.authorize_linked_edit(
    p_token text, p_orgs uuid[], p_kind text, p_key text
) RETURNS uuid
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    IF array_position(p_orgs, NULL) IS NOT NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'missing_link_scope', ERRCODE = '42501';
    END IF;
    RETURN gov.authorize_joint(p_token, 'edit',
        ARRAY(SELECT DISTINCT x FROM unnest(p_orgs) x ORDER BY x),
        'academic', p_kind, p_key, 'not_applicable', 'canonical');
END $$;

REVOKE ALL ON FUNCTION prv.linked_orgs(text, uuid),
    prv.authorize_linked_edit(text, uuid[], text, text) FROM PUBLIC;

-- Include persisted dependencies on reads, history and subsequent writes too.
-- Split the existing closed dispatcher from its additional typed edges.
ALTER FUNCTION prv.canonical_owner_orgs(text, uuid) RENAME TO _canonical_direct_orgs;
REVOKE ALL ON FUNCTION prv._canonical_direct_orgs(text, uuid) FROM PUBLIC;

CREATE FUNCTION prv.canonical_owner_orgs(p_kind text, p_entity_id uuid) RETURNS uuid[]
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_orgs uuid[] := prv._canonical_direct_orgs(p_kind, p_entity_id);
BEGIN
    IF p_kind = 'joint_agreement' AND cardinality(v_orgs) > 0 THEN
        SELECT array_agg(DISTINCT x ORDER BY x) INTO v_orgs FROM (
            SELECT unnest(v_orgs) AS x
            UNION ALL
            SELECT unnest(prv.linked_orgs('document_edition', av.document_edition_id))
              FROM core.joint_agreement_version av
             WHERE av.entity_id = p_entity_id AND av.document_edition_id IS NOT NULL
            UNION ALL
            SELECT unnest(prv.linked_orgs('program', ag.program_id))
              FROM core.joint_agreement ag WHERE ag.id = p_entity_id
        ) links;
    END IF;
    RETURN v_orgs;
END $$;

REVOKE ALL ON FUNCTION prv.canonical_owner_orgs(text, uuid) FROM PUBLIC;

CREATE OR REPLACE FUNCTION prv._implementation_base_orgs(p_implementation_id uuid)
RETURNS uuid[]
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_orgs uuid[];
BEGIN
    SELECT array_agg(DISTINCT x ORDER BY x) INTO v_orgs
      FROM (
        SELECT iv.organization_id AS x
          FROM prg.implementation_version iv WHERE iv.entity_id = p_implementation_id
        UNION
        SELECT po.organization_id
          FROM prg.implementation i
          JOIN prg.program_owner po ON po.program_id = i.program_id
         WHERE i.id = p_implementation_id
        UNION
        SELECT pv.organization_id
          FROM prg.implementation i
          JOIN prg.program_version pv ON pv.entity_id = i.program_id
         WHERE i.id = p_implementation_id
        UNION
        SELECT d.organization_id
          FROM prg.implementation i
          JOIN prg.program p ON p.id = i.program_id
          JOIN prg.direction d ON d.id = p.direction_id
         WHERE i.id = p_implementation_id
        UNION
        SELECT ip.organization_id
          FROM prg.implementation_participant ip WHERE ip.implementation_id = p_implementation_id
        UNION
        SELECT unnest(prv.linked_orgs('joint_agreement', iv.joint_agreement_id))
          FROM prg.implementation_version iv
         WHERE iv.entity_id = p_implementation_id AND iv.joint_agreement_id IS NOT NULL
        UNION
        SELECT unnest(prv.linked_orgs('education_standard', iv.standard_id))
          FROM prg.implementation_version iv
         WHERE iv.entity_id = p_implementation_id AND iv.standard_id IS NOT NULL
      ) s
     WHERE x IS NOT NULL;
    RETURN COALESCE(v_orgs, ARRAY[]::uuid[]);
END $$;

-- Subject, publisher, and explicit namespace are independent. Check the
-- complete set before idempotency lookup, including on an exact duplicate.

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
    v_scope text := 'idn.register_external_identifier:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_lock_key text;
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
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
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
    PERFORM prv.authorize_linked_edit(p_token,
        ARRAY[p_organization_id, p_organization_scope_id]
        || prv.linked_orgs(p_subject_kind, p_subject_id)
        || CASE WHEN p_publisher_kind = 'unknown' THEN ARRAY[]::uuid[]
                ELSE prv.linked_orgs(p_publisher_kind, p_publisher_id) END,
        'external_identifier', p_scheme || ':' || p_value);
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object(
            'org', p_organization_id, 'scheme', p_scheme, 'issuer', p_issuer,
            'pub_kind', p_publisher_kind, 'pub_id', p_publisher_id,
            'org_scope', p_organization_scope_id, 'etype', p_entity_type, 'value', p_value,
            'sk', p_subject_kind, 'sid', p_subject_id, 'vf', p_valid_from, 'vt', p_valid_to,
            'vfo', p_valid_from_open, 'vto', p_valid_to_open, 'ver', p_verification_status,
            'obs', p_observation_id, 'decision', p_resolution_decision_id, 'rec', p_recorded_at,
            'dec_org', p_organization_id));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    v_lock_key := 'idn:ext:' || md5(concat_ws(chr(1), p_scheme, p_issuer, p_publisher_kind,
        COALESCE(p_publisher_id::text,''), p_organization_scope_id::text, p_entity_type, p_value));
    PERFORM pg_advisory_xact_lock(hashtextextended(v_lock_key, 0));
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
    v_actor := gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'external_identifier', p_identifier_id::text, 'not_applicable', 'canonical');
    IF NOT EXISTS (SELECT 1 FROM gov.editorial_decision d
                   WHERE d.id = p_decision_id AND d.organization_id = p_organization_id
                     AND d.decision_kind = 'recode' AND d.status = 'effective') THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_recode_decision', ERRCODE = '23503';
    END IF;
    PERFORM prv.authorize_linked_edit(p_token,
        prv.linked_orgs('external_identifier', p_identifier_id),
        'external_identifier', p_identifier_id::text);
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'id', p_identifier_id,
            'value', p_new_value, 'dec', p_decision_id, 'obs', p_observation_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    PERFORM pg_advisory_xact_lock(hashtextextended('idn:identity:mutation', 0));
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
    -- Share the destination namespace lock with direct registrations.
    PERFORM pg_advisory_xact_lock(hashtextextended('idn:ext:' || md5(concat_ws(chr(1),
        v_old.scheme, v_old.issuer, v_old.publisher_kind, COALESCE(v_old.publisher_id::text,''),
        v_old.organization_scope_id::text, v_old.entity_type, p_new_value)), 0));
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
           AND v_existing.valid_to IS NOT DISTINCT FROM v_old.valid_to THEN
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

-- Match proposals and subsequent resolutions must retain all endpoints,
-- including the source of the evidence. Recompute at decision time.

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
    v_scope text := 'idn.propose_match:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_id uuid;
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'identity_match', p_target_kind || ':' || p_target_id::text, 'not_applicable', 'canonical');
    PERFORM prv.authorize_linked_edit(p_token,
        prv.linked_orgs(p_target_kind, p_target_id)
        || prv.linked_orgs(p_candidate_kind, p_candidate_id)
        || prv.linked_orgs(p_evidence_kind, p_evidence_id),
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

CREATE OR REPLACE FUNCTION idn.confirm_match(
    p_token text, p_organization_id uuid, p_match_id uuid, p_decision_id uuid
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_match idn.identity_match%ROWTYPE;
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'identity_match', p_match_id::text, 'not_applicable', 'canonical');
    SELECT * INTO v_match FROM idn.identity_match WHERE id = p_match_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'match_not_found', ERRCODE = '23503';
    END IF;
    IF v_match.organization_id <> p_organization_id THEN
        RAISE EXCEPTION USING MESSAGE = 'scope_mismatch', ERRCODE = '23514';
    END IF;
    IF v_match.match_status <> 'proposed' THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_match_transition', ERRCODE = '23514';
    END IF;
    PERFORM prv.authorize_linked_edit(p_token,
        prv.linked_orgs(v_match.target_kind, v_match.target_id)
        || prv.linked_orgs(v_match.candidate_kind, v_match.candidate_id)
        || ARRAY(SELECT unnest(prv.linked_orgs(e.evidence_kind, e.evidence_id))
                   FROM idn.identity_match_evidence e WHERE e.match_id = p_match_id),
        'identity_match', p_match_id::text);
    IF NOT EXISTS (SELECT 1 FROM gov.editorial_decision d
                   WHERE d.id = p_decision_id AND d.organization_id = p_organization_id
                     AND d.status = 'effective'
                     AND d.decision_kind IN ('accept','resolve','other','correct')) THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_decision', ERRCODE = '23503';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM idn.identity_match_evidence WHERE match_id = p_match_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'missing_evidence', ERRCODE = '23514';
    END IF;
    UPDATE idn.identity_match SET match_status = 'confirmed', decision_id = p_decision_id
     WHERE id = p_match_id;
    RETURN p_match_id;
END $$;

CREATE OR REPLACE FUNCTION idn.reject_match(
    p_token text, p_organization_id uuid, p_match_id uuid, p_decision_id uuid
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_match idn.identity_match%ROWTYPE;
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'identity_match', p_match_id::text, 'not_applicable', 'canonical');
    SELECT * INTO v_match FROM idn.identity_match WHERE id = p_match_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'match_not_found', ERRCODE = '23503';
    END IF;
    IF v_match.organization_id <> p_organization_id OR v_match.match_status <> 'proposed' THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_match_transition', ERRCODE = '23514';
    END IF;
    PERFORM prv.authorize_linked_edit(p_token,
        prv.linked_orgs(v_match.target_kind, v_match.target_id)
        || prv.linked_orgs(v_match.candidate_kind, v_match.candidate_id)
        || ARRAY(SELECT unnest(prv.linked_orgs(e.evidence_kind, e.evidence_id))
                   FROM idn.identity_match_evidence e WHERE e.match_id = p_match_id),
        'identity_match', p_match_id::text);
    IF NOT EXISTS (SELECT 1 FROM gov.editorial_decision d
                   WHERE d.id = p_decision_id AND d.organization_id = p_organization_id
                     AND d.status = 'effective' AND d.decision_kind IN ('reject','other')) THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_decision', ERRCODE = '23503';
    END IF;
    UPDATE idn.identity_match SET match_status = 'rejected', decision_id = p_decision_id
     WHERE id = p_match_id;
    RETURN p_match_id;
END $$;

-- Proposed dependencies are checked independently of existing ownership:
-- referencing a document or a standard never substitutes for owning the parent.

CREATE OR REPLACE FUNCTION core.create_joint_agreement(
    p_token text, p_organization_id uuid, p_program_id uuid, p_title text,
    p_document_edition_id uuid, p_status text,
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'core.create_joint_agreement:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_entity uuid;
    v_version uuid;
    v_result jsonb;
    v_orgs uuid[];
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'joint_agreement', 'new', 'not_applicable', 'canonical');
    v_orgs := prv.canonical_owner_orgs('program', p_program_id);
    IF v_orgs IS NULL OR cardinality(v_orgs) = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'program_not_found', ERRCODE = '23503';
    END IF;
    IF NOT (p_organization_id = ANY(v_orgs)) THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'agreement_organization_not_owner', ERRCODE = '42501';
    END IF;
    IF p_document_edition_id IS NOT NULL THEN
        v_orgs := v_orgs || prv.linked_orgs('document_edition', p_document_edition_id);
    END IF;
    PERFORM prv.authorize_linked_edit(p_token, v_orgs, 'joint_agreement', p_program_id::text);
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'program', p_program_id,
            'title', p_title, 'edition', p_document_edition_id, 'status', p_status,
            'vf', p_valid_from, 'vt', p_valid_to, 'vfo', p_valid_from_open, 'vto', p_valid_to_open,
            'obs', p_observation_id, 'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    v_entity := CASE WHEN p_idempotency_key IS NOT NULL
        THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':entity') ELSE gen_random_uuid() END;
    v_version := CASE WHEN p_idempotency_key IS NOT NULL
        THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':version') ELSE gen_random_uuid() END;
    INSERT INTO core.joint_agreement(id, organization_id, program_id)
    VALUES (v_entity, p_organization_id, p_program_id);
    INSERT INTO idn.identity(entity_kind, entity_id, status) VALUES ('joint_agreement', v_entity, 'active');
    INSERT INTO core.joint_agreement_version(version_id, entity_id, organization_id, title, document_edition_id,
        status, valid_from, valid_to, valid_from_open, valid_to_open, recorded_at,
        observation_id, decision_id)
    VALUES (v_version, v_entity, p_organization_id, p_title, p_document_edition_id, COALESCE(p_status,'active'),
        p_valid_from, p_valid_to, COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        COALESCE(p_recorded_at, clock_timestamp()), p_observation_id, p_decision_id);
    v_result := jsonb_build_object('entity_id', v_entity, 'version_id', v_version);
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;

CREATE OR REPLACE FUNCTION core.add_joint_agreement_version(
    p_token text, p_organization_id uuid, p_entity_id uuid, p_title text,
    p_document_edition_id uuid, p_status text,
    p_valid_from date, p_valid_to date, p_valid_from_open boolean, p_valid_to_open boolean,
    p_supersedes_version_id uuid, p_observation_id uuid, p_decision_id uuid,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'core.add_joint_agreement_version:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_version uuid;
    v_result jsonb;
    v_orgs uuid[];
BEGIN
    v_orgs := prv.canonical_owner_orgs('joint_agreement', p_entity_id);
    IF v_orgs IS NULL OR cardinality(v_orgs) = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'agreement_not_found', ERRCODE = '23503';
    END IF;
    IF NOT (p_organization_id = ANY(v_orgs)) THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'agreement_organization_not_owner', ERRCODE = '42501';
    END IF;
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'joint_agreement', p_entity_id::text, 'not_applicable', 'canonical');
    IF p_document_edition_id IS NOT NULL THEN
        v_orgs := v_orgs || prv.linked_orgs('document_edition', p_document_edition_id);
    END IF;
    PERFORM prv.authorize_linked_edit(p_token, v_orgs, 'joint_agreement', p_entity_id::text);
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'entity', p_entity_id,
            'title', p_title, 'edition', p_document_edition_id, 'status', p_status,
            'vf', p_valid_from, 'vt', p_valid_to, 'vfo', p_valid_from_open, 'vto', p_valid_to_open,
            'sup', p_supersedes_version_id, 'obs', p_observation_id, 'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    v_version := CASE WHEN p_idempotency_key IS NOT NULL
        THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':version') ELSE gen_random_uuid() END;
    INSERT INTO core.joint_agreement_version(version_id, entity_id, organization_id, title, document_edition_id,
        status, valid_from, valid_to, valid_from_open, valid_to_open, supersedes_version_id,
        recorded_at, observation_id, decision_id)
    VALUES (v_version, p_entity_id, p_organization_id, p_title, p_document_edition_id, p_status,
        p_valid_from, p_valid_to, COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        p_supersedes_version_id, COALESCE(p_recorded_at, clock_timestamp()), p_observation_id, p_decision_id);
    v_result := jsonb_build_object('entity_id', p_entity_id, 'version_id', v_version);
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;

CREATE OR REPLACE FUNCTION prg.create_implementation(
    p_token text, p_organization_id uuid, p_program_id uuid, p_admission_year integer,
    p_profile_id uuid DEFAULT NULL,
    p_study_form text DEFAULT NULL, p_study_form_status text DEFAULT 'not_stated',
    p_language text DEFAULT NULL, p_language_status text DEFAULT 'not_stated',
    p_delivery_mode text DEFAULT NULL, p_duration_months integer DEFAULT NULL,
    p_duration_text text DEFAULT NULL, p_campus_state text DEFAULT 'unknown',
    p_standard_id uuid DEFAULT NULL, p_standard_state text DEFAULT 'unknown',
    p_joint_agreement_id uuid DEFAULT NULL, p_status text DEFAULT 'active',
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'prg.create_implementation:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_entity uuid;
    v_version uuid;
    v_result jsonb;
    v_kind text;
    v_recorded timestamptz := COALESCE(p_recorded_at, clock_timestamp());
    v_orgs uuid[];
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'implementation', 'new', 'not_applicable', 'canonical');
    v_orgs := prv.canonical_owner_orgs('program', p_program_id);
    IF v_orgs IS NULL OR cardinality(v_orgs) = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'program_not_found', ERRCODE = '23503';
    END IF;
    IF NOT (p_organization_id = ANY(v_orgs)) THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'program_organization_not_owner', ERRCODE = '42501';
    END IF;
    SELECT program_kind INTO v_kind FROM prg.program_version
     WHERE entity_id = p_program_id ORDER BY recorded_at DESC, version_id DESC LIMIT 1;
    IF v_kind = 'joint' AND p_joint_agreement_id IS NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'joint_implementation_requires_agreement', ERRCODE = '23514';
    END IF;
    IF p_profile_id IS NOT NULL AND NOT EXISTS (
        SELECT 1 FROM prg.profile WHERE id = p_profile_id AND program_id = p_program_id
    ) THEN
        RAISE EXCEPTION USING MESSAGE = 'profile_program_mismatch', ERRCODE = '23514';
    END IF;
    IF p_joint_agreement_id IS NOT NULL THEN
        PERFORM prg._assert_joint_agreement_ready(p_program_id, p_joint_agreement_id);
        v_orgs := v_orgs || prv.linked_orgs('joint_agreement', p_joint_agreement_id);
    END IF;
    IF p_profile_id IS NOT NULL THEN
        v_orgs := v_orgs || prv.linked_orgs('profile', p_profile_id);
    END IF;
    IF p_standard_id IS NOT NULL THEN
        v_orgs := v_orgs || prv.linked_orgs('education_standard', p_standard_id);
    END IF;
    IF p_standard_state = 'known' AND p_standard_id IS NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'standard_state_mismatch', ERRCODE = '23514';
    END IF;
    PERFORM prv.authorize_linked_edit(p_token, v_orgs, 'implementation', 'new');
    IF p_study_form_status IN ('known','unverified') AND p_study_form IS NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'study_form_status_mismatch', ERRCODE = '23514';
    END IF;
    IF p_study_form IS NOT NULL AND NOT EXISTS (SELECT 1 FROM prg.study_form WHERE code = p_study_form) THEN
        RAISE EXCEPTION USING MESSAGE = 'unknown_study_form', ERRCODE = '23503';
    END IF;
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'program', p_program_id,
            'year', p_admission_year, 'profile', p_profile_id, 'form', p_study_form,
            'form_status', p_study_form_status, 'language', p_language, 'language_status', p_language_status,
            'delivery', p_delivery_mode, 'duration_months', p_duration_months, 'duration_text', p_duration_text,
            'campus_state', p_campus_state, 'standard', p_standard_id, 'standard_state', p_standard_state,
            'agreement', p_joint_agreement_id, 'status', p_status, 'vf', p_valid_from, 'vt', p_valid_to,
            'vfo', p_valid_from_open, 'vto', p_valid_to_open, 'obs', p_observation_id,
            'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    v_entity := CASE WHEN p_idempotency_key IS NOT NULL
        THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':entity') ELSE gen_random_uuid() END;
    v_version := CASE WHEN p_idempotency_key IS NOT NULL
        THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':version') ELSE gen_random_uuid() END;
    INSERT INTO prg.implementation(id, program_id) VALUES (v_entity, p_program_id);
    INSERT INTO idn.identity(entity_kind, entity_id, status) VALUES ('implementation', v_entity, 'active');
    INSERT INTO prg.implementation_version(version_id, entity_id, program_id, organization_id, profile_id,
        study_form, study_form_status, language, language_status, delivery_mode, duration_months,
        duration_text, admission_year, campus_state, standard_id, standard_state, joint_agreement_id,
        status, valid_from, valid_to, valid_from_open, valid_to_open, recorded_at, observation_id, decision_id)
    VALUES (v_version, v_entity, p_program_id, p_organization_id, p_profile_id,
        p_study_form, COALESCE(p_study_form_status,'not_stated'), p_language,
        COALESCE(p_language_status,'not_stated'), p_delivery_mode, p_duration_months,
        p_duration_text, p_admission_year, COALESCE(p_campus_state,'unknown'), p_standard_id,
        COALESCE(p_standard_state,'unknown'), p_joint_agreement_id, COALESCE(p_status,'active'),
        p_valid_from, p_valid_to, COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        v_recorded, p_observation_id, p_decision_id);
    IF p_joint_agreement_id IS NOT NULL THEN
        PERFORM prg._copy_joint_participants(v_entity, p_joint_agreement_id, p_organization_id,
            p_observation_id, p_decision_id, v_recorded);
    END IF;
    v_result := jsonb_build_object('entity_id', v_entity, 'version_id', v_version);
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;

CREATE OR REPLACE FUNCTION prg.add_implementation_version(
    p_token text, p_organization_id uuid, p_implementation_id uuid, p_admission_year integer,
    p_profile_id uuid DEFAULT NULL,
    p_study_form text DEFAULT NULL, p_study_form_status text DEFAULT 'not_stated',
    p_language text DEFAULT NULL, p_language_status text DEFAULT 'not_stated',
    p_delivery_mode text DEFAULT NULL, p_duration_months integer DEFAULT NULL,
    p_duration_text text DEFAULT NULL, p_campus_state text DEFAULT 'unknown',
    p_standard_id uuid DEFAULT NULL, p_standard_state text DEFAULT 'unknown',
    p_joint_agreement_id uuid DEFAULT NULL, p_status text DEFAULT 'active',
    p_supersedes_version_id uuid DEFAULT NULL,
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'prg.add_implementation_version:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_program uuid;
    v_version uuid;
    v_result jsonb;
    v_recorded timestamptz := COALESCE(p_recorded_at, clock_timestamp());
    v_orgs uuid[];
    v_kind text;
BEGIN
    v_orgs := prv.canonical_owner_orgs('implementation', p_implementation_id);
    IF v_orgs IS NULL OR cardinality(v_orgs) = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'implementation_not_found', ERRCODE = '23503';
    END IF;
    IF NOT (p_organization_id = ANY(v_orgs)) THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'implementation_organization_not_owner', ERRCODE = '42501';
    END IF;
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'implementation', p_implementation_id::text, 'not_applicable', 'canonical');
    SELECT program_id INTO v_program FROM prg.implementation WHERE id = p_implementation_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'implementation_not_found', ERRCODE = '23503';
    END IF;
    IF p_profile_id IS NOT NULL AND NOT EXISTS (
        SELECT 1 FROM prg.profile WHERE id = p_profile_id AND program_id = v_program
    ) THEN
        RAISE EXCEPTION USING MESSAGE = 'profile_program_mismatch', ERRCODE = '23514';
    END IF;
    SELECT program_kind INTO v_kind FROM prg.program_version
     WHERE entity_id = v_program ORDER BY recorded_at DESC, version_id DESC LIMIT 1;
    IF v_kind = 'joint' AND p_joint_agreement_id IS NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'joint_implementation_requires_agreement', ERRCODE = '23514';
    END IF;
    IF p_joint_agreement_id IS NOT NULL THEN
        PERFORM prg._assert_joint_agreement_ready(v_program, p_joint_agreement_id);
        v_orgs := v_orgs || prv.linked_orgs('joint_agreement', p_joint_agreement_id);
    END IF;
    IF p_profile_id IS NOT NULL THEN
        v_orgs := v_orgs || prv.linked_orgs('profile', p_profile_id);
    END IF;
    IF p_standard_id IS NOT NULL THEN
        v_orgs := v_orgs || prv.linked_orgs('education_standard', p_standard_id);
    END IF;
    IF p_standard_state = 'known' AND p_standard_id IS NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'standard_state_mismatch', ERRCODE = '23514';
    END IF;
    PERFORM prv.authorize_linked_edit(p_token, v_orgs, 'implementation', p_implementation_id::text);
    IF p_study_form_status IN ('known','unverified') AND p_study_form IS NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'study_form_status_mismatch', ERRCODE = '23514';
    END IF;
    IF p_study_form IS NOT NULL AND NOT EXISTS (SELECT 1 FROM prg.study_form WHERE code = p_study_form) THEN
        RAISE EXCEPTION USING MESSAGE = 'unknown_study_form', ERRCODE = '23503';
    END IF;
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'impl', p_implementation_id,
            'year', p_admission_year, 'profile', p_profile_id, 'form', p_study_form,
            'form_status', p_study_form_status, 'language', p_language, 'language_status', p_language_status,
            'delivery', p_delivery_mode, 'duration_months', p_duration_months, 'duration_text', p_duration_text,
            'campus_state', p_campus_state, 'standard', p_standard_id, 'standard_state', p_standard_state,
            'agreement', p_joint_agreement_id, 'status', p_status, 'sup', p_supersedes_version_id,
            'vf', p_valid_from, 'vt', p_valid_to, 'vfo', p_valid_from_open, 'vto', p_valid_to_open,
            'obs', p_observation_id, 'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    v_version := CASE WHEN p_idempotency_key IS NOT NULL
        THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':version') ELSE gen_random_uuid() END;
    INSERT INTO prg.implementation_version(version_id, entity_id, program_id, organization_id, profile_id,
        study_form, study_form_status, language, language_status, delivery_mode, duration_months,
        duration_text, admission_year, campus_state, standard_id, standard_state, joint_agreement_id,
        status, valid_from, valid_to, valid_from_open, valid_to_open, supersedes_version_id,
        recorded_at, observation_id, decision_id)
    VALUES (v_version, p_implementation_id, v_program, p_organization_id, p_profile_id,
        p_study_form, COALESCE(p_study_form_status,'not_stated'), p_language,
        COALESCE(p_language_status,'not_stated'), p_delivery_mode, p_duration_months,
        p_duration_text, p_admission_year, COALESCE(p_campus_state,'unknown'), p_standard_id,
        COALESCE(p_standard_state,'unknown'), p_joint_agreement_id, COALESCE(p_status,'active'),
        p_valid_from, p_valid_to, COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        p_supersedes_version_id, v_recorded, p_observation_id, p_decision_id);
    IF p_joint_agreement_id IS NOT NULL THEN
        PERFORM prg._copy_joint_participants(p_implementation_id, p_joint_agreement_id, p_organization_id,
            p_observation_id, p_decision_id, v_recorded);
    END IF;
    v_result := jsonb_build_object('entity_id', p_implementation_id, 'version_id', v_version);
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;

-- NF-07. The identity primary key is the arbiter, including against
-- concurrent direct entity creation. Roll back the entire statement if any
-- target already exists, regardless of status. Preserve replay before mutation.

CREATE OR REPLACE FUNCTION idn.split_identity(
    p_token text, p_organization_id uuid, p_source_kind text, p_source_id uuid,
    p_target_ids uuid[], p_decision_id uuid, p_effective_at timestamptz,
    p_idempotency_key text DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'idn.split_identity:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_actor uuid;
    v_source idn.identity%ROWTYPE;
    v_target uuid;
    v_targets int;
    v_change uuid;
    v_before jsonb;
    v_after jsonb;
    v_result jsonb;
    v_ids jsonb;
    v_orgs uuid[];
BEGIN
    v_actor := gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'identity', p_source_kind || ':' || p_source_id::text, 'not_applicable', 'canonical');
    IF NOT EXISTS (SELECT 1 FROM gov.editorial_decision d
                   WHERE d.id = p_decision_id AND d.organization_id = p_organization_id
                     AND d.decision_kind = 'split' AND d.status = 'effective') THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_split_decision', ERRCODE = '23503';
    END IF;
    IF p_effective_at IS NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'missing_effective_at', ERRCODE = '22023';
    END IF;
    IF p_target_ids IS NULL OR array_ndims(p_target_ids) <> 1 OR cardinality(p_target_ids) < 2 THEN
        RAISE EXCEPTION USING MESSAGE = 'split_requires_multiple_targets', ERRCODE = '23514';
    END IF;
    IF p_source_id = ANY(p_target_ids) THEN
        RAISE EXCEPTION USING MESSAGE = 'split_self_target', ERRCODE = '23514';
    END IF;
    SELECT count(DISTINCT x) INTO v_targets FROM unnest(p_target_ids) x;
    IF v_targets <> cardinality(p_target_ids) THEN
        RAISE EXCEPTION USING MESSAGE = 'split_duplicate_targets', ERRCODE = '23514';
    END IF;
    v_orgs := prv.canonical_owner_orgs(p_source_kind, p_source_id);
    IF v_orgs IS NULL OR cardinality(v_orgs) = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'entity_not_found', ERRCODE = '23503';
    END IF;
    IF NOT (p_organization_id = ANY(v_orgs)) THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'split_organization_not_owner', ERRCODE = '42501';
    END IF;
    PERFORM gov.authorize_joint(p_token, 'edit', v_orgs, 'academic',
        'identity', p_source_kind || ':' || p_source_id::text, 'not_applicable', 'canonical');
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id,
            'sk', p_source_kind, 'sid', p_source_id, 'targets', p_target_ids,
            'dec', p_decision_id, 'eff', p_effective_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    PERFORM pg_advisory_xact_lock(hashtextextended('idn:identity:mutation', 0));
    SELECT * INTO v_source FROM idn.identity
     WHERE entity_kind = p_source_kind AND entity_id = p_source_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'entity_not_found', ERRCODE = '23503';
    END IF;
    IF v_source.status <> 'active' THEN
        RAISE EXCEPTION USING MESSAGE = 'source_not_active', ERRCODE = '23514';
    END IF;
    IF EXISTS (
        SELECT 1 FROM idn.identity_change c
        JOIN idn.identity_change_source s ON s.change_id = c.id
        WHERE c.change_kind = 'split' AND c.status = 'applied'
          AND s.entity_kind = p_source_kind AND s.entity_id = p_source_id
    ) THEN
        RAISE EXCEPTION USING MESSAGE = 'already_split', ERRCODE = '23514';
    END IF;
    IF EXISTS (
        SELECT 1 FROM idn.identity_redirect
        WHERE from_kind = p_source_kind AND from_id = p_source_id
          AND relation_kind = 'merge' AND valid_to > p_effective_at
    ) THEN
        RAISE EXCEPTION USING MESSAGE = 'identity_period_overlap', ERRCODE = '23514';
    END IF;
    INSERT INTO idn.identity(entity_kind, entity_id, status)
        SELECT p_source_kind, x, 'active' FROM unnest(p_target_ids) x ORDER BY x
        ON CONFLICT (entity_kind, entity_id) DO NOTHING;
    GET DIAGNOSTICS v_targets = ROW_COUNT;
    IF v_targets <> cardinality(p_target_ids) THEN
        RAISE EXCEPTION USING MESSAGE = 'split_target_exists', ERRCODE = '23514';
    END IF;
    v_before := jsonb_build_object('source', idn._identity_json(p_source_kind, p_source_id));
    v_after := jsonb_build_object('source', idn._identity_json(p_source_kind, p_source_id),
        'targets', (SELECT jsonb_agg(idn._identity_json(p_source_kind, t)) FROM unnest(p_target_ids) t));
    INSERT INTO idn.identity_change(organization_id, change_kind, effective_at, decision_id,
        before_snapshot, after_snapshot, before_digest, after_digest, status, actor_id)
    VALUES (p_organization_id, 'split', p_effective_at, p_decision_id,
        v_before, v_after, '0', '0', 'applied', v_actor)
    RETURNING id INTO v_change;
    INSERT INTO idn.identity_change_source(change_id, entity_kind, entity_id)
    VALUES (v_change, p_source_kind, p_source_id);
    FOREACH v_target IN ARRAY p_target_ids LOOP
        INSERT INTO idn.identity_change_target(change_id, entity_kind, entity_id)
        VALUES (v_change, p_source_kind, v_target);
        INSERT INTO idn.identity_redirect(from_kind, from_id, to_kind, to_id, relation_kind,
            change_id, valid_from, valid_to, active)
        VALUES (p_source_kind, p_source_id, p_source_kind, v_target, 'split',
            v_change, p_effective_at, NULL, true);
    END LOOP;
    SELECT jsonb_agg(t) INTO v_ids FROM unnest(p_target_ids) t;
    v_result := jsonb_build_object('change_id', v_change, 'source_id', p_source_id,
        'target_ids', v_ids, 'status', 'applied');
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;

CREATE OR REPLACE FUNCTION idn.merge_identity(
    p_token text, p_organization_id uuid, p_source_kind text, p_source_id uuid,
    p_target_kind text, p_target_id uuid, p_decision_id uuid, p_effective_at timestamptz,
    p_idempotency_key text DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'idn.merge_identity:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_actor uuid;
    v_source idn.identity%ROWTYPE;
    v_target idn.identity%ROWTYPE;
    v_cur uuid;
    v_change uuid;
    v_before jsonb;
    v_after jsonb;
    v_result jsonb;
    v_hops int := 0;
    v_src_orgs uuid[];
    v_tgt_orgs uuid[];
    v_orgs uuid[];
BEGIN
    v_actor := gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'identity', p_source_kind || ':' || p_source_id::text, 'not_applicable', 'canonical');
    IF NOT EXISTS (SELECT 1 FROM gov.editorial_decision d
                   WHERE d.id = p_decision_id AND d.organization_id = p_organization_id
                     AND d.decision_kind = 'merge' AND d.status = 'effective') THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_merge_decision', ERRCODE = '23503';
    END IF;
    IF p_effective_at IS NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'missing_effective_at', ERRCODE = '22023';
    END IF;
    IF p_source_kind <> p_target_kind THEN
        RAISE EXCEPTION USING MESSAGE = 'type_mismatch', ERRCODE = '23514';
    END IF;
    IF p_source_id = p_target_id THEN
        RAISE EXCEPTION USING MESSAGE = 'self_merge', ERRCODE = '23514';
    END IF;
    v_src_orgs := prv.canonical_owner_orgs(p_source_kind, p_source_id);
    v_tgt_orgs := prv.canonical_owner_orgs(p_target_kind, p_target_id);
    IF v_src_orgs IS NULL OR cardinality(v_src_orgs) = 0 OR v_tgt_orgs IS NULL OR cardinality(v_tgt_orgs) = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'entity_not_found', ERRCODE = '23503';
    END IF;
    SELECT array_agg(DISTINCT x ORDER BY x) INTO v_orgs
      FROM unnest(v_src_orgs || v_tgt_orgs || ARRAY[p_organization_id]) x
     WHERE x IS NOT NULL;
    IF NOT (p_organization_id = ANY(v_src_orgs) OR p_organization_id = ANY(v_tgt_orgs)) THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'merge_organization_not_owner', ERRCODE = '42501';
    END IF;
    PERFORM gov.authorize_joint(p_token, 'edit', v_orgs, 'academic',
        'identity', p_source_kind || ':' || p_source_id::text, 'not_applicable', 'canonical');
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id,
            'sk', p_source_kind, 'sid', p_source_id, 'tk', p_target_kind, 'tid', p_target_id,
            'dec', p_decision_id, 'eff', p_effective_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    PERFORM pg_advisory_xact_lock(hashtextextended('idn:identity:mutation', 0));
    SELECT * INTO v_source FROM idn.identity
     WHERE entity_kind = p_source_kind AND entity_id = p_source_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'entity_not_found', ERRCODE = '23503';
    END IF;
    SELECT * INTO v_target FROM idn.identity
     WHERE entity_kind = p_target_kind AND entity_id = p_target_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'entity_not_found', ERRCODE = '23503';
    END IF;
    -- A split source has no single current successor. A subsequent merge
    -- must not hide an open split interval from the historical resolver.
    IF EXISTS (
        SELECT 1 FROM idn.identity_redirect
         WHERE from_kind = p_source_kind AND from_id IN (p_source_id, p_target_id)
           AND relation_kind = 'split' AND active
    ) THEN
        RAISE EXCEPTION USING MESSAGE = 'already_split', ERRCODE = '23514';
    END IF;
    IF EXISTS (
        SELECT 1 FROM idn.identity_redirect
         WHERE from_kind = p_source_kind AND from_id = p_source_id
           AND relation_kind = 'merge' AND valid_to > p_effective_at
    ) THEN
        RAISE EXCEPTION USING MESSAGE = 'identity_period_overlap', ERRCODE = '23514';
    END IF;
    IF v_source.status = 'merged' THEN
        RAISE EXCEPTION USING MESSAGE = 'already_merged', ERRCODE = '23514';
    END IF;
    IF v_target.status = 'merged' THEN
        v_cur := v_target.merged_into_id;
        v_hops := 0;
        WHILE v_cur IS NOT NULL AND v_hops < 32 LOOP
            IF v_cur = v_source.entity_id THEN
                RAISE EXCEPTION USING MESSAGE = 'cycle_detected', ERRCODE = '23514';
            END IF;
            SELECT merged_into_id INTO v_cur FROM idn.identity
             WHERE entity_kind = p_target_kind AND entity_id = v_cur;
            v_hops := v_hops + 1;
        END LOOP;
        RAISE EXCEPTION USING MESSAGE = 'already_merged', ERRCODE = '23514';
    END IF;
    v_before := jsonb_build_object('source', idn._identity_json(p_source_kind, p_source_id),
        'target', idn._identity_json(p_target_kind, p_target_id));
    UPDATE idn.identity SET status = 'merged', merged_into_kind = p_target_kind,
        merged_into_id = p_target_id
     WHERE entity_kind = p_source_kind AND entity_id = p_source_id;
    v_after := jsonb_build_object('source', idn._identity_json(p_source_kind, p_source_id),
        'target', idn._identity_json(p_target_kind, p_target_id));
    INSERT INTO idn.identity_change(organization_id, change_kind, effective_at, decision_id,
        before_snapshot, after_snapshot, before_digest, after_digest, status, actor_id)
    VALUES (p_organization_id, 'merge', p_effective_at, p_decision_id,
        v_before, v_after, '0', '0', 'applied', v_actor)
    RETURNING id INTO v_change;
    INSERT INTO idn.identity_change_source(change_id, entity_kind, entity_id)
    VALUES (v_change, p_source_kind, p_source_id);
    INSERT INTO idn.identity_change_target(change_id, entity_kind, entity_id)
    VALUES (v_change, p_target_kind, p_target_id);
    INSERT INTO idn.identity_redirect(from_kind, from_id, to_kind, to_id, relation_kind,
        change_id, valid_from, valid_to, active)
    VALUES (p_source_kind, p_source_id, p_target_kind, p_target_id, 'merge',
        v_change, p_effective_at, NULL, true);
    v_result := jsonb_build_object('change_id', v_change, 'source_id', p_source_id,
        'target_id', p_target_id, 'status', 'applied');
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;

CREATE OR REPLACE FUNCTION idn.unmerge_identity(
    p_token text, p_organization_id uuid, p_merge_change_id uuid, p_decision_id uuid,
    p_effective_at timestamptz, p_idempotency_key text DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'idn.unmerge_identity:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_actor uuid;
    v_change idn.identity_change%ROWTYPE;
    v_source_kind text; v_source_id uuid;
    v_target_kind text; v_target_id uuid;
    v_source idn.identity%ROWTYPE;
    v_before jsonb;
    v_after jsonb;
    v_new_change uuid;
    v_result jsonb;
    v_redirect idn.identity_redirect%ROWTYPE;
BEGIN
    v_actor := gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'identity', p_merge_change_id::text, 'not_applicable', 'canonical');
    IF NOT EXISTS (SELECT 1 FROM gov.editorial_decision d
                   WHERE d.id = p_decision_id AND d.organization_id = p_organization_id
                     AND d.decision_kind = 'unmerge' AND d.status = 'effective') THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_unmerge_decision', ERRCODE = '23503';
    END IF;
    IF p_effective_at IS NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'missing_effective_at', ERRCODE = '22023';
    END IF;
    SELECT * INTO v_change FROM idn.identity_change
     WHERE id = p_merge_change_id AND organization_id = p_organization_id;
    IF NOT FOUND OR v_change.change_kind <> 'merge' THEN
        RAISE EXCEPTION USING MESSAGE = 'unmerge_without_merge', ERRCODE = '23514';
    END IF;
    SELECT entity_kind, entity_id INTO v_source_kind, v_source_id
      FROM idn.identity_change_source WHERE change_id = p_merge_change_id LIMIT 1;
    SELECT entity_kind, entity_id INTO v_target_kind, v_target_id
      FROM idn.identity_change_target WHERE change_id = p_merge_change_id LIMIT 1;
    IF v_source_id IS NULL OR v_target_id IS NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'unmerge_without_merge', ERRCODE = '23514';
    END IF;
    PERFORM prv.authorize_linked_edit(p_token,
        prv.linked_orgs(v_source_kind, v_source_id) || prv.linked_orgs(v_target_kind, v_target_id),
        'identity', p_merge_change_id::text);
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id,
            'merge', p_merge_change_id, 'dec', p_decision_id, 'eff', p_effective_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    PERFORM pg_advisory_xact_lock(hashtextextended('idn:identity:mutation', 0));
    SELECT * INTO v_change FROM idn.identity_change WHERE id = p_merge_change_id FOR UPDATE;
    IF v_change.status <> 'applied' THEN
        RAISE EXCEPTION USING MESSAGE = 'unmerge_without_merge', ERRCODE = '23514';
    END IF;
    SELECT * INTO v_source FROM idn.identity
     WHERE entity_kind = v_source_kind AND entity_id = v_source_id FOR UPDATE;
    IF v_source.status <> 'merged' OR v_source.merged_into_id <> v_target_id THEN
        RAISE EXCEPTION USING MESSAGE = 'unmerge_without_merge', ERRCODE = '23514';
    END IF;
    SELECT * INTO v_redirect FROM idn.identity_redirect
     WHERE change_id = p_merge_change_id AND relation_kind = 'merge' AND active FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'unmerge_without_merge', ERRCODE = '23514';
    END IF;
    IF p_effective_at < v_redirect.valid_from THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_effective_at', ERRCODE = '23514';
    END IF;
    v_before := jsonb_build_object('source', idn._identity_json(v_source_kind, v_source_id),
        'target', idn._identity_json(v_target_kind, v_target_id));
    UPDATE idn.identity SET status = 'active', merged_into_kind = NULL, merged_into_id = NULL
     WHERE entity_kind = v_source_kind AND entity_id = v_source_id;
    UPDATE idn.identity_redirect SET valid_to = p_effective_at, active = false
     WHERE change_id = p_merge_change_id AND relation_kind = 'merge';
    v_after := jsonb_build_object('source', idn._identity_json(v_source_kind, v_source_id),
        'target', idn._identity_json(v_target_kind, v_target_id));
    INSERT INTO idn.identity_change(organization_id, change_kind, effective_at, decision_id,
        before_snapshot, after_snapshot, before_digest, after_digest, status, actor_id,
        reverts_change_id)
    VALUES (p_organization_id, 'unmerge', p_effective_at, p_decision_id,
        v_before, v_after, '0', '0', 'applied', v_actor, p_merge_change_id)
    RETURNING id INTO v_new_change;
    INSERT INTO idn.identity_change_source(change_id, entity_kind, entity_id)
    VALUES (v_new_change, v_source_kind, v_source_id);
    INSERT INTO idn.identity_change_target(change_id, entity_kind, entity_id)
    VALUES (v_new_change, v_target_kind, v_target_id);
    UPDATE idn.identity_change SET status = 'reverted', reverted_by_change_id = v_new_change
     WHERE id = p_merge_change_id;
    v_result := jsonb_build_object('change_id', v_new_change, 'merge_change_id', p_merge_change_id,
        'source_id', v_source_id, 'target_id', v_target_id, 'status', 'applied',
        'effective_at', p_effective_at);
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;

-- Requiring only the source leaked the resolved ID of another organization.
-- Compute the path from the same statement snapshot as resolution (STABLE).
-- Current identity follows applied merges, while history uses [from, to).
-- UNION bounds even malformed cycles. A split reservation without a typed
-- domain object inherits the authorized split source on this traversal.
CREATE FUNCTION idn._lineage_orgs(p_kind text, p_id uuid, p_at timestamptz)
RETURNS uuid[]
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
    WITH RECURSIVE path(id) AS (
        SELECT p_id
        UNION
        SELECT r.to_id FROM path p JOIN idn.identity_redirect r ON r.from_id = p.id
         WHERE r.from_kind = p_kind AND r.to_kind = p_kind
           AND ((p_at IS NULL AND r.active AND r.relation_kind = 'merge')
             OR (r.valid_from <= p_at AND (r.valid_to IS NULL OR p_at < r.valid_to)))
    )
    SELECT ARRAY(
        SELECT DISTINCT x FROM path p
        CROSS JOIN LATERAL unnest(prv.canonical_owner_orgs(p_kind, p.id)) x
        ORDER BY x
    )
$$;

REVOKE ALL ON FUNCTION idn._lineage_orgs(text, uuid, timestamptz) FROM PUBLIC;

CREATE OR REPLACE FUNCTION idn.canonical_identity_checked(
    p_token text, p_kind text, p_id uuid
) RETURNS uuid
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_orgs uuid[];
    v_result uuid;
BEGIN
    v_orgs := idn._lineage_orgs(p_kind, p_id, NULL);
    IF v_orgs IS NULL OR cardinality(v_orgs) = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'missing_organization_scope', ERRCODE = '42501';
    END IF;
    PERFORM gov.authorize_joint(p_token, 'read', v_orgs, 'academic',
        'identity', p_kind || ':' || p_id::text, 'not_applicable', 'canonical');
    v_result := idn.canonical_identity(p_kind, p_id);
    RETURN v_result;
END $$;

CREATE OR REPLACE FUNCTION idn.resolve_identity_at_checked(
    p_token text, p_kind text, p_id uuid, p_at timestamptz
) RETURNS uuid
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_orgs uuid[];
BEGIN
    v_orgs := idn._lineage_orgs(p_kind, p_id, p_at);
    IF v_orgs IS NULL OR cardinality(v_orgs) = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'missing_organization_scope', ERRCODE = '42501';
    END IF;
    PERFORM gov.authorize_joint(p_token, 'read', v_orgs, 'academic',
        'identity', p_kind || ':' || p_id::text, 'not_applicable', 'canonical');
    RETURN idn.resolve_identity_at(p_kind, p_id, p_at);
END $$;

CREATE OR REPLACE FUNCTION idn.resolve_identity_targets_at_checked(
    p_token text, p_kind text, p_id uuid, p_at timestamptz
) RETURNS uuid[]
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_orgs uuid[];
BEGIN
    v_orgs := idn._lineage_orgs(p_kind, p_id, p_at);
    IF v_orgs IS NULL OR cardinality(v_orgs) = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'missing_organization_scope', ERRCODE = '42501';
    END IF;
    PERFORM gov.authorize_joint(p_token, 'read', v_orgs, 'academic',
        'identity', p_kind || ':' || p_id::text, 'not_applicable', 'canonical');
    RETURN idn.resolve_identity_targets_at(p_kind, p_id, p_at);
END $$;
