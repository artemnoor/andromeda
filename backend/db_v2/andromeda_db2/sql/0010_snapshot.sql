-- valid_from/to represent business time. Unknown bounds cannot prove activity.
-- An uncertain observation is publishable as such unless a known bound excludes
-- it. Conflicting candidates for a subject block even a bounded selection.
CREATE FUNCTION pub._period_state(lo date,hi date,lo_open boolean,hi_open boolean,v date)
RETURNS text LANGUAGE sql IMMUTABLE AS $$
 SELECT CASE WHEN v IS NULL OR lo>v OR hi<=v THEN 'outside'
             WHEN (lo IS NULL AND NOT lo_open) OR (hi IS NULL AND NOT hi_open) THEN 'unknown'
             ELSE 'active' END
$$;

CREATE FUNCTION pub._selection(org uuid,ch text,v date,k timestamptz)
RETURNS TABLE(component_kind text,row_version_ref uuid,entity_id uuid,period_state text)
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
 WITH RECURSIVE versions AS MATERIALIZED (
    SELECT a.kind,a.version_id,a.entity_id,a.recorded_at,a.supersedes_version_id,
           a.valid_from,a.valid_to,a.valid_from_open,a.valid_to_open,NULL::uuid AS root_org FROM pub.academic_period a
     WHERE ch='academic' AND a.recorded_at<=k
    UNION ALL
    SELECT d.kind,d.version_id,d.entity_id,d.recorded_at,d.supersedes_version_id,
           d.valid_from,d.valid_to,d.valid_from_open,d.valid_to_open,d.root_org
      FROM pub.domain_revision d WHERE ch<>'academic' AND d.channel=ch AND d.recorded_at<=k
 ), candidates AS MATERIALIZED (
    SELECT x.kind,x.version_id,x.entity_id,x.root_org,
           pub._period_state(x.valid_from,x.valid_to,x.valid_from_open,x.valid_to_open,v) AS state
      FROM versions x
     WHERE (x.valid_from IS NULL OR x.valid_from<=v) AND (x.valid_to IS NULL OR v<x.valid_to)
       AND NOT EXISTS (SELECT FROM versions s WHERE s.kind=x.kind AND s.entity_id=x.entity_id
                          AND s.supersedes_version_id=x.version_id)
 ), roots AS (
    SELECT a.component_kind,a.row_version_ref FROM pub._snapshot_roots(org,k) a WHERE ch='academic'
    UNION ALL
    SELECT kind,version_id FROM candidates WHERE root_org=org
 ), reachable(kind,ref) AS (
    SELECT c.kind,c.version_id FROM roots r JOIN candidates c
      ON c.kind=r.component_kind AND c.version_id=r.row_version_ref
    UNION
    SELECT c.kind,c.version_id FROM reachable r
     CROSS JOIN LATERAL pub.entry_references(r.kind,r.ref) edge
     JOIN candidates c ON c.kind=edge.ref_kind AND c.entity_id=edge.ref_id
 )
 SELECT c.kind,c.version_id,c.entity_id,
        CASE WHEN count(*) OVER (PARTITION BY c.kind,c.entity_id)>1 THEN 'ambiguous' ELSE c.state END
   FROM reachable r JOIN candidates c ON c.kind=r.kind AND c.version_id=r.ref
$$;

CREATE OR REPLACE FUNCTION pub._required_full_snapshot(p_scope_org uuid,p_eval_at timestamptz)
RETURNS TABLE(component_kind text,row_version_ref uuid)
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
 SELECT component_kind,row_version_ref FROM pub._selection(
    p_scope_org,'academic',(p_eval_at AT TIME ZONE 'UTC')::date,p_eval_at)
$$;

-- Criterion dates are independent of session timezone / DateStyle.
CREATE FUNCTION pub._day(criteria jsonb,fallback timestamptz) RETURNS date
LANGUAGE plpgsql STABLE SET search_path=pg_catalog,pg_temp SET DateStyle='ISO, YMD' AS $$
DECLARE day text := criteria->>'valid_on';
BEGIN
    IF NOT (criteria ? 'valid_on') THEN RETURN (fallback AT TIME ZONE 'UTC')::date; END IF;
    IF day IS NULL OR day !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' THEN
        RAISE EXCEPTION 'invalid_business_date' USING ERRCODE='23514';
    END IF;
    RETURN day::date;
EXCEPTION WHEN datetime_field_overflow OR invalid_datetime_format THEN
    RAISE EXCEPTION 'invalid_business_date' USING ERRCODE='23514';
END $$;

ALTER FUNCTION pub._normalize_exact_coverage(jsonb) RENAME TO _exact_members;
CREATE FUNCTION pub._normalize_exact_coverage(p jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE STRICT SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    IF jsonb_typeof(p)<>'object' THEN RETURN NULL; END IF;
    IF p ? 'valid_on' THEN
       PERFORM pub._day(p,NULL);
       RETURN pub._exact_members(p-'valid_on') || jsonb_build_object('valid_on',p->>'valid_on');
    END IF;
    RETURN pub._exact_members(p);
END $$;

-- Existing full {} and exact-v1 retain their shape. Date is also part of
-- validation idempotency via coverage_criteria.
ALTER FUNCTION pub.set_release_coverage(text,uuid,text,jsonb) RENAME TO _set_members;
REVOKE ALL ON FUNCTION pub._set_members(text,uuid,text,jsonb) FROM PUBLIC,andromeda_db2_editor;
CREATE FUNCTION pub.set_release_coverage(p_token text,p_release_id uuid,p_coverage_kind text,
    p_coverage_criteria jsonb DEFAULT '{}') RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE result jsonb;
BEGIN
    IF p_coverage_kind='full' AND jsonb_typeof(p_coverage_criteria)='object'
       AND p_coverage_criteria ? 'valid_on' THEN
        result:=pub._set_members(p_token,p_release_id,'full',p_coverage_criteria-'valid_on');
        PERFORM pub._day(p_coverage_criteria,NULL);
        UPDATE pub.release SET coverage_criteria=p_coverage_criteria WHERE id=p_release_id;
        RETURN result || jsonb_build_object('coverage_criteria',p_coverage_criteria);
    END IF;
    RETURN pub._set_members(p_token,p_release_id,p_coverage_kind,p_coverage_criteria);
END $$;

-- The only public writer normalizes the entire set once. Read the stored
-- organization array on each entry, still authorize every organization.
-- Preserve the fallback for historical free-form declarations.
CREATE OR REPLACE FUNCTION pub._draft_orgs(r pub.release) RETURNS uuid[]
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
 SELECT ARRAY(
    SELECT organization_id FROM pub.release_contributor WHERE release_id=r.id
    UNION
    SELECT x::uuid FROM jsonb_array_elements_text(
        CASE WHEN r.coverage_kind='bounded' AND r.coverage_criteria->>'selection'='exact-v1'
              THEN r.coverage_criteria->'scope_org_ids' END) x
    ORDER BY 1)
$$;

REVOKE ALL ON FUNCTION pub._period_state(date,date,boolean,boolean,date),pub._day(jsonb,timestamptz),
 pub._selection(uuid,text,date,timestamptz),pub._normalize_exact_coverage(jsonb),
 pub.set_release_coverage(text,uuid,text,jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pub.set_release_coverage(text,uuid,text,jsonb) TO andromeda_db2_editor;

CREATE OR REPLACE FUNCTION pub._manifest_temporal_errors(p_release_id uuid, p_eval_at timestamptz)
RETURNS text[]
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_errors text[] := '{}';
    v_part text[];
BEGIN
    -- Program version vs its current direction version.
    SELECT array_agg(DISTINCT 'manifest_temporal_incompatibility:program:' || e.row_version_ref::text)
      INTO v_part
      FROM pub.release_manifest_entry e
      JOIN prg.program_version pv ON pv.version_id = e.row_version_ref
      JOIN prg.program p ON p.id = pv.entity_id
      JOIN pub.release_manifest_entry de
        ON de.release_id = p_release_id AND de.component_kind = 'direction'
      JOIN prv.version_catalog dvc
        ON dvc.kind = 'direction' AND dvc.version_id = de.row_version_ref AND dvc.entity_id = p.direction_id
      JOIN prg.direction_version dd ON dd.version_id = de.row_version_ref
     WHERE e.release_id = p_release_id AND e.component_kind = 'program'
       AND (
         (pv.first_admission_year IS NOT NULL AND dd.valid_to IS NOT NULL
          AND dd.valid_to <= make_date(pv.first_admission_year, 1, 1))
         OR (dd.status = 'closed' AND pv.status = 'active')
         OR (pv.valid_from IS NOT NULL AND pv.valid_to IS NOT NULL
             AND dd.valid_from IS NOT NULL AND dd.valid_to IS NOT NULL
             AND NOT (daterange(pv.valid_from, pv.valid_to, '[)')
                      && daterange(dd.valid_from, dd.valid_to, '[)')))
       );
    v_errors := v_errors || COALESCE(v_part, '{}');

    -- Implementation version vs program/direction/profile selected in the manifest.
    SELECT array_agg(DISTINCT 'manifest_temporal_incompatibility:implementation:' || e.row_version_ref::text)
      INTO v_part
      FROM pub.release_manifest_entry e
      JOIN prg.implementation_version iv ON iv.version_id = e.row_version_ref
      JOIN prg.program p ON p.id=iv.program_id
      JOIN prg.program_version pv ON pv.entity_id=p.id
        AND EXISTS (SELECT FROM pub.release_manifest_entry pe
                     WHERE pe.release_id=e.release_id AND pe.component_kind='program'
                       AND pe.row_version_ref=pv.version_id)
      LEFT JOIN prg.direction_version dd ON dd.entity_id=p.direction_id
        AND EXISTS (SELECT FROM pub.release_manifest_entry de
                     WHERE de.release_id=e.release_id AND de.component_kind='direction'
                       AND de.row_version_ref=dd.version_id)
      LEFT JOIN prg.profile_version pfv ON pfv.entity_id=iv.profile_id
        AND EXISTS (SELECT FROM pub.release_manifest_entry pfe
                     WHERE pfe.release_id=e.release_id AND pfe.component_kind='profile'
                       AND pfe.row_version_ref=pfv.version_id)
     WHERE e.release_id = p_release_id AND e.component_kind = 'implementation'
       AND (
         (dd.version_id IS NOT NULL AND dd.valid_to IS NOT NULL
          AND dd.valid_to <= make_date(iv.admission_year, 1, 1))
         OR (pv.version_id IS NOT NULL AND pv.valid_to IS NOT NULL
             AND pv.valid_to <= make_date(iv.admission_year, 1, 1))
         OR (iv.status = 'active' AND pv.status = 'closed')
         OR (pv.version_id IS NOT NULL AND iv.valid_from IS NOT NULL AND iv.valid_to IS NOT NULL
             AND pv.valid_from IS NOT NULL AND pv.valid_to IS NOT NULL
             AND NOT (daterange(iv.valid_from, iv.valid_to, '[)')
                      && daterange(pv.valid_from, pv.valid_to, '[)')))
         OR (pfv.version_id IS NOT NULL AND iv.valid_from IS NOT NULL AND iv.valid_to IS NOT NULL
             AND pfv.valid_from IS NOT NULL AND pfv.valid_to IS NOT NULL
             AND NOT (daterange(iv.valid_from, iv.valid_to, '[)')
                      && daterange(pfv.valid_from, pfv.valid_to, '[)')))
       );
    v_errors := v_errors || COALESCE(v_part, '{}');

    -- Joint implementation requires an active, documented agreement entry in the manifest.
    SELECT array_agg(DISTINCT 'manifest_joint_agreement_unready:' || e.row_version_ref::text)
      INTO v_part
      FROM pub.release_manifest_entry e
      JOIN prg.implementation_version iv ON iv.version_id = e.row_version_ref
     WHERE e.release_id = p_release_id AND e.component_kind = 'implementation'
       AND iv.joint_agreement_id IS NOT NULL
       AND NOT EXISTS (
           SELECT 1 FROM pub.release_manifest_entry je
           JOIN core.joint_agreement_version jav ON jav.version_id = je.row_version_ref
           WHERE je.release_id = p_release_id AND je.component_kind = 'joint_agreement'
             AND jav.entity_id = iv.joint_agreement_id
             AND jav.status = 'active' AND jav.document_edition_id IS NOT NULL
       );
    v_errors := v_errors || COALESCE(v_part, '{}');

    -- Version entry must not be recorded after the declared evaluation point.
    SELECT array_agg(DISTINCT 'manifest_version_not_visible:' || e.component_kind || ':' || e.row_version_ref::text)
      INTO v_part
      FROM pub.release_manifest_entry e
      JOIN prv.version_catalog vc ON vc.kind = e.component_kind AND vc.version_id = e.row_version_ref
     WHERE e.release_id = p_release_id
       AND vc.recorded_at > p_eval_at;
    v_errors := v_errors || COALESCE(v_part, '{}');
    RETURN v_errors;
END $$;
