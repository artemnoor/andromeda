-- Diagnostics may name required rows that have not yet been added. Recheck
-- their owners even for failed validations replayed from an older writer.
CREATE FUNCTION pub._authorize_diagnostics(tok text,r pub.release,errors text[]) RETURNS void
LANGUAGE plpgsql STABLE SET search_path=pg_catalog,pg_temp AS $$
DECLARE owners uuid[];
BEGIN
    SELECT array_agg(DISTINCT owner_id ORDER BY owner_id) INTO owners
      FROM (SELECT split_part(x,':',2) AS kind,split_part(x,':',3)::uuid AS ref
              FROM unnest(errors) x
             WHERE split_part(x,':',1) IN ('full_coverage_missing','full_coverage_ambiguous',
                   'bounded_coverage_missing','bounded_coverage_ambiguous','bounded_coverage_not_current')
            OFFSET 0) d
      LEFT JOIN LATERAL unnest(pub.entry_owner_orgs(d.kind,d.ref)) owner_id ON true;
    IF owners IS NOT NULL THEN
        IF array_position(owners,NULL) IS NOT NULL THEN
            RAISE EXCEPTION 'permission_denied' USING ERRCODE='42501';
        END IF;
        PERFORM gov.authorize_joint(tok,'decide',owners,'publication','release',
            r.id::text,r.release_key,'canonical');
    END IF;
END $$;
REVOKE ALL ON FUNCTION pub._authorize_diagnostics(text,pub.release,text[]) FROM PUBLIC;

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
    SELECT pub._evaluate(v_release,v_eval_at),
           pub._collect_manifest_errors(p_release_id,p_policy_key,p_policy_version,v_release.scope_org_id)
               || pub._collect_provenance_errors(p_release_id),
           pub.release_required_orgs(p_release_id) IS DISTINCT FROM v_orgs
      INTO v_coverage_report,v_errors,v_scope_changed;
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
            coverage_kind, coverage_criteria, coverage_report, required_orgs, evaluated_at)
        VALUES (p_release_id, v_manifest_digest, 'passed', v_policy.validator_version,
            p_policy_key, p_policy_version, v_entry_count, v_required_count, v_checks, '{}',
            v_actor, p_decision_id, v_release.coverage_kind, v_release.coverage_criteria,
            v_coverage_report, v_orgs, v_eval_at)
        RETURNING id INTO v_validation;
        v_result := jsonb_build_object('status','passed','validation_id',v_validation,
            'manifest_digest',v_manifest_digest,'entry_count',v_entry_count,'errors','[]'::jsonb,
            'coverage_kind', v_release.coverage_kind, 'coverage_status','passed');
    ELSE
        INSERT INTO pub.release_validation(release_id, manifest_digest, validation_status,
            validator_version, policy_key, policy_version, manifest_entry_count,
            required_component_count, checks, errors, actor_id, decision_id,
            coverage_kind, coverage_criteria, coverage_report, required_orgs, evaluated_at)
        VALUES (p_release_id, v_manifest_digest, 'failed', v_policy.validator_version,
            p_policy_key, p_policy_version, v_entry_count, v_required_count, v_checks, v_errors,
            v_actor, p_decision_id, v_release.coverage_kind, v_release.coverage_criteria,
            v_coverage_report, v_orgs, v_eval_at)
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
