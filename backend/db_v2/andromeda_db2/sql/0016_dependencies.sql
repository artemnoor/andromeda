-- Single source of academic references for a point lookup and for a batch.
-- Each output retains the exact originating version. A missing mandatory
-- reference is kept, so that a broken edge cannot turn into an empty set.
CREATE FUNCTION pub._academic_edge_batch(p_kind text, p_refs uuid[])
RETURNS TABLE(source_ref uuid, ref_kind text, ref_id uuid)
-- Internal callers pass a set of distinct version keys for one kind.
-- The common use is still the single-version adapter. Avoid replanning
-- UNNEST + typed joins for each such call. This setting stays local to
-- these indexed lookups. The recursive query keeps its own plan.
LANGUAGE plpgsql STABLE ROWS 4
SET search_path = pg_catalog, pg_temp
SET plan_cache_mode = force_generic_plan AS $$
BEGIN
    IF p_kind IN ('organization','external_organization','taxonomy_version','education_standard') THEN
        RETURN;
    ELSIF p_kind = 'campus' THEN
        RETURN QUERY
        SELECT k,'organization'::text,v.organization_id
          FROM unnest(p_refs) k LEFT JOIN core.campus_version v ON v.version_id=k;
    ELSIF p_kind = 'org_unit' THEN
        RETURN QUERY
        SELECT k,'organization'::text,v.organization_id
          FROM unnest(p_refs) k LEFT JOIN core.org_unit_version v ON v.version_id=k;
    ELSIF p_kind = 'direction' THEN
        RETURN QUERY
        SELECT k,e.kind,e.id
          FROM unnest(p_refs) k LEFT JOIN prg.direction_version v ON v.version_id=k
         CROSS JOIN LATERAL (VALUES ('organization',v.organization_id),
                                    ('classifier_entry',v.classifier_entry_id)) e(kind,id)
         WHERE e.kind='organization' OR e.id IS NOT NULL;
    ELSIF p_kind = 'program' THEN
        RETURN QUERY
        SELECT k,'direction'::text,p.direction_id
          FROM unnest(p_refs) k LEFT JOIN prg.program_version v ON v.version_id=k
          LEFT JOIN prg.program p ON p.id=v.entity_id;
    ELSIF p_kind = 'profile' THEN
        RETURN QUERY
        SELECT k,'program'::text,p.program_id
          FROM unnest(p_refs) k LEFT JOIN prg.profile_version v ON v.version_id=k
          LEFT JOIN prg.profile p ON p.id=v.entity_id;
    ELSIF p_kind = 'implementation' THEN
        RETURN QUERY
        SELECT k,e.kind,e.id
          FROM unnest(p_refs) k LEFT JOIN prg.implementation_version v ON v.version_id=k
         CROSS JOIN LATERAL (VALUES ('program',v.program_id), ('profile',v.profile_id),
                                    ('education_standard',v.standard_id),
                                    ('joint_agreement',v.joint_agreement_id)) e(kind,id)
         WHERE e.kind='program' OR e.id IS NOT NULL;
    ELSIF p_kind = 'taxonomy_category' THEN
        RETURN QUERY
        SELECT k,e.kind,e.id
          FROM unnest(p_refs) k LEFT JOIN cls.taxonomy_category c ON c.id=k
         CROSS JOIN LATERAL (VALUES ('taxonomy_version',c.taxonomy_version_id),
                                    ('taxonomy_category',c.parent_category_id)) e(kind,id)
         WHERE e.kind='taxonomy_version' OR e.id IS NOT NULL;
    ELSIF p_kind = 'designation' THEN
        RETURN QUERY
        SELECT d.id,d.subject_kind,d.subject_id
          FROM core.entity_designation d
         WHERE d.id=ANY(p_refs) AND d.subject_kind IN
            ('organization','org_unit','direction','program','profile',
             'implementation','campus','external_organization');
    ELSIF p_kind = 'org_relation' THEN
        RETURN QUERY
        SELECT k,e.kind,e.id
          FROM unnest(p_refs) k LEFT JOIN core.org_relation r ON r.id=k
         CROSS JOIN LATERAL (VALUES (r.from_kind,r.from_id,true),
                                    (r.to_kind,r.to_id,false)) e(kind,id,required)
         WHERE e.required OR e.id IS NOT NULL;
    ELSIF p_kind = 'program_owner' THEN
        RETURN QUERY
        SELECT k,e.kind,e.id
          FROM unnest(p_refs) k LEFT JOIN prg.program_owner r ON r.id=k
         CROSS JOIN LATERAL (VALUES ('program',r.program_id),
                                    ('organization',r.organization_id)) e(kind,id);
    ELSIF p_kind = 'program_unit' THEN
        RETURN QUERY
        SELECT k,e.kind,e.id
          FROM unnest(p_refs) k LEFT JOIN prg.program_unit r ON r.id=k
         CROSS JOIN LATERAL (VALUES ('program',r.program_id),
                                    ('org_unit',r.org_unit_id)) e(kind,id);
    ELSIF p_kind = 'implementation_unit' THEN
        RETURN QUERY
        SELECT k,e.kind,e.id
          FROM unnest(p_refs) k LEFT JOIN prg.implementation_unit r ON r.id=k
         CROSS JOIN LATERAL (VALUES ('implementation',r.implementation_id),
                                    ('org_unit',r.org_unit_id)) e(kind,id);
    ELSIF p_kind = 'implementation_campus' THEN
        RETURN QUERY
        SELECT k,e.kind,e.id
          FROM unnest(p_refs) k LEFT JOIN prg.implementation_campus r ON r.id=k
         CROSS JOIN LATERAL (VALUES ('implementation',r.implementation_id),
                                    ('campus',r.campus_id)) e(kind,id);
    ELSIF p_kind = 'implementation_participant' THEN
        RETURN QUERY
        SELECT k,e.kind,e.id
          FROM unnest(p_refs) k LEFT JOIN prg.implementation_participant r ON r.id=k
         CROSS JOIN LATERAL (VALUES ('implementation',r.implementation_id),
                                    ('organization',r.organization_id)) e(kind,id);
    ELSIF p_kind = 'program_relation' THEN
        RETURN QUERY
        SELECT k,e.kind,e.id
          FROM unnest(p_refs) k LEFT JOIN prg.program_relation r ON r.id=k
         CROSS JOIN LATERAL (VALUES ('program',r.source_program_id),
                                    ('program',r.target_program_id)) e(kind,id);
    ELSIF p_kind = 'joint_agreement' THEN
        IF EXISTS (SELECT FROM unnest(p_refs) k
                    WHERE NOT EXISTS (SELECT FROM core.joint_agreement_version v WHERE v.version_id=k)) THEN
            RAISE EXCEPTION USING MESSAGE='canonical_entry_missing', ERRCODE='23503';
        END IF;
        -- A signature added later must never change a historical version.
        RETURN QUERY
        WITH scope AS MATERIALIZED (
            SELECT v.version_id, v.entity_id, v.recorded_at, a.program_id, a.organization_id
              FROM core.joint_agreement_version v
              JOIN core.joint_agreement a ON a.id=v.entity_id
             WHERE v.version_id=ANY(p_refs)
        )
        SELECT s.version_id,'program'::text,s.program_id FROM scope s
        UNION SELECT s.version_id,'organization'::text,s.organization_id FROM scope s
        UNION SELECT s.version_id,'organization'::text,p.participant_organization_id
          FROM scope s JOIN core.joint_agreement_participant p ON p.agreement_id=s.entity_id
         WHERE p.recorded_at<=s.recorded_at;
    ELSIF p_kind = 'classifier_entry' THEN
        RETURN QUERY
        SELECT c.id,'education_standard'::text,c.standard_id
          FROM prg.classifier_entry c WHERE c.id=ANY(p_refs) AND c.standard_id IS NOT NULL;
    ELSE
        RAISE EXCEPTION USING MESSAGE='manifest_unknown_component', ERRCODE='22023';
    END IF;
END $$;
REVOKE ALL ON FUNCTION pub._academic_edge_batch(text,uuid[]) FROM PUBLIC;

-- Parse and bind both small SQL wrappers at migration time. The
-- underlying readers retain explicit search paths and invoker rights.
CREATE OR REPLACE FUNCTION pub._academic_edges(p_kind text, p_ref uuid)
RETURNS TABLE(ref_kind text, ref_id uuid)
LANGUAGE sql STABLE ROWS 4
BEGIN ATOMIC
    SELECT e.ref_kind,e.ref_id FROM pub._academic_edge_batch(p_kind, ARRAY[p_ref]) e;
END;

CREATE FUNCTION pub._domain_edges(p_kind text, p_ref uuid)
RETURNS TABLE(ref_kind text, ref_id uuid)
LANGUAGE sql STABLE ROWS 4 SET search_path = pg_catalog, pg_temp AS $$
    SELECT DISTINCT d.kind,d.id FROM
        jsonb_to_recordset((pub._domain_row(p_kind,p_ref)).dependencies) d(kind text,id uuid)
$$;
REVOKE ALL ON FUNCTION pub._domain_edges(text,uuid) FROM PUBLIC;

-- Keep domain dispatch separate. The domain reader still validates
-- the typed projection even for a revision with no outgoing references.
CREATE OR REPLACE FUNCTION pub.entry_references(p_kind text, p_ref uuid)
RETURNS TABLE(ref_kind text, ref_id uuid)
LANGUAGE sql STABLE ROWS 4
BEGIN ATOMIC
    SELECT e.ref_kind,e.ref_id FROM pub._academic_edges(p_kind, p_ref) e
     WHERE left(p_kind,4) IS DISTINCT FROM 'ext_'
    UNION ALL
    SELECT d.ref_kind,d.ref_id FROM pub._domain_edges(p_kind,p_ref) d
     WHERE left(p_kind,4) = 'ext_';
END;

-- The direct set contains only academic rows. Resolve its references in
-- groups, not once per row. Preserve all original candidates (including
-- ambiguous ones). The recursive frontier still follows cross-domain
-- edges through the point adapter, and does not expand unrelated roots.
CREATE OR REPLACE FUNCTION pub._selection(org uuid,ch text,v date,k timestamptz)
RETURNS TABLE(component_kind text,row_version_ref uuid,entity_id uuid,period_state text)
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp SET jit=off AS $$
 WITH RECURSIVE direct AS MATERIALIZED (
    SELECT * FROM pub._limited_versions(v,k,false,NULL,NULL,ARRAY(
       SELECT (a.kind,a.subject)::pub._subject_key FROM pub._academic_scope(org,v,k) a
    ))
     WHERE ch='academic' AND org IS NOT NULL
 ), outside(kind,subject) AS MATERIALIZED (
    SELECT edge.ref_kind,edge.ref_id
      FROM (SELECT c.kind,array_agg(DISTINCT c.version_id) AS ids FROM direct c GROUP BY c.kind) batches
     CROSS JOIN LATERAL pub._academic_edge_batch(batches.kind,batches.ids) edge
    EXCEPT SELECT c.kind,c.entity_id FROM direct c
 ), candidates AS MATERIALIZED (
    SELECT * FROM pub._visible_versions(v,k,ch<>'academic')
     WHERE ch<>'academic' OR EXISTS (SELECT FROM outside)
 ), roots AS (
    SELECT c.kind,c.version_id FROM candidates c JOIN outside a
        ON c.kind=a.kind AND c.entity_id=a.subject
    UNION ALL SELECT c.kind,c.version_id FROM candidates c WHERE c.root_org=org AND c.channel=ch
 ), reachable(kind,ref) AS (
    SELECT kind,version_id FROM roots
    UNION
    SELECT c.kind,c.version_id FROM reachable r
     CROSS JOIN LATERAL pub.entry_references(r.kind,r.ref) edge
     JOIN candidates c ON c.kind=edge.ref_kind AND c.entity_id=edge.ref_id
 ), chosen AS (
    SELECT c.kind,c.version_id,c.entity_id,c.state FROM direct c
    UNION ALL
    SELECT c.kind,c.version_id,c.entity_id,c.state
      FROM reachable r JOIN candidates c ON c.kind=r.kind AND c.version_id=r.ref
     WHERE NOT EXISTS (SELECT FROM direct a WHERE a.kind=c.kind AND a.version_id=c.version_id)
 )
 SELECT c.kind,c.version_id,c.entity_id,
        CASE WHEN count(*) OVER (PARTITION BY c.kind,c.entity_id)>1 THEN 'ambiguous' ELSE c.state END
   FROM chosen c
$$;
