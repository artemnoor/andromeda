-- Stage 05.1.2. The 0006 selector identifies the owned roots. Resolve their
-- transitive dependencies with the very same edges used to seal the manifest.
-- UNION (not UNION ALL) terminates on repeated targets including cycles.
ALTER FUNCTION pub._required_full_snapshot(uuid,timestamptz) RENAME TO _snapshot_roots;

CREATE FUNCTION pub._required_full_snapshot(p_scope_org uuid, p_eval_at timestamptz)
RETURNS TABLE(component_kind text, row_version_ref uuid)
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
    WITH RECURSIVE versions AS MATERIALIZED (
        SELECT kind, entity_id, version_id, supersedes_version_id
          FROM prv.version_catalog WHERE recorded_at <= p_eval_at
        UNION ALL
        SELECT 'joint_agreement', entity_id, version_id, supersedes_version_id
          FROM core.joint_agreement_version WHERE recorded_at <= p_eval_at
        UNION ALL
        SELECT 'classifier_entry', id, id, NULL::uuid
          FROM prg.classifier_entry WHERE recorded_at <= p_eval_at
    ), current_refs AS MATERIALIZED (
        SELECT v.kind, v.entity_id, v.version_id FROM versions v
         WHERE NOT EXISTS (
            SELECT FROM versions s WHERE s.kind = v.kind AND s.entity_id = v.entity_id
                                     AND s.supersedes_version_id = v.version_id)
    ), closure(kind, ref) AS (
        SELECT component_kind, row_version_ref FROM pub._snapshot_roots(p_scope_org, p_eval_at)
        UNION
        SELECT v.kind, v.version_id
          FROM closure c
          CROSS JOIN LATERAL pub.entry_references(c.kind, c.ref) r
          JOIN current_refs v ON v.kind = r.ref_kind AND v.entity_id = r.ref_id
    )
    SELECT kind, ref FROM closure
$$;

-- An exact bounded selection is a pair of finite, nonempty sets. No free
-- text, implicit filters, duplicate members, or client-selected clock.
-- NULL means invalid input. Canonicalization is independent of database state.
CREATE FUNCTION pub._normalize_exact_coverage(p jsonb) RETURNS jsonb
LANGUAGE plpgsql IMMUTABLE STRICT
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    orgs uuid[];
    entries jsonb;
BEGIN
    IF jsonb_typeof(p) <> 'object'
       OR p ->> 'selection' IS DISTINCT FROM 'exact-v1'
       OR jsonb_typeof(p -> 'scope_org_ids') IS DISTINCT FROM 'array'
       OR jsonb_typeof(p -> 'entries') IS DISTINCT FROM 'array'
       OR p - ARRAY['selection','scope_org_ids','entries'] <> '{}'::jsonb THEN
        RETURN NULL;
    END IF;
    IF EXISTS (SELECT FROM jsonb_array_elements(p -> 'scope_org_ids') x
                WHERE jsonb_typeof(x) <> 'string')
       OR EXISTS (SELECT FROM jsonb_array_elements(p -> 'entries') e
                   WHERE CASE WHEN jsonb_typeof(e) <> 'object' THEN true
                              ELSE e - ARRAY['kind','ref'] <> '{}'::jsonb
                                OR jsonb_typeof(e -> 'kind') IS DISTINCT FROM 'string'
                                OR jsonb_typeof(e -> 'ref') IS DISTINCT FROM 'string'
                                OR e ->> 'kind' !~ '^[a-z][a-z_]*$' END) THEN
        RETURN NULL;
    END IF;
    SELECT array_agg(DISTINCT x::uuid ORDER BY x::uuid) INTO orgs
      FROM jsonb_array_elements_text(p -> 'scope_org_ids') x;
    SELECT jsonb_agg(jsonb_build_object('kind',kind,'ref',ref) ORDER BY kind COLLATE "C", ref)
      INTO entries
      FROM (SELECT DISTINCT kind, ref FROM jsonb_to_recordset(p -> 'entries') e(kind text, ref uuid)) s;
    IF orgs IS NULL OR entries IS NULL
       OR cardinality(orgs) <> jsonb_array_length(p -> 'scope_org_ids')
       OR jsonb_array_length(entries) <> jsonb_array_length(p -> 'entries') THEN
        RETURN NULL;
    END IF;
    RETURN jsonb_build_object('selection','exact-v1','scope_org_ids',orgs,'entries',entries);
EXCEPTION WHEN invalid_text_representation THEN
    RETURN NULL;
END $$;

CREATE OR REPLACE FUNCTION pub.set_release_coverage(
    p_token text, p_release_id uuid, p_coverage_kind text, p_coverage_criteria jsonb DEFAULT '{}'
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_release pub.release%ROWTYPE;
    v_criteria jsonb := p_coverage_criteria;
    v_required uuid[];
    v_declared uuid[];
    v_owners uuid[];
BEGIN
    PERFORM pg_advisory_xact_lock(hashtextextended('pub:release:' || p_release_id::text, 0));
    SELECT * INTO v_release FROM pub.release WHERE id = p_release_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'release_not_found', ERRCODE = '23503';
    END IF;
    v_required := pub.release_required_orgs(p_release_id);
    PERFORM gov.authorize_joint(p_token, 'edit', v_required, 'publication',
        'release', p_release_id::text, v_release.release_key, 'canonical');
    IF v_release.status <> 'draft' THEN
        RAISE EXCEPTION USING MESSAGE = 'release_immutable', ERRCODE = '55000';
    END IF;
    IF p_coverage_kind = 'full' THEN
        IF v_criteria IS DISTINCT FROM '{}'::jsonb THEN
            RAISE EXCEPTION USING MESSAGE = 'full_coverage_criteria_must_be_empty', ERRCODE = '23514';
        END IF;
    ELSIF p_coverage_kind = 'bounded' THEN
        v_criteria := pub._normalize_exact_coverage(v_criteria);
        IF v_criteria IS NULL THEN
            RAISE EXCEPTION USING MESSAGE = 'bounded_coverage_invalid', ERRCODE = '23514';
        END IF;
        v_declared := ARRAY(SELECT x::uuid FROM jsonb_array_elements_text(v_criteria -> 'scope_org_ids') x);
        PERFORM gov.authorize_joint(p_token, 'edit', v_declared, 'publication',
            'release', p_release_id::text, v_release.release_key, 'canonical');
        SELECT array_agg(DISTINCT x ORDER BY x) INTO v_owners
          FROM (
              SELECT v_release.scope_org_id AS x
              UNION ALL
              SELECT owner_id
                FROM jsonb_to_recordset(v_criteria -> 'entries') e(kind text, ref uuid)
                LEFT JOIN LATERAL unnest(pub.entry_owner_orgs(e.kind,e.ref)) owner_id ON true
          ) owners;
        IF v_owners IS DISTINCT FROM v_declared OR EXISTS (
            SELECT FROM unnest(v_declared) x WHERE NOT EXISTS (SELECT FROM core.organization WHERE id=x)
        ) THEN
            RAISE EXCEPTION USING MESSAGE = 'bounded_coverage_scope_mismatch', ERRCODE = '23514';
        END IF;
    ELSE
        RAISE EXCEPTION USING MESSAGE = 'invalid_coverage_kind', ERRCODE = '23514';
    END IF;
    UPDATE pub.release SET coverage_kind = p_coverage_kind, coverage_criteria = v_criteria,
        coverage_declared_at = clock_timestamp() WHERE id = p_release_id;
    RETURN jsonb_build_object('release_id',p_release_id,'coverage_kind',p_coverage_kind,
                              'coverage_criteria',v_criteria);
END $$;

-- Compare actual and expected in both directions in a single join. For a
-- bounded selection also require each member to belong to a current snapshot
-- in its declared scope. Policy, dependency closure and provenance checks
-- remain independent of this comparison and apply equally to both modes.
CREATE OR REPLACE FUNCTION pub._collect_coverage_errors(
    p_release_id uuid, p_policy_key text, p_policy_version text, p_eval_at timestamptz
) RETURNS text[]
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    r pub.release%ROWTYPE;
    evaluated timestamptz := COALESCE(p_eval_at, clock_timestamp());
    scope_ids uuid[];
    errors text[];
    criteria jsonb;
BEGIN
    SELECT * INTO r FROM pub.release WHERE id = p_release_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'release_not_found', ERRCODE = '23503';
    END IF;
    IF r.coverage_kind = 'full' THEN
        IF r.coverage_criteria IS DISTINCT FROM '{}'::jsonb THEN
            RETURN ARRAY['full_coverage_criteria_must_be_empty'];
        END IF;
        scope_ids := ARRAY[r.scope_org_id];
    ELSIF r.coverage_kind = 'bounded' THEN
        criteria := pub._normalize_exact_coverage(r.coverage_criteria);
        IF criteria IS NULL THEN RETURN ARRAY['bounded_coverage_invalid']; END IF;
        scope_ids := ARRAY(SELECT x::uuid FROM jsonb_array_elements_text(criteria -> 'scope_org_ids') x);
        IF scope_ids IS DISTINCT FROM pub._manifest_orgs(p_release_id) THEN
            RETURN ARRAY['bounded_coverage_scope_mismatch'];
        END IF;
    ELSE
        RETURN ARRAY['coverage_undeclared'];
    END IF;
    WITH available AS MATERIALIZED (
        SELECT DISTINCT s.component_kind, s.row_version_ref
          FROM unnest(scope_ids) org CROSS JOIN LATERAL pub._required_full_snapshot(org,evaluated) s
    ), expected AS (
        SELECT * FROM available WHERE r.coverage_kind='full'
        UNION ALL
        SELECT kind, ref FROM jsonb_to_recordset(criteria -> 'entries') t(kind text, ref uuid)
    ), actual AS (
        SELECT component_kind, row_version_ref FROM pub.release_manifest_entry WHERE release_id = p_release_id
    ), differences AS (
        SELECT CASE WHEN a.row_version_ref IS NULL THEN 'missing' ELSE 'unexpected' END AS problem,
               component_kind AS kind, row_version_ref AS ref
          FROM expected e FULL JOIN actual a USING(component_kind,row_version_ref)
         WHERE e.row_version_ref IS NULL OR a.row_version_ref IS NULL
        UNION ALL
        SELECT 'not_current', e.component_kind, e.row_version_ref
          FROM expected e LEFT JOIN available s USING(component_kind,row_version_ref)
         WHERE r.coverage_kind='bounded' AND s.row_version_ref IS NULL
    )
    SELECT COALESCE(array_agg(r.coverage_kind || '_coverage_' || problem || ':' || kind || ':' || ref
                              ORDER BY problem, kind, ref), '{}')
      INTO errors FROM differences;
    RETURN errors || pub._manifest_temporal_errors(p_release_id,evaluated);
END $$;

-- Do not promote 0006 prose to a machine-verified selection. Existing
-- historical activations remain untouched, new activations require exact-v1.
CREATE FUNCTION pub._require_bounded_selection() RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    IF EXISTS (SELECT FROM pub.release WHERE id = NEW.release_id AND coverage_kind = 'bounded'
                AND pub._normalize_exact_coverage(coverage_criteria) IS NULL) THEN
        RAISE EXCEPTION USING MESSAGE = 'bounded_coverage_invalid', ERRCODE = '23514';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER require_bounded_selection BEFORE INSERT ON pub.release_activation
    FOR EACH ROW EXECUTE FUNCTION pub._require_bounded_selection();

CREATE OR REPLACE FUNCTION pub.validate_release(
    p_token text, p_release_id uuid, p_policy_key text, p_policy_version text,
    p_decision_id uuid, p_idempotency_key text DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text;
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
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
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
    v_errors := pub._collect_manifest_errors(p_release_id, p_policy_key, p_policy_version, v_release.scope_org_id);
    v_coverage_errors := pub._collect_coverage_errors(p_release_id, p_policy_key, p_policy_version, v_eval_at);
    v_errors := v_errors || v_coverage_errors;
    v_errors := v_errors || pub._collect_provenance_errors(p_release_id);
    v_coverage_report := jsonb_build_object(
        'status', CASE WHEN cardinality(v_coverage_errors) = 0 THEN 'passed' ELSE 'failed' END,
        'coverage_kind', v_release.coverage_kind,
        'criteria', v_release.coverage_criteria,
        'coverage_contract', '05.1.2',
        'evaluated_at', v_eval_at,
        'required_orgs', to_jsonb(v_orgs),
        'errors', to_jsonb(v_coverage_errors));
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

REVOKE ALL ON FUNCTION pub._require_bounded_selection(), pub._normalize_exact_coverage(jsonb),
    pub._required_full_snapshot(uuid,timestamptz), pub._snapshot_roots(uuid,timestamptz)
    FROM PUBLIC;
