-- One stable evaluation statement. K is a recorded_at cutoff within the
-- visible MVCC snapshot, never a promise to reconstruct arbitrary commit time.
CREATE FUNCTION pub._evaluate(r pub.release,k timestamptz) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path=pg_catalog,pg_temp SET TimeZone='UTC' SET DateStyle='ISO, YMD' AS $$
DECLARE
    v date := pub._day(r.coverage_criteria,r.created_at);
    orgs uuid[];
    errors text[] := '{}';
    criteria jsonb;
    selection_hash text;
    unknowns int;
BEGIN
    IF r.coverage_kind='full' THEN
        IF (r.coverage_criteria-'valid_on') IS DISTINCT FROM '{}'::jsonb THEN
            RETURN jsonb_build_object('errors',ARRAY['full_coverage_criteria_invalid']);
        END IF;
        orgs:=ARRAY[r.scope_org_id];
    ELSIF r.coverage_kind='bounded' THEN
        criteria:=pub._normalize_exact_coverage(r.coverage_criteria);
        IF criteria IS NULL THEN RETURN jsonb_build_object('errors',ARRAY['bounded_coverage_invalid']); END IF;
        orgs:=ARRAY(SELECT x::uuid FROM jsonb_array_elements_text(criteria->'scope_org_ids') x);
        IF orgs IS DISTINCT FROM pub._manifest_orgs(r.id) THEN
            RETURN jsonb_build_object('errors',ARRAY['bounded_coverage_scope_mismatch']);
        END IF;
    ELSE RETURN jsonb_build_object('errors',ARRAY['coverage_undeclared']);
    END IF;
    WITH available AS MATERIALIZED (
        SELECT DISTINCT s.component_kind,s.row_version_ref,s.period_state
          FROM unnest(orgs) org CROSS JOIN LATERAL pub._selection(org,r.channel,v,k) s
    ), expected AS MATERIALIZED (
        SELECT component_kind,row_version_ref FROM available WHERE r.coverage_kind='full'
        UNION ALL
        SELECT kind,ref FROM jsonb_to_recordset(criteria->'entries') t(kind text,ref uuid)
    ), actual AS (
        SELECT component_kind,row_version_ref FROM pub.release_manifest_entry WHERE release_id=r.id
    ), differences AS (
        SELECT CASE WHEN a.row_version_ref IS NULL THEN 'missing' ELSE 'unexpected' END problem,
               component_kind AS kind,row_version_ref AS ref
          FROM expected e FULL JOIN actual a USING(component_kind,row_version_ref)
         WHERE e.row_version_ref IS NULL OR a.row_version_ref IS NULL
        UNION ALL
        SELECT 'not_current',e.component_kind,e.row_version_ref
          FROM expected e LEFT JOIN available s USING(component_kind,row_version_ref)
         WHERE r.coverage_kind='bounded' AND s.row_version_ref IS NULL
        UNION ALL
        SELECT 'ambiguous',e.component_kind,e.row_version_ref
          FROM expected e JOIN available s USING(component_kind,row_version_ref)
         WHERE s.period_state='ambiguous'
    )
    SELECT COALESCE(array_agg(r.coverage_kind||'_coverage_'||problem||':'||kind||':'||ref
                                 ORDER BY problem,kind,ref),'{}'),
           (SELECT prv.json_digest(jsonb_agg(jsonb_build_array(component_kind,row_version_ref)
                      ORDER BY component_kind COLLATE "C",row_version_ref)) FROM expected),
           (SELECT count(*) FROM expected JOIN available USING(component_kind,row_version_ref)
             WHERE period_state='unknown')
      INTO errors,selection_hash,unknowns FROM differences;
    IF r.channel='academic' THEN
        errors:=errors || pub._manifest_temporal_errors(r.id,k);
    END IF;
    RETURN jsonb_build_object('valid_on',v,'selection_digest',selection_hash,
        'unknown_periods',unknowns,'errors',errors,'visibility','statement_snapshot');
END $$;

-- Recompute membership from frozen rows, not from backdated or late commits.
-- Older reports never acquire a new claim of historical completeness.
CREATE FUNCTION pub._proof_errors(v pub.release_validation) RETURNS text[]
LANGUAGE plpgsql STABLE SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    proof jsonb := v.coverage_report;
    selection_hash text;
BEGIN
    IF proof->>'coverage_contract' IS DISTINCT FROM '05.1.3' THEN
        IF proof ? 'seal' OR EXISTS (SELECT FROM pub.release_manifest_entry e
              WHERE e.release_id=v.release_id AND e.writer_zone IS NOT NULL)
        THEN RETURN ARRAY['snapshot_proof_mismatch']; END IF;
        RETURN '{}';
    END IF;
    SELECT prv.json_digest(jsonb_agg(jsonb_build_array(component_kind,row_version_ref)
             ORDER BY component_kind COLLATE "C",row_version_ref))
      INTO selection_hash FROM pub.release_manifest_entry WHERE release_id=v.release_id;
    IF proof->>'seal' IS DISTINCT FROM prv.json_digest(proof-'seal')
       OR proof->>'selection_digest' IS DISTINCT FROM selection_hash
       OR proof->>'manifest_digest' IS DISTINCT FROM v.manifest_digest::text
       OR proof->>'policy' IS DISTINCT FROM v.policy_key
       OR proof->>'policy_version' IS DISTINCT FROM v.policy_version
       OR proof->>'release' IS DISTINCT FROM v.release_id::text
       OR proof->'criteria' IS DISTINCT FROM v.coverage_criteria
       OR proof->'required_orgs' IS DISTINCT FROM to_jsonb(v.required_orgs)
       OR (proof->>'evaluated_at')::timestamptz IS DISTINCT FROM v.evaluated_at
       OR proof->>'status' IS DISTINCT FROM 'passed'
    THEN RETURN ARRAY['snapshot_proof_mismatch']; END IF;
    RETURN '{}';
END $$;

CREATE OR REPLACE FUNCTION pub._collect_coverage_errors(
    p_release_id uuid,p_policy_key text,p_policy_version text,p_eval_at timestamptz
) RETURNS text[] LANGUAGE plpgsql STABLE SET search_path=pg_catalog,pg_temp AS $$
DECLARE r pub.release; v pub.release_validation;
BEGIN
    SELECT * INTO STRICT r FROM pub.release WHERE id=p_release_id;
    IF r.status<>'draft' THEN
        SELECT * INTO v FROM pub.release_validation WHERE release_id=r.id
          AND policy_key=p_policy_key AND policy_version=p_policy_version
          AND validation_status='passed' AND evaluated_at=p_eval_at;
        IF NOT FOUND OR v.coverage_report->>'coverage_contract' IS DISTINCT FROM '05.1.3'
        THEN RETURN ARRAY['historical_selection_unavailable']; END IF;
        RETURN pub._proof_errors(v);
    END IF;
    RETURN ARRAY(SELECT jsonb_array_elements_text(pub._evaluate(r,COALESCE(p_eval_at,clock_timestamp()))->'errors'));
END $$;
REVOKE ALL ON FUNCTION pub._evaluate(pub.release,timestamptz),pub._proof_errors(pub.release_validation) FROM PUBLIC;
