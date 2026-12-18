-- Trace the same immutable fragment for a scalar fact or a structural row.
-- No data is copied into either projection. RLS and function ACLs stay in force.
CREATE VIEW prv.traceable_observation WITH (security_invoker = true) AS
SELECT o.id, o.organization_id, o.fragment_id, o.artifact_id, f.edition_id,
       a.source_id, a.sha256, o.raw_value_digest
  FROM prv.observation o
  JOIN prv.document_fragment f ON f.id = o.fragment_id
       AND f.artifact_id = o.artifact_id AND f.organization_id IS NOT DISTINCT FROM o.organization_id
  JOIN prv.document_edition ed ON ed.id = f.edition_id AND ed.organization_id IS NOT DISTINCT FROM o.organization_id
  JOIN prv.document d ON d.id = ed.document_id AND d.organization_id IS NOT DISTINCT FROM o.organization_id
  JOIN prv.source_artifact a ON a.id = o.artifact_id AND a.organization_id IS NOT DISTINCT FROM o.organization_id
  JOIN prv.source s ON s.id = a.source_id AND s.organization_id IS NOT DISTINCT FROM o.organization_id
 -- Organization is an invariant, never a join key for a document. Using
 -- null-safe comparisons keeps PostgreSQL from joining all rows of a
 -- university before checking the actual FK chain on an unanalyzed import.
 WHERE o.organization_id IS NOT NULL AND o.extraction_status = 'ok' AND f.availability_status = 'available'
   AND f.fragment_digest IS NOT DISTINCT FROM o.raw_value_digest
   AND f.quoted_text IS NOT DISTINCT FROM o.raw_value
   AND EXISTS (SELECT FROM prv.edition_artifact ea
                WHERE ea.edition_id = ed.id AND ea.artifact_id = a.id);

CREATE VIEW prv.supporting_evidence WITH (security_invoker = true) AS
SELECT el.id, el.claim_id, el.observation_id, el.organization_id
  FROM prv.evidence_link el JOIN prv.traceable_observation o
    ON o.id = el.observation_id AND o.organization_id = el.organization_id
 WHERE el.evidence_role = 'supports' AND el.availability_status = 'available'
   AND (el.fragment_id IS NULL OR el.fragment_id = o.fragment_id);

REVOKE ALL ON prv.traceable_observation, prv.supporting_evidence FROM PUBLIC;

CREATE OR REPLACE FUNCTION prv.assert_receipt(p_receipt_id uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_fact prv.accepted_fact%ROWTYPE;
    v_claim prv.claim%ROWTYPE;
    v_obs prv.observation%ROWTYPE;
    v_claim_count int;
    v_scope_count int;
    v_owner_orgs uuid[];
    v_org uuid;
    v_actual jsonb;
    v_expected char(64);
BEGIN
    SELECT * INTO v_fact FROM prv.accepted_fact WHERE id = p_receipt_id;
    IF NOT FOUND THEN
        RETURN;
    END IF;
    v_owner_orgs := prv.canonical_owner_orgs(v_fact.canonical_target_kind, v_fact.canonical_target_id);
    IF v_owner_orgs IS NULL OR cardinality(v_owner_orgs) = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_scope', DETAIL = 'missing_canonical_owner', ERRCODE = '23514';
    END IF;
    IF NOT (v_fact.organization_id = ANY(v_owner_orgs)) THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_scope', DETAIL = 'receipt_organization_not_canonical_owner', ERRCODE = '23514';
    END IF;
    SELECT count(*) INTO v_claim_count FROM prv.accepted_fact_claim WHERE accepted_fact_id = p_receipt_id;
    IF v_claim_count < 1 THEN
        RAISE EXCEPTION USING MESSAGE = 'missing_basis', DETAIL = 'receipt requires at least one claim', ERRCODE = '23514';
    END IF;
    SELECT count(*) INTO v_scope_count FROM prv.accepted_fact_scope WHERE accepted_fact_id = p_receipt_id;
    IF v_scope_count < 1 THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_scope', ERRCODE = '23514';
    END IF;
    FOREACH v_org IN ARRAY v_owner_orgs LOOP
        IF NOT EXISTS (SELECT 1 FROM prv.accepted_fact_scope s
                       WHERE s.accepted_fact_id = p_receipt_id
                         AND s.scope_kind = 'organization' AND s.scope_id = v_org) THEN
            RAISE EXCEPTION USING MESSAGE = 'invalid_scope', DETAIL = 'scope does not include canonical owner organization', ERRCODE = '23514';
        END IF;
    END LOOP;
    v_actual := prv.canonical_value(v_fact.canonical_target_kind, v_fact.canonical_version_id, v_fact.predicate);
    v_expected := prv.json_digest(v_actual);
    IF v_fact.value_digest IS DISTINCT FROM v_expected THEN
        RAISE EXCEPTION USING MESSAGE = 'value_digest_mismatch', ERRCODE = '23514';
    END IF;
    FOR v_claim IN
        SELECT c.* FROM prv.claim c JOIN prv.accepted_fact_claim ac ON ac.claim_id = c.id
         WHERE ac.accepted_fact_id = p_receipt_id
         ORDER BY c.id
    LOOP
        IF v_claim.subject_kind <> v_fact.subject_kind OR v_claim.subject_id <> v_fact.subject_id
           OR v_claim.predicate <> v_fact.predicate THEN
            RAISE EXCEPTION USING MESSAGE = 'claim_mismatch', ERRCODE = '23514';
        END IF;
        IF v_claim.claim_status NOT IN ('candidate','accepted') THEN
            RAISE EXCEPTION USING MESSAGE = 'claim_not_acceptable', ERRCODE = '23514';
        END IF;
        IF v_claim.organization_id IS DISTINCT FROM v_fact.organization_id THEN
            RAISE EXCEPTION USING MESSAGE = 'claim_scope_mismatch', ERRCODE = '23514';
        END IF;
        IF prv.claim_value_json(v_claim.id) IS DISTINCT FROM v_actual THEN
            RAISE EXCEPTION USING MESSAGE = 'claim_value_mismatch', ERRCODE = '23514';
        END IF;
        IF v_claim.observation_id IS NULL THEN
            RAISE EXCEPTION USING MESSAGE = 'missing_evidence', DETAIL = 'claim observation is required', ERRCODE = '23514';
        END IF;
        SELECT * INTO v_obs FROM prv.observation WHERE id = v_claim.observation_id;
        IF NOT FOUND OR v_obs.extraction_status <> 'ok' THEN
            RAISE EXCEPTION USING MESSAGE = 'observation_not_accepted', ERRCODE = '23514';
        END IF;
        IF v_obs.organization_id IS DISTINCT FROM v_fact.organization_id THEN
            RAISE EXCEPTION USING MESSAGE = 'scope_mismatch', DETAIL = 'claim observation organization mismatch', ERRCODE = '23514';
        END IF;
        IF NOT EXISTS (
            SELECT 1 FROM prv.supporting_evidence el
             WHERE el.claim_id = v_claim.id
               AND el.observation_id = v_claim.observation_id
               AND el.organization_id = v_fact.organization_id
        ) THEN
            RAISE EXCEPTION USING MESSAGE = 'missing_evidence', DETAIL = 'claim requires linked evidence', ERRCODE = '23514';
        END IF;
    END LOOP;
END $$;

CREATE OR REPLACE FUNCTION pub._collect_provenance_errors(p_release_id uuid) RETURNS text[]
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
    WITH entries AS MATERIALIZED (
        SELECT e.component_kind, e.row_version_ref,
               p.observation_id, p.decision_id,
               (vc.canonical_json -> 'fields') AS fields_json
          FROM pub.release_manifest_entry e
          LEFT JOIN LATERAL pub.entry_provenance(e.component_kind, e.row_version_ref) p ON true
          LEFT JOIN prv.version_catalog vc
            ON e.component_kind IN ('organization','external_organization','org_unit','campus','direction',
                   'education_standard','program','profile','implementation','taxonomy_version',
                   'taxonomy_category')
           AND vc.kind = e.component_kind AND vc.version_id = e.row_version_ref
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
    support AS MATERIALIZED (
        SELECT DISTINCT el.claim_id, el.observation_id, el.organization_id
          FROM prv.supporting_evidence el
         WHERE el.claim_id IN (
             SELECT ac.claim_id FROM prv.accepted_fact_claim ac
             JOIN receipts rr ON rr.id = ac.accepted_fact_id
         )
    ),
    bad_receipts AS MATERIALIZED (
        SELECT DISTINCT rr.component_kind, rr.row_version_ref, rr.code
          FROM receipts rr
          LEFT JOIN prv.accepted_fact_claim ac ON ac.accepted_fact_id = rr.id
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
