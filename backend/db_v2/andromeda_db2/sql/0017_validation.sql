-- Preserve existing validator, policy and decision checks. Only the validation
-- statement binds receipts. Live verification is deliberately independent.
CREATE OR REPLACE FUNCTION pub._proof_errors(v pub.release_validation) RETURNS text[]
LANGUAGE plpgsql STABLE SET search_path=pg_catalog,pg_temp SET DateStyle='ISO, YMD' AS $$
DECLARE errors text[] := pub._selection_errors(v);
BEGIN
    IF v.coverage_report ? 'evidence'
       AND v.coverage_report->'evidence' IS DISTINCT FROM pub._basis_contract(
           v.release_id,v.coverage_report#>'{evidence,predicates}',
           v.coverage_report#>>'{evidence,contract}'='basis-v2')
    THEN RETURN array_append(errors,'snapshot_proof_mismatch'); END IF;
    -- Validate only the sealed UUID set. Re-running live selection here
    -- would silently replace the statement snapshot with today's evidence.
    IF v.receipt_ids IS NOT NULL OR v.coverage_report ? 'receipt_snapshot' THEN
        IF v.receipt_ids IS NULL OR v.evaluated_at IS NULL
           OR v.coverage_report->'receipt_snapshot' IS DISTINCT FROM pub._receipt_proof(
                v.receipt_ids,(v.coverage_report->>'valid_on')::date,v.evaluated_at)
           OR (v.coverage_report#>>'{receipt_snapshot,count}')::bigint IS DISTINCT FROM cardinality(v.receipt_ids)
        THEN RETURN array_append(errors,'snapshot_proof_mismatch'); END IF;
    END IF;
    RETURN errors;
END $$;

CREATE OR REPLACE FUNCTION pub.validate_release(
    p_token text, p_release_id uuid, p_policy_key text, p_policy_version text,
    p_decision_id uuid, p_idempotency_key text DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp SET DateStyle='ISO, YMD'
AS $$
DECLARE
    v_scope text;
    v_scope_changed boolean;
    v_digest char(64);
    v_stored jsonb;
    v_release pub.release%ROWTYPE;
    v_policy pub.publication_policy%ROWTYPE;
    v_actor uuid;
    v_decision gov.editorial_decision%ROWTYPE;
    v_orgs uuid[];
    v_errors text[] := '{}';
    v_manifest_digest char(64);
    v_entry_count int;
    v_required_count int;
    v_validation uuid;
    v_checks jsonb;
    v_result jsonb;
    v_eval_at timestamptz;
    v_coverage_errors text[];
    v_coverage_report jsonb;
    v_receipts uuid[];
BEGIN
    PERFORM pg_advisory_xact_lock(hashtextextended('pub:release:' || p_release_id::text, 0));
    SELECT * INTO v_release FROM pub.release WHERE id = p_release_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'release_not_found', ERRCODE = '23503';
    END IF;
    v_orgs := pub.release_required_orgs(p_release_id);
    IF v_orgs IS NULL OR cardinality(v_orgs) = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'missing_organization_scope', ERRCODE = '42501';
    END IF;
    v_actor := gov.authorize_joint(p_token, 'decide', v_orgs, 'publication',
        'release', p_release_id::text, v_release.release_key, 'canonical');
    SELECT * INTO v_decision FROM gov.editorial_decision WHERE id = p_decision_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'missing_decision', ERRCODE = '23503';
    END IF;
    IF v_decision.status <> 'effective' OR NOT (v_decision.organization_id = ANY(v_orgs))
       OR v_decision.decision_kind NOT IN ('accept','publish','correct','other') THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_decision', ERRCODE = '23503';
    END IF;
    v_eval_at := clock_timestamp();
    v_manifest_digest := pub.compute_manifest_digest(p_release_id);
    SELECT count(*), count(*) FILTER (WHERE required) INTO v_entry_count, v_required_count
      FROM pub.release_manifest_entry WHERE release_id = p_release_id;
    v_scope := 'pub.validate_release:' || v_release.scope_org_id::text;
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('release', p_release_id,
            'policy', p_policy_key, 'pv', p_policy_version, 'dec', p_decision_id,
            'manifest', v_manifest_digest, 'entries', v_entry_count,
            'coverage', v_release.coverage_kind, 'criteria', v_release.coverage_criteria,
            'required_orgs', v_orgs));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN
            PERFORM pub._authorize_diagnostics(p_token,v_release,
                ARRAY(SELECT jsonb_array_elements_text(v_stored->'errors')));
            RETURN v_stored;
        END IF;
    END IF;
    -- After authorization, replay completed requests even after draft -> validated.
    IF v_release.status <> 'draft' THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_release_transition', ERRCODE = '23514';
    END IF;
    SELECT * INTO v_policy FROM pub.publication_policy
     WHERE policy_key = p_policy_key AND policy_version = p_policy_version;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'policy_missing_or_inactive', ERRCODE = '23503';
    END IF;
    -- Stable functions in this SELECT all use the same visible snapshot.
    SELECT pub._evaluate(v_release,v_eval_at) ||
               jsonb_build_object('receipt_snapshot',pub._receipt_proof(
                   a.receipt_ids,pub._day(coalesce(v_release.coverage_criteria,'{}'),v_release.created_at),v_eval_at)),
           pub._collect_manifest_errors(p_release_id,p_policy_key,p_policy_version,v_release.scope_org_id)
               || a.errors,
           pub.release_required_orgs(p_release_id) IS DISTINCT FROM v_orgs,
           a.receipt_ids
      INTO STRICT v_coverage_report,v_errors,v_scope_changed,v_receipts
      FROM pub._audit_receipts(p_release_id,v_eval_at) a;
    IF v_scope_changed THEN
        RAISE EXCEPTION 'release_owners_changed' USING ERRCODE='40001';
    END IF;
    v_coverage_errors := ARRAY(SELECT jsonb_array_elements_text(v_coverage_report->'errors'));
    PERFORM pub._authorize_diagnostics(p_token,v_release,v_coverage_errors);
    v_errors := v_errors || v_coverage_errors;
    v_coverage_report := v_coverage_report || jsonb_build_object(
        'status', CASE WHEN cardinality(v_coverage_errors)=0 THEN 'passed' ELSE 'failed' END,
        'coverage_kind',v_release.coverage_kind,'criteria',v_release.coverage_criteria,
        'coverage_contract','05.1.3','release',p_release_id,'manifest_digest',v_manifest_digest,
        'policy',p_policy_key,'policy_version',p_policy_version,
        'evaluated_at',to_char(v_eval_at AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),'required_orgs',v_orgs);
    v_coverage_report := v_coverage_report || jsonb_build_object('seal',prv.json_digest(v_coverage_report));
    v_checks := jsonb_build_array(
        jsonb_build_object('check','policy_digest','ok', NOT ('policy_integrity_mismatch' = ANY(v_errors))),
        jsonb_build_object('check','manifest_digest','digest',v_manifest_digest),
        jsonb_build_object('check','entries','count',v_entry_count),
        jsonb_build_object('check','required_components','count',v_required_count,
            'policy_required', v_policy.required_components),
        jsonb_build_object('check','reference_closure','ok', NOT EXISTS (
            SELECT 1 FROM unnest(v_errors) e WHERE e LIKE 'manifest_reference%' OR e LIKE 'manifest_ambiguous%')),
        jsonb_build_object('check','coverage','ok', cardinality(v_coverage_errors) = 0,
            'mode', v_release.coverage_kind),
        jsonb_build_object('check','provenance','ok', NOT EXISTS (
            SELECT 1 FROM unnest(v_errors) e WHERE e LIKE 'entry_%')),
        jsonb_build_object('check','entry_digests','ok', NOT EXISTS (
            SELECT 1 FROM unnest(v_errors) e WHERE e LIKE 'entry_digest_mismatch:%')));
    IF cardinality(v_errors) = 0 THEN
        UPDATE pub.release SET status = 'validated', manifest_digest = v_manifest_digest,
            validated_at = clock_timestamp()
         WHERE id = p_release_id;
        INSERT INTO pub.release_validation(release_id, manifest_digest, validation_status,
            validator_version, policy_key, policy_version, manifest_entry_count,
            required_component_count, checks, errors, actor_id, decision_id,
            coverage_kind, coverage_criteria, coverage_report, required_orgs, evaluated_at, receipt_ids)
        VALUES (p_release_id, v_manifest_digest, 'passed', v_policy.validator_version,
            p_policy_key, p_policy_version, v_entry_count, v_required_count, v_checks, '{}',
            v_actor, p_decision_id, v_release.coverage_kind, v_release.coverage_criteria,
            v_coverage_report, v_orgs, v_eval_at, v_receipts)
        RETURNING id INTO v_validation;
        v_result := jsonb_build_object('status','passed','validation_id',v_validation,
            'manifest_digest',v_manifest_digest,'entry_count',v_entry_count,'errors','[]'::jsonb,
            'coverage_kind', v_release.coverage_kind, 'coverage_status','passed');
    ELSE
        INSERT INTO pub.release_validation(release_id, manifest_digest, validation_status,
            validator_version, policy_key, policy_version, manifest_entry_count,
            required_component_count, checks, errors, actor_id, decision_id,
            coverage_kind, coverage_criteria, coverage_report, required_orgs, evaluated_at, receipt_ids)
        VALUES (p_release_id, v_manifest_digest, 'failed', v_policy.validator_version,
            p_policy_key, p_policy_version, v_entry_count, v_required_count, v_checks, v_errors,
            v_actor, p_decision_id, v_release.coverage_kind, v_release.coverage_criteria,
            v_coverage_report, v_orgs, v_eval_at, v_receipts)
        RETURNING id INTO v_validation;
        v_result := jsonb_build_object('status','failed','validation_id',v_validation,
            'manifest_digest',v_manifest_digest,'entry_count',v_entry_count,
            'errors',to_jsonb(v_errors), 'coverage_kind', v_release.coverage_kind,
            'coverage_status', CASE WHEN cardinality(v_coverage_errors) = 0 THEN 'passed' ELSE 'failed' END);
    END IF;
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;

CREATE OR REPLACE FUNCTION pub.verify_release(p_token text, p_release_id uuid) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_release pub.release%ROWTYPE;
    v_validation pub.release_validation%ROWTYPE;
    v_errors text[];
    v_digest char(64);
    v_count int;
    v_integrity boolean;
    v_coverage boolean;
    v_versions smallint[];
BEGIN
    SELECT * INTO v_release FROM pub.release WHERE id = p_release_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'release_not_found', ERRCODE = '23503';
    END IF;
    PERFORM gov.authorize_joint(p_token, 'read', pub.release_required_orgs(p_release_id), 'publication',
        'release', p_release_id::text, v_release.release_key, 'published');
    SELECT * INTO v_validation FROM pub.release_validation
     WHERE release_id = p_release_id AND validation_status IN ('passed', 'revoked')
     ORDER BY validated_at DESC, id DESC LIMIT 1;
    IF NOT FOUND THEN
        RETURN jsonb_build_object('valid', false, 'errors', jsonb_build_array('validation_missing'));
    END IF;
    v_errors := '{}';
    IF v_validation.validation_status = 'revoked' OR v_validation.revoked_at IS NOT NULL THEN
        v_errors := array_append(v_errors, 'validation_revoked');
    END IF;
    v_digest := pub.compute_manifest_digest(p_release_id);
    v_errors := v_errors || pub._collect_manifest_errors(p_release_id, v_validation.policy_key,
        v_validation.policy_version, v_release.scope_org_id);
    v_errors := v_errors || pub._collect_provenance_errors(p_release_id);
    IF v_release.manifest_digest IS DISTINCT FROM v_digest THEN
        v_errors := array_append(v_errors, 'manifest_digest_mismatch');
    END IF;
    IF v_validation.manifest_digest IS DISTINCT FROM v_digest THEN
        v_errors := array_append(v_errors, 'validation_manifest_mismatch');
    END IF;
    -- Historical byte integrity is independent of today's coverage,
    -- dependency and receipt policy. Keep all current errors visible.
    IF EXISTS (SELECT 1 FROM pub.release_activation a
                WHERE a.release_id = p_release_id AND a.manifest_digest IS DISTINCT FROM v_digest) THEN
        v_errors := array_append(v_errors, 'activation_manifest_mismatch');
    END IF;
    v_integrity := NOT EXISTS (
        SELECT 1 FROM unnest(v_errors) err
         WHERE split_part(err, ':', 1) IN (
            'manifest_digest_mismatch', 'validation_manifest_mismatch',
            'activation_manifest_mismatch', 'entry_digest_mismatch',
            'manifest_unknown_or_missing_entry', 'manifest_empty',
            'policy_missing_or_inactive'));
    v_coverage := v_validation.validation_status = 'passed' AND v_validation.revoked_at IS NULL;
    IF v_validation.coverage_report IS NULL
       OR (v_release.coverage_kind = 'bounded'
           AND pub._normalize_exact_coverage(v_release.coverage_criteria) IS NULL)
       OR COALESCE(v_validation.coverage_report ->> 'status', '') <> 'passed' THEN
        v_coverage := false;
        v_errors := array_append(v_errors, 'coverage_unverified');
    END IF;
    IF v_validation.coverage_kind IS DISTINCT FROM v_release.coverage_kind
       OR v_validation.coverage_criteria IS DISTINCT FROM v_release.coverage_criteria THEN
        v_coverage := false;
        v_errors := array_append(v_errors, 'coverage_kind_mismatch');
    END IF;
    IF 'snapshot_proof_mismatch'=ANY(v_errors) THEN
        v_coverage:=false;
    END IF;
    SELECT count(*), array_agg(DISTINCT canonicalization_version ORDER BY canonicalization_version)
      INTO v_count, v_versions FROM pub.release_manifest_entry WHERE release_id = p_release_id;
    RETURN jsonb_build_object('valid', cardinality(v_errors) = 0,
        'manifest_digest', v_digest, 'entries_checked', v_count,
        'errors', to_jsonb(v_errors), 'status', v_release.status,
        'entry_count', v_count, 'coverage_kind', v_release.coverage_kind,
        'snapshot_verified', COALESCE(v_validation.coverage_report->>'coverage_contract'='05.1.3'
              AND v_coverage AND v_integrity,false),
        'receipt_snapshot_verified',v_validation.receipt_ids IS NOT NULL AND COALESCE(
              v_validation.coverage_report->>'coverage_contract'='05.1.3' AND v_coverage AND v_integrity,false),
        'coverage_verified', v_coverage, 'integrity_verified', v_integrity,
        'canonicalization_versions', v_versions);
END $$;
