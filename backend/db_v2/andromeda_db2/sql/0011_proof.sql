-- Scalar facts must still pass _collect_provenance_errors. All other
-- canonical fields require an explicit row-evidence policy. Extending a
-- serializer cannot silently assign the weaker evidence class to new data.
CREATE FUNCTION pub._row_fields(kind text) RETURNS text[]
LANGUAGE sql IMMUTABLE SET search_path=pg_catalog,pg_temp AS $$
 SELECT CASE kind
   WHEN 'organization' THEN '{organization_kind,legal_form,official_site}'
   WHEN 'external_organization' THEN '{inn,kpp,ogrn,organization_role,status}'
   WHEN 'org_unit' THEN '{unit_type_code,official_code_status,branch_status,description}'
   WHEN 'campus' THEN '{name_status,address,city,region,coordinates}'
   WHEN 'direction' THEN '{level_code,classifier_entry_id,qualification_label_observed}'
   WHEN 'education_standard' THEN '{version_label,standard_name,document_edition_id,level_code,status}'
   WHEN 'program' THEN '{description}'
   WHEN 'profile' THEN '{program_id,profile_code_status,profile_kind,status}'
   WHEN 'implementation' THEN '{program_id,profile_id,study_form_status,language_status,delivery_mode,duration_months,duration_text,campus_state,standard_id,standard_state,joint_agreement_id}'
   WHEN 'taxonomy_version' THEN '{taxonomy_id,definition_digest,published_at,status}'
   WHEN 'taxonomy_category' THEN '{taxonomy_version_id,name,definition,ordinal,parent_category_id}'
   ELSE '{}'
 END::text[]
$$;

-- Bind the entire row, including optional and structural fields, to its
-- exact observation and effective decision. Counts exclude SQL/JSON nulls.
CREATE FUNCTION pub._basis_proof(rid uuid, frozen_rules jsonb DEFAULT NULL) RETURNS jsonb
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp SET TimeZone='UTC'
 SET DateStyle='ISO, YMD' SET jit=off AS $$
 WITH entries AS MATERIALIZED (
    SELECT e.component_kind AS kind,e.row_version_ref AS ref,e.content_digest AS digest,
           b.observation_id,b.decision_id,b.receipt_fields
      FROM pub.release_manifest_entry e
      LEFT JOIN pub.entry_basis b ON b.kind=e.component_kind AND b.version_id=e.row_version_ref
     WHERE e.release_id=rid
 ), policy AS MATERIALIZED (
    -- Preserve the scalar classification in force at validation. Future
    -- predicate additions still apply to current provenance checks.
    SELECT coalesce(frozen_rules,(
        SELECT jsonb_object_agg(kind,keys) FROM (
            SELECT kind,array_agg(p.field_key ORDER BY p.field_key COLLATE "C") AS keys
              FROM prv.predicate p CROSS JOIN LATERAL unnest(p.applicable_kinds) kind
             WHERE p.field_key IS NOT NULL GROUP BY kind
        ) by_kind
    ),'{}') AS rules
 ), rules AS MATERIALIZED (
    SELECT key AS kind,ARRAY(SELECT jsonb_array_elements_text(value)) AS scalar_keys
      FROM policy CROSS JOIN LATERAL jsonb_each(policy.rules)
 ), fields AS (
    SELECT f.key=ANY(coalesce(r.scalar_keys,'{}')) AS scalar,
           f.key=ANY(pub._row_fields(e.kind)) AS covered
      FROM entries e LEFT JOIN rules r USING(kind)
      CROSS JOIN LATERAL jsonb_each(e.receipt_fields) f
     WHERE f.value<>'null'::jsonb
 )
 SELECT jsonb_build_object(
   'contract','basis-v1','predicates',(SELECT rules FROM policy),
   'bindings', (SELECT prv.json_digest(jsonb_agg(jsonb_build_array(
                   kind,ref,digest,observation_id,decision_id) ORDER BY kind COLLATE "C",ref)) FROM entries),
   'structural_rows',(SELECT count(*) FROM entries WHERE receipt_fields IS NULL),
   'predicate_fields',count(*) FILTER (WHERE scalar),
   'row_fields',count(*) FILTER (WHERE NOT scalar AND covered),
   'unclassified',count(*) FILTER (WHERE NOT scalar AND NOT covered))
 FROM fields
$$;

ALTER FUNCTION pub._evaluate(pub.release,timestamptz) RENAME TO _evaluate_selection;
CREATE FUNCTION pub._evaluate(r pub.release,k timestamptz) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    report jsonb := pub._evaluate_selection(r,k);
    basis jsonb := pub._basis_proof(r.id);
BEGIN
    IF (basis->>'unclassified')::bigint<>0 THEN
        report:=jsonb_set(report,'{errors}',(report->'errors')||'["unclassified_evidence"]'::jsonb);
    END IF;
    RETURN report || jsonb_build_object('evidence',basis,'participation','business-window-v1');
END $$;

-- Existing validation records retain the exact contracts they were issued
-- under. Never manufacture evidence for a historical release.
ALTER FUNCTION pub._proof_errors(pub.release_validation) RENAME TO _selection_errors;
CREATE FUNCTION pub._proof_errors(v pub.release_validation) RETURNS text[]
LANGUAGE plpgsql STABLE SET search_path=pg_catalog,pg_temp AS $$
DECLARE errors text[] := pub._selection_errors(v);
BEGIN
    IF v.coverage_report ? 'evidence'
       AND v.coverage_report->'evidence' IS DISTINCT FROM pub._basis_proof(v.release_id,v.coverage_report#>'{evidence,predicates}')
    THEN RETURN array_append(errors,'snapshot_proof_mismatch'); END IF;
    RETURN errors;
END $$;
REVOKE ALL ON FUNCTION pub._row_fields(text),pub._basis_proof(uuid,jsonb),
 pub._evaluate(pub.release,timestamptz),pub._proof_errors(pub.release_validation) FROM PUBLIC;
