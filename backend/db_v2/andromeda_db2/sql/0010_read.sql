-- OFFSET 0 keeps the lateral serializer as a single evaluation per row,
-- reused for the entity id and the JSON payload.
CREATE OR REPLACE FUNCTION pub._release_payload(p_release_id uuid) RETURNS jsonb
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT jsonb_build_object(
        'id', r.id, 'scope_org_id', r.scope_org_id, 'channel', r.channel,
        'release_key', r.release_key, 'status', r.status,
        'manifest_digest', r.manifest_digest,
        'source_bundle_digest', r.source_bundle_digest,
        'created_at', r.created_at, 'validated_at', r.validated_at,
        'coverage_kind', r.coverage_kind,
        'coverage_criteria', r.coverage_criteria,
        'coverage', jsonb_build_object(
            'kind', r.coverage_kind,
            'criteria', r.coverage_criteria,
            'declared', r.coverage_kind IN ('full','bounded')),
        'coverage_report', (SELECT v.coverage_report FROM pub.release_validation v
                             WHERE v.release_id = r.id AND v.validation_status = 'passed'
                             ORDER BY v.validated_at DESC, v.id DESC LIMIT 1),
        'entries', COALESCE((
            SELECT jsonb_agg(jsonb_build_object(
                'component_kind', e.component_kind, 'row_version_ref', e.row_version_ref,
                'entity_id', (c.canonical ->> 'entity_id')::uuid,
                'content_digest', e.content_digest,
                'canonicalization_version', e.canonicalization_version, 'writer_zone',e.writer_zone,
                'canonical', c.canonical)
                ORDER BY e.component_kind, e.row_version_ref)
            FROM pub.release_manifest_entry e
            CROSS JOIN LATERAL (SELECT pub._entry_content(e) AS canonical OFFSET 0) c
            WHERE e.release_id = r.id), '[]'::jsonb))
      FROM pub.release r WHERE r.id = p_release_id
$$;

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
        'coverage_verified', v_coverage, 'integrity_verified', v_integrity,
        'canonicalization_versions', v_versions);
END $$;

-- Preview is an editor operation. Require release scope as well as each
-- entry's scope before returning any identifiers, including partner IDs.
CREATE FUNCTION pub.plan_full_release(p_token text,p_release_id uuid)
RETURNS TABLE(component_kind text,row_version_ref uuid,period_state text)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE r pub.release; x record; owners uuid[];
BEGIN
    SELECT * INTO STRICT r FROM pub.release WHERE id=p_release_id;
    PERFORM gov.authorize_joint(p_token,'edit',pub.release_required_orgs(r.id),
         'publication','release',r.id::text,r.release_key,'canonical');
    IF r.status<>'draft' OR r.coverage_kind<>'full' THEN
        RAISE EXCEPTION 'full_draft_required' USING ERRCODE='23514';
    END IF;
    FOR x IN SELECT * FROM pub._selection(r.scope_org_id,r.channel,
              pub._day(r.coverage_criteria,r.created_at),statement_timestamp()) s
              ORDER BY s.component_kind,s.row_version_ref
    LOOP
        owners:=pub.entry_owner_orgs(x.component_kind,x.row_version_ref);
        PERFORM gov.authorize_joint(p_token,'edit',owners,'publication','release_entry',
            x.component_kind||':'||x.row_version_ref::text,r.release_key,'canonical');
        component_kind:=x.component_kind;
        row_version_ref:=x.row_version_ref;
        period_state:=x.period_state;
        RETURN NEXT;
    END LOOP;
END $$;
REVOKE ALL ON FUNCTION pub.plan_full_release(text,uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pub.plan_full_release(text,uuid) TO andromeda_db2_editor;
