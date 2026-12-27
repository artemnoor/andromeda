-- Receipt version 1 used PostgreSQL's native jsonb text. Preserve every
-- historical byte and receipt. New receipts serialize the JSON value of the
-- named predicate with sorted keys in compact UTF-8. JSON dates are strings,
-- not Python date objects, and decimals are exact JSON numbers. The ledger,
-- manifests, decision inputs and signatures
-- keep their existing formats. Only accepted fact values change encoding.
ALTER TABLE prv.accepted_fact
    DROP CONSTRAINT accepted_fact_canonicalization_version_check,
    ADD CONSTRAINT accepted_fact_canonicalization_version_check
        CHECK (canonicalization_version IN ('1','2')),
    ALTER COLUMN canonicalization_version SET DEFAULT '2';

-- The snapshot contains timestamptz fields. Form it in the same timezone
-- as prv.accept_fact, including when a reader uses a different session zone.
ALTER FUNCTION prv.canonical_value(text,uuid,text) SET TimeZone TO 'UTC';
ALTER FUNCTION prv.canonical_value(text,uuid,text) SET DateStyle TO 'ISO, YMD';

-- Sort object keys by code point (byte order in UTF-8), retain array order
-- and exact JSON types. Decimal values use fixed point, no insignificant
-- trailing zeros. No whitespace is removed from string values.
CREATE FUNCTION prv._wire_json(v jsonb) RETURNS text
LANGUAGE plpgsql IMMUTABLE STRICT PARALLEL SAFE
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    CASE jsonb_typeof(v)
    WHEN 'object' THEN
        RETURN (SELECT '{' || coalesce(string_agg(
                    to_jsonb(k)::text || ':' || prv._wire_json(x), ','
                    ORDER BY k COLLATE "C"), '') || '}'
                FROM jsonb_each(v) AS pairs(k,x));
    WHEN 'array' THEN
        RETURN (SELECT '[' || coalesce(string_agg(prv._wire_json(x), ',' ORDER BY n), '') || ']'
                FROM jsonb_array_elements(v) WITH ORDINALITY AS items(x,n));
    WHEN 'number' THEN
        RETURN trim_scale(v::text::numeric)::text;
    ELSE
        RETURN v::text;
    END CASE;
END $$;
REVOKE ALL ON FUNCTION prv._wire_json(jsonb) FROM PUBLIC;

CREATE FUNCTION prv._fact_digest(v jsonb, encoding text) RETURNS char(64)
LANGUAGE plpgsql IMMUTABLE STRICT
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    IF encoding = '1' THEN
        RETURN prv.json_digest(v);
    ELSIF encoding = '2' THEN
        -- The scalar string, boolean and JSON null encodings already agree.
        IF jsonb_typeof(v) IN ('string','boolean','null') THEN
            RETURN prv.json_digest(v);
        END IF;
        RETURN prv.text_digest(prv._wire_json(v));
    END IF;
    RAISE EXCEPTION USING MESSAGE='invalid_canonicalization_version', ERRCODE='22023';
END $$;
REVOKE ALL ON FUNCTION prv._fact_digest(jsonb,text) FROM PUBLIC;

CREATE OR REPLACE FUNCTION prv.canonical_value_digest(
    p_kind text, p_version_ref uuid, p_predicate text
) RETURNS char(64)
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT prv._fact_digest(prv.canonical_value(p_kind, p_version_ref, p_predicate),'2')
$$;

-- Keep the 0012 checks and role requirements. Only new facts use version 2.

CREATE OR REPLACE FUNCTION prv.accepted_fact_guard() RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp SET TimeZone='UTC' SET DateStyle='ISO, YMD'
AS $$
DECLARE
    v_pred prv.predicate%ROWTYPE;
    v_actual jsonb;
    v_expected char(64);
    v_entity uuid;
    v_decision gov.editorial_decision%ROWTYPE;
    v_owner_orgs uuid[];
BEGIN
    IF TG_OP = 'UPDATE' THEN
        IF (to_jsonb(OLD) - 'status' - 'retracted_at') IS DISTINCT FROM (to_jsonb(NEW) - 'status' - 'retracted_at') THEN
            RAISE EXCEPTION USING MESSAGE = 'immutable_record', ERRCODE = '55000';
        END IF;
        IF NOT (OLD.status IN ('accepted','superseded','stale') AND NEW.status = 'retracted'
                AND OLD.retracted_at IS NULL AND NEW.retracted_at IS NOT NULL) THEN
            RAISE EXCEPTION USING MESSAGE = 'invalid_receipt_transition', ERRCODE = '23514';
        END IF;
        RETURN NEW;
    END IF;
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION USING MESSAGE = 'immutable_record', ERRCODE = '55000';
    END IF;
    IF NEW.recorded_at IS NULL THEN
        NEW.recorded_at := clock_timestamp();
    END IF;
    IF NEW.valid_from_open AND NEW.valid_from IS NOT NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'open_with_value', ERRCODE = '23514';
    END IF;
    IF NEW.valid_to_open AND NEW.valid_to IS NOT NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'open_with_value', ERRCODE = '23514';
    END IF;
    IF NEW.valid_from IS NOT NULL AND NEW.valid_to IS NOT NULL AND NEW.valid_from > NEW.valid_to THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_interval', ERRCODE = '23514';
    END IF;
    SELECT * INTO v_pred FROM prv.predicate WHERE code = NEW.predicate;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'unknown_predicate', ERRCODE = '23503';
    END IF;
    IF NEW.value_type <> v_pred.value_type THEN
        RAISE EXCEPTION USING MESSAGE = 'value_type_mismatch', ERRCODE = '23514';
    END IF;
    IF NOT (NEW.canonical_target_kind = ANY(v_pred.applicable_kinds)) THEN
        RAISE EXCEPTION USING MESSAGE = 'predicate_scope_mismatch', ERRCODE = '23514';
    END IF;
    IF NEW.schema_version <> '1' OR NEW.canonicalization_version <> '2' THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_schema_version', ERRCODE = '23514';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM prv.version_catalog
                   WHERE kind = NEW.canonical_target_kind AND version_id = NEW.canonical_version_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'canonical_version_missing', ERRCODE = '23503';
    END IF;
    IF prv.canonical_entity(NEW.canonical_target_kind, NEW.canonical_version_id) <> NEW.canonical_target_id THEN
        RAISE EXCEPTION USING MESSAGE = 'canonical_target_mismatch', ERRCODE = '23514';
    END IF;
    IF NEW.subject_kind <> NEW.canonical_target_kind OR NEW.subject_id <> NEW.canonical_target_id THEN
        RAISE EXCEPTION USING MESSAGE = 'subject_mismatch', ERRCODE = '23514';
    END IF;
    v_actual := prv.canonical_value(NEW.canonical_target_kind, NEW.canonical_version_id, NEW.predicate);
    v_expected := prv._fact_digest(v_actual,NEW.canonicalization_version);
    IF NEW.value_digest IS DISTINCT FROM v_expected THEN
        RAISE EXCEPTION USING MESSAGE = 'value_digest_mismatch', ERRCODE = '23514';
    END IF;
    SELECT * INTO v_decision FROM gov.editorial_decision WHERE id = NEW.decision_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'missing_decision', ERRCODE = '23503';
    END IF;
    IF v_decision.status <> 'effective' OR v_decision.organization_id <> NEW.organization_id
       OR v_decision.decision_kind NOT IN ('accept','correct','other','publish','rename','resolve') THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_decision', ERRCODE = '23514';
    END IF;
    v_owner_orgs := ext._receipt_orgs(NEW.canonical_target_kind, NEW.canonical_target_id, NEW.canonical_version_id);
    IF v_owner_orgs IS NULL OR cardinality(v_owner_orgs) = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_scope', DETAIL = 'missing_canonical_owner', ERRCODE = '23514';
    END IF;
    IF NOT (NEW.organization_id = ANY(v_owner_orgs)) THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_scope', DETAIL = 'receipt_organization_not_canonical_owner', ERRCODE = '23514';
    END IF;
    IF NEW.recorded_at < v_decision.decided_at THEN
        RAISE EXCEPTION USING MESSAGE = 'temporal_order_violation', ERRCODE = '23514';
    END IF;
    IF left(NEW.canonical_target_kind,4)='ext_' AND NOT EXISTS (
        SELECT FROM ext.revision r WHERE r.version_id=NEW.canonical_version_id
           AND r.kind=NEW.canonical_target_kind AND r.organization_id=NEW.organization_id
           AND r.recorded_at<=NEW.recorded_at
           AND (r.valid_from,r.valid_to,r.valid_from_open,r.valid_to_open)
             IS NOT DISTINCT FROM (NEW.valid_from,NEW.valid_to,NEW.valid_from_open,NEW.valid_to_open)
    ) THEN RAISE EXCEPTION 'receipt_revision_mismatch' USING ERRCODE='23514'; END IF;
    IF NEW.supersedes_id IS NOT NULL THEN
        IF NOT EXISTS (
            SELECT 1 FROM prv.accepted_fact prev_fact
             WHERE prev_fact.id = NEW.supersedes_id
               AND prev_fact.organization_id = NEW.organization_id
               AND prev_fact.canonical_target_kind = NEW.canonical_target_kind
               AND prev_fact.canonical_target_id = NEW.canonical_target_id
               AND prev_fact.predicate = NEW.predicate
               AND prev_fact.recorded_at <= NEW.recorded_at
        ) THEN
            RAISE EXCEPTION USING MESSAGE = 'invalid_supersedes', ERRCODE = '23514';
        END IF;
    END IF;
    RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION prv.assert_receipt(p_receipt_id uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp SET TimeZone='UTC' SET DateStyle='ISO, YMD'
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
    v_owner_orgs := ext._receipt_orgs(v_fact.canonical_target_kind, v_fact.canonical_target_id, v_fact.canonical_version_id);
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
    v_expected := prv._fact_digest(v_actual,v_fact.canonicalization_version);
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

CREATE OR REPLACE FUNCTION prv.accept_fact(
    p_token text, p_organization_id uuid, p_canonical_target_kind text,
    p_canonical_target_id uuid, p_canonical_version_id uuid, p_predicate text,
    p_claim_ids uuid[], p_scope_kind text, p_scope_id uuid, p_decision_id uuid,
    p_policy_ref text DEFAULT NULL,
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_supersedes_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp SET TimeZone='UTC' SET DateStyle='ISO, YMD'
AS $$
DECLARE
    v_scope text := 'prv.accept_fact:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_pred prv.predicate%ROWTYPE;
    v_actual jsonb;
    v_value_digest char(64);
    v_receipt uuid;
    v_claim uuid;
    v_entity uuid;
    v_result jsonb;
    v_recorded timestamptz := COALESCE(p_recorded_at, clock_timestamp());
    v_owner_orgs uuid[];
    v_orgs uuid[];
    v_decision gov.editorial_decision%ROWTYPE;
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, ext._module(p_canonical_target_kind),
        'accepted_fact', p_canonical_target_id::text, 'not_applicable', 'canonical');
    SELECT * INTO v_decision FROM gov.editorial_decision WHERE id = p_decision_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'missing_decision', ERRCODE = '23503';
    END IF;
    IF v_decision.status <> 'effective' OR v_decision.organization_id <> p_organization_id
       OR v_decision.decision_kind NOT IN ('accept','correct','other','publish','rename','resolve') THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_decision', ERRCODE = '23514';
    END IF;
    IF p_claim_ids IS NULL OR cardinality(p_claim_ids) = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'missing_basis', ERRCODE = '23514';
    END IF;
    SELECT * INTO v_pred FROM prv.predicate WHERE code = p_predicate;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'unknown_predicate', ERRCODE = '23503';
    END IF;
    IF NOT p_canonical_target_kind = ANY(v_pred.applicable_kinds) THEN
        RAISE EXCEPTION USING MESSAGE = 'predicate_scope_mismatch', ERRCODE = '23514';
    END IF;
    v_owner_orgs := ext._receipt_orgs(p_canonical_target_kind, p_canonical_target_id, p_canonical_version_id);
    IF v_owner_orgs IS NULL OR cardinality(v_owner_orgs) = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_scope', DETAIL = 'missing_canonical_owner', ERRCODE = '23514';
    END IF;
    IF NOT (p_organization_id = ANY(v_owner_orgs)) THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'receipt_organization_not_canonical_owner', ERRCODE = '42501';
    END IF;
    SELECT array_agg(DISTINCT x ORDER BY x) INTO v_orgs
      FROM unnest(v_owner_orgs || ARRAY[p_organization_id]) x WHERE x IS NOT NULL;
    PERFORM gov.authorize_joint(p_token, 'edit', v_orgs, ext._module(p_canonical_target_kind),
        'accepted_fact', p_canonical_target_id::text, 'not_applicable', 'canonical');
    IF p_scope_kind IS NULL OR p_scope_id IS NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_scope', ERRCODE = '23514';
    END IF;
    IF p_scope_kind <> 'organization' OR NOT (p_scope_id = ANY(v_owner_orgs)) THEN
        IF p_scope_kind IN ('organization','program','campus') THEN
            RAISE EXCEPTION USING MESSAGE = 'invalid_scope', DETAIL = 'scope does not include canonical owner organization', ERRCODE = '23514';
        END IF;
    END IF;
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id,
            'tk', p_canonical_target_kind, 'tid', p_canonical_target_id, 'ver', p_canonical_version_id,
            'pred', p_predicate, 'claims', p_claim_ids, 'sk', p_scope_kind, 'sid', p_scope_id,
            'dec', p_decision_id, 'policy', p_policy_ref, 'vf', p_valid_from, 'vt', p_valid_to,
            'vfo', p_valid_from_open, 'vto', p_valid_to_open, 'sup', p_supersedes_id,
            'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    v_actual := prv.canonical_value(p_canonical_target_kind, p_canonical_version_id, p_predicate);
    v_value_digest := prv._fact_digest(v_actual,'2');
    v_entity := prv.canonical_entity(p_canonical_target_kind, p_canonical_version_id);
    IF v_entity IS DISTINCT FROM p_canonical_target_id THEN
        RAISE EXCEPTION USING MESSAGE = 'canonical_target_mismatch', ERRCODE = '23514';
    END IF;
    INSERT INTO prv.accepted_fact(organization_id, subject_kind, subject_id,
        canonical_target_kind, canonical_target_id, canonical_version_id, predicate,
        value_type, value_digest, schema_version, canonicalization_version, decision_id,
        policy_ref, status, valid_from, valid_to, valid_from_open, valid_to_open,
        recorded_at, supersedes_id)
    VALUES (p_organization_id, p_canonical_target_kind, p_canonical_target_id,
        p_canonical_target_kind, p_canonical_target_id, p_canonical_version_id, p_predicate,
        v_pred.value_type, v_value_digest, '1', '2', p_decision_id,
        p_policy_ref, 'accepted', p_valid_from, p_valid_to,
        COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        v_recorded, p_supersedes_id)
    RETURNING id INTO v_receipt;
    FOR v_claim IN SELECT DISTINCT x FROM unnest(p_claim_ids) x LOOP
        INSERT INTO prv.accepted_fact_claim(accepted_fact_id, claim_id)
        VALUES (v_receipt, v_claim);
    END LOOP;
    INSERT INTO prv.accepted_fact_scope(accepted_fact_id, scope_kind, scope_id)
    VALUES (v_receipt, p_scope_kind, p_scope_id)
    ON CONFLICT DO NOTHING;
    INSERT INTO prv.accepted_fact_scope(accepted_fact_id, scope_kind, scope_id)
    SELECT v_receipt, 'organization', x
      FROM unnest(v_owner_orgs) x
    ON CONFLICT DO NOTHING;
    PERFORM prv.assert_receipt(v_receipt);
    v_result := jsonb_build_object('id', v_receipt, 'value_digest', v_value_digest,
        'canonicalization_version', '2',
        'canonical_version_id', p_canonical_version_id);
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;

-- Revalidate each eligible receipt under its recorded version. Compare
-- values rather than hashes from two encodings. Do not change any field
-- of a version 1 answer, even when a later receipt uses version 2.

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
    v_distinct boolean := false;
    v_first jsonb;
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
                v_value := prv.canonical_value(v_row.canonical_target_kind,
                    v_row.canonical_version_id, v_row.predicate);
                v_expected := prv._fact_digest(v_value,v_row.canonicalization_version);
                IF v_expected IS DISTINCT FROM v_row.value_digest THEN
                    RETURN jsonb_build_object('status','contradictory','reason','value_digest_mismatch');
                END IF;
                IF v_count = 0 THEN
                    v_first := v_value;
                ELSIF v_first IS DISTINCT FROM v_value THEN
                    v_distinct := true;
                END IF;
                v_count := v_count + 1;
                v_candidates := v_candidates || jsonb_build_array(jsonb_build_object(
                    'receipt_id', v_row.id, 'version_id', v_row.canonical_version_id,
                    'digest', v_row.value_digest, 'recorded_at', v_row.recorded_at)
                    || CASE WHEN v_row.canonicalization_version='2'
                            THEN jsonb_build_object('canonicalization_version','2')
                            ELSE '{}'::jsonb END);
            END IF;
        END;
    END LOOP;
    IF v_count = 0 THEN
        IF v_any_unknown THEN
            RETURN jsonb_build_object('status','unknown','reason','valid_period_unknown');
        END IF;
        RETURN jsonb_build_object('status','unknown','reason','no_known_valid_assertion');
    END IF;
    IF v_distinct THEN
        RETURN jsonb_build_object('status','contradictory','reason','conflicting_receipts',
            'candidates', v_candidates);
    END IF;
    RETURN ((v_candidates->0) - 'version_id') || jsonb_build_object(
        'status','known','reason',NULL,'value',v_first,
        'canonical_version_id',v_candidates->0->>'version_id');
END $$;

-- The bulk publisher must accept old and new receipts in one release.

CREATE OR REPLACE FUNCTION pub._audit_receipts(p_release_id uuid,k timestamptz)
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
         WHERE af.value_digest = prv._fact_digest(x.value_json, af.canonicalization_version)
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

-- Proposal hashes belong to the resolution ledger (0027). Its digest
-- still describes the native JSON value. Compare against that same
-- snapshot even when the new fact uses the portable wire representation.

CREATE OR REPLACE FUNCTION prv._resolution_receipt_guard() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    IF current_setting('transaction_isolation')<>'read committed' THEN
        PERFORM FROM gov.mutation_epoch WHERE scope='domain_registry' FOR SHARE;
    END IF;
    PERFORM FROM prv.predicate WHERE code=NEW.predicate FOR SHARE;
    IF NEW.policy_ref LIKE 'review:%' OR EXISTS (
        SELECT FROM prv.source_priority_policy p
        WHERE p.organization_id=ANY(ext._receipt_orgs(NEW.canonical_target_kind,
                NEW.canonical_target_id,NEW.canonical_version_id))
          AND p.subject_kind=NEW.canonical_target_kind
          AND p.predicate=NEW.predicate AND (NEW.valid_to IS NULL OR p.valid_from<NEW.valid_to)
          AND (NEW.valid_from IS NULL OR p.valid_to>NEW.valid_from)
    ) OR EXISTS (
        SELECT FROM gov.proposal_event e WHERE e.decision_id=NEW.decision_id
    ) THEN
        PERFORM cur.check(EXISTS (
            SELECT FROM gov.proposal_event e JOIN gov.proposal_revision r USING(task_id,revision_id)
            JOIN prv.resolution_task q USING(task_id)
            JOIN gov.proposal_event d ON d.task_id=e.task_id AND d.event_no=e.event_no-1
            WHERE e.receipt_id=NEW.id AND e.action='applied'
              AND d.action='approved' AND d.decision_id=NEW.decision_id
              AND q.organization_id=NEW.organization_id AND q.subject_id=NEW.subject_id
              AND q.subject_kind=NEW.subject_kind AND q.predicate=NEW.predicate
              AND q.subject_kind=NEW.canonical_target_kind AND q.subject_id=NEW.canonical_target_id
              AND NOT EXISTS (
                  SELECT FROM prv.source_priority_policy other
                  WHERE other.organization_id=ANY(ext._receipt_orgs(NEW.canonical_target_kind,
                        NEW.canonical_target_id,NEW.canonical_version_id))
                    AND other.organization_id<>q.organization_id AND other.subject_kind=q.subject_kind
                    AND other.predicate=q.predicate AND other.valid_from<=q.valid_on AND q.valid_on<other.valid_to
              )
              AND q.valid_on=NEW.valid_from AND q.valid_on+1=NEW.valid_to
              AND r.base_version=NEW.canonical_version_id AND r.winning_digest=prv.json_digest(
                    prv.canonical_value(NEW.canonical_target_kind,NEW.canonical_version_id,NEW.predicate))
              AND NEW.policy_ref='review:'||r.policy_id::text
        ),'reviewed_receipt_required');
    END IF;
    RETURN NULL;
END $$;
