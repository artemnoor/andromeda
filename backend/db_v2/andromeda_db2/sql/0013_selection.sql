-- Compute temporal eligibility over whole histories. The scope filter
-- constrains subject keys only, never individual versions or evidence.
-- Keep one selector for point reads, historical queries and releases.
CREATE TYPE pub._subject_key AS (kind text,subject uuid);
REVOKE ALL ON TYPE pub._subject_key FROM PUBLIC;

CREATE FUNCTION pub._limited_versions(v date,k timestamptz,with_domains boolean,
                                    only_kind text,only_id uuid,subject_keys pub._subject_key[])
RETURNS TABLE(kind text,version_id uuid,entity_id uuid,root_org uuid,channel text,state text)
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp SET jit=off AS $$
 WITH RECURSIVE versions AS MATERIALIZED (
    SELECT a.kind,a.version_id,a.entity_id,a.supersedes_version_id,
           NULL::uuid AS root_org,'academic'::text AS channel,
           pub._period_state(a.valid_from,a.valid_to,a.valid_from_open,a.valid_to_open,v) AS state
      FROM pub.academic_period a
     WHERE (subject_keys IS NULL OR cardinality(subject_keys)>0) AND a.recorded_at<=k
       AND (only_kind IS NULL OR only_kind=a.kind)
       AND (only_id IS NULL OR only_id=a.entity_id)
       AND (subject_keys IS NULL OR (a.kind,a.entity_id) IN (
            SELECT p.kind,p.subject FROM unnest(subject_keys) p
       ))
    UNION ALL
    SELECT d.kind,d.version_id,d.entity_id,d.supersedes_version_id,d.root_org,d.channel,
           pub._period_state(d.valid_from,d.valid_to,d.valid_from_open,d.valid_to_open,v)
      FROM pub.domain_catalog d
     WHERE with_domains AND d.recorded_at<=k AND (only_kind IS NULL OR only_kind=d.kind)
       AND (only_id IS NULL OR only_id=d.entity_id)
 ), displaced(kind,entity_id,ref) AS (
    SELECT x.kind,x.entity_id,x.supersedes_version_id FROM versions x
     WHERE x.state<>'outside' AND x.supersedes_version_id IS NOT NULL
    UNION
    SELECT p.kind,p.entity_id,p.supersedes_version_id
      FROM displaced s JOIN versions p ON p.kind=s.kind AND p.entity_id=s.entity_id AND p.version_id=s.ref
     WHERE p.supersedes_version_id IS NOT NULL
 ), eligible AS (
    SELECT x.*,bool_or(x.state='active') OVER (PARTITION BY x.kind,x.entity_id) AS definite
      FROM versions x
     WHERE x.state<>'outside' AND NOT EXISTS (
         SELECT FROM displaced s WHERE s.kind=x.kind AND s.entity_id=x.entity_id AND s.ref=x.version_id)
 )
 -- Unknown bounds cannot prove applicability against a definite version.
 -- Retain uncertainty when it is the only evidence. Multiple applicable
 -- versions are returned together, never resolved by arbitrary row order.
 SELECT e.kind,e.version_id,e.entity_id,e.root_org,e.channel,e.state
   FROM eligible e WHERE e.state='active' OR NOT e.definite
$$;
REVOKE ALL ON FUNCTION pub._limited_versions FROM PUBLIC;

CREATE OR REPLACE FUNCTION pub._visible_versions(v date,k timestamptz,with_domains boolean,
                                    only_kind text DEFAULT NULL,only_id uuid DEFAULT NULL)
RETURNS TABLE(kind text,version_id uuid,entity_id uuid,root_org uuid,channel text,state text)
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp SET jit=off AS $$
 SELECT * FROM pub._limited_versions(v,k,with_domains,only_kind,only_id,NULL)
$$;

CREATE OR REPLACE FUNCTION pub._academic_scope(org uuid,v date,k timestamptz)
RETURNS TABLE(kind text,subject uuid)
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp SET jit=off AS $$
 WITH RECURSIVE replacements(kind,child,parent,eligible) AS MATERIALIZED (
    -- Editions and names have separate subject IDs. Traverse their explicit
    -- replacement chains without collapsing independent roots or languages.
    SELECT 'taxonomy_version',id,supersedes_id,
           pub._period_state(valid_from,valid_to,valid_from_open,valid_to_open,v)<>'outside'
      FROM cls.taxonomy_version WHERE supersedes_id IS NOT NULL AND recorded_at<=k
    UNION ALL
    SELECT 'designation',id,supersedes_id,
           pub._period_state(valid_from,valid_to,valid_from_open,valid_to_open,v)<>'outside'
      FROM core.entity_designation WHERE supersedes_id IS NOT NULL AND recorded_at<=k
 ), displaced(kind,id) AS (
    SELECT kind,parent FROM replacements WHERE eligible
    UNION
    SELECT r.kind,r.parent FROM replacements r JOIN displaced d ON d.kind=r.kind AND d.id=r.child
 ), programs AS MATERIALIZED (
    SELECT p.id FROM prg.program p JOIN prg.direction d ON p.direction_id=d.id
     WHERE d.organization_id=org
    UNION
    SELECT o.program_id FROM prg.program_owner o
     WHERE o.organization_id=org AND o.recorded_at<=k
       AND pub._period_state(o.valid_from,o.valid_to,o.valid_from_open,o.valid_to_open,v)<>'outside'
 ), agreements AS MATERIALIZED (
    SELECT a.id FROM core.joint_agreement a
     WHERE a.organization_id=org OR a.program_id IN (SELECT id FROM programs)
    UNION
    SELECT p.agreement_id FROM core.joint_agreement_participant p
     WHERE p.participant_organization_id=org AND p.recorded_at<=k
       AND pub._period_state(p.valid_from,p.valid_to,p.valid_from_open,p.valid_to_open,v)<>'outside'
 ), direct_implementations AS MATERIALIZED (
    SELECT i.id FROM prg.implementation i WHERE i.program_id IN (SELECT id FROM programs)
    UNION
    SELECT p.implementation_id FROM prg.implementation_participant p
     WHERE p.organization_id=org AND p.recorded_at<=k AND NOT prg._inherited_role(p.*)
       AND pub._period_state(p.valid_from,p.valid_to,p.valid_from_open,p.valid_to_open,v)<>'outside'
 ), current_agreements AS MATERIALIZED (
    -- Find the subject first, then select among ALL of its versions. The
    -- visible replacement may no longer point to the original agreement.
    SELECT i.entity_id,i.joint_agreement_id
      FROM pub._limited_versions(v,k,false,'implementation',NULL,ARRAY(
         SELECT DISTINCT ('implementation',x.entity_id)::pub._subject_key
           FROM prg.implementation_version x
          WHERE x.joint_agreement_id IS NOT NULL AND x.recorded_at<=k
            AND (x.joint_agreement_id IN (SELECT id FROM agreements)
                 OR x.entity_id IN (SELECT id FROM direct_implementations))
      )) a
      JOIN prg.implementation_version i ON i.version_id=a.version_id
 ), implementations AS MATERIALIZED (
    SELECT id FROM direct_implementations
    UNION
    SELECT entity_id FROM current_agreements WHERE joint_agreement_id IN (SELECT id FROM agreements)
 ), roles AS MATERIALIZED (
    SELECT p.* FROM prg.implementation_participant p
     WHERE p.implementation_id IN (SELECT id FROM implementations)
       AND p.recorded_at<=k
       AND pub._period_state(p.valid_from,p.valid_to,p.valid_from_open,p.valid_to_open,v)<>'outside'
 ), participants AS (
    SELECT p.id FROM roles p WHERE NOT prg._inherited_role(p.*)
    UNION
    SELECT p.id FROM roles p
      JOIN current_agreements i ON i.entity_id=p.implementation_id
      JOIN core.joint_agreement_participant a ON a.agreement_id=i.joint_agreement_id
        AND a.participant_organization_id=p.organization_id AND prg._implementation_role(a.role)=p.role
        AND a.access_scope IS NOT DISTINCT FROM p.access_scope
     WHERE a.recorded_at<=k
       AND pub._period_state(a.valid_from,a.valid_to,a.valid_from_open,a.valid_to_open,v)<>'outside'
       AND (a.id=p.agreement_participant_id OR (
            p.agreement_participant_id IS NULL AND prg._inherited_role(p.*)
            AND NOT EXISTS (SELECT FROM roles n WHERE n.implementation_id=p.implementation_id
                              AND n.agreement_participant_id=a.id)
       ))
 ), campuses AS MATERIALIZED (
    SELECT c.entity_id AS id
      FROM pub._limited_versions(v,k,false,'campus',NULL,ARRAY(
        SELECT DISTINCT ('campus',x.entity_id)::pub._subject_key FROM core.campus_version x
         WHERE x.organization_id=org AND x.recorded_at<=k
      )) a
      JOIN core.campus_version c ON c.version_id=a.version_id
     WHERE c.organization_id=org
    UNION
    SELECT c.campus_id FROM core.campus_organization c
     WHERE org IN (c.organization_id,c.target_organization_id) AND c.recorded_at<=k
       AND pub._period_state(c.valid_from,c.valid_to,c.valid_from_open,c.valid_to_open,v)<>'outside'
 ), catalogs AS MATERIALIZED (
    SELECT t.id FROM cls.taxonomy_version t JOIN cls.taxonomy a ON t.taxonomy_id=a.id
     WHERE org IN (t.organization_id,a.organization_id) AND t.recorded_at<=k
       AND NOT EXISTS (SELECT FROM displaced d WHERE d.kind='taxonomy_version' AND d.id=t.id)
 ), subjects(kind,id) AS MATERIALIZED (
    SELECT 'organization',org
    UNION ALL SELECT 'external_organization',id FROM core.external_organization WHERE organization_id=org
    UNION ALL SELECT 'org_unit',id FROM core.org_unit WHERE organization_id=org
    UNION ALL SELECT 'direction',id FROM prg.direction WHERE organization_id=org
    UNION ALL SELECT 'education_standard',id FROM prg.education_standard WHERE organization_id=org
    UNION ALL SELECT 'campus',id FROM campuses
    UNION ALL SELECT 'program',id FROM programs
    UNION ALL SELECT 'profile',id FROM prg.profile WHERE program_id IN (SELECT id FROM programs)
    UNION ALL SELECT 'implementation',id FROM implementations
    UNION ALL SELECT 'joint_agreement',id FROM agreements
    UNION ALL SELECT 'taxonomy_version',id FROM catalogs
    UNION ALL SELECT 'taxonomy_category',id FROM cls.taxonomy_category
              WHERE taxonomy_version_id IN (SELECT id FROM catalogs)
 )
 SELECT kind,id FROM subjects
 -- A current participant may have joined after the document was
 -- signed. Include the organization independently of frozen signer edges.
 UNION ALL SELECT 'organization',p.participant_organization_id FROM core.joint_agreement_participant p
    WHERE p.agreement_id IN (SELECT id FROM agreements) AND p.recorded_at<=k
      AND pub._period_state(p.valid_from,p.valid_to,p.valid_from_open,p.valid_to_open,v)<>'outside'
 UNION ALL SELECT 'organization',c.target_organization_id FROM core.campus_organization c
    WHERE c.campus_id IN (SELECT id FROM campuses) AND c.recorded_at<=k
      AND pub._period_state(c.valid_from,c.valid_to,c.valid_from_open,c.valid_to_open,v)<>'outside'
 UNION ALL SELECT 'designation',d.id FROM core.entity_designation d
    WHERE d.status<>'historical'
      AND NOT EXISTS (SELECT FROM displaced x WHERE x.kind='designation' AND x.id=d.id)
      AND (d.organization_id=org OR (d.subject_kind,d.subject_id) IN (SELECT kind,id FROM subjects))
 UNION ALL SELECT 'org_relation',r.id FROM core.org_relation r
    WHERE (r.retracted_at IS NULL OR r.retracted_at>k)
      AND (r.organization_id=org OR (r.from_kind,r.from_id) IN (SELECT kind,id FROM subjects)
         OR (r.to_kind,r.to_id) IN (SELECT kind,id FROM subjects))
 UNION ALL SELECT 'program_owner',id FROM prg.program_owner WHERE program_id IN (SELECT id FROM programs)
 UNION ALL SELECT 'program_unit',id FROM prg.program_unit WHERE program_id IN (SELECT id FROM programs)
 UNION ALL SELECT 'implementation_unit',id FROM prg.implementation_unit
    WHERE implementation_id IN (SELECT id FROM implementations)
 UNION ALL SELECT 'implementation_campus',id FROM prg.implementation_campus
    WHERE implementation_id IN (SELECT id FROM implementations)
 UNION ALL SELECT 'implementation_participant',id FROM participants
 UNION ALL SELECT 'program_relation',id FROM prg.program_relation
    WHERE organization_id=org OR source_program_id IN (SELECT id FROM programs)
       OR target_program_id IN (SELECT id FROM programs)
 UNION ALL SELECT 'classifier_entry',id FROM prg.classifier_entry
    WHERE organization_id=org OR standard_id IN (SELECT id FROM prg.education_standard WHERE organization_id=org)
$$;

-- Most academic snapshots are closed within their roots. In that case
-- avoid evaluating periods in every other school. If an edge leaves the
-- initial set, start the usual recursive search at the missing subjects.
-- For other channels, use the full catalog and follow only reached edges.
-- Keep duplicates of invalid manual projections visible as ambiguities.
CREATE OR REPLACE FUNCTION pub._selection(org uuid,ch text,v date,k timestamptz)
RETURNS TABLE(component_kind text,row_version_ref uuid,entity_id uuid,period_state text)
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp SET jit=off AS $$
 WITH RECURSIVE direct AS MATERIALIZED (
    SELECT * FROM pub._limited_versions(v,k,false,NULL,NULL,ARRAY(
       SELECT (a.kind,a.subject)::pub._subject_key FROM pub._academic_scope(org,v,k) a
    ))
     WHERE ch='academic' AND org IS NOT NULL
 ), outside(kind,subject) AS MATERIALIZED (
    SELECT edge.ref_kind,edge.ref_id FROM direct c
     CROSS JOIN LATERAL pub.entry_references(c.kind,c.version_id) edge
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
