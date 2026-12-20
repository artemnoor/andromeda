-- Store only the UUIDs selected in the validator's statement snapshot.
-- They are private, immutable under release_validation_mutation_guard, and
-- deliberately NULL for earlier validations. An empty set is distinct.
ALTER TABLE pub.release_validation ADD COLUMN receipt_ids uuid[];
CREATE INDEX accepted_fact_predecessor_idx ON prv.accepted_fact(supersedes_id)
 WHERE supersedes_id IS NOT NULL;

-- Canonical selection (or a frozen manifest) chooses the revision. A
-- correction to another revision preserves the prior version's evidence.
-- Within one version, displace ancestors in the correcting assertion's own
-- window, even through a narrower intermediate or another revision. A later
-- withdrawal does not reinstate an already displaced assertion.
CREATE FUNCTION prv._displaced_receipts(v date,k timestamptz,only_kind text DEFAULT NULL,
                                         only_id uuid DEFAULT NULL,only_predicate text DEFAULT NULL)
RETURNS TABLE(id uuid) LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
 WITH RECURSIVE linked AS MATERIALIZED (
    SELECT f.id,f.supersedes_id,f.canonical_version_id,f.canonical_target_kind,f.predicate,
           (f.retracted_at IS NULL OR f.recorded_at < f.retracted_at) AS has_interval,
           pub._period_state(f.valid_from,f.valid_to,f.valid_from_open,f.valid_to_open,v) AS state
      FROM prv.accepted_fact f
     WHERE f.supersedes_id IS NOT NULL AND f.recorded_at<=k
       AND (only_kind IS NULL OR f.canonical_target_kind=only_kind)
       AND (only_id IS NULL OR f.canonical_target_id=only_id)
       AND (only_predicate IS NULL OR f.predicate=only_predicate)
 ), displaced(id,version_id) AS (
    -- In the common case of one accepted receipt per version and field,
    -- a long version history has no within-version replacements to walk.
    SELECT s.supersedes_id,s.canonical_version_id FROM linked s
     WHERE s.state<>'outside' AND s.has_interval
       AND EXISTS (
           SELECT FROM prv.accepted_fact p
            WHERE (p.canonical_target_kind,p.canonical_version_id,p.predicate)
                 =(s.canonical_target_kind,s.canonical_version_id,s.predicate)
              AND p.id<>s.id AND p.recorded_at<=k
       )
    UNION
    SELECT l.supersedes_id,d.version_id FROM displaced d JOIN linked l ON l.id=d.id
 )
 SELECT d.id FROM displaced d JOIN prv.accepted_fact p ON p.id=d.id
  WHERE p.canonical_version_id=d.version_id
$$;
REVOKE ALL ON FUNCTION prv._displaced_receipts(date,timestamptz,text,uuid,text) FROM PUBLIC;

-- An explicitly excluded or not-yet-recorded claim cannot serve as a basis.
-- Unknown endpoints remain unknown. A dated editorial decision can be more
-- precise than an observation, but cannot contradict a known time bound.
CREATE FUNCTION prv._claim_applicable(c prv.claim,v date,k timestamptz)
RETURNS boolean LANGUAGE sql IMMUTABLE
RETURN c.recorded_at<=k AND pub._period_state(c.valid_from,c.valid_to,c.valid_from_open,c.valid_to_open,v)<>'outside';
REVOKE ALL ON FUNCTION prv._claim_applicable(prv.claim,date,timestamptz) FROM PUBLIC;

CREATE OR REPLACE FUNCTION prv.accepted_fact_at(
    p_predicate text, p_canonical_target_kind text, p_canonical_target_id uuid,
    p_valid_on date, p_known_at timestamptz
) RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_row record;
    v_count int := 0;
    v_distinct int := 0;
    v_any_unknown boolean := false;
    v_candidates jsonb := '[]'::jsonb;
    v_value jsonb;
    v_expected char(64);
BEGIN
    IF p_valid_on IS NULL OR p_known_at IS NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'both_temporal_axes_required', ERRCODE = '22023';
    END IF;
    FOR v_row IN
        SELECT af.* FROM prv.accepted_fact af
         WHERE af.predicate = p_predicate
           AND af.canonical_target_kind = p_canonical_target_kind
           AND af.canonical_target_id = p_canonical_target_id
           AND af.recorded_at <= p_known_at
           -- Use the same typed revision selection as the publication adapter.
           AND af.canonical_version_id IN (
               SELECT version_id FROM pub._visible_versions(
                    p_valid_on,p_known_at,true,p_canonical_target_kind,p_canonical_target_id)
           )
           AND (af.retracted_at IS NULL OR af.retracted_at > p_known_at)
           AND NOT EXISTS (
               SELECT FROM prv._displaced_receipts(p_valid_on,p_known_at,p_canonical_target_kind,
                   p_canonical_target_id,p_predicate) d WHERE d.id=af.id
           )
           AND NOT EXISTS (
               SELECT FROM prv.accepted_fact_claim ac JOIN prv.claim c ON c.id=ac.claim_id
                WHERE ac.accepted_fact_id=af.id AND NOT prv._claim_applicable(c,p_valid_on,p_known_at)
           )
         ORDER BY af.recorded_at, af.id
    LOOP
        DECLARE
            v_status text;
        BEGIN
            v_status := prv._period_contains(v_row.valid_from, v_row.valid_to,
                v_row.valid_from_open, v_row.valid_to_open, p_valid_on);
            IF v_status = 'unknown' THEN
                v_any_unknown := true;
            ELSIF v_status = 'yes' THEN
                v_count := v_count + 1;
                v_candidates := v_candidates || jsonb_build_array(jsonb_build_object(
                    'receipt_id', v_row.id, 'version_id', v_row.canonical_version_id,
                    'digest', v_row.value_digest, 'recorded_at', v_row.recorded_at));
            END IF;
        END;
    END LOOP;
    IF v_count = 0 THEN
        IF v_any_unknown THEN
            RETURN jsonb_build_object('status','unknown','reason','valid_period_unknown');
        END IF;
        RETURN jsonb_build_object('status','unknown','reason','no_known_valid_assertion');
    END IF;
    SELECT count(DISTINCT (c ->> 'digest')) INTO v_distinct FROM jsonb_array_elements(v_candidates) c;
    IF v_distinct > 1 THEN
        RETURN jsonb_build_object('status','contradictory','reason','conflicting_receipts',
            'candidates', v_candidates);
    END IF;
    v_value := prv.canonical_value(p_canonical_target_kind,
        (v_candidates -> 0 ->> 'version_id')::uuid, p_predicate);
    v_expected := prv.json_digest(v_value);
    IF v_expected <> (v_candidates -> 0 ->> 'digest') THEN
        RETURN jsonb_build_object('status','contradictory','reason','value_digest_mismatch');
    END IF;
    RETURN jsonb_build_object('status','known','reason',NULL,'value', v_value,
        'digest', v_expected, 'receipt_id', v_candidates -> 0 ->> 'receipt_id',
        'canonical_version_id', v_candidates -> 0 ->> 'version_id',
        'recorded_at', v_candidates -> 0 ->> 'recorded_at');
END $$;

CREATE FUNCTION pub._audit_receipts(p_release_id uuid,k timestamptz)
RETURNS TABLE(errors text[],receipt_ids uuid[])
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp SET jit=off SET enable_nestloop=off
AS $$
    WITH cutoff AS MATERIALIZED (
        SELECT pub._day(coalesce(r.coverage_criteria,'{}'),r.created_at) AS v
          FROM pub.release r WHERE r.id=p_release_id
    ), displaced AS MATERIALIZED (
        SELECT d.id FROM cutoff x CROSS JOIN LATERAL prv._displaced_receipts(x.v,k) d
    ), entries AS MATERIALIZED (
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
    candidates AS MATERIALIZED (
        SELECT x.component_kind, x.row_version_ref, x.code, x.value_type, x.value_json,
               af.id, af.organization_id, af.canonical_target_id
          FROM expected x
          JOIN prv.accepted_fact af
            ON af.canonical_target_kind = x.component_kind
           AND af.canonical_version_id = x.row_version_ref
           AND af.predicate = x.code
           AND af.status = 'accepted'
          CROSS JOIN cutoff moment
         WHERE af.value_digest = prv.json_digest(x.value_json)
           AND af.recorded_at<=k AND af.retracted_at IS NULL
           AND pub._period_state(af.valid_from,af.valid_to,af.valid_from_open,af.valid_to_open,moment.v)<>'outside'
           AND NOT EXISTS (SELECT FROM displaced d WHERE d.id=af.id)
    ),
    -- Compute support once. A correlated EXISTS inside an OR can re-run
    -- the entire artifact/fragment join once per claim on a fresh database.
    links AS MATERIALIZED (
        SELECT ac.accepted_fact_id,ac.claim_id,prv._claim_applicable(c,moment.v,k) AS applicable
          FROM candidates rr JOIN prv.accepted_fact_claim ac ON ac.accepted_fact_id=rr.id
          JOIN prv.claim c ON c.id=ac.claim_id
          CROSS JOIN cutoff moment
    ),
    receipts AS MATERIALIZED (
        SELECT * FROM candidates a
         WHERE NOT EXISTS (SELECT FROM links l WHERE l.accepted_fact_id=a.id AND NOT l.applicable)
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
             SELECT FROM receipts rr
              WHERE rr.component_kind=x.component_kind AND rr.row_version_ref=x.row_version_ref
                AND rr.code=x.code
         )
        UNION
        SELECT DISTINCT 'entry_receipt_invalid:' || b.component_kind || ':' ||
                        b.row_version_ref::text || ':' || b.code
          FROM bad_receipts b
    )
    SELECT ARRAY(SELECT err FROM all_errors ORDER BY err),
           ARRAY(SELECT DISTINCT rr.id FROM receipts rr ORDER BY rr.id)
$$;
REVOKE ALL ON FUNCTION pub._audit_receipts(uuid,timestamptz) FROM PUBLIC;

-- Bind only immutable bindings. A live withdrawal changes the current
-- verification result but never the original membership. Re-read only
-- stored UUIDs, never a reconstructed view of late or backdated commits.
CREATE FUNCTION pub._receipt_proof(receipt_ids uuid[],v date,k timestamptz) RETURNS jsonb
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp SET TimeZone='UTC'
 SET DateStyle='ISO, YMD' SET jit=off AS $$
 SELECT jsonb_build_object(
   'contract','receipt-set-v1',
   'count',count(DISTINCT f.id),
   'unknown_periods',count(DISTINCT f.id) FILTER (
       WHERE pub._period_state(f.valid_from,f.valid_to,f.valid_from_open,f.valid_to_open,v)='unknown'),
   'claim_links',count(c.id),
   'unknown_claim_periods',count(c.id) FILTER (
       WHERE pub._period_state(c.valid_from,c.valid_to,c.valid_from_open,c.valid_to_open,v)='unknown'),
   'bindings',prv.json_digest(coalesce(jsonb_agg(jsonb_build_array(
       f.id,f.canonical_target_kind,f.canonical_version_id,f.predicate,f.value_digest,
       f.decision_id,f.recorded_at,f.valid_from,f.valid_to,f.valid_from_open,f.valid_to_open,
       c.id,c.observation_id) ORDER BY f.id,c.id),'[]'::jsonb)))
  FROM unnest(receipt_ids) ids(id)
  JOIN prv.accepted_fact f ON f.id=ids.id
  JOIN prv.accepted_fact_claim ac ON ac.accepted_fact_id=f.id
  JOIN prv.claim c ON c.id=ac.claim_id
 WHERE f.recorded_at<=k AND prv._claim_applicable(c,v,k)
   AND pub._period_state(f.valid_from,f.valid_to,f.valid_from_open,f.valid_to_open,v)<>'outside'
$$;
REVOKE ALL ON FUNCTION pub._receipt_proof(uuid[],date,timestamptz) FROM PUBLIC;

-- Live checks always use the issued business date. The validation path
-- passes the same explicit cutoff as its complete or bounded selection.
CREATE OR REPLACE FUNCTION pub._collect_provenance_errors(p_release_id uuid) RETURNS text[]
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
 SELECT a.errors FROM pub._audit_receipts(p_release_id,statement_timestamp()) a
$$;
