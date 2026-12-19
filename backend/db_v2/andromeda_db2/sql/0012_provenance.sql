-- Link the existing provenance pipeline to the platform ownership resolver.
-- A reader must have access to every historical owner of a subject. A
-- receipt must retain exactly the owners of the version it was issued for,
-- even when a later revision adds a partner.
CREATE FUNCTION ext._receipt_orgs(k text,subject uuid,ref uuid) RETURNS uuid[]
LANGUAGE plpgsql STABLE SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    IF left(k,4)<>'ext_' THEN RETURN prv.canonical_owner_orgs(k,subject); END IF;
    RETURN (SELECT owners FROM ext.revision
             WHERE kind=k AND entity_id=subject AND version_id=ref);
END $$;
REVOKE ALL ON FUNCTION ext._receipt_orgs(text,uuid,uuid) FROM PUBLIC;

CREATE OR REPLACE FUNCTION prv.record_claim(
    p_token text, p_organization_id uuid, p_subject_kind text, p_subject_id uuid,
    p_predicate text, p_value_text text, p_value_number numeric, p_value_boolean boolean,
    p_value_date date, p_value_json jsonb, p_epistemic_status text,
    p_observation_id uuid, p_version text,
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_supersedes_id uuid DEFAULT NULL, p_asserted_at timestamptz DEFAULT NULL
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    claim_id uuid;
    v_orgs uuid[];
    v_obs prv.observation%ROWTYPE;
BEGIN
    PERFORM gov.require_permission(p_token, 'ingest', p_organization_id, 'ingestion',
        'claim', p_predicate, 'not_applicable', 'raw');
    IF NOT EXISTS (SELECT 1 FROM idn.identity WHERE entity_kind = p_subject_kind AND entity_id = p_subject_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'subject_not_found', ERRCODE = '23503';
    END IF;
    v_orgs := ext.owner_orgs(p_subject_kind, p_subject_id);
    IF v_orgs IS NULL OR cardinality(v_orgs) = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'missing_organization_scope', ERRCODE = '42501';
    END IF;
    PERFORM gov.authorize_joint(p_token, 'ingest', v_orgs, 'ingestion',
        'claim', p_predicate, 'not_applicable', 'raw');
    IF NOT (p_organization_id = ANY(v_orgs)) THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'claim_organization_not_owner', ERRCODE = '42501';
    END IF;
    IF p_observation_id IS NOT NULL THEN
        SELECT * INTO v_obs FROM prv.observation WHERE id = p_observation_id;
        IF NOT FOUND THEN
            RAISE EXCEPTION USING MESSAGE = 'observation_not_found', ERRCODE = '23503';
        END IF;
        IF v_obs.organization_id IS DISTINCT FROM p_organization_id THEN
            RAISE EXCEPTION USING MESSAGE = 'scope_mismatch', DETAIL = 'observation belongs to another organization', ERRCODE = '23514';
        END IF;
        IF v_obs.extraction_status <> 'ok' THEN
            RAISE EXCEPTION USING MESSAGE = 'observation_not_accepted', ERRCODE = '23514';
        END IF;
    END IF;
    INSERT INTO prv.claim(subject_kind, subject_id, predicate,
        value_text, value_number, value_boolean, value_date, value_json,
        epistemic_status, observation_id, version, valid_from, valid_to,
        valid_from_open, valid_to_open, supersedes_id, asserted_at, organization_id)
    VALUES (p_subject_kind, p_subject_id, p_predicate,
        p_value_text, p_value_number, p_value_boolean, p_value_date, p_value_json,
        COALESCE(p_epistemic_status, 'known'), p_observation_id, p_version,
        p_valid_from, p_valid_to, COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        p_supersedes_id, p_asserted_at, p_organization_id)
    RETURNING id INTO claim_id;
    INSERT INTO prv.claim_scope(claim_id, scope_kind, scope_id)
    VALUES (claim_id, 'organization', p_organization_id)
    ON CONFLICT DO NOTHING;
    RETURN claim_id;
END $$;

CREATE OR REPLACE FUNCTION prv.ensure_primary_claim(
    p_token text, p_organization_id uuid, p_subject_kind text, p_subject_id uuid,
    p_predicate text, p_value_text text, p_value_number numeric, p_value_boolean boolean,
    p_value_date date, p_value_json jsonb, p_observation_id uuid, p_version text,
    p_idempotency_key text
) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp SET TimeZone='UTC' SET DateStyle='ISO, YMD' AS $$
DECLARE
    scope_key text := 'primary_claim:'||p_organization_id::text;
    stored jsonb;
    cid uuid;
    receipt uuid;
    owners uuid[];
BEGIN
    PERFORM gov.require_permission(p_token,'ingest',p_organization_id,'ingestion',
        'claim',p_predicate,'not_applicable','raw');
    owners := ext.owner_orgs(p_subject_kind,p_subject_id);
    IF (p_organization_id=ANY(owners)) IS NOT TRUE THEN
        RAISE EXCEPTION 'permission_denied' USING ERRCODE='42501';
    END IF;
    PERFORM gov.authorize_joint(p_token,'ingest',owners,'ingestion',
        'claim',p_predicate,'not_applicable','raw');
    IF p_observation_id IS NULL OR NULLIF(btrim(p_idempotency_key),'') IS NULL THEN
        RAISE EXCEPTION 'missing_primary_input' USING ERRCODE='23514';
    END IF;
    stored := ing.idempotent_lookup(scope_key,p_idempotency_key,
        prv.json_digest(jsonb_build_array(p_subject_kind,p_subject_id,p_predicate,p_value_text,
            p_value_number,p_value_boolean,p_value_date,p_value_json,p_value_json IS NULL,p_observation_id,p_version)));
    IF stored IS NOT NULL THEN
        cid := (stored->>'id')::uuid;
    ELSE
        -- Prefer the exact claim already committed under this acceptance
        -- key, even if a separate identical candidate predates the receipt.
        SELECT (result_json->>'id')::uuid INTO receipt FROM ing.idempotency_record
         WHERE scope='prv.accept_fact:'||p_organization_id::text
           AND idempotency_key=p_idempotency_key AND state='completed';
        SELECT c.id INTO cid FROM prv.claim c
         WHERE c.organization_id=p_organization_id AND c.observation_id=p_observation_id
           AND c.subject_kind=p_subject_kind AND c.subject_id=p_subject_id AND c.predicate=p_predicate
           AND c.version=p_version AND c.epistemic_status='known' AND c.claim_status IN ('candidate','accepted')
           AND (c.value_text,c.value_number,c.value_boolean,c.value_date,c.value_json)
             IS NOT DISTINCT FROM (p_value_text,p_value_number,p_value_boolean,p_value_date,p_value_json)
           AND c.valid_from IS NULL AND c.valid_to IS NULL AND NOT c.valid_from_open AND NOT c.valid_to_open
           AND c.asserted_at IS NULL AND c.supersedes_id IS NULL AND c.retracted_at IS NULL
           AND (receipt IS NULL OR EXISTS (SELECT FROM prv.accepted_fact_claim f
                WHERE f.accepted_fact_id=receipt AND f.claim_id=c.id))
         ORDER BY c.recorded_at,c.id LIMIT 1;
        IF receipt IS NOT NULL AND cid IS NULL THEN
            RAISE EXCEPTION 'incompatible_claim_receipt' USING ERRCODE='23514';
        END IF;
        IF cid IS NULL THEN
            cid := prv.record_claim(p_token,p_organization_id,p_subject_kind,p_subject_id,p_predicate,
                p_value_text,p_value_number,p_value_boolean,p_value_date,p_value_json,'known',
                p_observation_id,p_version);
        END IF;
    END IF;
    PERFORM gov.require_permission(p_token,'ingest',p_organization_id,'ingestion',
        'evidence_link',cid::text,'not_applicable','raw');
    IF stored IS NULL THEN
        IF NOT EXISTS (SELECT FROM prv.evidence_link WHERE claim_id=cid
             AND observation_id=p_observation_id AND organization_id=p_organization_id
             AND fragment_id IS NULL AND evidence_role='supports' AND strength='primary'
             AND quoted_text IS NULL AND availability_status='available') THEN
            PERFORM prv.link_evidence(p_token,p_organization_id,cid,p_observation_id,NULL,
                                      'supports','primary',NULL,'available');
        END IF;
        PERFORM ing.idempotent_finish(scope_key,p_idempotency_key,jsonb_build_object('id',cid));
    END IF;
    RETURN cid;
END $$;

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
    IF NEW.schema_version <> '1' OR NEW.canonicalization_version <> '1' THEN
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
    v_expected := prv.json_digest(v_actual);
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
    v_value_digest := prv.json_digest(v_actual);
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
        v_pred.value_type, v_value_digest, '1', '1', p_decision_id,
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
        'canonical_version_id', p_canonical_version_id);
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;

CREATE OR REPLACE FUNCTION prv.retract_fact(
    p_token text, p_organization_id uuid, p_receipt_id uuid, p_decision_id uuid
) RETURNS timestamptz
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_ts timestamptz;
    v_fact prv.accepted_fact%ROWTYPE;
    v_orgs uuid[];
BEGIN
    -- Resolve the module without disclosing any foreign claim.
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id,
        coalesce((SELECT ext._module(f.canonical_target_kind) FROM prv.accepted_fact f
                   WHERE f.id=p_receipt_id AND f.organization_id=p_organization_id),'academic'),
        'accepted_fact', p_receipt_id::text, 'not_applicable', 'canonical');
    SELECT * INTO v_fact FROM prv.accepted_fact WHERE id = p_receipt_id FOR UPDATE;
    IF NOT FOUND OR v_fact.status <> 'accepted' OR v_fact.retracted_at IS NOT NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'receipt_not_found_or_not_retractable', ERRCODE = '23503';
    END IF;
    IF v_fact.organization_id <> p_organization_id THEN
        RAISE EXCEPTION USING MESSAGE = 'scope_mismatch', ERRCODE = '23514';
    END IF;
    v_orgs := ext.owner_orgs(v_fact.canonical_target_kind, v_fact.canonical_target_id);
    IF v_orgs IS NULL OR cardinality(v_orgs) = 0 OR NOT (p_organization_id = ANY(v_orgs)) THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'organization_not_canonical_owner', ERRCODE = '42501';
    END IF;
    PERFORM gov.authorize_joint(p_token, 'edit', v_orgs, ext._module(v_fact.canonical_target_kind),
        'accepted_fact', p_receipt_id::text, 'not_applicable', 'canonical');
    IF NOT EXISTS (SELECT 1 FROM gov.editorial_decision d
                   WHERE d.id = p_decision_id AND d.organization_id = p_organization_id
                     AND d.status = 'effective' AND d.decision_kind IN ('retract','correct','other')) THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_decision', ERRCODE = '23503';
    END IF;
    v_ts := clock_timestamp();
    UPDATE prv.accepted_fact SET status = 'retracted', retracted_at = v_ts
     WHERE id = p_receipt_id AND status = 'accepted';
    RETURN v_ts;
END $$;

CREATE OR REPLACE FUNCTION prv.canonical_version_at_checked(
    p_token text, p_kind text, p_entity_id uuid, p_valid_on date, p_known_at timestamptz
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp SET TimeZone='UTC' SET DateStyle='ISO, YMD'
AS $$
DECLARE
    v_orgs uuid[];
BEGIN
    PERFORM gov._resolve_session(p_token);
    v_orgs := ext.owner_orgs(p_kind, p_entity_id);
    IF v_orgs IS NULL OR cardinality(v_orgs) = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'missing_organization_scope', ERRCODE = '42501';
    END IF;
    PERFORM gov.authorize_joint(p_token, 'read', v_orgs, ext._module(p_kind),
        p_kind, p_entity_id::text, 'not_applicable', 'canonical');
    RETURN prv.canonical_version_at(p_kind, p_entity_id, p_valid_on, p_known_at);
END $$;

CREATE OR REPLACE FUNCTION prv.canonical_history_checked(
    p_token text, p_kind text, p_entity_id uuid
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp SET TimeZone='UTC' SET DateStyle='ISO, YMD'
AS $$
DECLARE
    v_orgs uuid[];
BEGIN
    PERFORM gov._resolve_session(p_token);
    v_orgs := ext.owner_orgs(p_kind, p_entity_id);
    IF v_orgs IS NULL OR cardinality(v_orgs) = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'missing_organization_scope', ERRCODE = '42501';
    END IF;
    PERFORM gov.authorize_joint(p_token, 'read', v_orgs, ext._module(p_kind),
        p_kind, p_entity_id::text, 'not_applicable', 'canonical');
    RETURN prv.canonical_history(p_kind, p_entity_id);
END $$;

CREATE OR REPLACE FUNCTION prv.accepted_fact_at_checked(
    p_token text, p_predicate text, p_canonical_target_kind text,
    p_canonical_target_id uuid, p_valid_on date, p_known_at timestamptz
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp SET TimeZone='UTC' SET DateStyle='ISO, YMD'
AS $$
DECLARE
    v_orgs uuid[];
BEGIN
    PERFORM gov._resolve_session(p_token);
    v_orgs := ext.owner_orgs(p_canonical_target_kind, p_canonical_target_id);
    IF v_orgs IS NULL OR cardinality(v_orgs) = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'missing_organization_scope', ERRCODE = '42501';
    END IF;
    PERFORM gov.authorize_joint(p_token, 'read', v_orgs, ext._module(p_canonical_target_kind),
        p_canonical_target_kind, p_canonical_target_id::text, 'not_applicable', 'canonical');
    RETURN prv.accepted_fact_at(p_predicate, p_canonical_target_kind, p_canonical_target_id, p_valid_on, p_known_at);
END $$;

-- Keep unknown endpoint semantics identical in facts and selection.
CREATE OR REPLACE FUNCTION prv._period_contains(f date,t date,fo boolean,t_open boolean,d date)
RETURNS text LANGUAGE sql IMMUTABLE SET search_path=pg_catalog,pg_temp AS $$
 SELECT CASE pub._period_state(f,t,fo,t_open,d)
            WHEN 'outside' THEN 'no' WHEN 'active' THEN 'yes' ELSE 'unknown' END
$$;

CREATE OR REPLACE FUNCTION prv.canonical_version_at(
    p_kind text, p_entity_id uuid, p_valid_on date, p_known_at timestamptz
) RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_rec record;
    v_any_visible boolean := false;
    v_any_unknown boolean := false;
    v_candidates jsonb := '[]'::jsonb;
    v_distinct int;
    v_count int := 0;
BEGIN
    IF p_valid_on IS NULL OR p_known_at IS NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'both_temporal_axes_required', ERRCODE = '22023';
    END IF;
    SELECT EXISTS (SELECT 1 FROM prv.version_catalog vc
                   WHERE vc.kind = p_kind AND vc.entity_id = p_entity_id
                     AND vc.recorded_at <= p_known_at) INTO v_any_visible;
    IF NOT v_any_visible THEN
        RETURN jsonb_build_object('status','unknown','reason','no_known_valid_assertion');
    END IF;
    FOR v_rec IN
        SELECT vc.* FROM pub._visible_versions(p_valid_on,p_known_at,left(p_kind,4)='ext_',
                                                p_kind,p_entity_id) f
          JOIN prv.version_catalog vc ON vc.kind=f.kind AND vc.version_id=f.version_id
         WHERE vc.kind=p_kind AND vc.entity_id=p_entity_id
         ORDER BY vc.recorded_at,vc.version_id
    LOOP
        IF prv._period_contains(v_rec.valid_from, v_rec.valid_to,
                                v_rec.valid_from_open, v_rec.valid_to_open, p_valid_on) = 'unknown' THEN
            v_any_unknown := true;
        ELSIF prv._period_contains(v_rec.valid_from, v_rec.valid_to,
                                   v_rec.valid_from_open, v_rec.valid_to_open, p_valid_on) = 'yes' THEN
            v_count := v_count + 1;
            v_candidates := v_candidates || jsonb_build_array(jsonb_build_object(
                'version_id', v_rec.version_id, 'recorded_at', v_rec.recorded_at,
                'canonical_json', v_rec.canonical_json,
                'digest', prv.json_digest(v_rec.canonical_json)));
        END IF;
    END LOOP;
    IF v_count = 0 THEN
        IF v_any_unknown THEN
            RETURN jsonb_build_object('status','unknown','reason','valid_period_unknown');
        END IF;
        RETURN jsonb_build_object('status','unknown','reason','no_valid_assertion');
    END IF;
    SELECT count(DISTINCT (c ->> 'digest')) INTO v_distinct FROM jsonb_array_elements(v_candidates) c;
    IF v_distinct > 1 THEN
        RETURN jsonb_build_object('status','contradictory','reason','overlapping_accepted_versions',
            'candidates', v_candidates);
    END IF;
    RETURN jsonb_build_object('status','known','reason',NULL,
        'version_id', v_candidates -> 0 ->> 'version_id',
        'recorded_at', v_candidates -> 0 ->> 'recorded_at',
        'canonical_json', v_candidates -> 0 -> 'canonical_json',
        'digest', v_candidates -> 0 ->> 'digest');
END $$;
