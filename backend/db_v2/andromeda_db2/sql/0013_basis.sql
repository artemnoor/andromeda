-- Keep storage references until the manifest has selected its rows. A
-- payload expression inside UNION ALL can otherwise run on every unrelated
-- revision, even for a historical release with one entry. Use the same
-- evidence sources for point reads, proof construction and verification.
CREATE VIEW pub._basis_sources WITH (security_invoker=true) AS
 SELECT kind,version_id,observation_id,decision_id,receipt_fields,NULL::integer AS schema_version
   FROM pub.academic_period
 UNION ALL
 SELECT kind,version_id,observation_id,decision_id,fields,NULL::integer FROM pub.domain_revision
 UNION ALL
 SELECT kind,version_id,observation_id,decision_id,NULL::jsonb,schema_version FROM ext.revision;
REVOKE ALL ON pub._basis_sources FROM PUBLIC;

-- Bind the field rule once at definition time. Keep manifest keys in its
-- arguments so the typed lookup still depends on the selected entry.
CREATE FUNCTION pub._receipt_fields(inline_fields jsonb,k text,v integer,ref uuid)
RETURNS jsonb LANGUAGE sql STABLE
RETURN CASE WHEN v IS NULL THEN inline_fields ELSE ext._fields_at(k,v,ref) END;
REVOKE ALL ON FUNCTION pub._receipt_fields FROM PUBLIC;

CREATE OR REPLACE VIEW pub.entry_basis WITH (security_invoker=true) AS
 SELECT kind,version_id,observation_id,decision_id,
        pub._receipt_fields(receipt_fields,kind,schema_version,version_id) AS receipt_fields
   FROM pub._basis_sources;

CREATE VIEW pub._release_basis WITH (security_invoker=true) AS
 SELECT e.release_id,e.component_kind,e.row_version_ref,e.content_digest,
        b.observation_id,b.decision_id,
        pub._receipt_fields(b.receipt_fields,e.component_kind,b.schema_version,e.row_version_ref) AS receipt_fields
   FROM pub.release_manifest_entry e
   LEFT JOIN pub._basis_sources b ON b.kind=e.component_kind AND b.version_id=e.row_version_ref;
REVOKE ALL ON pub._release_basis FROM PUBLIC;

-- The proof format and policy for basis-v1 and basis-v2 remain unchanged.
CREATE OR REPLACE FUNCTION pub._basis_contract(rid uuid,frozen_rules jsonb,include_domain_fields boolean) RETURNS jsonb
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp SET TimeZone='UTC'
 SET DateStyle='ISO, YMD' SET jit=off AS $$
 WITH entries AS MATERIALIZED (
    SELECT e.component_kind AS kind,e.row_version_ref AS ref,e.content_digest AS digest,
           e.observation_id,e.decision_id,
           CASE WHEN include_domain_fields OR left(e.component_kind,4)<>'ext_'
                THEN e.receipt_fields END AS receipt_fields
      FROM pub._release_basis e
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

-- Preserve all receipt, claim, observation and supporting artifact checks
-- from 0010 and the local provenance planning setting from 0012.
CREATE OR REPLACE FUNCTION pub._collect_provenance_errors(p_release_id uuid) RETURNS text[]
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp SET jit=off SET enable_nestloop=off
AS $$
    WITH entries AS MATERIALIZED (
        SELECT e.component_kind, e.row_version_ref,
               e.observation_id, e.decision_id,
               e.receipt_fields AS fields_json
          FROM pub._release_basis e
         WHERE e.release_id = p_release_id
    ),
    expected AS MATERIALIZED (
        SELECT en.component_kind, en.row_version_ref, p.code, p.value_type,
               (en.fields_json -> p.field_key) AS value_json
          FROM entries en
          JOIN prv.predicate p
            ON en.component_kind = ANY(p.applicable_kinds) AND p.field_key IS NOT NULL
         WHERE en.fields_json IS NOT NULL
           AND (en.fields_json -> p.field_key) IS NOT NULL
           AND (en.fields_json -> p.field_key) <> 'null'::jsonb
    ),
    receipts AS MATERIALIZED (
        SELECT x.component_kind, x.row_version_ref, x.code, x.value_type, x.value_json,
               af.id, af.organization_id, af.canonical_target_id
          FROM expected x
          JOIN prv.accepted_fact af
            ON af.canonical_target_kind = x.component_kind
           AND af.canonical_version_id = x.row_version_ref
           AND af.predicate = x.code
           AND af.status = 'accepted'
         WHERE af.value_digest = prv.json_digest(x.value_json)
    ),
    -- Compute support once. A correlated EXISTS inside an OR can re-run
    -- the entire artifact/fragment join once per claim on a fresh database.
    links AS MATERIALIZED (
        SELECT ac.accepted_fact_id,ac.claim_id
          FROM receipts rr JOIN prv.accepted_fact_claim ac ON ac.accepted_fact_id=rr.id
    ),
    support AS MATERIALIZED (
        SELECT DISTINCT el.claim_id, el.observation_id, el.organization_id
          FROM prv.supporting_evidence el
         WHERE el.claim_id IN (
             SELECT claim_id FROM links
         )
    ),
    bad_receipts AS MATERIALIZED (
        SELECT DISTINCT rr.component_kind, rr.row_version_ref, rr.code
          FROM receipts rr
          LEFT JOIN links ac ON ac.accepted_fact_id = rr.id
          LEFT JOIN prv.claim c ON c.id = ac.claim_id
          LEFT JOIN support s ON s.claim_id = c.id AND s.observation_id = c.observation_id
                             AND s.organization_id = rr.organization_id
         WHERE s.claim_id IS NULL
            OR c.subject_kind <> rr.component_kind
            OR c.subject_id <> rr.canonical_target_id
            OR c.predicate <> rr.code
            OR c.organization_id IS DISTINCT FROM rr.organization_id
            OR c.claim_status NOT IN ('candidate','accepted')
            OR (CASE WHEN c.epistemic_status = 'known' THEN
                    CASE rr.value_type
                        WHEN 'text' THEN to_jsonb(c.value_text)
                        WHEN 'number' THEN to_jsonb(c.value_number)
                        WHEN 'boolean' THEN to_jsonb(c.value_boolean)
                        WHEN 'date' THEN to_jsonb(c.value_date)
                        WHEN 'json' THEN c.value_json
                    END
                END) IS DISTINCT FROM rr.value_json
    ),
    all_errors AS (
        SELECT DISTINCT 'entry_missing_provenance:' || en.component_kind || ':' ||
                        en.row_version_ref::text AS err
          FROM entries en
          LEFT JOIN prv.observation o ON o.id = en.observation_id
          LEFT JOIN gov.editorial_decision d ON d.id = en.decision_id
         WHERE en.observation_id IS NULL OR en.decision_id IS NULL OR o.id IS NULL OR d.id IS NULL
        UNION
        SELECT DISTINCT 'entry_provenance_chain_broken:' || en.component_kind || ':' ||
                        en.row_version_ref::text
          FROM entries en
          LEFT JOIN prv.traceable_observation o ON o.id = en.observation_id
          LEFT JOIN gov.editorial_decision d ON d.id = en.decision_id
         WHERE en.observation_id IS NOT NULL AND en.decision_id IS NOT NULL
           AND (o.id IS NULL OR d.id IS NULL
                OR d.status <> 'effective'
                OR d.organization_id IS DISTINCT FROM o.organization_id
                OR d.decision_kind NOT IN ('accept','correct','other','publish','rename','recode','resolve'))
        UNION
        SELECT DISTINCT 'entry_missing_receipt:' || x.component_kind || ':' ||
                        x.row_version_ref::text || ':' || x.code
          FROM expected x
         WHERE NOT EXISTS (
             SELECT 1 FROM prv.accepted_fact af
              WHERE af.canonical_target_kind = x.component_kind
                AND af.canonical_version_id = x.row_version_ref
                AND af.predicate = x.code
                AND af.status = 'accepted'
                AND af.value_digest = prv.json_digest(x.value_json)
         )
        UNION
        SELECT DISTINCT 'entry_receipt_invalid:' || b.component_kind || ':' ||
                        b.row_version_ref::text || ':' || b.code
          FROM bad_receipts b
    )
    SELECT COALESCE(array_agg(err ORDER BY err), '{}'::text[])
      FROM all_errors
$$;
