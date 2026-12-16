-- Andromeda DB 2.0 Stage 05.1 — 0002 organizational core
CREATE SCHEMA core;
GRANT USAGE ON SCHEMA core TO andromeda_db2_importer, andromeda_db2_editor, andromeda_db2_reviewer, andromeda_db2_reader, andromeda_db2_service;

-- Generic temporal/provenance/supersedes/immutability helpers reused by later modules.
CREATE FUNCTION prv.immutable_row() RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    RAISE EXCEPTION USING MESSAGE = 'immutable_record', ERRCODE = '55000';
END $$;

CREATE FUNCTION prv.provenance_guard() RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_org uuid;
BEGIN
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
    IF TG_NARGS > 0 THEN
        v_org := (to_jsonb(NEW) ->> TG_ARGV[0])::uuid;
    ELSE
        v_org := NEW.organization_id;
    END IF;
    PERFORM prv.require_provenance(NEW.observation_id, NEW.decision_id, v_org, NEW.recorded_at);
    RETURN NEW;
END $$;

CREATE FUNCTION prv.supersedes_guard() RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_entity uuid;
    v_recorded timestamptz;
    v_rows integer;
BEGIN
    IF NEW.supersedes_version_id IS NULL THEN
        RETURN NEW;
    END IF;
    EXECUTE format('SELECT entity_id, recorded_at FROM %I.%I WHERE version_id = $1',
                   TG_TABLE_SCHEMA, TG_TABLE_NAME)
      INTO v_entity, v_recorded
      USING NEW.supersedes_version_id;
    GET DIAGNOSTICS v_rows = ROW_COUNT;
    IF v_rows = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'supersedes_not_found', ERRCODE = '23503';
    END IF;
    IF v_entity <> NEW.entity_id THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_supersedes', ERRCODE = '23514';
    END IF;
    IF NEW.recorded_at < v_recorded THEN
        RAISE EXCEPTION USING MESSAGE = 'temporal_order_violation', ERRCODE = '23514';
    END IF;
    RETURN NEW;
END $$;

-- ============================================================
-- core dictionaries
-- ============================================================
CREATE TABLE core.org_unit_type (
    code text PRIMARY KEY,
    name text NOT NULL,
    allowed_parent_types text[] NOT NULL DEFAULT '{}',
    description text NOT NULL DEFAULT ''
);
INSERT INTO core.org_unit_type(code, name, description) VALUES
    ('department','Кафедра','Base academic department'),
    ('faculty','Факультет','Faculty'),
    ('institute','Институт','Institute'),
    ('branch','Филиал','Branch, distinct from campus'),
    ('administration','Административное подразделение','Administrative unit'),
    ('other','Иное','Other'),
    ('unknown','Неизвестно','Explicit unknown type');
CREATE TRIGGER org_unit_type_immutable BEFORE UPDATE OR DELETE ON core.org_unit_type
    FOR EACH ROW EXECUTE FUNCTION prv.immutable_row();

-- ============================================================
-- core.organization
-- ============================================================
CREATE TABLE core.organization (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    created_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE TRIGGER organization_immutable BEFORE UPDATE OR DELETE ON core.organization
    FOR EACH ROW EXECUTE FUNCTION prv.immutable_row();

CREATE TABLE core.organization_version (
    version_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    entity_id uuid NOT NULL REFERENCES core.organization(id),
    organization_id uuid NOT NULL,
    official_name text NOT NULL CHECK (length(btrim(official_name)) > 0),
    organization_kind text NOT NULL CHECK (organization_kind IN ('university','institute','academy','other')),
    legal_form text,
    official_site text,
    status text NOT NULL CHECK (status IN ('active','reorganizing','closed','unknown')),
    valid_from date,
    valid_to date,
    valid_from_open boolean NOT NULL DEFAULT false,
    valid_to_open boolean NOT NULL DEFAULT false,
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    supersedes_version_id uuid REFERENCES core.organization_version(version_id),
    observation_id uuid NOT NULL REFERENCES prv.observation(id),
    decision_id uuid NOT NULL REFERENCES gov.editorial_decision(id),
    CHECK (organization_id = entity_id)
);
CREATE INDEX organization_version_entity_idx ON core.organization_version(entity_id, recorded_at DESC);
CREATE TRIGGER organization_version_provenance BEFORE INSERT ON core.organization_version
    FOR EACH ROW EXECUTE FUNCTION prv.provenance_guard();
CREATE TRIGGER organization_version_supersedes BEFORE INSERT ON core.organization_version
    FOR EACH ROW EXECUTE FUNCTION prv.supersedes_guard();
CREATE TRIGGER organization_version_immutable BEFORE UPDATE OR DELETE ON core.organization_version
    FOR EACH ROW EXECUTE FUNCTION prv.immutable_row();

-- ============================================================
-- core.external_organization
-- ============================================================
CREATE TABLE core.external_organization (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id uuid NOT NULL REFERENCES core.organization(id),
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    UNIQUE (id, organization_id)
);
CREATE TRIGGER external_organization_immutable BEFORE UPDATE OR DELETE ON core.external_organization
    FOR EACH ROW EXECUTE FUNCTION prv.immutable_row();

CREATE TABLE core.external_organization_version (
    version_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    entity_id uuid NOT NULL,
    organization_id uuid NOT NULL,
    legal_name text NOT NULL CHECK (length(btrim(legal_name)) > 0),
    inn text,
    kpp text,
    ogrn text,
    organization_role text[] NOT NULL CHECK (cardinality(organization_role) > 0
        AND organization_role <@ ARRAY['target_customer','employer','partner','issuer','source_operator','other']),
    status text NOT NULL CHECK (status IN ('active','closed','unknown')),
    valid_from date,
    valid_to date,
    valid_from_open boolean NOT NULL DEFAULT false,
    valid_to_open boolean NOT NULL DEFAULT false,
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    supersedes_version_id uuid REFERENCES core.external_organization_version(version_id),
    observation_id uuid NOT NULL REFERENCES prv.observation(id),
    decision_id uuid NOT NULL REFERENCES gov.editorial_decision(id),
    FOREIGN KEY (entity_id, organization_id) REFERENCES core.external_organization(id, organization_id)
);
CREATE INDEX external_organization_version_entity_idx ON core.external_organization_version(entity_id, recorded_at DESC);
CREATE TRIGGER external_organization_version_provenance BEFORE INSERT ON core.external_organization_version
    FOR EACH ROW EXECUTE FUNCTION prv.provenance_guard();
CREATE TRIGGER external_organization_version_supersedes BEFORE INSERT ON core.external_organization_version
    FOR EACH ROW EXECUTE FUNCTION prv.supersedes_guard();
CREATE TRIGGER external_organization_version_immutable BEFORE UPDATE OR DELETE ON core.external_organization_version
    FOR EACH ROW EXECUTE FUNCTION prv.immutable_row();

-- ============================================================
-- core.org_unit
-- ============================================================
CREATE TABLE core.org_unit (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id uuid NOT NULL REFERENCES core.organization(id),
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    UNIQUE (id, organization_id)
);
CREATE TRIGGER org_unit_immutable BEFORE UPDATE OR DELETE ON core.org_unit
    FOR EACH ROW EXECUTE FUNCTION prv.immutable_row();

CREATE TABLE core.org_unit_version (
    version_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    entity_id uuid NOT NULL,
    organization_id uuid NOT NULL,
    unit_type_code text NOT NULL REFERENCES core.org_unit_type(code),
    name text NOT NULL CHECK (length(btrim(name)) > 0),
    official_code text,
    official_code_status text NOT NULL CHECK (official_code_status IN ('known','not_stated','unknown','unverified')),
    status text NOT NULL CHECK (status IN ('active','reorganized','closed','unknown')),
    branch_status text NOT NULL DEFAULT 'unknown' CHECK (branch_status IN ('main_unit','branch','separate_legal_entity','unknown')),
    description text,
    valid_from date,
    valid_to date,
    valid_from_open boolean NOT NULL DEFAULT false,
    valid_to_open boolean NOT NULL DEFAULT false,
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    supersedes_version_id uuid REFERENCES core.org_unit_version(version_id),
    observation_id uuid NOT NULL REFERENCES prv.observation(id),
    decision_id uuid NOT NULL REFERENCES gov.editorial_decision(id),
    FOREIGN KEY (entity_id, organization_id) REFERENCES core.org_unit(id, organization_id),
    CHECK ((official_code_status = 'known') = (official_code IS NOT NULL))
);
CREATE INDEX org_unit_version_entity_idx ON core.org_unit_version(entity_id, recorded_at DESC);
CREATE TRIGGER org_unit_version_provenance BEFORE INSERT ON core.org_unit_version
    FOR EACH ROW EXECUTE FUNCTION prv.provenance_guard();
CREATE TRIGGER org_unit_version_supersedes BEFORE INSERT ON core.org_unit_version
    FOR EACH ROW EXECUTE FUNCTION prv.supersedes_guard();
CREATE TRIGGER org_unit_version_immutable BEFORE UPDATE OR DELETE ON core.org_unit_version
    FOR EACH ROW EXECUTE FUNCTION prv.immutable_row();

-- ============================================================
-- core.campus + campus_organization
-- ============================================================
CREATE TABLE core.campus (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    created_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE TRIGGER campus_immutable BEFORE UPDATE OR DELETE ON core.campus
    FOR EACH ROW EXECUTE FUNCTION prv.immutable_row();

CREATE TABLE core.campus_version (
    version_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    entity_id uuid NOT NULL REFERENCES core.campus(id),
    organization_id uuid NOT NULL REFERENCES core.organization(id),
    name text,
    name_status text NOT NULL CHECK (name_status IN ('known','not_stated','unknown','unverified')),
    address text,
    city text,
    region text,
    coordinates text,
    status text NOT NULL CHECK (status IN ('active','closed','planned','unknown')),
    valid_from date,
    valid_to date,
    valid_from_open boolean NOT NULL DEFAULT false,
    valid_to_open boolean NOT NULL DEFAULT false,
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    supersedes_version_id uuid REFERENCES core.campus_version(version_id),
    observation_id uuid NOT NULL REFERENCES prv.observation(id),
    decision_id uuid NOT NULL REFERENCES gov.editorial_decision(id),
    CHECK (
        (name_status IN ('unknown','not_stated') AND name IS NULL)
        OR (name_status IN ('known','unverified') AND name IS NOT NULL)
    )
);
CREATE INDEX campus_version_entity_idx ON core.campus_version(entity_id, recorded_at DESC);
CREATE TRIGGER campus_version_provenance BEFORE INSERT ON core.campus_version
    FOR EACH ROW EXECUTE FUNCTION prv.provenance_guard();
CREATE TRIGGER campus_version_supersedes BEFORE INSERT ON core.campus_version
    FOR EACH ROW EXECUTE FUNCTION prv.supersedes_guard();
CREATE TRIGGER campus_version_immutable BEFORE UPDATE OR DELETE ON core.campus_version
    FOR EACH ROW EXECUTE FUNCTION prv.immutable_row();

CREATE TABLE core.campus_organization (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id uuid NOT NULL REFERENCES core.organization(id),
    provenance_organization_id uuid NOT NULL REFERENCES core.organization(id),
    campus_id uuid NOT NULL REFERENCES core.campus(id),
    target_organization_id uuid NOT NULL REFERENCES core.organization(id),
    role text NOT NULL CHECK (role IN ('operator','user','owner')),
    valid_from date,
    valid_to date,
    valid_from_open boolean NOT NULL DEFAULT false,
    valid_to_open boolean NOT NULL DEFAULT false,
    observation_id uuid NOT NULL REFERENCES prv.observation(id),
    decision_id uuid NOT NULL REFERENCES gov.editorial_decision(id),
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE INDEX campus_organization_campus_idx ON core.campus_organization(campus_id, target_organization_id, role);
CREATE TRIGGER campus_organization_provenance BEFORE INSERT ON core.campus_organization
    FOR EACH ROW EXECUTE FUNCTION prv.provenance_guard('provenance_organization_id');
CREATE TRIGGER campus_organization_immutable BEFORE UPDATE OR DELETE ON core.campus_organization
    FOR EACH ROW EXECUTE FUNCTION prv.immutable_row();

-- ============================================================
-- core.entity_designation
-- ============================================================
CREATE TABLE core.entity_designation (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id uuid NOT NULL REFERENCES core.organization(id),
    subject_kind text NOT NULL,
    subject_id uuid NOT NULL,
    designation_value text NOT NULL CHECK (length(btrim(designation_value)) > 0),
    designation_kind text NOT NULL CHECK (designation_kind IN ('official','short','former','alternative','transliteration','foreign_language')),
    language text,
    valid_from date,
    valid_to date,
    valid_from_open boolean NOT NULL DEFAULT false,
    valid_to_open boolean NOT NULL DEFAULT false,
    status text NOT NULL CHECK (status IN ('active','historical','unverified')),
    supersedes_id uuid REFERENCES core.entity_designation(id),
    observation_id uuid NOT NULL REFERENCES prv.observation(id),
    decision_id uuid NOT NULL REFERENCES gov.editorial_decision(id),
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    FOREIGN KEY (subject_kind, subject_id) REFERENCES idn.identity(entity_kind, entity_id)
);
CREATE INDEX entity_designation_subject_idx ON core.entity_designation(subject_kind, subject_id, designation_kind);
CREATE FUNCTION core.designation_guard() RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_prev core.entity_designation%ROWTYPE;
BEGIN
    IF NEW.supersedes_id IS NOT NULL THEN
        SELECT * INTO v_prev FROM core.entity_designation WHERE id = NEW.supersedes_id;
        IF NOT FOUND THEN
            RAISE EXCEPTION USING MESSAGE = 'supersedes_not_found', ERRCODE = '23503';
        END IF;
        IF v_prev.subject_kind <> NEW.subject_kind OR v_prev.subject_id <> NEW.subject_id
           OR v_prev.designation_kind <> NEW.designation_kind THEN
            RAISE EXCEPTION USING MESSAGE = 'invalid_supersedes', ERRCODE = '23514';
        END IF;
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER entity_designation_provenance BEFORE INSERT ON core.entity_designation
    FOR EACH ROW EXECUTE FUNCTION prv.provenance_guard();
CREATE TRIGGER entity_designation_guard BEFORE INSERT ON core.entity_designation
    FOR EACH ROW EXECUTE FUNCTION core.designation_guard();
CREATE TRIGGER entity_designation_immutable BEFORE UPDATE OR DELETE ON core.entity_designation
    FOR EACH ROW EXECUTE FUNCTION prv.immutable_row();

-- ============================================================
-- core.org_relation (typed, temporal, acyclic for administrative_subordination)
-- ============================================================
CREATE TABLE core.org_relation (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id uuid NOT NULL REFERENCES core.organization(id),
    relation_kind text NOT NULL CHECK (relation_kind IN (
        'legal_membership','administrative_subordination','territorial_affiliation',
        'program_participation','academic_responsibility','ownership',
        'site_location','program_delivery','campus_operation','cooperation',
        'joint_implementation','other')),
    from_kind text NOT NULL CHECK (from_kind IN ('organization','org_unit')),
    from_id uuid NOT NULL,
    to_kind text,
    to_id uuid,
    target_unknown boolean NOT NULL DEFAULT false,
    verification_status text NOT NULL CHECK (verification_status IN ('verified','unverified','needs_review')),
    valid_from date,
    valid_to date,
    valid_from_open boolean NOT NULL DEFAULT false,
    valid_to_open boolean NOT NULL DEFAULT false,
    note text,
    supersedes_id uuid REFERENCES core.org_relation(id),
    retracted_at timestamptz,
    observation_id uuid NOT NULL REFERENCES prv.observation(id),
    decision_id uuid NOT NULL REFERENCES gov.editorial_decision(id),
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    CHECK (to_kind IS NULL OR to_kind IN ('organization','org_unit','campus')),
    CHECK ((to_kind IS NULL) = (to_id IS NULL)),
    CHECK (target_unknown = (to_id IS NULL)),
    CHECK (NOT target_unknown OR to_kind IS NULL),
    CHECK (NOT target_unknown OR relation_kind = 'administrative_subordination'),
    CHECK (NOT (to_id IS NOT NULL AND from_kind = to_kind AND from_id = to_id))
);
CREATE INDEX org_relation_from_idx ON core.org_relation(organization_id, relation_kind, from_kind, from_id);
CREATE INDEX org_relation_to_idx ON core.org_relation(organization_id, relation_kind, to_kind, to_id);

CREATE FUNCTION core._period_span(p_from date, p_to date, p_from_open boolean, p_to_open boolean)
RETURNS daterange
LANGUAGE plpgsql IMMUTABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    d_from date;
    d_to date;
BEGIN
    -- Constraint-only span: explicit open = infinity; unknown boundary is treated
    -- conservatively as potentially overlapping every period (never as data infinity).
    d_from := CASE WHEN p_from IS NULL THEN '-infinity'::date ELSE p_from END;
    d_to := CASE WHEN p_to IS NULL THEN 'infinity'::date ELSE p_to END;
    IF d_from > d_to THEN
        RETURN daterange('-infinity'::date, d_from, '[)');
    END IF;
    RETURN daterange(d_from, d_to, '[)');
END $$;

CREATE FUNCTION core._assert_no_admin_cycle(
    p_organization_id uuid, p_from uuid, p_to uuid,
    p_from_date date, p_to_date date, p_from_open boolean, p_to_open boolean
) RETURNS void
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_new_span daterange;
    v_cycle boolean;
BEGIN
    IF p_to IS NULL THEN
        RETURN;
    END IF;
    IF p_from = p_to THEN
        RAISE EXCEPTION USING MESSAGE = 'self_loop', ERRCODE = '23514';
    END IF;
    v_new_span := core._period_span(p_from_date, p_to_date, p_from_open, p_to_open);
    WITH RECURSIVE edges(from_id, to_id, span) AS (
        SELECT r.from_id, r.to_id,
               core._period_span(r.valid_from, r.valid_to, r.valid_from_open, r.valid_to_open)
          FROM core.org_relation r
         WHERE r.organization_id = p_organization_id
           AND r.relation_kind = 'administrative_subordination'
           AND r.retracted_at IS NULL
           AND r.to_id IS NOT NULL
    ), walk(current_id, span, visited) AS (
        SELECT p_to, v_new_span, ARRAY[p_to]
        UNION ALL
        SELECT e.to_id, w.span * e.span, w.visited || e.to_id
          FROM walk w
          JOIN edges e ON e.from_id = w.current_id
         WHERE NOT isempty(w.span * e.span)
           AND (e.to_id = p_from OR NOT e.to_id = ANY(w.visited))
    )
    SELECT EXISTS (
        SELECT 1 FROM walk WHERE current_id = p_from AND NOT isempty(span)
    ) INTO v_cycle;
    IF v_cycle THEN
        RAISE EXCEPTION USING MESSAGE = 'administrative_cycle', ERRCODE = '23514';
    END IF;
END $$;

CREATE FUNCTION core.org_relation_insert_guard() RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    IF NEW.relation_kind = 'administrative_subordination' AND NEW.to_id IS NOT NULL AND NEW.from_id = NEW.to_id THEN
        RAISE EXCEPTION USING MESSAGE = 'self_loop', ERRCODE = '23514';
    END IF;
    IF NEW.relation_kind = 'administrative_subordination' THEN
        PERFORM pg_advisory_xact_lock(hashtextextended('core:org_relations:' || NEW.organization_id::text, 0));
        IF NEW.to_id IS NOT NULL THEN
            PERFORM core._assert_no_admin_cycle(NEW.organization_id, NEW.from_id, NEW.to_id,
                NEW.valid_from, NEW.valid_to, NEW.valid_from_open, NEW.valid_to_open);
        END IF;
    END IF;
    IF NEW.supersedes_id IS NOT NULL THEN
        IF NOT EXISTS (SELECT 1 FROM core.org_relation
                       WHERE id = NEW.supersedes_id AND organization_id = NEW.organization_id
                         AND relation_kind = NEW.relation_kind
                         AND from_kind = NEW.from_kind AND from_id = NEW.from_id) THEN
            RAISE EXCEPTION USING MESSAGE = 'invalid_supersedes', ERRCODE = '23514';
        END IF;
    END IF;
    RETURN NEW;
END $$;

CREATE FUNCTION core.org_relation_mutation_guard() RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION USING MESSAGE = 'immutable_record', ERRCODE = '55000';
    END IF;
    IF (to_jsonb(OLD) - 'retracted_at') IS DISTINCT FROM (to_jsonb(NEW) - 'retracted_at') THEN
        RAISE EXCEPTION USING MESSAGE = 'immutable_record', ERRCODE = '55000';
    END IF;
    IF OLD.retracted_at IS NOT NULL AND NEW.retracted_at IS DISTINCT FROM OLD.retracted_at THEN
        RAISE EXCEPTION USING MESSAGE = 'immutable_record', ERRCODE = '55000';
    END IF;
    RETURN NEW;
END $$;

CREATE TRIGGER org_relation_provenance BEFORE INSERT ON core.org_relation
    FOR EACH ROW EXECUTE FUNCTION prv.provenance_guard();
CREATE TRIGGER org_relation_insert_guard BEFORE INSERT ON core.org_relation
    FOR EACH ROW EXECUTE FUNCTION core.org_relation_insert_guard();
CREATE TRIGGER org_relation_mutation_guard BEFORE UPDATE OR DELETE ON core.org_relation
    FOR EACH ROW EXECUTE FUNCTION core.org_relation_mutation_guard();

-- ============================================================
-- core.joint_agreement (versioned, participants)
-- ============================================================
CREATE TABLE core.joint_agreement (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id uuid NOT NULL REFERENCES core.organization(id),
    program_id uuid NOT NULL,
    created_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE TRIGGER joint_agreement_immutable BEFORE UPDATE OR DELETE ON core.joint_agreement
    FOR EACH ROW EXECUTE FUNCTION prv.immutable_row();

CREATE TABLE core.joint_agreement_version (
    version_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    entity_id uuid NOT NULL REFERENCES core.joint_agreement(id),
    organization_id uuid NOT NULL REFERENCES core.organization(id),
    title text NOT NULL CHECK (length(btrim(title)) > 0),
    document_edition_id uuid REFERENCES prv.document_edition(id),
    status text NOT NULL CHECK (status IN ('draft','active','terminated','unknown')),
    valid_from date,
    valid_to date,
    valid_from_open boolean NOT NULL DEFAULT false,
    valid_to_open boolean NOT NULL DEFAULT false,
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    supersedes_version_id uuid REFERENCES core.joint_agreement_version(version_id),
    observation_id uuid NOT NULL REFERENCES prv.observation(id),
    decision_id uuid NOT NULL REFERENCES gov.editorial_decision(id)
);
CREATE TRIGGER joint_agreement_version_provenance BEFORE INSERT ON core.joint_agreement_version
    FOR EACH ROW EXECUTE FUNCTION prv.provenance_guard();
CREATE TRIGGER joint_agreement_version_supersedes BEFORE INSERT ON core.joint_agreement_version
    FOR EACH ROW EXECUTE FUNCTION prv.supersedes_guard();
CREATE TRIGGER joint_agreement_version_immutable BEFORE UPDATE OR DELETE ON core.joint_agreement_version
    FOR EACH ROW EXECUTE FUNCTION prv.immutable_row();

CREATE TABLE core.joint_agreement_participant (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id uuid NOT NULL REFERENCES core.organization(id),
    provenance_organization_id uuid NOT NULL REFERENCES core.organization(id),
    agreement_id uuid NOT NULL REFERENCES core.joint_agreement(id),
    participant_organization_id uuid NOT NULL REFERENCES core.organization(id),
    role text NOT NULL CHECK (role IN ('lead','partner','participant','awarding')),
    access_scope text,
    valid_from date,
    valid_to date,
    valid_from_open boolean NOT NULL DEFAULT false,
    valid_to_open boolean NOT NULL DEFAULT false,
    observation_id uuid NOT NULL REFERENCES prv.observation(id),
    decision_id uuid NOT NULL REFERENCES gov.editorial_decision(id),
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE INDEX joint_agreement_participant_agreement_idx ON core.joint_agreement_participant(agreement_id, participant_organization_id, role);
CREATE TRIGGER joint_agreement_participant_provenance BEFORE INSERT ON core.joint_agreement_participant
    FOR EACH ROW EXECUTE FUNCTION prv.provenance_guard('provenance_organization_id');
CREATE TRIGGER joint_agreement_participant_immutable BEFORE UPDATE OR DELETE ON core.joint_agreement_participant
    FOR EACH ROW EXECUTE FUNCTION prv.immutable_row();

-- ============================================================
-- core write operations
-- ============================================================
CREATE FUNCTION core.create_organization(
    p_token text, p_organization_id uuid, p_official_name text, p_organization_kind text,
    p_legal_form text, p_official_site text, p_status text,
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'core.create_organization:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_version uuid;
    v_result jsonb;
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'organization', p_organization_id::text, 'not_applicable', 'canonical');
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object(
            'org', p_organization_id, 'name', p_official_name, 'kind', p_organization_kind,
            'legal_form', p_legal_form, 'site', p_official_site, 'status', p_status,
            'vf', p_valid_from, 'vt', p_valid_to, 'vfo', p_valid_from_open, 'vto', p_valid_to_open,
            'obs', p_observation_id, 'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    INSERT INTO core.organization(id) VALUES (p_organization_id);
    INSERT INTO idn.identity(entity_kind, entity_id, status) VALUES ('organization', p_organization_id, 'active');
    INSERT INTO core.organization_version(entity_id, organization_id, official_name, organization_kind,
        legal_form, official_site, status, valid_from, valid_to, valid_from_open, valid_to_open,
        recorded_at, observation_id, decision_id)
    VALUES (p_organization_id, p_organization_id, p_official_name, p_organization_kind,
        p_legal_form, p_official_site, p_status, p_valid_from, p_valid_to,
        COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        COALESCE(p_recorded_at, clock_timestamp()), p_observation_id, p_decision_id)
    RETURNING version_id INTO v_version;
    v_result := jsonb_build_object('entity_id', p_organization_id, 'version_id', v_version);
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;

CREATE FUNCTION core.add_organization_version(
    p_token text, p_organization_id uuid, p_entity_id uuid, p_official_name text,
    p_organization_kind text, p_legal_form text, p_official_site text, p_status text,
    p_valid_from date, p_valid_to date, p_valid_from_open boolean, p_valid_to_open boolean,
    p_supersedes_version_id uuid, p_observation_id uuid, p_decision_id uuid,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'core.add_organization_version:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_version uuid;
    v_result jsonb;
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'organization', p_entity_id::text, 'not_applicable', 'canonical');
    IF p_organization_id <> p_entity_id THEN
        RAISE EXCEPTION USING MESSAGE = 'organization_scope_mismatch', ERRCODE = '23514';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM core.organization WHERE id = p_entity_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'entity_not_found', ERRCODE = '23503';
    END IF;
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object(
            'entity', p_entity_id, 'name', p_official_name, 'kind', p_organization_kind,
            'legal_form', p_legal_form, 'site', p_official_site, 'status', p_status,
            'vf', p_valid_from, 'vt', p_valid_to, 'vfo', p_valid_from_open, 'vto', p_valid_to_open,
            'sup', p_supersedes_version_id, 'obs', p_observation_id, 'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    INSERT INTO core.organization_version(entity_id, organization_id, official_name, organization_kind,
        legal_form, official_site, status, valid_from, valid_to, valid_from_open, valid_to_open,
        supersedes_version_id, recorded_at, observation_id, decision_id)
    VALUES (p_entity_id, p_organization_id, p_official_name, p_organization_kind,
        p_legal_form, p_official_site, p_status, p_valid_from, p_valid_to,
        COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        p_supersedes_version_id, COALESCE(p_recorded_at, clock_timestamp()),
        p_observation_id, p_decision_id)
    RETURNING version_id INTO v_version;
    v_result := jsonb_build_object('entity_id', p_entity_id, 'version_id', v_version);
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;

CREATE FUNCTION core.create_external_organization(
    p_token text, p_organization_id uuid, p_legal_name text, p_inn text, p_kpp text, p_ogrn text,
    p_organization_role text[], p_status text,
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'core.create_external_organization:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_entity uuid;
    v_version uuid;
    v_result jsonb;
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'external_organization', 'new', 'not_applicable', 'canonical');
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'name', p_legal_name,
            'inn', p_inn, 'kpp', p_kpp, 'ogrn', p_ogrn, 'roles', p_organization_role, 'status', p_status,
            'vf', p_valid_from, 'vt', p_valid_to, 'vfo', p_valid_from_open, 'vto', p_valid_to_open,
            'obs', p_observation_id, 'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    v_entity := gen_random_uuid();
    INSERT INTO core.external_organization(id, organization_id) VALUES (v_entity, p_organization_id);
    INSERT INTO idn.identity(entity_kind, entity_id, status) VALUES ('external_organization', v_entity, 'active');
    INSERT INTO core.external_organization_version(entity_id, organization_id, legal_name, inn, kpp, ogrn,
        organization_role, status, valid_from, valid_to, valid_from_open, valid_to_open,
        recorded_at, observation_id, decision_id)
    VALUES (v_entity, p_organization_id, p_legal_name, p_inn, p_kpp, p_ogrn,
        p_organization_role, p_status, p_valid_from, p_valid_to,
        COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        COALESCE(p_recorded_at, clock_timestamp()), p_observation_id, p_decision_id)
    RETURNING version_id INTO v_version;
    v_result := jsonb_build_object('entity_id', v_entity, 'version_id', v_version);
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;

CREATE FUNCTION core.add_external_organization_version(
    p_token text, p_organization_id uuid, p_entity_id uuid, p_legal_name text,
    p_inn text, p_kpp text, p_ogrn text, p_organization_role text[], p_status text,
    p_valid_from date, p_valid_to date, p_valid_from_open boolean, p_valid_to_open boolean,
    p_supersedes_version_id uuid, p_observation_id uuid, p_decision_id uuid,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'core.add_external_organization_version:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_version uuid;
    v_result jsonb;
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'external_organization', p_entity_id::text, 'not_applicable', 'canonical');
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('entity', p_entity_id, 'org', p_organization_id,
            'name', p_legal_name, 'inn', p_inn, 'kpp', p_kpp, 'ogrn', p_ogrn,
            'roles', p_organization_role, 'status', p_status, 'vf', p_valid_from, 'vt', p_valid_to,
            'vfo', p_valid_from_open, 'vto', p_valid_to_open, 'sup', p_supersedes_version_id,
            'obs', p_observation_id, 'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    INSERT INTO core.external_organization_version(entity_id, organization_id, legal_name, inn, kpp, ogrn,
        organization_role, status, valid_from, valid_to, valid_from_open, valid_to_open,
        supersedes_version_id, recorded_at, observation_id, decision_id)
    VALUES (p_entity_id, p_organization_id, p_legal_name, p_inn, p_kpp, p_ogrn,
        p_organization_role, p_status, p_valid_from, p_valid_to,
        COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        p_supersedes_version_id, COALESCE(p_recorded_at, clock_timestamp()), p_observation_id, p_decision_id)
    RETURNING version_id INTO v_version;
    v_result := jsonb_build_object('entity_id', p_entity_id, 'version_id', v_version);
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;

CREATE FUNCTION core.create_org_unit(
    p_token text, p_organization_id uuid, p_unit_type_code text, p_name text,
    p_official_code text, p_official_code_status text, p_status text, p_branch_status text,
    p_description text, p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'core.create_org_unit:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_entity uuid;
    v_version uuid;
    v_result jsonb;
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'org_unit', 'new', 'not_applicable', 'canonical');
    IF NOT EXISTS (SELECT 1 FROM core.organization WHERE id = p_organization_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'organization_not_found', ERRCODE = '23503';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM core.org_unit_type WHERE code = p_unit_type_code) THEN
        RAISE EXCEPTION USING MESSAGE = 'unknown_unit_type', ERRCODE = '23503';
    END IF;
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'type', p_unit_type_code,
            'name', p_name, 'code', p_official_code, 'code_status', p_official_code_status,
            'status', p_status, 'branch', p_branch_status, 'description', p_description,
            'vf', p_valid_from, 'vt', p_valid_to, 'vfo', p_valid_from_open, 'vto', p_valid_to_open,
            'obs', p_observation_id, 'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    v_entity := gen_random_uuid();
    INSERT INTO core.org_unit(id, organization_id) VALUES (v_entity, p_organization_id);
    INSERT INTO idn.identity(entity_kind, entity_id, status) VALUES ('org_unit', v_entity, 'active');
    INSERT INTO core.org_unit_version(entity_id, organization_id, unit_type_code, name,
        official_code, official_code_status, status, branch_status, description,
        valid_from, valid_to, valid_from_open, valid_to_open, recorded_at, observation_id, decision_id)
    VALUES (v_entity, p_organization_id, p_unit_type_code, p_name,
        p_official_code, p_official_code_status, p_status, COALESCE(p_branch_status,'unknown'), p_description,
        p_valid_from, p_valid_to, COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        COALESCE(p_recorded_at, clock_timestamp()), p_observation_id, p_decision_id)
    RETURNING version_id INTO v_version;
    v_result := jsonb_build_object('entity_id', v_entity, 'version_id', v_version);
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;

CREATE FUNCTION core.add_org_unit_version(
    p_token text, p_organization_id uuid, p_entity_id uuid, p_unit_type_code text, p_name text,
    p_official_code text, p_official_code_status text, p_status text, p_branch_status text,
    p_description text, p_valid_from date, p_valid_to date, p_valid_from_open boolean, p_valid_to_open boolean,
    p_supersedes_version_id uuid, p_observation_id uuid, p_decision_id uuid,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'core.add_org_unit_version:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_version uuid;
    v_result jsonb;
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'org_unit', p_entity_id::text, 'not_applicable', 'canonical');
    IF NOT EXISTS (SELECT 1 FROM core.org_unit WHERE id = p_entity_id AND organization_id = p_organization_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'entity_not_found', ERRCODE = '23503';
    END IF;
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('entity', p_entity_id, 'org', p_organization_id,
            'type', p_unit_type_code, 'name', p_name, 'code', p_official_code,
            'code_status', p_official_code_status, 'status', p_status, 'branch', p_branch_status,
            'description', p_description, 'vf', p_valid_from, 'vt', p_valid_to,
            'vfo', p_valid_from_open, 'vto', p_valid_to_open, 'sup', p_supersedes_version_id,
            'obs', p_observation_id, 'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    INSERT INTO core.org_unit_version(entity_id, organization_id, unit_type_code, name,
        official_code, official_code_status, status, branch_status, description,
        valid_from, valid_to, valid_from_open, valid_to_open, supersedes_version_id,
        recorded_at, observation_id, decision_id)
    VALUES (p_entity_id, p_organization_id, p_unit_type_code, p_name,
        p_official_code, p_official_code_status, p_status, COALESCE(p_branch_status,'unknown'), p_description,
        p_valid_from, p_valid_to, COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        p_supersedes_version_id, COALESCE(p_recorded_at, clock_timestamp()), p_observation_id, p_decision_id)
    RETURNING version_id INTO v_version;
    v_result := jsonb_build_object('entity_id', p_entity_id, 'version_id', v_version);
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;

CREATE FUNCTION core.create_campus(
    p_token text, p_organization_id uuid, p_name text, p_name_status text,
    p_address text, p_city text, p_region text, p_coordinates text, p_status text,
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'core.create_campus:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_entity uuid;
    v_version uuid;
    v_result jsonb;
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'campus', 'new', 'not_applicable', 'canonical');
    IF NOT EXISTS (SELECT 1 FROM core.organization WHERE id = p_organization_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'organization_not_found', ERRCODE = '23503';
    END IF;
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'name', p_name,
            'name_status', p_name_status, 'address', p_address, 'city', p_city, 'region', p_region,
            'coords', p_coordinates, 'status', p_status, 'vf', p_valid_from, 'vt', p_valid_to,
            'vfo', p_valid_from_open, 'vto', p_valid_to_open, 'obs', p_observation_id,
            'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    v_entity := gen_random_uuid();
    INSERT INTO core.campus(id) VALUES (v_entity);
    INSERT INTO idn.identity(entity_kind, entity_id, status) VALUES ('campus', v_entity, 'active');
    INSERT INTO core.campus_version(entity_id, organization_id, name, name_status, address, city,
        region, coordinates, status, valid_from, valid_to, valid_from_open, valid_to_open,
        recorded_at, observation_id, decision_id)
    VALUES (v_entity, p_organization_id, p_name, p_name_status, p_address, p_city, p_region,
        p_coordinates, p_status, p_valid_from, p_valid_to,
        COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        COALESCE(p_recorded_at, clock_timestamp()), p_observation_id, p_decision_id)
    RETURNING version_id INTO v_version;
    v_result := jsonb_build_object('entity_id', v_entity, 'version_id', v_version);
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;

CREATE FUNCTION core.add_campus_version(
    p_token text, p_organization_id uuid, p_entity_id uuid, p_name text, p_name_status text,
    p_address text, p_city text, p_region text, p_coordinates text, p_status text,
    p_valid_from date, p_valid_to date, p_valid_from_open boolean, p_valid_to_open boolean,
    p_supersedes_version_id uuid, p_observation_id uuid, p_decision_id uuid,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'core.add_campus_version:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_version uuid;
    v_result jsonb;
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'campus', p_entity_id::text, 'not_applicable', 'canonical');
    IF NOT EXISTS (SELECT 1 FROM core.campus WHERE id = p_entity_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'entity_not_found', ERRCODE = '23503';
    END IF;
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('entity', p_entity_id, 'org', p_organization_id,
            'name', p_name, 'name_status', p_name_status, 'address', p_address, 'city', p_city,
            'region', p_region, 'coords', p_coordinates, 'status', p_status, 'vf', p_valid_from,
            'vt', p_valid_to, 'vfo', p_valid_from_open, 'vto', p_valid_to_open,
            'sup', p_supersedes_version_id, 'obs', p_observation_id, 'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    INSERT INTO core.campus_version(entity_id, organization_id, name, name_status, address, city,
        region, coordinates, status, valid_from, valid_to, valid_from_open, valid_to_open,
        supersedes_version_id, recorded_at, observation_id, decision_id)
    VALUES (p_entity_id, p_organization_id, p_name, p_name_status, p_address, p_city, p_region,
        p_coordinates, p_status, p_valid_from, p_valid_to,
        COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        p_supersedes_version_id, COALESCE(p_recorded_at, clock_timestamp()), p_observation_id, p_decision_id)
    RETURNING version_id INTO v_version;
    v_result := jsonb_build_object('entity_id', p_entity_id, 'version_id', v_version);
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;

CREATE FUNCTION core.add_campus_organization(
    p_token text, p_organization_id uuid, p_campus_id uuid, p_target_organization_id uuid,
    p_role text, p_valid_from date, p_valid_to date, p_valid_from_open boolean, p_valid_to_open boolean,
    p_observation_id uuid, p_decision_id uuid,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'core.add_campus_organization:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_id uuid;
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'campus', p_campus_id::text, 'not_applicable', 'canonical');
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'campus', p_campus_id,
            'target', p_target_organization_id, 'role', p_role, 'vf', p_valid_from, 'vt', p_valid_to,
            'vfo', p_valid_from_open, 'vto', p_valid_to_open, 'obs', p_observation_id,
            'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN (v_stored ->> 'id')::uuid; END IF;
    END IF;
    INSERT INTO core.campus_organization(organization_id, provenance_organization_id, campus_id,
        target_organization_id, role, valid_from, valid_to, valid_from_open, valid_to_open,
        observation_id, decision_id, recorded_at)
    VALUES (p_organization_id, p_organization_id, p_campus_id, p_target_organization_id, p_role,
        p_valid_from, p_valid_to, COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        p_observation_id, p_decision_id, COALESCE(p_recorded_at, clock_timestamp()))
    RETURNING id INTO v_id;
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, jsonb_build_object('id', v_id));
    END IF;
    RETURN v_id;
END $$;

CREATE FUNCTION core.add_designation(
    p_token text, p_organization_id uuid, p_subject_kind text, p_subject_id uuid,
    p_designation_value text, p_designation_kind text, p_language text,
    p_valid_from date, p_valid_to date, p_valid_from_open boolean, p_valid_to_open boolean,
    p_status text, p_supersedes_id uuid, p_observation_id uuid, p_decision_id uuid,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'core.add_designation:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_id uuid;
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'designation', p_subject_id::text, 'not_applicable', 'canonical');
    IF NOT EXISTS (SELECT 1 FROM idn.identity WHERE entity_kind = p_subject_kind AND entity_id = p_subject_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'subject_not_found', ERRCODE = '23503';
    END IF;
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'sk', p_subject_kind,
            'sid', p_subject_id, 'value', p_designation_value, 'kind', p_designation_kind,
            'lang', p_language, 'vf', p_valid_from, 'vt', p_valid_to, 'vfo', p_valid_from_open,
            'vto', p_valid_to_open, 'status', p_status, 'sup', p_supersedes_id,
            'obs', p_observation_id, 'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN (v_stored ->> 'id')::uuid; END IF;
    END IF;
    INSERT INTO core.entity_designation(organization_id, subject_kind, subject_id, designation_value,
        designation_kind, language, valid_from, valid_to, valid_from_open, valid_to_open,
        status, supersedes_id, observation_id, decision_id, recorded_at)
    VALUES (p_organization_id, p_subject_kind, p_subject_id, p_designation_value,
        p_designation_kind, p_language, p_valid_from, p_valid_to,
        COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        p_status, p_supersedes_id, p_observation_id, p_decision_id,
        COALESCE(p_recorded_at, clock_timestamp()))
    RETURNING id INTO v_id;
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, jsonb_build_object('id', v_id));
    END IF;
    RETURN v_id;
END $$;

CREATE FUNCTION core.create_org_relation(
    p_token text, p_organization_id uuid, p_relation_kind text,
    p_from_kind text, p_from_id uuid, p_to_kind text, p_to_id uuid, p_target_unknown boolean,
    p_verification_status text, p_valid_from date, p_valid_to date,
    p_valid_from_open boolean, p_valid_to_open boolean, p_note text,
    p_supersedes_id uuid, p_observation_id uuid, p_decision_id uuid,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'core.create_org_relation:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_id uuid;
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'org_relation', p_from_id::text, 'not_applicable', 'canonical');
    IF p_from_kind = 'organization' AND NOT EXISTS (SELECT 1 FROM core.organization WHERE id = p_from_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'endpoint_not_found', ERRCODE = '23503';
    END IF;
    IF p_from_kind = 'org_unit' AND NOT EXISTS (SELECT 1 FROM core.org_unit WHERE id = p_from_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'endpoint_not_found', ERRCODE = '23503';
    END IF;
    IF p_to_id IS NOT NULL THEN
        IF p_to_kind = 'organization' AND NOT EXISTS (SELECT 1 FROM core.organization WHERE id = p_to_id) THEN
            RAISE EXCEPTION USING MESSAGE = 'endpoint_not_found', ERRCODE = '23503';
        END IF;
        IF p_to_kind = 'org_unit' AND NOT EXISTS (SELECT 1 FROM core.org_unit WHERE id = p_to_id) THEN
            RAISE EXCEPTION USING MESSAGE = 'endpoint_not_found', ERRCODE = '23503';
        END IF;
        IF p_to_kind = 'campus' AND NOT EXISTS (SELECT 1 FROM core.campus WHERE id = p_to_id) THEN
            RAISE EXCEPTION USING MESSAGE = 'endpoint_not_found', ERRCODE = '23503';
        END IF;
    END IF;
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'kind', p_relation_kind,
            'fk', p_from_kind, 'fid', p_from_id, 'tk', p_to_kind, 'tid', p_to_id,
            'unknown', p_target_unknown, 'ver', p_verification_status, 'vf', p_valid_from,
            'vt', p_valid_to, 'vfo', p_valid_from_open, 'vto', p_valid_to_open, 'note', p_note,
            'sup', p_supersedes_id, 'obs', p_observation_id, 'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN (v_stored ->> 'id')::uuid; END IF;
    END IF;
    INSERT INTO core.org_relation(organization_id, relation_kind, from_kind, from_id,
        to_kind, to_id, target_unknown, verification_status, valid_from, valid_to,
        valid_from_open, valid_to_open, note, supersedes_id, observation_id, decision_id, recorded_at)
    VALUES (p_organization_id, p_relation_kind, p_from_kind, p_from_id,
        p_to_kind, p_to_id, COALESCE(p_target_unknown,false), p_verification_status,
        p_valid_from, p_valid_to, COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        p_note, p_supersedes_id, p_observation_id, p_decision_id,
        COALESCE(p_recorded_at, clock_timestamp()))
    RETURNING id INTO v_id;
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, jsonb_build_object('id', v_id));
    END IF;
    RETURN v_id;
END $$;

CREATE FUNCTION core.retract_org_relation(
    p_token text, p_organization_id uuid, p_relation_id uuid
) RETURNS timestamptz
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_ts timestamptz := clock_timestamp();
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'org_relation', p_relation_id::text, 'not_applicable', 'canonical');
    UPDATE core.org_relation SET retracted_at = v_ts
     WHERE id = p_relation_id AND organization_id = p_organization_id AND retracted_at IS NULL;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'relation_not_found_or_already_retracted', ERRCODE = '23503';
    END IF;
    RETURN v_ts;
END $$;

CREATE FUNCTION core.create_joint_agreement(
    p_token text, p_organization_id uuid, p_program_id uuid, p_title text,
    p_document_edition_id uuid, p_status text,
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'core.create_joint_agreement:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_entity uuid;
    v_version uuid;
    v_result jsonb;
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'joint_agreement', 'new', 'not_applicable', 'canonical');
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'program', p_program_id,
            'title', p_title, 'edition', p_document_edition_id, 'status', p_status,
            'vf', p_valid_from, 'vt', p_valid_to, 'vfo', p_valid_from_open, 'vto', p_valid_to_open,
            'obs', p_observation_id, 'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    v_entity := gen_random_uuid();
    INSERT INTO core.joint_agreement(id, organization_id, program_id)
    VALUES (v_entity, p_organization_id, p_program_id);
    INSERT INTO idn.identity(entity_kind, entity_id, status) VALUES ('joint_agreement', v_entity, 'active');
    INSERT INTO core.joint_agreement_version(entity_id, organization_id, title, document_edition_id,
        status, valid_from, valid_to, valid_from_open, valid_to_open, recorded_at,
        observation_id, decision_id)
    VALUES (v_entity, p_organization_id, p_title, p_document_edition_id, p_status,
        p_valid_from, p_valid_to, COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        COALESCE(p_recorded_at, clock_timestamp()), p_observation_id, p_decision_id)
    RETURNING version_id INTO v_version;
    v_result := jsonb_build_object('entity_id', v_entity, 'version_id', v_version);
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;

CREATE FUNCTION core.add_joint_agreement_version(
    p_token text, p_organization_id uuid, p_entity_id uuid, p_title text,
    p_document_edition_id uuid, p_status text,
    p_valid_from date, p_valid_to date, p_valid_from_open boolean, p_valid_to_open boolean,
    p_supersedes_version_id uuid, p_observation_id uuid, p_decision_id uuid,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'core.add_joint_agreement_version:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_version uuid;
    v_result jsonb;
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'joint_agreement', p_entity_id::text, 'not_applicable', 'canonical');
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'entity', p_entity_id,
            'title', p_title, 'edition', p_document_edition_id, 'status', p_status,
            'vf', p_valid_from, 'vt', p_valid_to, 'vfo', p_valid_from_open, 'vto', p_valid_to_open,
            'sup', p_supersedes_version_id, 'obs', p_observation_id, 'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    INSERT INTO core.joint_agreement_version(entity_id, organization_id, title, document_edition_id,
        status, valid_from, valid_to, valid_from_open, valid_to_open, supersedes_version_id,
        recorded_at, observation_id, decision_id)
    VALUES (p_entity_id, p_organization_id, p_title, p_document_edition_id, p_status,
        p_valid_from, p_valid_to, COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        p_supersedes_version_id, COALESCE(p_recorded_at, clock_timestamp()), p_observation_id, p_decision_id)
    RETURNING version_id INTO v_version;
    v_result := jsonb_build_object('entity_id', p_entity_id, 'version_id', v_version);
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;

CREATE FUNCTION core.add_joint_agreement_participant(
    p_token text, p_organization_id uuid, p_agreement_id uuid, p_participant_organization_id uuid,
    p_role text, p_access_scope text, p_valid_from date, p_valid_to date,
    p_valid_from_open boolean, p_valid_to_open boolean,
    p_observation_id uuid, p_decision_id uuid,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'core.add_joint_agreement_participant:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_id uuid;
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'joint_agreement', p_agreement_id::text, 'not_applicable', 'canonical');
    IF NOT EXISTS (SELECT 1 FROM core.joint_agreement WHERE id = p_agreement_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'agreement_not_found', ERRCODE = '23503';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM core.organization WHERE id = p_participant_organization_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'organization_not_found', ERRCODE = '23503';
    END IF;
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'agreement', p_agreement_id,
            'participant', p_participant_organization_id, 'role', p_role, 'scope', p_access_scope,
            'vf', p_valid_from, 'vt', p_valid_to, 'vfo', p_valid_from_open, 'vto', p_valid_to_open,
            'obs', p_observation_id, 'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN (v_stored ->> 'id')::uuid; END IF;
    END IF;
    INSERT INTO core.joint_agreement_participant(organization_id, provenance_organization_id,
        agreement_id, participant_organization_id, role, access_scope,
        valid_from, valid_to, valid_from_open, valid_to_open, observation_id, decision_id, recorded_at)
    VALUES (p_organization_id, p_organization_id, p_agreement_id, p_participant_organization_id,
        p_role, p_access_scope, p_valid_from, p_valid_to, COALESCE(p_valid_from_open,false),
        COALESCE(p_valid_to_open,false), p_observation_id, p_decision_id,
        COALESCE(p_recorded_at, clock_timestamp()))
    RETURNING id INTO v_id;
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, jsonb_build_object('id', v_id));
    END IF;
    RETURN v_id;
END $$;

-- ============================================================
-- Security posture
-- ============================================================
REVOKE ALL ON ALL TABLES IN SCHEMA core FROM PUBLIC, andromeda_db2_importer, andromeda_db2_editor, andromeda_db2_reviewer, andromeda_db2_reader, andromeda_db2_service;
REVOKE ALL ON ALL SEQUENCES IN SCHEMA core FROM PUBLIC, andromeda_db2_importer, andromeda_db2_editor, andromeda_db2_reviewer, andromeda_db2_reader, andromeda_db2_service;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA core, prv FROM PUBLIC;

ALTER TABLE core.org_unit_type ENABLE ROW LEVEL SECURITY;
ALTER TABLE core.organization ENABLE ROW LEVEL SECURITY;
ALTER TABLE core.organization_version ENABLE ROW LEVEL SECURITY;
ALTER TABLE core.external_organization ENABLE ROW LEVEL SECURITY;
ALTER TABLE core.external_organization_version ENABLE ROW LEVEL SECURITY;
ALTER TABLE core.org_unit ENABLE ROW LEVEL SECURITY;
ALTER TABLE core.org_unit_version ENABLE ROW LEVEL SECURITY;
ALTER TABLE core.campus ENABLE ROW LEVEL SECURITY;
ALTER TABLE core.campus_version ENABLE ROW LEVEL SECURITY;
ALTER TABLE core.campus_organization ENABLE ROW LEVEL SECURITY;
ALTER TABLE core.entity_designation ENABLE ROW LEVEL SECURITY;
ALTER TABLE core.org_relation ENABLE ROW LEVEL SECURITY;
ALTER TABLE core.joint_agreement ENABLE ROW LEVEL SECURITY;
ALTER TABLE core.joint_agreement_version ENABLE ROW LEVEL SECURITY;
ALTER TABLE core.joint_agreement_participant ENABLE ROW LEVEL SECURITY;

GRANT EXECUTE ON FUNCTION core.create_organization(text,uuid,text,text,text,text,text,date,date,boolean,boolean,uuid,uuid,text,timestamptz) TO andromeda_db2_editor;
GRANT EXECUTE ON FUNCTION core.add_organization_version(text,uuid,uuid,text,text,text,text,text,date,date,boolean,boolean,uuid,uuid,uuid,text,timestamptz) TO andromeda_db2_editor;
GRANT EXECUTE ON FUNCTION core.create_external_organization(text,uuid,text,text,text,text,text[],text,date,date,boolean,boolean,uuid,uuid,text,timestamptz) TO andromeda_db2_editor;
GRANT EXECUTE ON FUNCTION core.add_external_organization_version(text,uuid,uuid,text,text,text,text,text[],text,date,date,boolean,boolean,uuid,uuid,uuid,text,timestamptz) TO andromeda_db2_editor;
GRANT EXECUTE ON FUNCTION core.create_org_unit(text,uuid,text,text,text,text,text,text,text,date,date,boolean,boolean,uuid,uuid,text,timestamptz) TO andromeda_db2_editor;
GRANT EXECUTE ON FUNCTION core.add_org_unit_version(text,uuid,uuid,text,text,text,text,text,text,text,date,date,boolean,boolean,uuid,uuid,uuid,text,timestamptz) TO andromeda_db2_editor;
GRANT EXECUTE ON FUNCTION core.create_campus(text,uuid,text,text,text,text,text,text,text,date,date,boolean,boolean,uuid,uuid,text,timestamptz) TO andromeda_db2_editor;
GRANT EXECUTE ON FUNCTION core.add_campus_version(text,uuid,uuid,text,text,text,text,text,text,text,date,date,boolean,boolean,uuid,uuid,uuid,text,timestamptz) TO andromeda_db2_editor;
GRANT EXECUTE ON FUNCTION core.add_campus_organization(text,uuid,uuid,uuid,text,date,date,boolean,boolean,uuid,uuid,text,timestamptz) TO andromeda_db2_editor;
GRANT EXECUTE ON FUNCTION core.add_designation(text,uuid,text,uuid,text,text,text,date,date,boolean,boolean,text,uuid,uuid,uuid,text,timestamptz) TO andromeda_db2_editor;
GRANT EXECUTE ON FUNCTION core.create_org_relation(text,uuid,text,text,uuid,text,uuid,boolean,text,date,date,boolean,boolean,text,uuid,uuid,uuid,text,timestamptz) TO andromeda_db2_editor;
GRANT EXECUTE ON FUNCTION core.retract_org_relation(text,uuid,uuid) TO andromeda_db2_editor;
GRANT EXECUTE ON FUNCTION core.create_joint_agreement(text,uuid,uuid,text,uuid,text,date,date,boolean,boolean,uuid,uuid,text,timestamptz) TO andromeda_db2_editor;
GRANT EXECUTE ON FUNCTION core.add_joint_agreement_version(text,uuid,uuid,text,uuid,text,date,date,boolean,boolean,uuid,uuid,uuid,text,timestamptz) TO andromeda_db2_editor;
GRANT EXECUTE ON FUNCTION core.add_joint_agreement_participant(text,uuid,uuid,uuid,text,text,date,date,boolean,boolean,uuid,uuid,text,timestamptz) TO andromeda_db2_editor;
