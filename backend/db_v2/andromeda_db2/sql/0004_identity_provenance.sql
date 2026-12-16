-- Andromeda DB 2.0 Stage 05.1 — 0004 identity, temporal catalog, provenance receipts

-- ============================================================
-- idn tables
-- ============================================================
CREATE TABLE idn.identity_change (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id uuid NOT NULL REFERENCES core.organization(id),
    change_kind text NOT NULL CHECK (change_kind IN ('merge','split','unmerge','rename','recode','transfer','other')),
    effective_at timestamptz NOT NULL,
    decision_id uuid NOT NULL REFERENCES gov.editorial_decision(id),
    before_snapshot jsonb NOT NULL,
    after_snapshot jsonb NOT NULL,
    before_digest char(64) NOT NULL,
    after_digest char(64) NOT NULL,
    status text NOT NULL DEFAULT 'applied' CHECK (status IN ('proposed','applied','reverted')),
    actor_id uuid NOT NULL REFERENCES gov.actor(id),
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    reverts_change_id uuid UNIQUE REFERENCES idn.identity_change(id),
    reverted_by_change_id uuid UNIQUE REFERENCES idn.identity_change(id)
);

CREATE TABLE idn.identity_change_source (
    change_id uuid NOT NULL REFERENCES idn.identity_change(id),
    entity_kind text NOT NULL,
    entity_id uuid NOT NULL,
    PRIMARY KEY (change_id, entity_kind, entity_id),
    FOREIGN KEY (entity_kind, entity_id) REFERENCES idn.identity(entity_kind, entity_id)
);
CREATE TABLE idn.identity_change_target (
    change_id uuid NOT NULL REFERENCES idn.identity_change(id),
    entity_kind text NOT NULL,
    entity_id uuid NOT NULL,
    PRIMARY KEY (change_id, entity_kind, entity_id),
    FOREIGN KEY (entity_kind, entity_id) REFERENCES idn.identity(entity_kind, entity_id)
);
CREATE TABLE idn.identity_redirect (
    id bigserial PRIMARY KEY,
    from_kind text NOT NULL,
    from_id uuid NOT NULL,
    to_kind text NOT NULL,
    to_id uuid NOT NULL,
    relation_kind text NOT NULL CHECK (relation_kind IN ('merge','split')),
    change_id uuid NOT NULL REFERENCES idn.identity_change(id),
    valid_from timestamptz NOT NULL,
    valid_to timestamptz,
    active boolean NOT NULL DEFAULT true,
    CHECK (valid_to IS NULL OR valid_to >= valid_from),
    FOREIGN KEY (from_kind, from_id) REFERENCES idn.identity(entity_kind, entity_id),
    FOREIGN KEY (to_kind, to_id) REFERENCES idn.identity(entity_kind, entity_id),
    UNIQUE (from_kind, from_id, to_kind, to_id, change_id)
);

CREATE FUNCTION idn.identity_change_guard() RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    IF NEW.before_snapshot IS NULL OR NEW.after_snapshot IS NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'missing_snapshot', ERRCODE = '23514';
    END IF;
    NEW.before_digest := prv.json_digest(NEW.before_snapshot);
    NEW.after_digest := prv.json_digest(NEW.after_snapshot);
    IF TG_OP = 'INSERT' THEN
        RETURN NEW;
    END IF;
    RAISE EXCEPTION USING MESSAGE = 'immutable_record', ERRCODE = '55000';
END $$;
CREATE TRIGGER identity_change_insert_guard BEFORE INSERT ON idn.identity_change
    FOR EACH ROW EXECUTE FUNCTION idn.identity_change_guard();

CREATE FUNCTION idn.identity_change_mutation_guard() RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION USING MESSAGE = 'immutable_record', ERRCODE = '55000';
    END IF;
    IF (to_jsonb(OLD) - 'status' - 'reverted_by_change_id')
       IS DISTINCT FROM (to_jsonb(NEW) - 'status' - 'reverted_by_change_id') THEN
        RAISE EXCEPTION USING MESSAGE = 'immutable_record', ERRCODE = '55000';
    END IF;
    IF NOT (OLD.status = 'applied' AND OLD.reverted_by_change_id IS NULL
            AND NEW.status = 'reverted' AND NEW.reverted_by_change_id IS NOT NULL) THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_identity_change_transition', ERRCODE = '23514';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER identity_change_mutation_guard BEFORE UPDATE OR DELETE ON idn.identity_change
    FOR EACH ROW EXECUTE FUNCTION idn.identity_change_mutation_guard();

CREATE TRIGGER identity_change_source_immutable BEFORE UPDATE OR DELETE ON idn.identity_change_source
    FOR EACH ROW EXECUTE FUNCTION prv.immutable_row();
CREATE TRIGGER identity_change_target_immutable BEFORE UPDATE OR DELETE ON idn.identity_change_target
    FOR EACH ROW EXECUTE FUNCTION prv.immutable_row();
CREATE TRIGGER identity_redirect_immutable BEFORE UPDATE OR DELETE ON idn.identity_redirect
    FOR EACH ROW EXECUTE FUNCTION prv.immutable_row();

CREATE TABLE idn.external_identifier (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id uuid NOT NULL REFERENCES core.organization(id),
    scheme text NOT NULL CHECK (length(btrim(scheme)) > 0),
    issuer text NOT NULL CHECK (length(btrim(issuer)) > 0),
    publisher_kind text NOT NULL CHECK (publisher_kind IN ('organization','external_organization','source','unknown')),
    publisher_id uuid,
    organization_scope_id uuid NOT NULL REFERENCES core.organization(id),
    entity_type text NOT NULL CHECK (length(btrim(entity_type)) > 0),
    value text NOT NULL CHECK (length(btrim(value)) > 0),
    subject_kind text NOT NULL,
    subject_id uuid NOT NULL,
    valid_from date,
    valid_to date,
    valid_from_open boolean NOT NULL DEFAULT false,
    valid_to_open boolean NOT NULL DEFAULT false,
    verification_status text NOT NULL CHECK (verification_status IN ('verified','candidate','rejected','unverified')),
    resolution_kind text NOT NULL CHECK (resolution_kind IN (
        'new_scope','idempotent_duplicate','disjoint_new','reuse_after_period',
        'overlap_conflict','overlap_different_entity_conflict','review_required_unknown_period',
        'editorial_overlap_allowed')),
    resolution_decision_id uuid REFERENCES gov.editorial_decision(id),
    supersedes_id uuid REFERENCES idn.external_identifier(id),
    retracted_at timestamptz,
    observation_id uuid NOT NULL REFERENCES prv.observation(id),
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    FOREIGN KEY (subject_kind, subject_id) REFERENCES idn.identity(entity_kind, entity_id),
    CHECK (subject_kind = entity_type),
    CHECK (publisher_kind = 'unknown' OR publisher_id IS NOT NULL),
    CHECK (NOT valid_from_open OR valid_from IS NULL),
    CHECK (NOT valid_to_open OR valid_to IS NULL),
    CHECK (valid_from IS NULL OR valid_to IS NULL OR valid_from <= valid_to),
    CHECK ((resolution_kind = 'editorial_overlap_allowed') = (resolution_decision_id IS NOT NULL))
);
CREATE INDEX external_identifier_scoped_key_idx ON idn.external_identifier
    (scheme, issuer, publisher_kind, publisher_id, organization_scope_id, entity_type, value);

CREATE FUNCTION idn.external_identifier_guard() RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_obs prv.observation%ROWTYPE;
    v_identity idn.identity%ROWTYPE;
BEGIN
    IF NEW.valid_from_open AND NEW.valid_from IS NOT NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'open_with_value', ERRCODE = '23514';
    END IF;
    IF NEW.valid_to_open AND NEW.valid_to IS NOT NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'open_with_value', ERRCODE = '23514';
    END IF;
    IF NEW.valid_from IS NOT NULL AND NEW.valid_to IS NOT NULL AND NEW.valid_from > NEW.valid_to THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_interval', ERRCODE = '23514';
    END IF;
    SELECT * INTO v_obs FROM prv.observation WHERE id = NEW.observation_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'observation_not_found', ERRCODE = '23503';
    END IF;
    IF v_obs.extraction_status <> 'ok' THEN
        RAISE EXCEPTION USING MESSAGE = 'observation_not_accepted', ERRCODE = '23514';
    END IF;
    IF NEW.recorded_at < v_obs.observed_at THEN
        RAISE EXCEPTION USING MESSAGE = 'temporal_order_violation', ERRCODE = '23514';
    END IF;
    SELECT * INTO v_identity FROM idn.identity
     WHERE entity_kind = NEW.subject_kind AND entity_id = NEW.subject_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'entity_not_found', ERRCODE = '23503';
    END IF;
    IF v_identity.status <> 'active' THEN
        RAISE EXCEPTION USING MESSAGE = 'subject_merged', ERRCODE = '23514';
    END IF;
    IF NEW.resolution_decision_id IS NOT NULL THEN
        IF NOT EXISTS (SELECT 1 FROM gov.editorial_decision d
                       WHERE d.id = NEW.resolution_decision_id AND d.status = 'effective'
                         AND d.organization_id = NEW.organization_id
                         AND d.decision_kind IN ('resolve','other','correct','accept')) THEN
            RAISE EXCEPTION USING MESSAGE = 'invalid_overlap_decision', ERRCODE = '23503';
        END IF;
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER external_identifier_guard BEFORE INSERT ON idn.external_identifier
    FOR EACH ROW EXECUTE FUNCTION idn.external_identifier_guard();
CREATE TRIGGER external_identifier_immutable BEFORE UPDATE OR DELETE ON idn.external_identifier
    FOR EACH ROW EXECUTE FUNCTION prv.immutable_row();

CREATE TABLE idn.identity_match (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id uuid NOT NULL REFERENCES core.organization(id),
    target_kind text NOT NULL,
    target_id uuid NOT NULL,
    candidate_kind text NOT NULL,
    candidate_id uuid NOT NULL,
    match_status text NOT NULL CHECK (match_status IN ('proposed','confirmed','rejected','unmerged')),
    confidence numeric CHECK (confidence IS NULL OR (confidence >= 0 AND confidence <= 100)),
    method text NOT NULL CHECK (method IN ('exact_code','exact_name','composite','manual','model','other')),
    decision_id uuid REFERENCES gov.editorial_decision(id),
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    supersedes_id uuid REFERENCES idn.identity_match(id),
    retracted_at timestamptz,
    FOREIGN KEY (target_kind, target_id) REFERENCES idn.identity(entity_kind, entity_id),
    CHECK (match_status = 'proposed' OR decision_id IS NOT NULL)
);
CREATE UNIQUE INDEX identity_match_active_confirmed
    ON idn.identity_match(organization_id, target_kind, target_id, candidate_kind, candidate_id)
    WHERE match_status = 'confirmed' AND retracted_at IS NULL;

CREATE TABLE idn.identity_match_evidence (
    match_id uuid NOT NULL REFERENCES idn.identity_match(id),
    evidence_kind text NOT NULL CHECK (evidence_kind IN ('observation','claim','external_identifier')),
    evidence_id uuid NOT NULL,
    PRIMARY KEY (match_id, evidence_kind, evidence_id)
);
CREATE FUNCTION idn.match_evidence_guard() RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    IF NEW.evidence_kind = 'observation' THEN
        IF NOT EXISTS (SELECT 1 FROM prv.observation WHERE id = NEW.evidence_id) THEN
            RAISE EXCEPTION USING MESSAGE = 'evidence_not_found', ERRCODE = '23503';
        END IF;
    ELSIF NEW.evidence_kind = 'claim' THEN
        IF NOT EXISTS (SELECT 1 FROM prv.claim WHERE id = NEW.evidence_id) THEN
            RAISE EXCEPTION USING MESSAGE = 'evidence_not_found', ERRCODE = '23503';
        END IF;
    ELSIF NEW.evidence_kind = 'external_identifier' THEN
        IF NOT EXISTS (SELECT 1 FROM idn.external_identifier WHERE id = NEW.evidence_id) THEN
            RAISE EXCEPTION USING MESSAGE = 'evidence_not_found', ERRCODE = '23503';
        END IF;
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER identity_match_evidence_guard BEFORE INSERT ON idn.identity_match_evidence
    FOR EACH ROW EXECUTE FUNCTION idn.match_evidence_guard();
CREATE TRIGGER identity_match_evidence_immutable BEFORE UPDATE OR DELETE ON idn.identity_match_evidence
    FOR EACH ROW EXECUTE FUNCTION prv.immutable_row();

CREATE FUNCTION idn.identity_match_insert_guard() RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM idn.identity WHERE entity_kind = NEW.target_kind AND entity_id = NEW.target_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'entity_not_found', ERRCODE = '23503';
    END IF;
    IF NEW.candidate_kind = 'external_identifier' THEN
        IF NOT EXISTS (SELECT 1 FROM idn.external_identifier WHERE id = NEW.candidate_id) THEN
            RAISE EXCEPTION USING MESSAGE = 'candidate_not_found', ERRCODE = '23503';
        END IF;
    ELSE
        IF NOT EXISTS (SELECT 1 FROM idn.identity WHERE entity_kind = NEW.candidate_kind AND entity_id = NEW.candidate_id) THEN
            RAISE EXCEPTION USING MESSAGE = 'candidate_not_found', ERRCODE = '23503';
        END IF;
        IF NEW.candidate_kind = NEW.target_kind AND NEW.candidate_id = NEW.target_id THEN
            RAISE EXCEPTION USING MESSAGE = 'self_match', ERRCODE = '23514';
        END IF;
    END IF;
    IF NEW.decision_id IS NOT NULL AND NOT EXISTS (
        SELECT 1 FROM gov.editorial_decision d WHERE d.id = NEW.decision_id
          AND d.status = 'effective' AND d.organization_id = NEW.organization_id
    ) THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_decision', ERRCODE = '23503';
    END IF;
    RETURN NEW;
END $$;
CREATE FUNCTION idn.identity_match_mutation_guard() RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION USING MESSAGE = 'immutable_record', ERRCODE = '55000';
    END IF;
    IF (to_jsonb(OLD) - 'match_status' - 'decision_id')
       IS DISTINCT FROM (to_jsonb(NEW) - 'match_status' - 'decision_id') THEN
        RAISE EXCEPTION USING MESSAGE = 'immutable_record', ERRCODE = '55000';
    END IF;
    IF NOT (OLD.match_status = 'proposed' AND NEW.match_status IN ('confirmed','rejected')) THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_match_transition', ERRCODE = '23514';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER identity_match_insert_guard BEFORE INSERT ON idn.identity_match
    FOR EACH ROW EXECUTE FUNCTION idn.identity_match_insert_guard();
CREATE TRIGGER identity_match_mutation_guard BEFORE UPDATE OR DELETE ON idn.identity_match
    FOR EACH ROW EXECUTE FUNCTION idn.identity_match_mutation_guard();

-- Period helpers that never treat unknown as infinity.
CREATE FUNCTION idn.period_disjoint(
    f1 date, t1 date, fo1 boolean, to1 boolean,
    f2 date, t2 date, fo2 boolean, to2 boolean
) RETURNS boolean
LANGUAGE plpgsql IMMUTABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    r1 daterange;
    r2 daterange;
BEGIN
    IF (f1 IS NULL AND NOT fo1) OR (t1 IS NULL AND NOT to1)
       OR (f2 IS NULL AND NOT fo2) OR (t2 IS NULL AND NOT to2) THEN
        RETURN false; -- cannot prove disjoint with unknown boundary
    END IF;
    r1 := daterange(COALESCE(f1, '-infinity'::date), COALESCE(t1, 'infinity'::date), '[)');
    r2 := daterange(COALESCE(f2, '-infinity'::date), COALESCE(t2, 'infinity'::date), '[)');
    RETURN NOT (r1 && r2);
END $$;

CREATE FUNCTION idn.period_unknown(f date, t date, fo boolean, t_open boolean) RETURNS boolean
LANGUAGE sql IMMUTABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT (f IS NULL AND NOT fo) OR (t IS NULL AND NOT t_open)
$$;

-- ============================================================
-- identity operations
-- ============================================================
CREATE FUNCTION idn.register_external_identifier(
    p_token text, p_organization_id uuid, p_scheme text, p_issuer text,
    p_publisher_kind text, p_publisher_id uuid, p_organization_scope_id uuid,
    p_entity_type text, p_value text, p_subject_kind text, p_subject_id uuid,
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_verification_status text DEFAULT 'unverified',
    p_observation_id uuid DEFAULT NULL,
    p_resolution_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'idn.register_external_identifier:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_lock_key text;
    v_existing idn.external_identifier%ROWTYPE;
    v_found_existing boolean := false;
    v_exact_id uuid;
    v_any_overlap boolean := false;
    v_any_unknown boolean := false;
    v_any_diff_subject boolean := false;
    v_any_same_subject boolean := false;
    v_outcome text;
    v_resolution text;
    v_verification text := p_verification_status;
    v_new_id uuid;
    v_result jsonb;
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'external_identifier', p_scheme || ':' || p_value, 'not_applicable', 'canonical');
    IF p_scheme IS NULL OR p_issuer IS NULL OR p_value IS NULL OR p_entity_type IS NULL
       OR p_subject_kind IS NULL OR p_entity_type <> p_subject_kind THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_external_identifier_scope', ERRCODE = '23514';
    END IF;
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object(
            'org', p_organization_id, 'scheme', p_scheme, 'issuer', p_issuer,
            'pub_kind', p_publisher_kind, 'pub_id', p_publisher_id,
            'org_scope', p_organization_scope_id, 'etype', p_entity_type, 'value', p_value,
            'sk', p_subject_kind, 'sid', p_subject_id, 'vf', p_valid_from, 'vt', p_valid_to,
            'vfo', p_valid_from_open, 'vto', p_valid_to_open, 'ver', p_verification_status,
            'obs', p_observation_id, 'decision', p_resolution_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    v_lock_key := 'idn:ext:' || md5(concat_ws(chr(1), p_scheme, p_issuer, p_publisher_kind,
        COALESCE(p_publisher_id::text,''), p_organization_scope_id::text, p_entity_type, p_value));
    PERFORM pg_advisory_xact_lock(hashtextextended(v_lock_key, 0));
    IF idn.period_unknown(p_valid_from, p_valid_to, p_valid_from_open, p_valid_to_open) THEN
        v_any_unknown := true;
    END IF;
    FOR v_existing IN
        SELECT * FROM idn.external_identifier e
         WHERE e.scheme = p_scheme AND e.issuer = p_issuer
           AND e.publisher_kind = p_publisher_kind
           AND e.publisher_id IS NOT DISTINCT FROM p_publisher_id
           AND e.organization_scope_id = p_organization_scope_id
           AND e.entity_type = p_entity_type AND e.value = p_value
           AND e.retracted_at IS NULL
         ORDER BY e.recorded_at, e.id
    LOOP
        v_found_existing := true;
        IF v_existing.subject_kind = p_subject_kind AND v_existing.subject_id = p_subject_id
           AND v_existing.valid_from IS NOT DISTINCT FROM p_valid_from
           AND v_existing.valid_to IS NOT DISTINCT FROM p_valid_to
           AND v_existing.valid_from_open = p_valid_from_open
           AND v_existing.valid_to_open = p_valid_to_open THEN
            v_exact_id := v_existing.id;
        ELSIF idn.period_unknown(p_valid_from, p_valid_to, p_valid_from_open, p_valid_to_open)
              OR idn.period_unknown(v_existing.valid_from, v_existing.valid_to, v_existing.valid_from_open, v_existing.valid_to_open) THEN
            v_any_unknown := true;
        ELSIF idn.period_disjoint(p_valid_from, p_valid_to, p_valid_from_open, p_valid_to_open,
                                  v_existing.valid_from, v_existing.valid_to, v_existing.valid_from_open, v_existing.valid_to_open) THEN
            IF v_existing.subject_kind = p_subject_kind AND v_existing.subject_id = p_subject_id THEN
                v_any_same_subject := true;
            ELSE
                v_any_diff_subject := true;
            END IF;
        ELSE
            v_any_overlap := true;
        END IF;
    END LOOP;
    IF v_exact_id IS NOT NULL THEN
        v_result := jsonb_build_object('id', v_exact_id, 'outcome', 'idempotent_duplicate');
        IF p_idempotency_key IS NOT NULL THEN
            PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
        END IF;
        RETURN v_result;
    END IF;
    IF v_any_overlap THEN
        IF p_resolution_decision_id IS NULL THEN
            RAISE EXCEPTION USING MESSAGE = CASE WHEN v_any_diff_subject AND NOT v_any_same_subject
                THEN 'overlap_different_entity_conflict' ELSE 'overlap_conflict' END,
                ERRCODE = '23514';
        END IF;
        v_outcome := 'editorial_overlap_allowed';
        v_resolution := 'editorial_overlap_allowed';
    ELSIF v_any_unknown THEN
        v_outcome := 'review_required_unknown_period';
        v_resolution := 'review_required_unknown_period';
        v_verification := 'unverified';
    ELSIF NOT v_found_existing THEN
        v_outcome := 'new_scope';
        v_resolution := 'new_scope';
    ELSIF v_any_diff_subject THEN
        v_outcome := 'reuse_after_period';
        v_resolution := 'reuse_after_period';
    ELSIF v_any_same_subject THEN
        v_outcome := 'disjoint_new';
        v_resolution := 'disjoint_new';
    ELSE
        v_outcome := 'new_scope';
        v_resolution := 'new_scope';
    END IF;
    INSERT INTO idn.external_identifier(
        organization_id, scheme, issuer, publisher_kind, publisher_id, organization_scope_id,
        entity_type, value, subject_kind, subject_id, valid_from, valid_to,
        valid_from_open, valid_to_open, verification_status, resolution_kind,
        resolution_decision_id, observation_id, recorded_at)
    VALUES (p_organization_id, p_scheme, p_issuer, p_publisher_kind, p_publisher_id,
        p_organization_scope_id, p_entity_type, p_value, p_subject_kind, p_subject_id,
        p_valid_from, p_valid_to, COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        v_verification, v_resolution, p_resolution_decision_id, p_observation_id,
        COALESCE(p_recorded_at, clock_timestamp()))
    RETURNING id INTO v_new_id;
    v_result := jsonb_build_object('id', v_new_id, 'outcome', v_outcome);
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;

CREATE FUNCTION idn.recode_external_identifier(
    p_token text, p_organization_id uuid, p_identifier_id uuid, p_new_value text,
    p_decision_id uuid, p_observation_id uuid, p_idempotency_key text DEFAULT NULL,
    p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'idn.recode_external_identifier:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_old idn.external_identifier%ROWTYPE;
    v_change uuid;
    v_new_id uuid;
    v_actor uuid;
    v_result jsonb;
    v_lock_key text;
    v_before jsonb;
    v_after jsonb;
BEGIN
    v_actor := gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'external_identifier', p_identifier_id::text, 'not_applicable', 'canonical');
    IF NOT EXISTS (SELECT 1 FROM gov.editorial_decision d
                   WHERE d.id = p_decision_id AND d.organization_id = p_organization_id
                     AND d.decision_kind = 'recode' AND d.status = 'effective') THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_recode_decision', ERRCODE = '23503';
    END IF;
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'id', p_identifier_id,
            'value', p_new_value, 'dec', p_decision_id, 'obs', p_observation_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    PERFORM pg_advisory_xact_lock(hashtextextended('idn:identity:mutation', 0));
    SELECT * INTO v_old FROM idn.external_identifier WHERE id = p_identifier_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'external_identifier_not_found', ERRCODE = '23503';
    END IF;
    IF v_old.organization_id <> p_organization_id THEN
        RAISE EXCEPTION USING MESSAGE = 'scope_mismatch', ERRCODE = '23514';
    END IF;
    IF v_old.retracted_at IS NOT NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'external_identifier_retracted', ERRCODE = '23514';
    END IF;
    IF p_new_value IS NULL OR btrim(p_new_value) = '' THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_external_identifier_scope', ERRCODE = '23514';
    END IF;
    IF EXISTS (
        SELECT 1 FROM idn.external_identifier e
         WHERE e.scheme = v_old.scheme AND e.issuer = v_old.issuer
           AND e.publisher_kind = v_old.publisher_kind
           AND e.publisher_id IS NOT DISTINCT FROM v_old.publisher_id
           AND e.organization_scope_id = v_old.organization_scope_id
           AND e.entity_type = v_old.entity_type AND e.value = p_new_value
           AND e.retracted_at IS NULL AND e.id <> v_old.id
    ) THEN
        RAISE EXCEPTION USING MESSAGE = 'external_identifier_conflict', ERRCODE = '23514';
    END IF;
    v_before := to_jsonb(v_old);
    INSERT INTO idn.external_identifier(
        organization_id, scheme, issuer, publisher_kind, publisher_id, organization_scope_id,
        entity_type, value, subject_kind, subject_id, valid_from, valid_to,
        valid_from_open, valid_to_open, verification_status, resolution_kind,
        resolution_decision_id, supersedes_id, observation_id, recorded_at)
    VALUES (v_old.organization_id, v_old.scheme, v_old.issuer, v_old.publisher_kind,
        v_old.publisher_id, v_old.organization_scope_id, v_old.entity_type, p_new_value,
        v_old.subject_kind, v_old.subject_id, v_old.valid_from, v_old.valid_to,
        v_old.valid_from_open, v_old.valid_to_open, v_old.verification_status, 'new_scope',
        NULL, v_old.id, p_observation_id, COALESCE(p_recorded_at, clock_timestamp()))
    RETURNING id INTO v_new_id;
    SELECT to_jsonb(e) INTO v_after FROM idn.external_identifier e WHERE e.id = v_new_id;
    INSERT INTO idn.identity_change(organization_id, change_kind, effective_at, decision_id,
        before_snapshot, after_snapshot, before_digest, after_digest, status, actor_id)
    VALUES (p_organization_id, 'recode', clock_timestamp(), p_decision_id,
        v_before, v_after, '0', '0', 'applied', v_actor)
    RETURNING id INTO v_change;
    INSERT INTO idn.identity_change_source(change_id, entity_kind, entity_id)
    VALUES (v_change, v_old.subject_kind, v_old.subject_id);
    INSERT INTO idn.identity_change_target(change_id, entity_kind, entity_id)
    VALUES (v_change, v_old.subject_kind, v_old.subject_id);
    v_result := jsonb_build_object('change_id', v_change, 'identifier_id', v_new_id,
        'subject_kind', v_old.subject_kind, 'subject_id', v_old.subject_id);
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;

CREATE FUNCTION idn.propose_match(
    p_token text, p_organization_id uuid, p_target_kind text, p_target_id uuid,
    p_candidate_kind text, p_candidate_id uuid, p_method text, p_confidence numeric,
    p_evidence_kind text, p_evidence_id uuid,
    p_idempotency_key text DEFAULT NULL
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'idn.propose_match:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_id uuid;
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'identity_match', p_target_kind || ':' || p_target_id::text, 'not_applicable', 'canonical');
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id,
            'tk', p_target_kind, 'tid', p_target_id, 'ck', p_candidate_kind, 'cid', p_candidate_id,
            'method', p_method, 'conf', p_confidence, 'ek', p_evidence_kind, 'eid', p_evidence_id));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN (v_stored ->> 'id')::uuid; END IF;
    END IF;
    INSERT INTO idn.identity_match(organization_id, target_kind, target_id, candidate_kind,
        candidate_id, match_status, confidence, method)
    VALUES (p_organization_id, p_target_kind, p_target_id, p_candidate_kind, p_candidate_id,
        'proposed', p_confidence, p_method)
    RETURNING id INTO v_id;
    INSERT INTO idn.identity_match_evidence(match_id, evidence_kind, evidence_id)
    VALUES (v_id, p_evidence_kind, p_evidence_id);
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, jsonb_build_object('id', v_id));
    END IF;
    RETURN v_id;
END $$;

CREATE FUNCTION idn.confirm_match(
    p_token text, p_organization_id uuid, p_match_id uuid, p_decision_id uuid
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_match idn.identity_match%ROWTYPE;
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'identity_match', p_match_id::text, 'not_applicable', 'canonical');
    SELECT * INTO v_match FROM idn.identity_match WHERE id = p_match_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'match_not_found', ERRCODE = '23503';
    END IF;
    IF v_match.organization_id <> p_organization_id THEN
        RAISE EXCEPTION USING MESSAGE = 'scope_mismatch', ERRCODE = '23514';
    END IF;
    IF v_match.match_status <> 'proposed' THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_match_transition', ERRCODE = '23514';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM gov.editorial_decision d
                   WHERE d.id = p_decision_id AND d.organization_id = p_organization_id
                     AND d.status = 'effective'
                     AND d.decision_kind IN ('accept','resolve','other','correct')) THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_decision', ERRCODE = '23503';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM idn.identity_match_evidence WHERE match_id = p_match_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'missing_evidence', ERRCODE = '23514';
    END IF;
    UPDATE idn.identity_match SET match_status = 'confirmed', decision_id = p_decision_id
     WHERE id = p_match_id;
    RETURN p_match_id;
END $$;

CREATE FUNCTION idn.reject_match(
    p_token text, p_organization_id uuid, p_match_id uuid, p_decision_id uuid
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_match idn.identity_match%ROWTYPE;
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'identity_match', p_match_id::text, 'not_applicable', 'canonical');
    SELECT * INTO v_match FROM idn.identity_match WHERE id = p_match_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'match_not_found', ERRCODE = '23503';
    END IF;
    IF v_match.organization_id <> p_organization_id OR v_match.match_status <> 'proposed' THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_match_transition', ERRCODE = '23514';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM gov.editorial_decision d
                   WHERE d.id = p_decision_id AND d.organization_id = p_organization_id
                     AND d.status = 'effective' AND d.decision_kind IN ('reject','other')) THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_decision', ERRCODE = '23503';
    END IF;
    UPDATE idn.identity_match SET match_status = 'rejected', decision_id = p_decision_id
     WHERE id = p_match_id;
    RETURN p_match_id;
END $$;

CREATE FUNCTION idn._identity_json(p_kind text, p_id uuid) RETURNS jsonb
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT to_jsonb(i) FROM idn.identity i WHERE i.entity_kind = p_kind AND i.entity_id = p_id
$$;

CREATE FUNCTION idn.merge_identity(
    p_token text, p_organization_id uuid, p_source_kind text, p_source_id uuid,
    p_target_kind text, p_target_id uuid, p_decision_id uuid, p_effective_at timestamptz,
    p_idempotency_key text DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'idn.merge_identity:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_actor uuid;
    v_source idn.identity%ROWTYPE;
    v_target idn.identity%ROWTYPE;
    v_cur uuid;
    v_change uuid;
    v_before jsonb;
    v_after jsonb;
    v_result jsonb;
    v_hops int := 0;
BEGIN
    v_actor := gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'identity', p_source_kind || ':' || p_source_id::text, 'not_applicable', 'canonical');
    IF NOT EXISTS (SELECT 1 FROM gov.editorial_decision d
                   WHERE d.id = p_decision_id AND d.organization_id = p_organization_id
                     AND d.decision_kind = 'merge' AND d.status = 'effective') THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_merge_decision', ERRCODE = '23503';
    END IF;
    IF p_effective_at IS NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'missing_effective_at', ERRCODE = '22023';
    END IF;
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id,
            'sk', p_source_kind, 'sid', p_source_id, 'tk', p_target_kind, 'tid', p_target_id,
            'dec', p_decision_id, 'eff', p_effective_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    IF p_source_kind <> p_target_kind THEN
        RAISE EXCEPTION USING MESSAGE = 'type_mismatch', ERRCODE = '23514';
    END IF;
    IF p_source_id = p_target_id THEN
        RAISE EXCEPTION USING MESSAGE = 'self_merge', ERRCODE = '23514';
    END IF;
    PERFORM pg_advisory_xact_lock(hashtextextended('idn:identity:mutation', 0));
    SELECT * INTO v_source FROM idn.identity
     WHERE entity_kind = p_source_kind AND entity_id = p_source_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'entity_not_found', ERRCODE = '23503';
    END IF;
    SELECT * INTO v_target FROM idn.identity
     WHERE entity_kind = p_target_kind AND entity_id = p_target_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'entity_not_found', ERRCODE = '23503';
    END IF;
    IF v_source.status = 'merged' THEN
        RAISE EXCEPTION USING MESSAGE = 'already_merged', ERRCODE = '23514';
    END IF;
    IF v_target.status = 'merged' THEN
        v_cur := v_target.merged_into_id;
        v_hops := 0;
        WHILE v_cur IS NOT NULL AND v_hops < 32 LOOP
            IF v_cur = v_source.entity_id THEN
                RAISE EXCEPTION USING MESSAGE = 'cycle_detected', ERRCODE = '23514';
            END IF;
            SELECT merged_into_id INTO v_cur FROM idn.identity
             WHERE entity_kind = p_target_kind AND entity_id = v_cur;
            v_hops := v_hops + 1;
        END LOOP;
        RAISE EXCEPTION USING MESSAGE = 'already_merged', ERRCODE = '23514';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM idn.identity_change c
                   JOIN idn.identity_change_source s ON s.change_id = c.id
                   WHERE c.change_kind = 'merge' AND c.status = 'applied'
                     AND s.entity_kind = p_source_kind AND s.entity_id = p_source_id) THEN
        NULL;
    END IF;
    v_before := jsonb_build_object('source', idn._identity_json(p_source_kind, p_source_id),
        'target', idn._identity_json(p_target_kind, p_target_id));
    UPDATE idn.identity SET status = 'merged', merged_into_kind = p_target_kind,
        merged_into_id = p_target_id
     WHERE entity_kind = p_source_kind AND entity_id = p_source_id;
    v_after := jsonb_build_object('source', idn._identity_json(p_source_kind, p_source_id),
        'target', idn._identity_json(p_target_kind, p_target_id));
    INSERT INTO idn.identity_change(organization_id, change_kind, effective_at, decision_id,
        before_snapshot, after_snapshot, before_digest, after_digest, status, actor_id)
    VALUES (p_organization_id, 'merge', p_effective_at, p_decision_id,
        v_before, v_after, '0', '0', 'applied', v_actor)
    RETURNING id INTO v_change;
    INSERT INTO idn.identity_change_source(change_id, entity_kind, entity_id)
    VALUES (v_change, p_source_kind, p_source_id);
    INSERT INTO idn.identity_change_target(change_id, entity_kind, entity_id)
    VALUES (v_change, p_target_kind, p_target_id);
    INSERT INTO idn.identity_redirect(from_kind, from_id, to_kind, to_id, relation_kind,
        change_id, valid_from, valid_to, active)
    VALUES (p_source_kind, p_source_id, p_target_kind, p_target_id, 'merge',
        v_change, p_effective_at, NULL, true);
    v_result := jsonb_build_object('change_id', v_change, 'source_id', p_source_id,
        'target_id', p_target_id, 'status', 'applied');
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;

CREATE FUNCTION idn.unmerge_identity(
    p_token text, p_organization_id uuid, p_merge_change_id uuid, p_decision_id uuid,
    p_effective_at timestamptz, p_idempotency_key text DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'idn.unmerge_identity:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_actor uuid;
    v_change idn.identity_change%ROWTYPE;
    v_source_kind text; v_source_id uuid;
    v_target_kind text; v_target_id uuid;
    v_source idn.identity%ROWTYPE;
    v_before jsonb;
    v_after jsonb;
    v_new_change uuid;
    v_now timestamptz := clock_timestamp();
    v_result jsonb;
BEGIN
    v_actor := gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'identity', p_merge_change_id::text, 'not_applicable', 'canonical');
    IF NOT EXISTS (SELECT 1 FROM gov.editorial_decision d
                   WHERE d.id = p_decision_id AND d.organization_id = p_organization_id
                     AND d.decision_kind = 'unmerge' AND d.status = 'effective') THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_unmerge_decision', ERRCODE = '23503';
    END IF;
    IF p_effective_at IS NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'missing_effective_at', ERRCODE = '22023';
    END IF;
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id,
            'merge', p_merge_change_id, 'dec', p_decision_id, 'eff', p_effective_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    PERFORM pg_advisory_xact_lock(hashtextextended('idn:identity:mutation', 0));
    SELECT * INTO v_change FROM idn.identity_change
     WHERE id = p_merge_change_id AND organization_id = p_organization_id FOR UPDATE;
    IF NOT FOUND OR v_change.change_kind <> 'merge' OR v_change.status <> 'applied' THEN
        RAISE EXCEPTION USING MESSAGE = 'unmerge_without_merge', ERRCODE = '23514';
    END IF;
    SELECT entity_kind, entity_id INTO v_source_kind, v_source_id
      FROM idn.identity_change_source WHERE change_id = p_merge_change_id LIMIT 1;
    SELECT entity_kind, entity_id INTO v_target_kind, v_target_id
      FROM idn.identity_change_target WHERE change_id = p_merge_change_id LIMIT 1;
    IF v_source_id IS NULL OR v_target_id IS NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'unmerge_without_merge', ERRCODE = '23514';
    END IF;
    SELECT * INTO v_source FROM idn.identity
     WHERE entity_kind = v_source_kind AND entity_id = v_source_id FOR UPDATE;
    IF v_source.status <> 'merged' OR v_source.merged_into_id <> v_target_id THEN
        RAISE EXCEPTION USING MESSAGE = 'unmerge_without_merge', ERRCODE = '23514';
    END IF;
    v_before := jsonb_build_object('source', idn._identity_json(v_source_kind, v_source_id),
        'target', idn._identity_json(v_target_kind, v_target_id));
    UPDATE idn.identity SET status = 'active', merged_into_kind = NULL, merged_into_id = NULL
     WHERE entity_kind = v_source_kind AND entity_id = v_source_id;
    UPDATE idn.identity_redirect SET valid_to = v_now, active = false
     WHERE change_id = p_merge_change_id AND relation_kind = 'merge';
    v_after := jsonb_build_object('source', idn._identity_json(v_source_kind, v_source_id),
        'target', idn._identity_json(v_target_kind, v_target_id));
    INSERT INTO idn.identity_change(organization_id, change_kind, effective_at, decision_id,
        before_snapshot, after_snapshot, before_digest, after_digest, status, actor_id,
        reverts_change_id)
    VALUES (p_organization_id, 'unmerge', p_effective_at, p_decision_id,
        v_before, v_after, '0', '0', 'applied', v_actor, p_merge_change_id)
    RETURNING id INTO v_new_change;
    INSERT INTO idn.identity_change_source(change_id, entity_kind, entity_id)
    VALUES (v_new_change, v_source_kind, v_source_id);
    INSERT INTO idn.identity_change_target(change_id, entity_kind, entity_id)
    VALUES (v_new_change, v_target_kind, v_target_id);
    UPDATE idn.identity_change SET status = 'reverted', reverted_by_change_id = v_new_change
     WHERE id = p_merge_change_id;
    v_result := jsonb_build_object('change_id', v_new_change, 'merge_change_id', p_merge_change_id,
        'source_id', v_source_id, 'target_id', v_target_id, 'status', 'applied');
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;

-- Note: redirect mutation on unmerge is allowed only through this security-definer function.
CREATE OR REPLACE FUNCTION idn.identity_redirect_immutable_guard() RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION USING MESSAGE = 'immutable_record', ERRCODE = '55000';
    END IF;
    IF (to_jsonb(OLD) - 'valid_to' - 'active') IS DISTINCT FROM (to_jsonb(NEW) - 'valid_to' - 'active') THEN
        RAISE EXCEPTION USING MESSAGE = 'immutable_record', ERRCODE = '55000';
    END IF;
    IF NOT (OLD.active AND NEW.active = false AND NEW.valid_to IS NOT NULL) THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_redirect_transition', ERRCODE = '23514';
    END IF;
    RETURN NEW;
END $$;
DROP TRIGGER identity_redirect_immutable ON idn.identity_redirect;
CREATE TRIGGER identity_redirect_immutable BEFORE UPDATE OR DELETE ON idn.identity_redirect
    FOR EACH ROW EXECUTE FUNCTION idn.identity_redirect_immutable_guard();

CREATE FUNCTION idn.split_identity(
    p_token text, p_organization_id uuid, p_source_kind text, p_source_id uuid,
    p_target_ids uuid[], p_decision_id uuid, p_effective_at timestamptz,
    p_idempotency_key text DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'idn.split_identity:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_actor uuid;
    v_source idn.identity%ROWTYPE;
    v_target uuid;
    v_targets int;
    v_change uuid;
    v_before jsonb;
    v_after jsonb;
    v_result jsonb;
    v_ids jsonb;
BEGIN
    v_actor := gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'identity', p_source_kind || ':' || p_source_id::text, 'not_applicable', 'canonical');
    IF NOT EXISTS (SELECT 1 FROM gov.editorial_decision d
                   WHERE d.id = p_decision_id AND d.organization_id = p_organization_id
                     AND d.decision_kind = 'split' AND d.status = 'effective') THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_split_decision', ERRCODE = '23503';
    END IF;
    IF p_effective_at IS NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'missing_effective_at', ERRCODE = '22023';
    END IF;
    IF p_target_ids IS NULL OR cardinality(p_target_ids) < 2 THEN
        RAISE EXCEPTION USING MESSAGE = 'split_requires_multiple_targets', ERRCODE = '23514';
    END IF;
    IF p_source_id = ANY(p_target_ids) THEN
        RAISE EXCEPTION USING MESSAGE = 'split_self_target', ERRCODE = '23514';
    END IF;
    SELECT count(DISTINCT x) INTO v_targets FROM unnest(p_target_ids) x;
    IF v_targets <> cardinality(p_target_ids) THEN
        RAISE EXCEPTION USING MESSAGE = 'split_duplicate_targets', ERRCODE = '23514';
    END IF;
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id,
            'sk', p_source_kind, 'sid', p_source_id, 'targets', p_target_ids,
            'dec', p_decision_id, 'eff', p_effective_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    PERFORM pg_advisory_xact_lock(hashtextextended('idn:identity:mutation', 0));
    SELECT * INTO v_source FROM idn.identity
     WHERE entity_kind = p_source_kind AND entity_id = p_source_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'entity_not_found', ERRCODE = '23503';
    END IF;
    IF v_source.status <> 'active' THEN
        RAISE EXCEPTION USING MESSAGE = 'source_not_active', ERRCODE = '23514';
    END IF;
    IF EXISTS (
        SELECT 1 FROM idn.identity_change c
        JOIN idn.identity_change_source s ON s.change_id = c.id
        WHERE c.organization_id = p_organization_id AND c.change_kind = 'split'
          AND c.status = 'applied' AND s.entity_kind = p_source_kind AND s.entity_id = p_source_id
    ) THEN
        RAISE EXCEPTION USING MESSAGE = 'already_split', ERRCODE = '23514';
    END IF;
    FOREACH v_target IN ARRAY p_target_ids LOOP
        IF NOT EXISTS (SELECT 1 FROM idn.identity
                       WHERE entity_kind = p_source_kind AND entity_id = v_target AND status = 'active') THEN
            RAISE EXCEPTION USING MESSAGE = 'entity_not_found', ERRCODE = '23503';
        END IF;
    END LOOP;
    v_before := jsonb_build_object('source', idn._identity_json(p_source_kind, p_source_id));
    v_after := jsonb_build_object('source', idn._identity_json(p_source_kind, p_source_id),
        'targets', (SELECT jsonb_agg(idn._identity_json(p_source_kind, t)) FROM unnest(p_target_ids) t));
    INSERT INTO idn.identity_change(organization_id, change_kind, effective_at, decision_id,
        before_snapshot, after_snapshot, before_digest, after_digest, status, actor_id)
    VALUES (p_organization_id, 'split', p_effective_at, p_decision_id,
        v_before, v_after, '0', '0', 'applied', v_actor)
    RETURNING id INTO v_change;
    INSERT INTO idn.identity_change_source(change_id, entity_kind, entity_id)
    VALUES (v_change, p_source_kind, p_source_id);
    FOREACH v_target IN ARRAY p_target_ids LOOP
        INSERT INTO idn.identity_change_target(change_id, entity_kind, entity_id)
        VALUES (v_change, p_source_kind, v_target);
        INSERT INTO idn.identity_redirect(from_kind, from_id, to_kind, to_id, relation_kind,
            change_id, valid_from, valid_to, active)
        VALUES (p_source_kind, p_source_id, p_source_kind, v_target, 'split',
            v_change, p_effective_at, NULL, true);
    END LOOP;
    SELECT jsonb_agg(t) INTO v_ids FROM unnest(p_target_ids) t;
    v_result := jsonb_build_object('change_id', v_change, 'source_id', p_source_id,
        'target_ids', v_ids, 'status', 'applied');
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;

CREATE FUNCTION idn.rename_entity(
    p_token text, p_organization_id uuid, p_subject_kind text, p_subject_id uuid,
    p_designation_value text, p_designation_kind text, p_language text,
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_supersedes_id uuid DEFAULT NULL,
    p_decision_id uuid DEFAULT NULL, p_observation_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'idn.rename_entity:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_actor uuid;
    v_designation uuid;
    v_change uuid;
    v_before jsonb;
    v_after jsonb;
    v_result jsonb;
    v_subject idn.identity%ROWTYPE;
BEGIN
    v_actor := gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'identity', p_subject_kind || ':' || p_subject_id::text, 'not_applicable', 'canonical');
    IF NOT EXISTS (SELECT 1 FROM gov.editorial_decision d
                   WHERE d.id = p_decision_id AND d.organization_id = p_organization_id
                     AND d.decision_kind = 'rename' AND d.status = 'effective') THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_rename_decision', ERRCODE = '23503';
    END IF;
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id,
            'sk', p_subject_kind, 'sid', p_subject_id, 'value', p_designation_value,
            'kind', p_designation_kind, 'lang', p_language, 'vf', p_valid_from, 'vt', p_valid_to,
            'vfo', p_valid_from_open, 'vto', p_valid_to_open, 'sup', p_supersedes_id,
            'dec', p_decision_id, 'obs', p_observation_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    SELECT * INTO v_subject FROM idn.identity
     WHERE entity_kind = p_subject_kind AND entity_id = p_subject_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'entity_not_found', ERRCODE = '23503';
    END IF;
    v_before := jsonb_build_object('identity', idn._identity_json(p_subject_kind, p_subject_id));
    INSERT INTO core.entity_designation(organization_id, subject_kind, subject_id,
        designation_value, designation_kind, language, valid_from, valid_to,
        valid_from_open, valid_to_open, status, supersedes_id, observation_id, decision_id, recorded_at)
    VALUES (p_organization_id, p_subject_kind, p_subject_id, p_designation_value,
        p_designation_kind, p_language, p_valid_from, p_valid_to,
        COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false), 'active',
        p_supersedes_id, p_observation_id, p_decision_id, COALESCE(p_recorded_at, clock_timestamp()))
    RETURNING id INTO v_designation;
    v_after := jsonb_build_object('identity', idn._identity_json(p_subject_kind, p_subject_id),
        'designation_id', v_designation, 'designation_value', p_designation_value);
    INSERT INTO idn.identity_change(organization_id, change_kind, effective_at, decision_id,
        before_snapshot, after_snapshot, before_digest, after_digest, status, actor_id)
    VALUES (p_organization_id, 'rename', clock_timestamp(), p_decision_id,
        v_before, v_after, '0', '0', 'applied', v_actor)
    RETURNING id INTO v_change;
    INSERT INTO idn.identity_change_source(change_id, entity_kind, entity_id)
    VALUES (v_change, p_subject_kind, p_subject_id);
    INSERT INTO idn.identity_change_target(change_id, entity_kind, entity_id)
    VALUES (v_change, p_subject_kind, p_subject_id);
    v_result := jsonb_build_object('change_id', v_change, 'designation_id', v_designation,
        'subject_kind', p_subject_kind, 'subject_id', p_subject_id);
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;

CREATE FUNCTION prg.rename_program(
    p_token text, p_organization_id uuid, p_program_id uuid, p_new_name text,
    p_decision_id uuid, p_observation_id uuid,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'prg.rename_program:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_actor uuid;
    v_prev prg.program_version%ROWTYPE;
    v_version uuid;
    v_designation uuid;
    v_change uuid;
    v_before jsonb;
    v_after jsonb;
    v_recorded timestamptz := COALESCE(p_recorded_at, clock_timestamp());
    v_result jsonb;
    v_direction uuid;
BEGIN
    v_actor := gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'program', p_program_id::text, 'not_applicable', 'canonical');
    IF NOT EXISTS (SELECT 1 FROM gov.editorial_decision d
                   WHERE d.id = p_decision_id AND d.organization_id = p_organization_id
                     AND d.decision_kind = 'rename' AND d.status = 'effective') THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_rename_decision', ERRCODE = '23503';
    END IF;
    SELECT p.direction_id INTO v_direction FROM prg.program p WHERE p.id = p_program_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'program_not_found', ERRCODE = '23503';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM prg.direction WHERE id = v_direction AND organization_id = p_organization_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'direction_scope_mismatch', ERRCODE = '23514';
    END IF;
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id,
            'program', p_program_id, 'name', p_new_name, 'dec', p_decision_id,
            'obs', p_observation_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    SELECT * INTO v_prev FROM prg.program_version WHERE entity_id = p_program_id
     ORDER BY recorded_at DESC, version_id DESC LIMIT 1;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'program_version_not_found', ERRCODE = '23503';
    END IF;
    v_before := jsonb_build_object('program', to_jsonb(v_prev));
    INSERT INTO prg.program_version(entity_id, organization_id, name, program_kind, status,
        first_admission_year, description, supersedes_version_id, recorded_at,
        observation_id, decision_id)
    VALUES (p_program_id, p_organization_id, p_new_name, v_prev.program_kind, v_prev.status,
        v_prev.first_admission_year, v_prev.description, v_prev.version_id, v_recorded,
        p_observation_id, p_decision_id)
    RETURNING version_id INTO v_version;
    INSERT INTO core.entity_designation(organization_id, subject_kind, subject_id,
        designation_value, designation_kind, language, status, observation_id, decision_id, recorded_at)
    VALUES (p_organization_id, 'program', p_program_id, p_new_name, 'official', 'ru', 'active',
        p_observation_id, p_decision_id, v_recorded)
    RETURNING id INTO v_designation;
    SELECT to_jsonb(v) INTO v_after FROM prg.program_version v WHERE v.version_id = v_version;
    v_after := jsonb_build_object('program', v_after, 'designation_id', v_designation);
    INSERT INTO idn.identity_change(organization_id, change_kind, effective_at, decision_id,
        before_snapshot, after_snapshot, before_digest, after_digest, status, actor_id)
    VALUES (p_organization_id, 'rename', v_recorded, p_decision_id,
        v_before, v_after, '0', '0', 'applied', v_actor)
    RETURNING id INTO v_change;
    INSERT INTO idn.identity_change_source(change_id, entity_kind, entity_id)
    VALUES (v_change, 'program', p_program_id);
    INSERT INTO idn.identity_change_target(change_id, entity_kind, entity_id)
    VALUES (v_change, 'program', p_program_id);
    v_result := jsonb_build_object('entity_id', p_program_id, 'version_id', v_version,
        'designation_id', v_designation, 'change_id', v_change);
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;

CREATE FUNCTION idn.canonical_identity(p_kind text, p_id uuid) RETURNS uuid
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_cur uuid := p_id;
    v_next uuid;
    v_hops int := 0;
BEGIN
    LOOP
        SELECT merged_into_id INTO v_next FROM idn.identity
         WHERE entity_kind = p_kind AND entity_id = v_cur;
        IF NOT FOUND THEN
            RETURN v_cur;
        END IF;
        IF v_next IS NULL THEN
            RETURN v_cur;
        END IF;
        v_cur := v_next;
        v_hops := v_hops + 1;
        IF v_hops > 64 THEN
            RAISE EXCEPTION USING MESSAGE = 'identity_cycle', ERRCODE = '23514';
        END IF;
    END LOOP;
END $$;

CREATE FUNCTION idn.resolve_identity_at(p_kind text, p_id uuid, p_at timestamptz) RETURNS uuid
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_cur uuid := p_id;
    v_next uuid;
    v_hops int := 0;
BEGIN
    IF p_at IS NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'missing_time', ERRCODE = '22023';
    END IF;
    LOOP
        SELECT r.to_id INTO v_next FROM idn.identity_redirect r
         WHERE r.relation_kind = 'merge' AND r.from_kind = p_kind AND r.from_id = v_cur
           AND r.valid_from <= p_at AND (r.valid_to IS NULL OR p_at < r.valid_to)
         ORDER BY r.valid_from DESC, r.id DESC LIMIT 1;
        IF NOT FOUND OR v_next IS NULL THEN
            RETURN v_cur;
        END IF;
        v_cur := v_next;
        v_hops := v_hops + 1;
        IF v_hops > 64 THEN
            RAISE EXCEPTION USING MESSAGE = 'identity_cycle', ERRCODE = '23514';
        END IF;
    END LOOP;
END $$;

-- ============================================================
-- canonical version catalog (view over canonical owners, no duplicate store)
-- ============================================================
CREATE VIEW prv.version_catalog AS
SELECT 'organization'::text AS kind, v.version_id, v.entity_id, v.organization_id,
       v.valid_from, v.valid_to, v.valid_from_open, v.valid_to_open, v.recorded_at,
       v.supersedes_version_id, v.observation_id, v.decision_id,
       jsonb_build_object('version_id', v.version_id, 'entity_id', v.entity_id,
           'organization_id', v.organization_id,
           'fields', jsonb_build_object('official_name', v.official_name,
               'organization_kind', v.organization_kind, 'legal_form', v.legal_form,
               'official_site', v.official_site, 'status', v.status),
           'valid_from', v.valid_from, 'valid_to', v.valid_to,
           'valid_from_open', v.valid_from_open, 'valid_to_open', v.valid_to_open,
           'recorded_at', v.recorded_at, 'supersedes_version_id', v.supersedes_version_id) AS canonical_json
  FROM core.organization_version v
UNION ALL
SELECT 'external_organization', v.version_id, v.entity_id, v.organization_id,
       v.valid_from, v.valid_to, v.valid_from_open, v.valid_to_open, v.recorded_at,
       v.supersedes_version_id, v.observation_id, v.decision_id,
       jsonb_build_object('version_id', v.version_id, 'entity_id', v.entity_id,
           'organization_id', v.organization_id,
           'fields', jsonb_build_object('legal_name', v.legal_name, 'inn', v.inn,
               'kpp', v.kpp, 'ogrn', v.ogrn, 'organization_role', v.organization_role,
               'status', v.status),
           'valid_from', v.valid_from, 'valid_to', v.valid_to,
           'valid_from_open', v.valid_from_open, 'valid_to_open', v.valid_to_open,
           'recorded_at', v.recorded_at, 'supersedes_version_id', v.supersedes_version_id)
  FROM core.external_organization_version v
UNION ALL
SELECT 'org_unit', v.version_id, v.entity_id, v.organization_id,
       v.valid_from, v.valid_to, v.valid_from_open, v.valid_to_open, v.recorded_at,
       v.supersedes_version_id, v.observation_id, v.decision_id,
       jsonb_build_object('version_id', v.version_id, 'entity_id', v.entity_id,
           'organization_id', v.organization_id,
           'fields', jsonb_build_object('unit_type_code', v.unit_type_code, 'name', v.name,
               'official_code', v.official_code, 'official_code_status', v.official_code_status,
               'status', v.status, 'branch_status', v.branch_status, 'description', v.description),
           'valid_from', v.valid_from, 'valid_to', v.valid_to,
           'valid_from_open', v.valid_from_open, 'valid_to_open', v.valid_to_open,
           'recorded_at', v.recorded_at, 'supersedes_version_id', v.supersedes_version_id)
  FROM core.org_unit_version v
UNION ALL
SELECT 'campus', v.version_id, v.entity_id, v.organization_id,
       v.valid_from, v.valid_to, v.valid_from_open, v.valid_to_open, v.recorded_at,
       v.supersedes_version_id, v.observation_id, v.decision_id,
       jsonb_build_object('version_id', v.version_id, 'entity_id', v.entity_id,
           'organization_id', v.organization_id,
           'fields', jsonb_build_object('name', v.name, 'name_status', v.name_status,
               'address', v.address, 'city', v.city, 'region', v.region,
               'coordinates', v.coordinates, 'status', v.status),
           'valid_from', v.valid_from, 'valid_to', v.valid_to,
           'valid_from_open', v.valid_from_open, 'valid_to_open', v.valid_to_open,
           'recorded_at', v.recorded_at, 'supersedes_version_id', v.supersedes_version_id)
  FROM core.campus_version v
UNION ALL
SELECT 'direction', v.version_id, v.entity_id, v.organization_id,
       v.valid_from, v.valid_to, v.valid_from_open, v.valid_to_open, v.recorded_at,
       v.supersedes_version_id, v.observation_id, v.decision_id,
       jsonb_build_object('version_id', v.version_id, 'entity_id', v.entity_id,
           'organization_id', v.organization_id,
           'fields', jsonb_build_object('level_code', v.level_code, 'official_code', v.official_code,
               'name', v.name, 'classifier_entry_id', v.classifier_entry_id,
               'qualification_label_observed', v.qualification_label_observed, 'status', v.status),
           'valid_from', v.valid_from, 'valid_to', v.valid_to,
           'valid_from_open', v.valid_from_open, 'valid_to_open', v.valid_to_open,
           'recorded_at', v.recorded_at, 'supersedes_version_id', v.supersedes_version_id)
  FROM prg.direction_version v
UNION ALL
SELECT 'education_standard', v.version_id, v.entity_id, v.organization_id,
       v.valid_from, v.valid_to, v.valid_from_open, v.valid_to_open, v.recorded_at,
       v.supersedes_version_id, v.observation_id, v.decision_id,
       jsonb_build_object('version_id', v.version_id, 'entity_id', v.entity_id,
           'organization_id', v.organization_id,
           'fields', jsonb_build_object('standard_code', v.standard_code,
               'version_label', v.version_label, 'standard_name', v.standard_name,
               'document_edition_id', v.document_edition_id, 'level_code', v.level_code,
               'status', v.status),
           'valid_from', v.valid_from, 'valid_to', v.valid_to,
           'valid_from_open', v.valid_from_open, 'valid_to_open', v.valid_to_open,
           'recorded_at', v.recorded_at, 'supersedes_version_id', v.supersedes_version_id)
  FROM prg.education_standard_version v
UNION ALL
SELECT 'program', v.version_id, v.entity_id, v.organization_id,
       v.valid_from, v.valid_to, v.valid_from_open, v.valid_to_open, v.recorded_at,
       v.supersedes_version_id, v.observation_id, v.decision_id,
       jsonb_build_object('version_id', v.version_id, 'entity_id', v.entity_id,
           'organization_id', v.organization_id,
           'fields', jsonb_build_object('name', v.name, 'program_kind', v.program_kind,
               'status', v.status, 'first_admission_year', v.first_admission_year,
               'description', v.description),
           'valid_from', v.valid_from, 'valid_to', v.valid_to,
           'valid_from_open', v.valid_from_open, 'valid_to_open', v.valid_to_open,
           'recorded_at', v.recorded_at, 'supersedes_version_id', v.supersedes_version_id)
  FROM prg.program_version v
UNION ALL
SELECT 'profile', v.version_id, v.entity_id, v.organization_id,
       v.valid_from, v.valid_to, v.valid_from_open, v.valid_to_open, v.recorded_at,
       v.supersedes_version_id, v.observation_id, v.decision_id,
       jsonb_build_object('version_id', v.version_id, 'entity_id', v.entity_id,
           'organization_id', v.organization_id,
           'fields', jsonb_build_object('program_id', v.program_id, 'name', v.name,
               'profile_code', v.profile_code, 'profile_code_status', v.profile_code_status,
               'profile_kind', v.profile_kind, 'status', v.status),
           'valid_from', v.valid_from, 'valid_to', v.valid_to,
           'valid_from_open', v.valid_from_open, 'valid_to_open', v.valid_to_open,
           'recorded_at', v.recorded_at, 'supersedes_version_id', v.supersedes_version_id)
  FROM prg.profile_version v
UNION ALL
SELECT 'implementation', v.version_id, v.entity_id, v.organization_id,
       v.valid_from, v.valid_to, v.valid_from_open, v.valid_to_open, v.recorded_at,
       v.supersedes_version_id, v.observation_id, v.decision_id,
       jsonb_build_object('version_id', v.version_id, 'entity_id', v.entity_id,
           'organization_id', v.organization_id,
           'fields', jsonb_build_object('program_id', v.program_id, 'profile_id', v.profile_id,
               'study_form', v.study_form, 'study_form_status', v.study_form_status,
               'language', v.language, 'language_status', v.language_status,
               'delivery_mode', v.delivery_mode, 'duration_months', v.duration_months,
               'duration_text', v.duration_text, 'admission_year', v.admission_year,
               'campus_state', v.campus_state, 'standard_id', v.standard_id,
               'standard_state', v.standard_state, 'joint_agreement_id', v.joint_agreement_id,
               'status', v.status),
           'valid_from', v.valid_from, 'valid_to', v.valid_to,
           'valid_from_open', v.valid_from_open, 'valid_to_open', v.valid_to_open,
           'recorded_at', v.recorded_at, 'supersedes_version_id', v.supersedes_version_id)
  FROM prg.implementation_version v
UNION ALL
SELECT 'taxonomy_version', v.id, v.id, v.organization_id,
       v.valid_from, v.valid_to, v.valid_from_open, v.valid_to_open, v.recorded_at,
       NULL::uuid, v.observation_id, v.decision_id,
       jsonb_build_object('version_id', v.id, 'entity_id', v.id,
           'organization_id', v.organization_id,
           'fields', jsonb_build_object('taxonomy_id', v.taxonomy_id,
               'version_label', v.version_label, 'definition_digest', v.definition_digest,
               'published_at', v.published_at, 'status', v.status),
           'valid_from', v.valid_from, 'valid_to', v.valid_to,
           'valid_from_open', v.valid_from_open, 'valid_to_open', v.valid_to_open,
           'recorded_at', v.recorded_at, 'supersedes_version_id', NULL::uuid)
  FROM cls.taxonomy_version v
UNION ALL
SELECT 'taxonomy_category', c.id, c.id, c.organization_id,
       c.valid_from, c.valid_to, c.valid_from_open, c.valid_to_open, c.recorded_at,
       NULL::uuid, c.observation_id, c.decision_id,
       jsonb_build_object('version_id', c.id, 'entity_id', c.id,
           'organization_id', c.organization_id,
           'fields', jsonb_build_object('taxonomy_version_id', c.taxonomy_version_id,
               'code', c.code, 'name', c.name, 'definition', c.definition,
               'ordinal', c.ordinal, 'parent_category_id', c.parent_category_id),
           'valid_from', c.valid_from, 'valid_to', c.valid_to,
           'valid_from_open', c.valid_from_open, 'valid_to_open', c.valid_to_open,
           'recorded_at', c.recorded_at, 'supersedes_version_id', NULL::uuid)
  FROM cls.taxonomy_category c;

-- ============================================================
-- canonical value helpers and temporal queries
-- ============================================================
CREATE FUNCTION prv.canonical_value(p_kind text, p_version_ref uuid, p_predicate text)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_pred prv.predicate%ROWTYPE;
    v_json jsonb;
    v_val jsonb;
BEGIN
    SELECT * INTO v_pred FROM prv.predicate WHERE code = p_predicate;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'unknown_predicate', ERRCODE = '23503';
    END IF;
    IF NOT p_kind = ANY(v_pred.applicable_kinds) THEN
        RAISE EXCEPTION USING MESSAGE = 'predicate_scope_mismatch', ERRCODE = '23514';
    END IF;
    SELECT canonical_json INTO v_json FROM prv.version_catalog
     WHERE kind = p_kind AND version_id = p_version_ref;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'canonical_version_missing', ERRCODE = '23503';
    END IF;
    IF v_pred.field_key IS NULL THEN
        v_val := v_json;
    ELSE
        v_val := v_json -> 'fields' -> v_pred.field_key;
        IF v_val IS NULL OR v_val = 'null'::jsonb THEN
            RAISE EXCEPTION USING MESSAGE = 'canonical_value_missing', ERRCODE = '23514';
        END IF;
    END IF;
    RETURN v_val;
END $$;

CREATE FUNCTION prv.canonical_value_digest(p_kind text, p_version_ref uuid, p_predicate text)
RETURNS char(64)
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT prv.json_digest(prv.canonical_value(p_kind, p_version_ref, p_predicate))
$$;

CREATE FUNCTION prv.canonical_entity(p_kind text, p_version_ref uuid) RETURNS uuid
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT entity_id FROM prv.version_catalog WHERE kind = p_kind AND version_id = p_version_ref
$$;

CREATE FUNCTION prv.canonical_owner_orgs(p_kind text, p_entity_id uuid) RETURNS uuid[]
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_orgs uuid[];
BEGIN
    CASE p_kind
        WHEN 'organization' THEN
            RETURN ARRAY[p_entity_id];
        WHEN 'external_organization' THEN
            SELECT organization_id INTO v_orgs FROM core.external_organization WHERE id = p_entity_id;
            RETURN COALESCE(v_orgs, ARRAY[]::uuid[]);
        WHEN 'org_unit' THEN
            SELECT organization_id INTO v_orgs FROM core.org_unit WHERE id = p_entity_id;
            RETURN COALESCE(v_orgs, ARRAY[]::uuid[]);
        WHEN 'campus' THEN
            RETURN COALESCE((SELECT array_agg(DISTINCT target_organization_id)
                             FROM core.campus_organization WHERE campus_id = p_entity_id), ARRAY[]::uuid[]);
        WHEN 'direction' THEN
            SELECT organization_id INTO v_orgs FROM prg.direction WHERE id = p_entity_id;
            RETURN COALESCE(v_orgs, ARRAY[]::uuid[]);
        WHEN 'program' THEN
            RETURN COALESCE((SELECT array_agg(DISTINCT organization_id)
                             FROM prg.program_owner WHERE program_id = p_entity_id), ARRAY[]::uuid[]);
        WHEN 'profile' THEN
            RETURN COALESCE((SELECT array_agg(DISTINCT po.organization_id)
                             FROM prg.profile pr JOIN prg.program_owner po ON po.program_id = pr.program_id
                             WHERE pr.id = p_entity_id), ARRAY[]::uuid[]);
        WHEN 'implementation' THEN
            RETURN COALESCE((SELECT array_agg(DISTINCT po.organization_id)
                             FROM prg.implementation i JOIN prg.program_owner po ON po.program_id = i.program_id
                             WHERE i.id = p_entity_id), ARRAY[]::uuid[]);
        WHEN 'education_standard', 'taxonomy_version', 'taxonomy_category' THEN
            RETURN ARRAY[]::uuid[];
        ELSE
            RAISE EXCEPTION USING MESSAGE = 'unknown_canonical_kind', ERRCODE = '22023';
    END CASE;
END $$;

CREATE FUNCTION prv._period_contains(
    f date, t date, fo boolean, t_open boolean, d date
) RETURNS text
LANGUAGE plpgsql IMMUTABLE
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    IF (f IS NULL AND NOT fo) OR (t IS NULL AND NOT t_open) THEN
        RETURN 'unknown';
    END IF;
    IF f IS NOT NULL AND d < f THEN RETURN 'no'; END IF;
    IF t IS NOT NULL AND d >= t THEN RETURN 'no'; END IF;
    RETURN 'yes';
END $$;

CREATE FUNCTION prv.canonical_version_at(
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
                     AND vc.recorded_at <= p_known_at
                     AND NOT EXISTS (SELECT 1 FROM prv.version_catalog s
                                     WHERE s.kind = vc.kind AND s.entity_id = vc.entity_id
                                       AND s.supersedes_version_id = vc.version_id
                                       AND s.recorded_at <= p_known_at)
                  ) INTO v_any_visible;
    IF NOT v_any_visible THEN
        RETURN jsonb_build_object('status','unknown','reason','no_known_valid_assertion');
    END IF;
    FOR v_rec IN
        SELECT vc.* FROM prv.version_catalog vc
         WHERE vc.kind = p_kind AND vc.entity_id = p_entity_id
           AND vc.recorded_at <= p_known_at
           AND NOT EXISTS (SELECT 1 FROM prv.version_catalog s
                           WHERE s.kind = vc.kind AND s.entity_id = vc.entity_id
                             AND s.supersedes_version_id = vc.version_id
                             AND s.recorded_at <= p_known_at)
         ORDER BY vc.recorded_at, vc.version_id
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

CREATE FUNCTION prv.canonical_history(p_kind text, p_entity_id uuid) RETURNS jsonb
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'version_id', version_id, 'recorded_at', recorded_at,
        'valid_from', valid_from, 'valid_to', valid_to,
        'valid_from_open', valid_from_open, 'valid_to_open', valid_to_open,
        'supersedes_version_id', supersedes_version_id,
        'digest', prv.json_digest(canonical_json)) ORDER BY recorded_at, version_id), '[]'::jsonb)
      FROM prv.version_catalog
     WHERE kind = p_kind AND entity_id = p_entity_id
$$;

-- ============================================================
-- prv.accepted_fact receipt (no accepted_value column)
-- ============================================================
CREATE TABLE prv.accepted_fact (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id uuid NOT NULL REFERENCES core.organization(id),
    subject_kind text NOT NULL,
    subject_id uuid NOT NULL,
    canonical_target_kind text NOT NULL,
    canonical_target_id uuid NOT NULL,
    canonical_version_id uuid NOT NULL,
    predicate text NOT NULL REFERENCES prv.predicate(code),
    value_type text NOT NULL CHECK (value_type IN ('text','number','boolean','date','json')),
    value_digest char(64) NOT NULL,
    schema_version text NOT NULL DEFAULT '1' CHECK (schema_version = '1'),
    canonicalization_version text NOT NULL DEFAULT '1' CHECK (canonicalization_version = '1'),
    decision_id uuid NOT NULL REFERENCES gov.editorial_decision(id),
    policy_ref text,
    status text NOT NULL DEFAULT 'accepted' CHECK (status IN ('accepted','retracted','superseded','stale')),
    valid_from date,
    valid_to date,
    valid_from_open boolean NOT NULL DEFAULT false,
    valid_to_open boolean NOT NULL DEFAULT false,
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    supersedes_id uuid REFERENCES prv.accepted_fact(id),
    retracted_at timestamptz,
    FOREIGN KEY (subject_kind, subject_id) REFERENCES idn.identity(entity_kind, entity_id)
);

CREATE TABLE prv.accepted_fact_claim (
    accepted_fact_id uuid NOT NULL REFERENCES prv.accepted_fact(id),
    claim_id uuid NOT NULL REFERENCES prv.claim(id),
    PRIMARY KEY (accepted_fact_id, claim_id)
);
CREATE TABLE prv.accepted_fact_scope (
    id bigserial PRIMARY KEY,
    accepted_fact_id uuid NOT NULL REFERENCES prv.accepted_fact(id),
    scope_kind text NOT NULL CHECK (scope_kind IN ('organization','program','campus','global','other')),
    scope_id uuid,
    CHECK (scope_kind = 'global' OR scope_id IS NOT NULL),
    CONSTRAINT accepted_fact_scope_identity UNIQUE NULLS NOT DISTINCT (accepted_fact_id, scope_kind, scope_id)
);

CREATE FUNCTION prv.accepted_fact_guard() RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_pred prv.predicate%ROWTYPE;
    v_actual jsonb;
    v_expected char(64);
    v_entity uuid;
    v_decision gov.editorial_decision%ROWTYPE;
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
    IF v_decision.status <> 'effective' OR v_decision.organization_id <> NEW.organization_id THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_decision', ERRCODE = '23514';
    END IF;
    IF NEW.recorded_at < v_decision.decided_at THEN
        RAISE EXCEPTION USING MESSAGE = 'temporal_order_violation', ERRCODE = '23514';
    END IF;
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
CREATE TRIGGER accepted_fact_guard BEFORE INSERT OR UPDATE OR DELETE ON prv.accepted_fact
    FOR EACH ROW EXECUTE FUNCTION prv.accepted_fact_guard();
CREATE TRIGGER accepted_fact_claim_immutable BEFORE UPDATE OR DELETE ON prv.accepted_fact_claim
    FOR EACH ROW EXECUTE FUNCTION prv.immutable_row();
CREATE TRIGGER accepted_fact_scope_immutable BEFORE UPDATE OR DELETE ON prv.accepted_fact_scope
    FOR EACH ROW EXECUTE FUNCTION prv.immutable_row();

CREATE FUNCTION prv.claim_value_json(p_claim_id uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_claim prv.claim%ROWTYPE;
    v_pred prv.predicate%ROWTYPE;
BEGIN
    SELECT * INTO v_claim FROM prv.claim WHERE id = p_claim_id;
    IF NOT FOUND OR v_claim.epistemic_status <> 'known' THEN
        RETURN NULL;
    END IF;
    SELECT * INTO v_pred FROM prv.predicate WHERE code = v_claim.predicate;
    RETURN CASE v_pred.value_type
        WHEN 'text' THEN to_jsonb(v_claim.value_text)
        WHEN 'number' THEN to_jsonb(v_claim.value_number)
        WHEN 'boolean' THEN to_jsonb(v_claim.value_boolean)
        WHEN 'date' THEN to_jsonb(v_claim.value_date)
        WHEN 'json' THEN v_claim.value_json
    END;
END $$;

CREATE FUNCTION prv.assert_receipt(p_receipt_id uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_fact prv.accepted_fact%ROWTYPE;
    v_claim prv.claim%ROWTYPE;
    v_claim_count int;
    v_scope_count int;
    v_owner_orgs uuid[];
    v_actual jsonb;
    v_expected char(64);
BEGIN
    SELECT * INTO v_fact FROM prv.accepted_fact WHERE id = p_receipt_id;
    IF NOT FOUND THEN
        RETURN;
    END IF;
    SELECT count(*) INTO v_claim_count FROM prv.accepted_fact_claim WHERE accepted_fact_id = p_receipt_id;
    IF v_claim_count < 1 THEN
        RAISE EXCEPTION USING MESSAGE = 'missing_basis', DETAIL = 'receipt requires at least one claim', ERRCODE = '23514';
    END IF;
    SELECT count(*) INTO v_scope_count FROM prv.accepted_fact_scope WHERE accepted_fact_id = p_receipt_id;
    IF v_scope_count < 1 THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_scope', ERRCODE = '23514';
    END IF;
    FOR v_claim IN
        SELECT c.* FROM prv.claim c JOIN prv.accepted_fact_claim ac ON ac.claim_id = c.id
         WHERE ac.accepted_fact_id = p_receipt_id
    LOOP
        IF v_claim.subject_kind <> v_fact.subject_kind OR v_claim.subject_id <> v_fact.subject_id
           OR v_claim.predicate <> v_fact.predicate THEN
            RAISE EXCEPTION USING MESSAGE = 'claim_mismatch', ERRCODE = '23514';
        END IF;
        IF v_claim.claim_status NOT IN ('candidate','accepted') THEN
            RAISE EXCEPTION USING MESSAGE = 'claim_not_acceptable', ERRCODE = '23514';
        END IF;
        IF v_claim.observation_id IS NULL AND NOT EXISTS (
            SELECT 1 FROM prv.evidence_link el WHERE el.claim_id = v_claim.id
        ) THEN
            RAISE EXCEPTION USING MESSAGE = 'missing_evidence', ERRCODE = '23514';
        END IF;
    END LOOP;
    v_owner_orgs := prv.canonical_owner_orgs(v_fact.canonical_target_kind, v_fact.canonical_target_id);
    IF cardinality(v_owner_orgs) > 0 THEN
        IF NOT EXISTS (
            SELECT 1 FROM prv.accepted_fact_scope s
             WHERE s.accepted_fact_id = p_receipt_id AND s.scope_kind = 'organization'
               AND s.scope_id = ANY(v_owner_orgs)
        ) THEN
            RAISE EXCEPTION USING MESSAGE = 'invalid_scope', DETAIL = 'scope does not include canonical owner organization', ERRCODE = '23514';
        END IF;
    END IF;
    v_actual := prv.canonical_value(v_fact.canonical_target_kind, v_fact.canonical_version_id, v_fact.predicate);
    v_expected := prv.json_digest(v_actual);
    IF v_fact.value_digest IS DISTINCT FROM v_expected THEN
        RAISE EXCEPTION USING MESSAGE = 'value_digest_mismatch', ERRCODE = '23514';
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM prv.accepted_fact_claim ac
         WHERE ac.accepted_fact_id = p_receipt_id
           AND prv.claim_value_json(ac.claim_id) = v_actual
    ) THEN
        RAISE EXCEPTION USING MESSAGE = 'claim_value_mismatch', ERRCODE = '23514';
    END IF;
END $$;

CREATE FUNCTION prv.trg_accept_fact_assert() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    PERFORM prv.assert_receipt(NEW.id);
    RETURN NULL;
END $$;
CREATE CONSTRAINT TRIGGER accepted_fact_assert AFTER INSERT ON prv.accepted_fact
    DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION prv.trg_accept_fact_assert();

CREATE FUNCTION prv.accept_fact(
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
SET search_path = pg_catalog, pg_temp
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
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'accepted_fact', p_canonical_target_id::text, 'not_applicable', 'canonical');
    IF NOT EXISTS (SELECT 1 FROM gov.editorial_decision d
                   WHERE d.id = p_decision_id AND d.organization_id = p_organization_id
                     AND d.status = 'effective') THEN
        RAISE EXCEPTION USING MESSAGE = 'missing_decision', ERRCODE = '23503';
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
    FOREACH v_claim IN ARRAY p_claim_ids LOOP
        INSERT INTO prv.accepted_fact_claim(accepted_fact_id, claim_id)
        VALUES (v_receipt, v_claim);
    END LOOP;
    INSERT INTO prv.accepted_fact_scope(accepted_fact_id, scope_kind, scope_id)
    VALUES (v_receipt, p_scope_kind, p_scope_id);
    PERFORM prv.assert_receipt(v_receipt);
    v_result := jsonb_build_object('id', v_receipt, 'value_digest', v_value_digest,
        'canonical_version_id', p_canonical_version_id);
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;

CREATE FUNCTION prv.retract_fact(
    p_token text, p_organization_id uuid, p_receipt_id uuid, p_decision_id uuid
) RETURNS timestamptz
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_ts timestamptz := clock_timestamp();
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'accepted_fact', p_receipt_id::text, 'not_applicable', 'canonical');
    IF NOT EXISTS (SELECT 1 FROM gov.editorial_decision d
                   WHERE d.id = p_decision_id AND d.organization_id = p_organization_id
                     AND d.status = 'effective' AND d.decision_kind IN ('retract','correct','other')) THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_decision', ERRCODE = '23503';
    END IF;
    UPDATE prv.accepted_fact SET status = 'retracted', retracted_at = v_ts
     WHERE id = p_receipt_id AND organization_id = p_organization_id AND status = 'accepted';
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'receipt_not_found_or_not_retractable', ERRCODE = '23503';
    END IF;
    RETURN v_ts;
END $$;

CREATE FUNCTION prv.accepted_fact_at(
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
           AND (af.retracted_at IS NULL OR af.retracted_at > p_known_at)
           AND NOT EXISTS (
               SELECT 1 FROM prv.accepted_fact newer
                WHERE newer.supersedes_id = af.id AND newer.recorded_at <= p_known_at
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

-- ============================================================
-- Security posture
-- ============================================================
REVOKE ALL ON ALL TABLES IN SCHEMA idn, prv FROM PUBLIC, andromeda_db2_importer, andromeda_db2_editor, andromeda_db2_reviewer, andromeda_db2_reader, andromeda_db2_service;
REVOKE ALL ON ALL SEQUENCES IN SCHEMA idn, prv FROM PUBLIC, andromeda_db2_importer, andromeda_db2_editor, andromeda_db2_reviewer, andromeda_db2_reader, andromeda_db2_service;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA idn, prv, prg FROM PUBLIC;

DO $$
DECLARE
    t text;
BEGIN
    FOREACH t IN ARRAY ARRAY[
        'identity_change','identity_change_source','identity_change_target','identity_redirect',
        'external_identifier','identity_match','identity_match_evidence'
    ] LOOP
        EXECUTE format('ALTER TABLE idn.%I ENABLE ROW LEVEL SECURITY', t);
    END LOOP;
    FOREACH t IN ARRAY ARRAY['accepted_fact','accepted_fact_claim','accepted_fact_scope'] LOOP
        EXECUTE format('ALTER TABLE prv.%I ENABLE ROW LEVEL SECURITY', t);
    END LOOP;
END $$;

GRANT EXECUTE ON FUNCTION idn.register_external_identifier(text,uuid,text,text,text,uuid,uuid,text,text,text,uuid,date,date,boolean,boolean,text,uuid,uuid,text,timestamptz) TO andromeda_db2_editor;
GRANT EXECUTE ON FUNCTION idn.recode_external_identifier(text,uuid,uuid,text,uuid,uuid,text,timestamptz) TO andromeda_db2_editor;
GRANT EXECUTE ON FUNCTION idn.propose_match(text,uuid,text,uuid,text,uuid,text,numeric,text,uuid,text) TO andromeda_db2_editor;
GRANT EXECUTE ON FUNCTION idn.confirm_match(text,uuid,uuid,uuid) TO andromeda_db2_editor;
GRANT EXECUTE ON FUNCTION idn.reject_match(text,uuid,uuid,uuid) TO andromeda_db2_editor;
GRANT EXECUTE ON FUNCTION idn.merge_identity(text,uuid,text,uuid,text,uuid,uuid,timestamptz,text) TO andromeda_db2_editor;
GRANT EXECUTE ON FUNCTION idn.unmerge_identity(text,uuid,uuid,uuid,timestamptz,text) TO andromeda_db2_editor;
GRANT EXECUTE ON FUNCTION idn.split_identity(text,uuid,text,uuid,uuid[],uuid,timestamptz,text) TO andromeda_db2_editor;
GRANT EXECUTE ON FUNCTION idn.rename_entity(text,uuid,text,uuid,text,text,text,date,date,boolean,boolean,uuid,uuid,uuid,text,timestamptz) TO andromeda_db2_editor;
GRANT EXECUTE ON FUNCTION prg.rename_program(text,uuid,uuid,text,uuid,uuid,text,timestamptz) TO andromeda_db2_editor;
GRANT EXECUTE ON FUNCTION idn.canonical_identity(text,uuid) TO andromeda_db2_importer, andromeda_db2_editor, andromeda_db2_reviewer, andromeda_db2_reader, andromeda_db2_service;
GRANT EXECUTE ON FUNCTION idn.resolve_identity_at(text,uuid,timestamptz) TO andromeda_db2_importer, andromeda_db2_editor, andromeda_db2_reviewer, andromeda_db2_reader, andromeda_db2_service;
GRANT EXECUTE ON FUNCTION prv.accept_fact(text,uuid,text,uuid,uuid,text,uuid[],text,uuid,uuid,text,date,date,boolean,boolean,uuid,text,timestamptz) TO andromeda_db2_editor;
GRANT EXECUTE ON FUNCTION prv.retract_fact(text,uuid,uuid,uuid) TO andromeda_db2_editor;
