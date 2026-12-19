-- Manual projections and typed payloads share the same publication contract.
-- Validate the adapter boundary before serializing or traversing its edges.
CREATE OR REPLACE FUNCTION pub._domain_row(k text,ref uuid) RETURNS pub.domain_revision
LANGUAGE plpgsql STABLE SET search_path=pg_catalog,pg_temp SET TimeZone='UTC'
 SET DateStyle='ISO, YMD' AS $$
DECLARE d pub.domain_revision;
BEGIN
    SELECT * INTO STRICT d FROM pub.domain_catalog WHERE kind=k AND version_id=ref;
    IF k !~ '^ext_[a-z][a-z0-9_]*$' OR ext._channel_allowed(d.channel) IS NOT TRUE
       OR d.entity_id IS NULL OR d.root_org IS NULL OR d.owners IS NULL
       OR array_ndims(d.owners) IS DISTINCT FROM 1 OR array_position(d.owners,NULL) IS NOT NULL
       OR NOT d.root_org=ANY(d.owners)
       OR (SELECT count(*) FROM core.organization WHERE id=ANY(d.owners))<>cardinality(d.owners)
       OR d.recorded_at IS NULL OR NOT isfinite(d.recorded_at)
       OR d.valid_from_open IS NULL OR d.valid_to_open IS NULL
       OR (d.valid_from_open AND d.valid_from IS NOT NULL) OR (d.valid_to_open AND d.valid_to IS NOT NULL)
       OR d.valid_from>=d.valid_to OR NOT isfinite(d.valid_from) OR NOT isfinite(d.valid_to)
       OR jsonb_typeof(d.fields) IS DISTINCT FROM 'object' OR d.fields='{}'
       OR jsonb_typeof(d.dependencies) IS DISTINCT FROM 'array'
       OR NOT EXISTS (SELECT FROM prv.observation o JOIN gov.editorial_decision ed
                       ON ed.organization_id=o.organization_id
                      WHERE o.id=d.observation_id AND ed.id=d.decision_id AND o.organization_id=d.root_org)
    THEN RAISE EXCEPTION 'invalid_domain_revision' USING ERRCODE='23514'; END IF;

    IF EXISTS (SELECT FROM jsonb_array_elements(d.dependencies) item
                WHERE jsonb_typeof(item)<>'object'
                   OR ((item->>'kind') ~ '^[a-z][a-z0-9_]*$') IS NOT TRUE
                   OR jsonb_typeof(item->'id') IS DISTINCT FROM 'string'
                   OR item-ARRAY['kind','id']<>'{}'::jsonb)
       OR EXISTS (SELECT FROM jsonb_to_recordset(d.dependencies) dep(kind text,id uuid)
                   GROUP BY dep.kind,dep.id HAVING count(*)>1)
    THEN RAISE EXCEPTION 'invalid_domain_dependencies' USING ERRCODE='23514'; END IF;

    -- The FK, disjoint sibling windows and increasing clock of a registered
    -- payload prove the same invariants without traversing its history per read.
    IF EXISTS (SELECT FROM ext.domain_type t WHERE t.kind=k) THEN
        IF NOT EXISTS (SELECT FROM ext.revision r WHERE r.kind=k AND r.version_id=ref)
        THEN RAISE EXCEPTION 'reserved_domain_kind' USING ERRCODE='23514'; END IF;
    ELSIF EXISTS (
        WITH RECURSIVE past AS (
            SELECT d.version_id AS vid,d.supersedes_version_id AS prev,d.recorded_at AS instant
            UNION
            SELECT p.version_id,p.supersedes_version_id,p.recorded_at
              FROM past a JOIN pub.domain_revision p ON p.kind=k AND p.version_id=a.prev
             WHERE p.recorded_at<a.instant AND p.entity_id=d.entity_id AND p.channel=d.channel
               AND p.root_org=d.root_org
        )
        SELECT FROM past a WHERE a.prev IS NOT NULL AND (
            (SELECT count(*) FROM pub.domain_revision p WHERE p.kind=k AND p.version_id=a.prev
                AND p.recorded_at<a.instant AND p.entity_id=d.entity_id AND p.channel=d.channel
                AND p.root_org=d.root_org)<>1 OR
            (SELECT count(*) FROM pub.domain_revision s WHERE s.kind=k AND s.supersedes_version_id=a.prev)<>1
        )
    ) THEN RAISE EXCEPTION 'invalid_domain_history' USING ERRCODE='23514'; END IF;
    RETURN d;
EXCEPTION
    WHEN no_data_found OR too_many_rows OR invalid_text_representation OR invalid_parameter_value
    THEN RAISE EXCEPTION 'invalid_domain_revision' USING ERRCODE='23514';
END $$;

CREATE OR REPLACE VIEW pub.entry_basis WITH (security_invoker=true) AS
 SELECT kind,version_id,observation_id,decision_id,receipt_fields FROM pub.academic_period
 UNION ALL SELECT kind,version_id,observation_id,decision_id,fields FROM pub.domain_catalog;

-- The typed schema is part of the content digest. Previously published
-- manual projections retain their serializer byte for byte.
CREATE OR REPLACE FUNCTION pub.manifest_content(p_kind text,p_ref uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path=pg_catalog,pg_temp SET TimeZone='UTC' SET DateStyle='ISO, YMD' AS $$
DECLARE d pub.domain_revision; content jsonb; contract jsonb;
BEGIN
    IF left(p_kind,4)<>'ext_' THEN RETURN pub._academic_content(p_kind,p_ref); END IF;
    d:=pub._domain_row(p_kind,p_ref);
    content:=to_jsonb(d)-'recorded_at'-'dependencies';
    SELECT jsonb_build_object('schema_version',c.schema_version,'schema_digest',c.schema_digest)
      INTO contract FROM ext.revision r JOIN ext.contract c USING(kind,schema_version)
     WHERE r.version_id=p_ref AND r.kind=p_kind;
    RETURN content||coalesce(contract,'{}');
END $$;

CREATE OR REPLACE FUNCTION pub._academic_scope(org uuid,v date,k timestamptz)
RETURNS TABLE(kind text,subject uuid)
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
 WITH programs AS MATERIALIZED (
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
 ), implementations AS MATERIALIZED (
    SELECT i.id FROM prg.implementation i WHERE i.program_id IN (SELECT id FROM programs)
    UNION
    SELECT p.implementation_id FROM prg.implementation_participant p
     WHERE p.organization_id=org AND p.recorded_at<=k
       AND pub._period_state(p.valid_from,p.valid_to,p.valid_from_open,p.valid_to_open,v)<>'outside'
    UNION
    SELECT i.entity_id FROM prg.implementation_version i
     WHERE i.joint_agreement_id IN (SELECT id FROM agreements)
       AND i.recorded_at<=k
       AND pub._period_state(i.valid_from,i.valid_to,i.valid_from_open,i.valid_to_open,v)<>'outside'
       AND NOT EXISTS (SELECT FROM prg.implementation_version s WHERE s.entity_id=i.entity_id
                      AND s.supersedes_version_id=i.version_id AND s.recorded_at<=k
                      AND pub._period_state(s.valid_from,s.valid_to,s.valid_from_open,s.valid_to_open,v)<>'outside')
 ), campuses AS MATERIALIZED (
    SELECT c.entity_id AS id FROM core.campus_version c
     WHERE c.organization_id=org AND c.recorded_at<=k
       AND pub._period_state(c.valid_from,c.valid_to,c.valid_from_open,c.valid_to_open,v)<>'outside'
       AND NOT EXISTS (SELECT FROM core.campus_version s WHERE s.entity_id=c.entity_id
                      AND s.supersedes_version_id=c.version_id AND s.recorded_at<=k
                      AND pub._period_state(s.valid_from,s.valid_to,s.valid_from_open,s.valid_to_open,v)<>'outside')
    UNION
    SELECT c.campus_id FROM core.campus_organization c
     WHERE org IN (c.organization_id,c.target_organization_id) AND c.recorded_at<=k
       AND pub._period_state(c.valid_from,c.valid_to,c.valid_from_open,c.valid_to_open,v)<>'outside'
 ), catalogs AS MATERIALIZED (
    SELECT t.id FROM cls.taxonomy_version t JOIN cls.taxonomy a ON t.taxonomy_id=a.id
     WHERE org IN (t.organization_id,a.organization_id) AND t.recorded_at<=k
       AND NOT EXISTS (SELECT FROM cls.taxonomy_version s WHERE s.taxonomy_id=t.taxonomy_id
                      AND s.supersedes_id=t.id AND s.recorded_at<=k
                      AND pub._period_state(s.valid_from,s.valid_to,s.valid_from_open,s.valid_to_open,v)<>'outside')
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
      AND NOT EXISTS (SELECT FROM core.entity_designation s WHERE s.supersedes_id=d.id AND s.recorded_at<=k
                      AND pub._period_state(s.valid_from,s.valid_to,s.valid_from_open,s.valid_to_open,v)<>'outside')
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
 UNION ALL SELECT 'implementation_participant',id FROM prg.implementation_participant
    WHERE implementation_id IN (SELECT id FROM implementations)
 UNION ALL SELECT 'program_relation',id FROM prg.program_relation
    WHERE organization_id=org OR source_program_id IN (SELECT id FROM programs)
       OR target_program_id IN (SELECT id FROM programs)
 UNION ALL SELECT 'classifier_entry',id FROM prg.classifier_entry
    WHERE organization_id=org OR standard_id IN (SELECT id FROM prg.education_standard WHERE organization_id=org)
$$;
-- One recorded/valid-time selector for canonical reads, extension facts,
-- release previews, bounded eligibility and full validation. A correction
-- masks its ancestors only on days covered by its own assertion. Walk all
-- ancestors even when an intermediate version is outside the queried day.
CREATE FUNCTION pub._visible_versions(v date,k timestamptz,with_domains boolean,
                                    only_kind text DEFAULT NULL,only_id uuid DEFAULT NULL)
RETURNS TABLE(kind text,version_id uuid,entity_id uuid,root_org uuid,channel text,state text)
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp SET jit=off AS $$
 WITH RECURSIVE versions AS MATERIALIZED (
    SELECT a.kind,a.version_id,a.entity_id,a.supersedes_version_id,
           NULL::uuid AS root_org,'academic'::text AS channel,
           pub._period_state(a.valid_from,a.valid_to,a.valid_from_open,a.valid_to_open,v) AS state
      FROM pub.academic_period a
     WHERE a.recorded_at<=k AND (only_kind IS NULL OR only_kind=a.kind)
       AND (only_id IS NULL OR only_id=a.entity_id)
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
REVOKE ALL ON FUNCTION pub._visible_versions FROM PUBLIC;

-- Roots stay inside the selected channel. Only the transitive typed
-- dependencies of those roots are eligible to cross a channel boundary.
-- The academic hot path does not scan installed payload tables.
CREATE OR REPLACE FUNCTION pub._selection(org uuid,ch text,v date,k timestamptz)
RETURNS TABLE(component_kind text,row_version_ref uuid,entity_id uuid,period_state text)
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp SET jit=off AS $$
 WITH RECURSIVE candidates AS MATERIALIZED (
    SELECT * FROM pub._visible_versions(v,k,ch<>'academic')
 ), roots AS (
    SELECT c.kind,c.version_id
      FROM pub._academic_scope(org,v,k) a JOIN candidates c ON c.kind=a.kind AND c.entity_id=a.subject
     WHERE ch='academic'
    UNION ALL
    SELECT c.kind,c.version_id FROM candidates c WHERE c.root_org=org AND c.channel=ch
 ), reachable(kind,ref) AS (
    SELECT kind,version_id FROM roots
    UNION
    SELECT c.kind,c.version_id FROM reachable r
     CROSS JOIN LATERAL pub.entry_references(r.kind,r.ref) edge
     JOIN candidates c ON c.kind=edge.ref_kind AND c.entity_id=edge.ref_id
 )
 SELECT c.kind,c.version_id,c.entity_id,
        CASE WHEN count(*) OVER (PARTITION BY c.kind,c.entity_id)>1 THEN 'ambiguous' ELSE c.state END
   FROM reachable r JOIN candidates c ON c.kind=r.kind AND c.version_id=r.ref
$$;

-- Prior validators classified a projected row as structural in its entirety.
-- Retain that classification when verifying a signed v1 report. New validation
-- must classify every non-null field of every domain, including manual adapters.
CREATE FUNCTION pub._basis_contract(rid uuid,frozen_rules jsonb,include_domain_fields boolean) RETURNS jsonb
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp SET TimeZone='UTC'
 SET DateStyle='ISO, YMD' SET jit=off AS $$
 WITH entries AS MATERIALIZED (
    SELECT e.component_kind AS kind,e.row_version_ref AS ref,e.content_digest AS digest,
           b.observation_id,b.decision_id,
           CASE WHEN include_domain_fields OR left(e.component_kind,4)<>'ext_'
                THEN b.receipt_fields END AS receipt_fields
      FROM pub.release_manifest_entry e
      LEFT JOIN pub.entry_basis b ON b.kind=e.component_kind AND b.version_id=e.row_version_ref
     WHERE e.release_id=rid
 ), policy AS MATERIALIZED (
    -- Preserve the scalar classification in force at validation. Future
    -- predicate additions still apply to current provenance checks.
    SELECT coalesce(frozen_rules,(
        SELECT jsonb_object_agg(kind,keys) FROM (
            SELECT kind,array_agg(p.field_key ORDER BY p.field_key COLLATE "C") AS keys
              FROM prv.predicate p CROSS JOIN LATERAL unnest(p.applicable_kinds) allowed(kind)
             WHERE p.field_key IS NOT NULL
               AND (NOT include_domain_fields OR EXISTS (SELECT FROM entries e WHERE e.kind=allowed.kind))
             GROUP BY allowed.kind
        ) by_kind
    ),'{}') AS rules
 ), rules AS MATERIALIZED (
    SELECT key AS kind,ARRAY(SELECT jsonb_array_elements_text(value)) AS scalar_keys
      FROM policy CROSS JOIN LATERAL jsonb_each(policy.rules)
 ), fields AS (
    SELECT f.key=ANY(coalesce(r.scalar_keys,'{}')) AS scalar,
           (f.key=ANY(pub._row_fields(e.kind)) OR EXISTS (
               SELECT FROM ext.structural_field s WHERE s.kind=e.kind AND s.field_key=f.key
           )) AS covered
      FROM entries e LEFT JOIN rules r USING(kind)
      CROSS JOIN LATERAL jsonb_each(e.receipt_fields) f
     WHERE f.value<>'null'::jsonb
 )
 SELECT jsonb_build_object(
   'contract',CASE WHEN include_domain_fields THEN 'basis-v2' ELSE 'basis-v1' END,'predicates',(SELECT rules FROM policy),
   'bindings', (SELECT prv.json_digest(jsonb_agg(jsonb_build_array(
                   kind,ref,digest,observation_id,decision_id) ORDER BY kind COLLATE "C",ref)) FROM entries),
   'structural_rows',(SELECT count(*) FROM entries WHERE receipt_fields IS NULL),
   'predicate_fields',count(*) FILTER (WHERE scalar),
   'row_fields',count(*) FILTER (WHERE NOT scalar AND covered),
   'unclassified',count(*) FILTER (WHERE NOT scalar AND NOT covered))
 FROM fields
$$;

CREATE OR REPLACE FUNCTION pub._basis_proof(rid uuid,frozen_rules jsonb DEFAULT NULL) RETURNS jsonb
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
 SELECT pub._basis_contract(rid,frozen_rules,true)
$$;
REVOKE ALL ON FUNCTION pub._basis_contract(uuid,jsonb,boolean) FROM PUBLIC;

CREATE OR REPLACE FUNCTION pub._proof_errors(v pub.release_validation) RETURNS text[]
LANGUAGE plpgsql STABLE SET search_path=pg_catalog,pg_temp AS $$
DECLARE errors text[] := pub._selection_errors(v);
BEGIN
    IF v.coverage_report ? 'evidence'
       AND v.coverage_report->'evidence' IS DISTINCT FROM pub._basis_contract(
           v.release_id,v.coverage_report#>'{evidence,predicates}',
           v.coverage_report#>>'{evidence,contract}'='basis-v2')
    THEN RETURN array_append(errors,'snapshot_proof_mismatch'); END IF;
    RETURN errors;
END $$;

-- Full selection can reach dependencies of roots later excluded by a
-- bounded request. Recompute reachability on its exact induced subgraph.
CREATE FUNCTION pub._bounded_reachable(r pub.release) RETURNS boolean
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
 WITH RECURSIVE entries AS MATERIALIZED (
    SELECT e.id,e.component_kind AS kind,e.row_version_ref AS ref,
           pub.entry_entity_id(e.component_kind,e.row_version_ref) AS subject
      FROM pub.release_manifest_entry e WHERE e.release_id=r.id
 ), reached(id) AS (
    SELECT e.id FROM entries e JOIN pub.domain_catalog d ON d.kind=e.kind AND d.version_id=e.ref
      WHERE d.channel=r.channel AND d.root_org IN (
          SELECT x::uuid FROM jsonb_array_elements_text(r.coverage_criteria->'scope_org_ids') x)
    UNION
    SELECT e.id FROM reached a JOIN pub.release_manifest_reference m ON m.entry_id=a.id
      JOIN entries e ON e.kind=m.referenced_kind AND e.subject=m.referenced_ref
 )
 SELECT NOT EXISTS (SELECT id FROM entries EXCEPT SELECT id FROM reached)
$$;
REVOKE ALL ON FUNCTION pub._bounded_reachable(pub.release) FROM PUBLIC;

CREATE OR REPLACE FUNCTION pub._evaluate(r pub.release,k timestamptz) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    report jsonb := pub._evaluate_selection(r,k);
    basis jsonb := pub._basis_proof(r.id);
BEGIN
    -- A domain may depend on academic revisions. Keep all temporal
    -- compatibility checks when those revisions cross a channel boundary.
    IF r.channel<>'academic' THEN
        report:=jsonb_set(report,'{errors}',(report->'errors')||to_jsonb(pub._manifest_temporal_errors(r.id,k)));
        IF r.coverage_kind='bounded' AND report->'errors'='[]' AND NOT pub._bounded_reachable(r) THEN
            report:=jsonb_set(report,'{errors}',(report->'errors')||'["bounded_coverage_unreachable"]'::jsonb);
        END IF;
    END IF;
    IF (basis->>'unclassified')::bigint<>0 THEN
        report:=jsonb_set(report,'{errors}',(report->'errors')||'["unclassified_evidence"]'::jsonb);
    END IF;
    RETURN report || jsonb_build_object('evidence',basis,'participation','business-window-v1');
END $$;
