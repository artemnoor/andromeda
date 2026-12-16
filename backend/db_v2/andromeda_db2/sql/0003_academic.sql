-- Andromeda DB 2.0 Stage 05.1 — 0003 academic core (cls + prg)
CREATE SCHEMA cls;
CREATE SCHEMA prg;
GRANT USAGE ON SCHEMA cls, prg TO andromeda_db2_importer, andromeda_db2_editor, andromeda_db2_reviewer, andromeda_db2_reader, andromeda_db2_service;

-- ============================================================
-- dictionaries
-- ============================================================
CREATE TABLE prg.education_level (
    code text PRIMARY KEY,
    name text NOT NULL,
    description text NOT NULL DEFAULT ''
);
INSERT INTO prg.education_level(code, name, description) VALUES
    ('bachelor','Бакалавриат','Bachelor level'),
    ('specialist','Специалитет','Specialist level'),
    ('master','Магистратура','Master level'),
    ('postgraduate','Аспирантура','Postgraduate level'),
    ('secondary','Среднее профессиональное','Secondary vocational'),
    ('other','Иное','Other level'),
    ('not_stated','Не указан','Source did not state the education level'),
    ('unknown','Неизвестно','Explicit unknown level');
CREATE TRIGGER education_level_immutable BEFORE UPDATE OR DELETE ON prg.education_level
    FOR EACH ROW EXECUTE FUNCTION prv.immutable_row();

CREATE TABLE prg.study_form (
    code text PRIMARY KEY,
    name text NOT NULL
);
INSERT INTO prg.study_form(code, name) VALUES
    ('очная','Очная'),
    ('очно-заочная','Очно-заочная'),
    ('заочная','Заочная'),
    ('дистанционная','Дистанционная'),
    ('other','Иная');
CREATE TRIGGER study_form_immutable BEFORE UPDATE OR DELETE ON prg.study_form
    FOR EACH ROW EXECUTE FUNCTION prv.immutable_row();

-- ============================================================
-- cls taxonomy
-- ============================================================
CREATE TABLE cls.taxonomy (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id uuid NOT NULL REFERENCES core.organization(id),
    taxonomy_key text NOT NULL UNIQUE CHECK (length(btrim(taxonomy_key)) > 0),
    name text NOT NULL CHECK (length(btrim(name)) > 0),
    purpose text NOT NULL CHECK (length(btrim(purpose)) > 0),
    publisher_ref text,
    status text NOT NULL CHECK (status IN ('active','archived','unknown')),
    valid_from date,
    valid_to date,
    valid_from_open boolean NOT NULL DEFAULT false,
    valid_to_open boolean NOT NULL DEFAULT false,
    observation_id uuid NOT NULL REFERENCES prv.observation(id),
    decision_id uuid NOT NULL REFERENCES gov.editorial_decision(id),
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE TRIGGER cls_taxonomy_provenance BEFORE INSERT ON cls.taxonomy
    FOR EACH ROW EXECUTE FUNCTION prv.provenance_guard();
CREATE TRIGGER cls_taxonomy_immutable BEFORE UPDATE OR DELETE ON cls.taxonomy
    FOR EACH ROW EXECUTE FUNCTION prv.immutable_row();

CREATE TABLE cls.taxonomy_version (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    taxonomy_id uuid NOT NULL REFERENCES cls.taxonomy(id),
    organization_id uuid NOT NULL REFERENCES core.organization(id),
    version_label text NOT NULL CHECK (length(btrim(version_label)) > 0),
    definition_digest char(64) NOT NULL,
    published_at timestamptz,
    status text NOT NULL CHECK (status IN ('draft','published','archived')),
    valid_from date,
    valid_to date,
    valid_from_open boolean NOT NULL DEFAULT false,
    valid_to_open boolean NOT NULL DEFAULT false,
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    supersedes_id uuid REFERENCES cls.taxonomy_version(id),
    observation_id uuid NOT NULL REFERENCES prv.observation(id),
    decision_id uuid NOT NULL REFERENCES gov.editorial_decision(id),
    UNIQUE (taxonomy_id, version_label)
);
CREATE INDEX cls_taxonomy_version_taxonomy_idx ON cls.taxonomy_version(taxonomy_id, status);
CREATE FUNCTION cls.taxonomy_version_guard() RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_digest char(64);
    v_prev_taxonomy uuid;
BEGIN
    SELECT a.sha256 INTO v_digest
      FROM prv.observation o JOIN prv.source_artifact a ON a.id = o.artifact_id
     WHERE o.id = NEW.observation_id;
    IF v_digest IS NULL OR v_digest <> NEW.definition_digest THEN
        RAISE EXCEPTION USING MESSAGE = 'definition_digest_mismatch', ERRCODE = '23514';
    END IF;
    IF NEW.supersedes_id IS NOT NULL THEN
        SELECT taxonomy_id INTO v_prev_taxonomy FROM cls.taxonomy_version WHERE id = NEW.supersedes_id;
        IF NOT FOUND THEN
            RAISE EXCEPTION USING MESSAGE = 'supersedes_not_found', ERRCODE = '23503';
        END IF;
        IF v_prev_taxonomy <> NEW.taxonomy_id THEN
            RAISE EXCEPTION USING MESSAGE = 'invalid_supersedes', ERRCODE = '23514';
        END IF;
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER cls_taxonomy_version_provenance BEFORE INSERT ON cls.taxonomy_version
    FOR EACH ROW EXECUTE FUNCTION prv.provenance_guard();
CREATE TRIGGER cls_taxonomy_version_guard BEFORE INSERT ON cls.taxonomy_version
    FOR EACH ROW EXECUTE FUNCTION cls.taxonomy_version_guard();
CREATE TRIGGER cls_taxonomy_version_immutable BEFORE UPDATE OR DELETE ON cls.taxonomy_version
    FOR EACH ROW EXECUTE FUNCTION prv.immutable_row();

CREATE TABLE cls.taxonomy_category (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    taxonomy_version_id uuid NOT NULL REFERENCES cls.taxonomy_version(id),
    organization_id uuid NOT NULL REFERENCES core.organization(id),
    code text NOT NULL CHECK (length(btrim(code)) > 0),
    name text NOT NULL CHECK (length(btrim(name)) > 0),
    definition text NOT NULL CHECK (length(btrim(definition)) > 0),
    ordinal integer NOT NULL CHECK (ordinal > 0),
    parent_category_id uuid,
    valid_from date,
    valid_to date,
    valid_from_open boolean NOT NULL DEFAULT false,
    valid_to_open boolean NOT NULL DEFAULT false,
    observation_id uuid NOT NULL REFERENCES prv.observation(id),
    decision_id uuid NOT NULL REFERENCES gov.editorial_decision(id),
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    UNIQUE (taxonomy_version_id, code),
    UNIQUE (taxonomy_version_id, id),
    FOREIGN KEY (taxonomy_version_id, parent_category_id)
        REFERENCES cls.taxonomy_category(taxonomy_version_id, id),
    CHECK (parent_category_id IS NULL OR parent_category_id <> id)
);
CREATE FUNCTION cls.taxonomy_category_guard() RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_loop boolean;
BEGIN
    IF NEW.parent_category_id IS NULL THEN
        RETURN NEW;
    END IF;
    IF NEW.parent_category_id = NEW.id THEN
        RAISE EXCEPTION USING MESSAGE = 'taxonomy_cycle', ERRCODE = '23514';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM cls.taxonomy_category
                   WHERE id = NEW.parent_category_id AND taxonomy_version_id = NEW.taxonomy_version_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'category_parent_version_mismatch', ERRCODE = '23503';
    END IF;
    PERFORM pg_advisory_xact_lock(hashtextextended('cls:taxonomy:' || NEW.taxonomy_version_id::text, 0));
    WITH RECURSIVE walk(id, parent_id, depth) AS (
        SELECT c.id, c.parent_category_id, 1
          FROM cls.taxonomy_category c WHERE c.id = NEW.parent_category_id
        UNION ALL
        SELECT c.id, c.parent_category_id, w.depth + 1
          FROM walk w JOIN cls.taxonomy_category c ON c.id = w.parent_id
         WHERE w.parent_id IS NOT NULL AND w.depth < 1000
    )
    SELECT EXISTS (SELECT 1 FROM walk WHERE id = NEW.id OR depth >= 1000) INTO v_loop;
    IF v_loop THEN
        RAISE EXCEPTION USING MESSAGE = 'taxonomy_cycle', ERRCODE = '23514';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER cls_taxonomy_category_provenance BEFORE INSERT ON cls.taxonomy_category
    FOR EACH ROW EXECUTE FUNCTION prv.provenance_guard();
CREATE TRIGGER cls_taxonomy_category_guard BEFORE INSERT ON cls.taxonomy_category
    FOR EACH ROW EXECUTE FUNCTION cls.taxonomy_category_guard();
CREATE TRIGGER cls_taxonomy_category_immutable BEFORE UPDATE OR DELETE ON cls.taxonomy_category
    FOR EACH ROW EXECUTE FUNCTION prv.immutable_row();

-- ============================================================
-- prg.classifier_entry
-- ============================================================
CREATE TABLE prg.classifier_entry (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id uuid NOT NULL REFERENCES core.organization(id),
    classifier_key text NOT NULL,
    classifier_version text NOT NULL,
    code text NOT NULL,
    name text NOT NULL,
    level_code text NOT NULL REFERENCES prg.education_level(code),
    standard_id uuid,
    valid_from date,
    valid_to date,
    valid_from_open boolean NOT NULL DEFAULT false,
    valid_to_open boolean NOT NULL DEFAULT false,
    observation_id uuid NOT NULL REFERENCES prv.observation(id),
    decision_id uuid NOT NULL REFERENCES gov.editorial_decision(id),
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    UNIQUE (classifier_key, classifier_version, code, level_code)
);
CREATE TRIGGER classifier_entry_provenance BEFORE INSERT ON prg.classifier_entry
    FOR EACH ROW EXECUTE FUNCTION prv.provenance_guard();
CREATE TRIGGER classifier_entry_immutable BEFORE UPDATE OR DELETE ON prg.classifier_entry
    FOR EACH ROW EXECUTE FUNCTION prv.immutable_row();

-- ============================================================
-- prg.education_standard
-- ============================================================
CREATE TABLE prg.education_standard (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    standard_code text NOT NULL,
    version_label text NOT NULL,
    organization_id uuid NOT NULL REFERENCES core.organization(id),
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    UNIQUE (standard_code, version_label)
);
CREATE TRIGGER education_standard_immutable BEFORE UPDATE OR DELETE ON prg.education_standard
    FOR EACH ROW EXECUTE FUNCTION prv.immutable_row();

CREATE TABLE prg.education_standard_version (
    version_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    entity_id uuid NOT NULL REFERENCES prg.education_standard(id),
    organization_id uuid NOT NULL REFERENCES core.organization(id),
    standard_code text NOT NULL,
    version_label text NOT NULL,
    standard_name text NOT NULL,
    document_edition_id uuid REFERENCES prv.document_edition(id),
    level_code text NOT NULL REFERENCES prg.education_level(code),
    status text NOT NULL CHECK (status IN ('draft','active','superseded','cancelled','unknown')),
    valid_from date,
    valid_to date,
    valid_from_open boolean NOT NULL DEFAULT false,
    valid_to_open boolean NOT NULL DEFAULT false,
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    supersedes_version_id uuid REFERENCES prg.education_standard_version(version_id),
    observation_id uuid NOT NULL REFERENCES prv.observation(id),
    decision_id uuid NOT NULL REFERENCES gov.editorial_decision(id)
);
CREATE TRIGGER education_standard_version_provenance BEFORE INSERT ON prg.education_standard_version
    FOR EACH ROW EXECUTE FUNCTION prv.provenance_guard();
CREATE TRIGGER education_standard_version_supersedes BEFORE INSERT ON prg.education_standard_version
    FOR EACH ROW EXECUTE FUNCTION prv.supersedes_guard();
CREATE TRIGGER education_standard_version_immutable BEFORE UPDATE OR DELETE ON prg.education_standard_version
    FOR EACH ROW EXECUTE FUNCTION prv.immutable_row();

-- ============================================================
-- prg.direction
-- ============================================================
CREATE TABLE prg.direction (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id uuid NOT NULL REFERENCES core.organization(id),
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    UNIQUE (id, organization_id)
);
CREATE TRIGGER direction_immutable BEFORE UPDATE OR DELETE ON prg.direction
    FOR EACH ROW EXECUTE FUNCTION prv.immutable_row();

CREATE TABLE prg.direction_version (
    version_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    entity_id uuid NOT NULL,
    organization_id uuid NOT NULL,
    level_code text NOT NULL REFERENCES prg.education_level(code),
    official_code text NOT NULL CHECK (length(btrim(official_code)) > 0),
    name text NOT NULL CHECK (length(btrim(name)) > 0),
    classifier_entry_id uuid REFERENCES prg.classifier_entry(id),
    qualification_label_observed text,
    status text NOT NULL CHECK (status IN ('active','suspended','closed','unknown')),
    valid_from date,
    valid_to date,
    valid_from_open boolean NOT NULL DEFAULT false,
    valid_to_open boolean NOT NULL DEFAULT false,
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    supersedes_version_id uuid REFERENCES prg.direction_version(version_id),
    observation_id uuid NOT NULL REFERENCES prv.observation(id),
    decision_id uuid NOT NULL REFERENCES gov.editorial_decision(id),
    FOREIGN KEY (entity_id, organization_id) REFERENCES prg.direction(id, organization_id)
);
CREATE INDEX direction_version_code_idx ON prg.direction_version(organization_id, level_code, official_code);
CREATE TRIGGER direction_version_provenance BEFORE INSERT ON prg.direction_version
    FOR EACH ROW EXECUTE FUNCTION prv.provenance_guard();
CREATE TRIGGER direction_version_supersedes BEFORE INSERT ON prg.direction_version
    FOR EACH ROW EXECUTE FUNCTION prv.supersedes_guard();
CREATE TRIGGER direction_version_immutable BEFORE UPDATE OR DELETE ON prg.direction_version
    FOR EACH ROW EXECUTE FUNCTION prv.immutable_row();

-- ============================================================
-- prg.program
-- ============================================================
CREATE TABLE prg.program (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    direction_id uuid NOT NULL REFERENCES prg.direction(id),
    created_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE TRIGGER program_immutable BEFORE UPDATE OR DELETE ON prg.program
    FOR EACH ROW EXECUTE FUNCTION prv.immutable_row();

CREATE TABLE prg.program_version (
    version_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    entity_id uuid NOT NULL REFERENCES prg.program(id),
    organization_id uuid NOT NULL REFERENCES core.organization(id),
    name text NOT NULL CHECK (length(btrim(name)) > 0),
    program_kind text NOT NULL CHECK (program_kind IN ('main','joint','network','additional','other')),
    status text NOT NULL CHECK (status IN ('active','suspended','closed','unknown')),
    first_admission_year integer CHECK (first_admission_year IS NULL OR first_admission_year BETWEEN 1900 AND 2300),
    description text,
    valid_from date,
    valid_to date,
    valid_from_open boolean NOT NULL DEFAULT false,
    valid_to_open boolean NOT NULL DEFAULT false,
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    supersedes_version_id uuid REFERENCES prg.program_version(version_id),
    observation_id uuid NOT NULL REFERENCES prv.observation(id),
    decision_id uuid NOT NULL REFERENCES gov.editorial_decision(id)
);
CREATE INDEX program_version_entity_idx ON prg.program_version(entity_id, recorded_at DESC);
CREATE TRIGGER program_version_provenance BEFORE INSERT ON prg.program_version
    FOR EACH ROW EXECUTE FUNCTION prv.provenance_guard();
CREATE TRIGGER program_version_supersedes BEFORE INSERT ON prg.program_version
    FOR EACH ROW EXECUTE FUNCTION prv.supersedes_guard();
CREATE TRIGGER program_version_immutable BEFORE UPDATE OR DELETE ON prg.program_version
    FOR EACH ROW EXECUTE FUNCTION prv.immutable_row();

CREATE TABLE prg.program_owner (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    program_id uuid NOT NULL REFERENCES prg.program(id),
    organization_id uuid NOT NULL REFERENCES core.organization(id),
    provenance_organization_id uuid NOT NULL REFERENCES core.organization(id),
    role text NOT NULL CHECK (role IN ('owner','lead','partner')),
    valid_from date,
    valid_to date,
    valid_from_open boolean NOT NULL DEFAULT false,
    valid_to_open boolean NOT NULL DEFAULT false,
    observation_id uuid NOT NULL REFERENCES prv.observation(id),
    decision_id uuid NOT NULL REFERENCES gov.editorial_decision(id),
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    UNIQUE (program_id, organization_id, role)
);
CREATE TRIGGER program_owner_provenance BEFORE INSERT ON prg.program_owner
    FOR EACH ROW EXECUTE FUNCTION prv.provenance_guard('provenance_organization_id');
CREATE TRIGGER program_owner_immutable BEFORE UPDATE OR DELETE ON prg.program_owner
    FOR EACH ROW EXECUTE FUNCTION prv.immutable_row();

-- ============================================================
-- prg.profile
-- ============================================================
CREATE TABLE prg.profile (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    program_id uuid NOT NULL REFERENCES prg.program(id),
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    UNIQUE (id, program_id)
);
CREATE TRIGGER profile_immutable BEFORE UPDATE OR DELETE ON prg.profile
    FOR EACH ROW EXECUTE FUNCTION prv.immutable_row();

CREATE TABLE prg.profile_version (
    version_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    entity_id uuid NOT NULL,
    program_id uuid NOT NULL,
    organization_id uuid NOT NULL REFERENCES core.organization(id),
    name text NOT NULL CHECK (length(btrim(name)) > 0),
    profile_code text,
    profile_code_status text NOT NULL CHECK (profile_code_status IN ('known','not_stated','unknown','unverified')),
    profile_kind text NOT NULL CHECK (profile_kind IN ('profile','specialization','track','minor','other')),
    status text NOT NULL CHECK (status IN ('active','closed','unknown')),
    valid_from date,
    valid_to date,
    valid_from_open boolean NOT NULL DEFAULT false,
    valid_to_open boolean NOT NULL DEFAULT false,
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    supersedes_version_id uuid REFERENCES prg.profile_version(version_id),
    observation_id uuid NOT NULL REFERENCES prv.observation(id),
    decision_id uuid NOT NULL REFERENCES gov.editorial_decision(id),
    FOREIGN KEY (entity_id, program_id) REFERENCES prg.profile(id, program_id),
    CHECK (
        (profile_code_status IN ('unknown','not_stated') AND profile_code IS NULL)
        OR (profile_code_status IN ('known','unverified') AND profile_code IS NOT NULL)
    )
);
CREATE INDEX profile_version_entity_idx ON prg.profile_version(entity_id, recorded_at DESC);
CREATE TRIGGER profile_version_provenance BEFORE INSERT ON prg.profile_version
    FOR EACH ROW EXECUTE FUNCTION prv.provenance_guard();
CREATE TRIGGER profile_version_supersedes BEFORE INSERT ON prg.profile_version
    FOR EACH ROW EXECUTE FUNCTION prv.supersedes_guard();
CREATE TRIGGER profile_version_immutable BEFORE UPDATE OR DELETE ON prg.profile_version
    FOR EACH ROW EXECUTE FUNCTION prv.immutable_row();

-- ============================================================
-- prg.implementation + relations
-- ============================================================
CREATE TABLE prg.implementation (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    program_id uuid NOT NULL REFERENCES prg.program(id),
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    UNIQUE (id, program_id)
);
CREATE TRIGGER implementation_immutable BEFORE UPDATE OR DELETE ON prg.implementation
    FOR EACH ROW EXECUTE FUNCTION prv.immutable_row();

CREATE TABLE prg.implementation_version (
    version_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    entity_id uuid NOT NULL,
    program_id uuid NOT NULL,
    organization_id uuid NOT NULL REFERENCES core.organization(id),
    profile_id uuid REFERENCES prg.profile(id),
    study_form text REFERENCES prg.study_form(code),
    study_form_status text NOT NULL CHECK (study_form_status IN ('known','not_stated','unknown','unverified')),
    language text,
    language_status text NOT NULL CHECK (language_status IN ('known','not_stated','unknown','unverified')),
    delivery_mode text CHECK (delivery_mode IS NULL OR delivery_mode IN ('campus','online','distance_technologies','hybrid','other','unknown')),
    duration_months integer CHECK (duration_months IS NULL OR duration_months > 0),
    duration_text text,
    admission_year integer NOT NULL CHECK (admission_year BETWEEN 1900 AND 2300),
    campus_state text NOT NULL DEFAULT 'unknown' CHECK (campus_state IN ('known','unknown','unverified','not_applicable')),
    standard_id uuid REFERENCES prg.education_standard(id),
    standard_state text NOT NULL CHECK (standard_state IN ('known','unknown','unverified','not_stated')),
    joint_agreement_id uuid REFERENCES core.joint_agreement(id),
    status text NOT NULL CHECK (status IN ('active','suspended','closed','unknown')),
    valid_from date,
    valid_to date,
    valid_from_open boolean NOT NULL DEFAULT false,
    valid_to_open boolean NOT NULL DEFAULT false,
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    supersedes_version_id uuid REFERENCES prg.implementation_version(version_id),
    observation_id uuid NOT NULL REFERENCES prv.observation(id),
    decision_id uuid NOT NULL REFERENCES gov.editorial_decision(id),
    FOREIGN KEY (entity_id, program_id) REFERENCES prg.implementation(id, program_id),
    CHECK ((study_form_status IN ('unknown','not_stated')) = (study_form IS NULL)),
    CHECK ((language_status IN ('unknown','not_stated')) = (language IS NULL)),
    CHECK ((standard_state = 'known') = (standard_id IS NOT NULL))
);
CREATE INDEX implementation_version_entity_idx ON prg.implementation_version(entity_id, recorded_at DESC);
CREATE TRIGGER implementation_version_provenance BEFORE INSERT ON prg.implementation_version
    FOR EACH ROW EXECUTE FUNCTION prv.provenance_guard();
CREATE TRIGGER implementation_version_supersedes BEFORE INSERT ON prg.implementation_version
    FOR EACH ROW EXECUTE FUNCTION prv.supersedes_guard();
CREATE TRIGGER implementation_version_immutable BEFORE UPDATE OR DELETE ON prg.implementation_version
    FOR EACH ROW EXECUTE FUNCTION prv.immutable_row();

CREATE TABLE prg.program_unit (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    program_id uuid NOT NULL REFERENCES prg.program(id),
    org_unit_id uuid NOT NULL REFERENCES core.org_unit(id),
    provenance_organization_id uuid NOT NULL REFERENCES core.organization(id),
    relation_type text NOT NULL CHECK (relation_type IN ('delivery','academic_responsibility','administrative_responsibility','other')),
    valid_from date,
    valid_to date,
    valid_from_open boolean NOT NULL DEFAULT false,
    valid_to_open boolean NOT NULL DEFAULT false,
    observation_id uuid NOT NULL REFERENCES prv.observation(id),
    decision_id uuid NOT NULL REFERENCES gov.editorial_decision(id),
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE TRIGGER program_unit_provenance BEFORE INSERT ON prg.program_unit
    FOR EACH ROW EXECUTE FUNCTION prv.provenance_guard('provenance_organization_id');
CREATE TRIGGER program_unit_immutable BEFORE UPDATE OR DELETE ON prg.program_unit
    FOR EACH ROW EXECUTE FUNCTION prv.immutable_row();

CREATE TABLE prg.implementation_unit (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    implementation_id uuid NOT NULL REFERENCES prg.implementation(id),
    org_unit_id uuid NOT NULL REFERENCES core.org_unit(id),
    provenance_organization_id uuid NOT NULL REFERENCES core.organization(id),
    relation_type text NOT NULL DEFAULT 'delivery' CHECK (relation_type IN ('delivery','responsible','other')),
    valid_from date,
    valid_to date,
    valid_from_open boolean NOT NULL DEFAULT false,
    valid_to_open boolean NOT NULL DEFAULT false,
    observation_id uuid NOT NULL REFERENCES prv.observation(id),
    decision_id uuid NOT NULL REFERENCES gov.editorial_decision(id),
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE TRIGGER implementation_unit_provenance BEFORE INSERT ON prg.implementation_unit
    FOR EACH ROW EXECUTE FUNCTION prv.provenance_guard('provenance_organization_id');
CREATE TRIGGER implementation_unit_immutable BEFORE UPDATE OR DELETE ON prg.implementation_unit
    FOR EACH ROW EXECUTE FUNCTION prv.immutable_row();

CREATE TABLE prg.implementation_campus (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    implementation_id uuid NOT NULL REFERENCES prg.implementation(id),
    campus_id uuid NOT NULL REFERENCES core.campus(id),
    provenance_organization_id uuid NOT NULL REFERENCES core.organization(id),
    relation_role text NOT NULL DEFAULT 'delivery',
    valid_from date,
    valid_to date,
    valid_from_open boolean NOT NULL DEFAULT false,
    valid_to_open boolean NOT NULL DEFAULT false,
    observation_id uuid NOT NULL REFERENCES prv.observation(id),
    decision_id uuid NOT NULL REFERENCES gov.editorial_decision(id),
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE TRIGGER implementation_campus_provenance BEFORE INSERT ON prg.implementation_campus
    FOR EACH ROW EXECUTE FUNCTION prv.provenance_guard('provenance_organization_id');
CREATE TRIGGER implementation_campus_immutable BEFORE UPDATE OR DELETE ON prg.implementation_campus
    FOR EACH ROW EXECUTE FUNCTION prv.immutable_row();

CREATE TABLE prg.implementation_participant (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    implementation_id uuid NOT NULL REFERENCES prg.implementation(id),
    organization_id uuid NOT NULL REFERENCES core.organization(id),
    provenance_organization_id uuid NOT NULL REFERENCES core.organization(id),
    role text NOT NULL CHECK (role IN ('awarding','partner','participant')),
    access_scope text,
    valid_from date,
    valid_to date,
    valid_from_open boolean NOT NULL DEFAULT false,
    valid_to_open boolean NOT NULL DEFAULT false,
    observation_id uuid NOT NULL REFERENCES prv.observation(id),
    decision_id uuid NOT NULL REFERENCES gov.editorial_decision(id),
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    UNIQUE (implementation_id, organization_id, role)
);
CREATE TRIGGER implementation_participant_provenance BEFORE INSERT ON prg.implementation_participant
    FOR EACH ROW EXECUTE FUNCTION prv.provenance_guard('provenance_organization_id');
CREATE TRIGGER implementation_participant_immutable BEFORE UPDATE OR DELETE ON prg.implementation_participant
    FOR EACH ROW EXECUTE FUNCTION prv.immutable_row();

CREATE TABLE prg.program_relation (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id uuid NOT NULL REFERENCES core.organization(id),
    source_program_id uuid NOT NULL REFERENCES prg.program(id),
    target_program_id uuid NOT NULL REFERENCES prg.program(id),
    relation_type text NOT NULL CHECK (relation_type IN ('successor','variant','joint','equivalent','other')),
    valid_from date,
    valid_to date,
    valid_from_open boolean NOT NULL DEFAULT false,
    valid_to_open boolean NOT NULL DEFAULT false,
    status text NOT NULL CHECK (status IN ('active','terminated','unknown')),
    source_ref text,
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    observation_id uuid NOT NULL REFERENCES prv.observation(id),
    decision_id uuid NOT NULL REFERENCES gov.editorial_decision(id),
    CHECK (source_program_id <> target_program_id)
);
CREATE FUNCTION prg.program_relation_guard() RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_span daterange;
    v_cycle boolean;
BEGIN
    IF NEW.source_program_id = NEW.target_program_id THEN
        RAISE EXCEPTION USING MESSAGE = 'self_loop', ERRCODE = '23514';
    END IF;
    IF NEW.relation_type = 'successor' THEN
        PERFORM pg_advisory_xact_lock(hashtextextended('prg:program_relations:' || NEW.organization_id::text, 0));
        v_span := core._period_span(NEW.valid_from, NEW.valid_to, NEW.valid_from_open, NEW.valid_to_open);
        WITH RECURSIVE edges(from_id, to_id, span) AS (
            SELECT r.source_program_id, r.target_program_id,
                   core._period_span(r.valid_from, r.valid_to, r.valid_from_open, r.valid_to_open)
              FROM prg.program_relation r
             WHERE r.organization_id = NEW.organization_id AND r.relation_type = 'successor'
        ), walk(current_id, span, visited) AS (
            SELECT NEW.target_program_id, v_span, ARRAY[NEW.target_program_id]
            UNION ALL
            SELECT e.to_id, w.span * e.span, w.visited || e.to_id
              FROM walk w JOIN edges e ON e.from_id = w.current_id
             WHERE NOT isempty(w.span * e.span)
               AND (e.to_id = NEW.source_program_id OR NOT e.to_id = ANY(w.visited))
        )
        SELECT EXISTS (
            SELECT 1 FROM walk WHERE current_id = NEW.source_program_id AND NOT isempty(span)
        ) INTO v_cycle;
        IF v_cycle THEN
            RAISE EXCEPTION USING MESSAGE = 'program_relation_cycle', ERRCODE = '23514';
        END IF;
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER program_relation_provenance BEFORE INSERT ON prg.program_relation
    FOR EACH ROW EXECUTE FUNCTION prv.provenance_guard();
CREATE TRIGGER program_relation_guard BEFORE INSERT ON prg.program_relation
    FOR EACH ROW EXECUTE FUNCTION prg.program_relation_guard();
CREATE TRIGGER program_relation_immutable BEFORE UPDATE OR DELETE ON prg.program_relation
    FOR EACH ROW EXECUTE FUNCTION prv.immutable_row();

-- ============================================================
-- program integrity (owners and joint agreement) — deferred constraints
-- ============================================================
CREATE FUNCTION prg.assert_program_integrity(p_program_id uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_kind text;
    v_owners int;
    v_agreements int;
    v_documented int;
    v_participants int;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM prg.program WHERE id = p_program_id) THEN
        RETURN;
    END IF;
    SELECT program_kind INTO v_kind FROM prg.program_version
     WHERE entity_id = p_program_id ORDER BY recorded_at DESC, version_id DESC LIMIT 1;
    IF v_kind IS NULL THEN
        RETURN;
    END IF;
    SELECT count(DISTINCT organization_id) INTO v_owners FROM prg.program_owner WHERE program_id = p_program_id;
    IF v_kind <> 'joint' THEN
        IF v_owners < 1 THEN
            RAISE EXCEPTION USING MESSAGE = 'program_requires_owner', ERRCODE = '23514';
        END IF;
        RETURN;
    END IF;
    IF v_owners < 2 THEN
        RAISE EXCEPTION USING MESSAGE = 'joint_program_requires_multiple_owners', ERRCODE = '23514';
    END IF;
    SELECT count(*) INTO v_agreements FROM core.joint_agreement WHERE program_id = p_program_id;
    IF v_agreements < 1 THEN
        RAISE EXCEPTION USING MESSAGE = 'joint_program_requires_agreement', ERRCODE = '23514';
    END IF;
    SELECT count(DISTINCT a.id) INTO v_documented
      FROM core.joint_agreement a
      JOIN core.joint_agreement_version v ON v.entity_id = a.id
     WHERE a.program_id = p_program_id AND v.document_edition_id IS NOT NULL AND v.status <> 'draft';
    IF v_documented < 1 THEN
        RAISE EXCEPTION USING MESSAGE = 'joint_program_requires_document_edition', ERRCODE = '23514';
    END IF;
    SELECT count(DISTINCT p.participant_organization_id) INTO v_participants
      FROM core.joint_agreement a
      JOIN core.joint_agreement_participant p ON p.agreement_id = a.id
     WHERE a.program_id = p_program_id
       AND EXISTS (SELECT 1 FROM core.joint_agreement_version v
                   WHERE v.entity_id = a.id AND v.document_edition_id IS NOT NULL AND v.status <> 'draft');
    IF v_participants < 2 THEN
        RAISE EXCEPTION USING MESSAGE = 'joint_program_requires_participants', ERRCODE = '23514';
    END IF;
END $$;

CREATE FUNCTION prg.trg_program_version_integrity() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    PERFORM prg.assert_program_integrity(NEW.entity_id);
    RETURN NULL;
END $$;
CREATE CONSTRAINT TRIGGER program_version_integrity AFTER INSERT ON prg.program_version
    DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION prg.trg_program_version_integrity();

CREATE FUNCTION prg.trg_program_owner_integrity() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    PERFORM prg.assert_program_integrity(NEW.program_id);
    RETURN NULL;
END $$;
CREATE CONSTRAINT TRIGGER program_owner_integrity AFTER INSERT ON prg.program_owner
    DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION prg.trg_program_owner_integrity();

CREATE FUNCTION prg.trg_joint_agreement_integrity() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_program uuid;
BEGIN
    IF TG_TABLE_NAME = 'joint_agreement' THEN
        v_program := NEW.program_id;
    ELSIF TG_TABLE_NAME = 'joint_agreement_version' THEN
        SELECT program_id INTO v_program FROM core.joint_agreement WHERE id = NEW.entity_id;
    ELSE
        SELECT program_id INTO v_program FROM core.joint_agreement WHERE id = NEW.agreement_id;
    END IF;
    IF v_program IS NOT NULL THEN
        PERFORM prg.assert_program_integrity(v_program);
    END IF;
    RETURN NULL;
END $$;
CREATE CONSTRAINT TRIGGER joint_agreement_integrity AFTER INSERT ON core.joint_agreement
    DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION prg.trg_joint_agreement_integrity();
CREATE CONSTRAINT TRIGGER joint_agreement_version_integrity AFTER INSERT ON core.joint_agreement_version
    DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION prg.trg_joint_agreement_integrity();
CREATE CONSTRAINT TRIGGER joint_agreement_participant_integrity AFTER INSERT ON core.joint_agreement_participant
    DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION prg.trg_joint_agreement_integrity();

ALTER TABLE core.joint_agreement
    ADD CONSTRAINT joint_agreement_program_fk FOREIGN KEY (program_id) REFERENCES prg.program(id);

-- ============================================================
-- cls operations
-- ============================================================
CREATE FUNCTION cls.create_taxonomy(
    p_token text, p_organization_id uuid, p_taxonomy_key text, p_name text, p_purpose text,
    p_publisher_ref text DEFAULT NULL, p_status text DEFAULT 'active',
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'cls.create_taxonomy:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_id uuid;
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'taxonomy', 'new', 'not_applicable', 'canonical');
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'key', p_taxonomy_key,
            'name', p_name, 'purpose', p_purpose, 'publisher', p_publisher_ref, 'status', p_status,
            'obs', p_observation_id, 'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN (v_stored ->> 'id')::uuid; END IF;
    END IF;
    INSERT INTO cls.taxonomy(organization_id, taxonomy_key, name, purpose, publisher_ref, status,
        observation_id, decision_id, recorded_at)
    VALUES (p_organization_id, p_taxonomy_key, p_name, p_purpose, p_publisher_ref,
        COALESCE(p_status,'active'), p_observation_id, p_decision_id,
        COALESCE(p_recorded_at, clock_timestamp()))
    RETURNING id INTO v_id;
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, jsonb_build_object('id', v_id));
    END IF;
    RETURN v_id;
END $$;

CREATE FUNCTION cls.create_taxonomy_version(
    p_token text, p_organization_id uuid, p_taxonomy_id uuid, p_version_label text,
    p_definition_digest text, p_published_at timestamptz DEFAULT NULL, p_status text DEFAULT 'published',
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_supersedes_id uuid DEFAULT NULL, p_observation_id uuid DEFAULT NULL,
    p_decision_id uuid DEFAULT NULL, p_idempotency_key text DEFAULT NULL,
    p_recorded_at timestamptz DEFAULT NULL
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'cls.create_taxonomy_version:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_id uuid;
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'taxonomy_version', p_taxonomy_id::text, 'not_applicable', 'canonical');
    IF NOT EXISTS (SELECT 1 FROM cls.taxonomy WHERE id = p_taxonomy_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'taxonomy_not_found', ERRCODE = '23503';
    END IF;
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'taxonomy', p_taxonomy_id,
            'label', p_version_label, 'digest', p_definition_digest, 'published', p_published_at,
            'status', p_status, 'vf', p_valid_from, 'vt', p_valid_to, 'vfo', p_valid_from_open,
            'vto', p_valid_to_open, 'sup', p_supersedes_id, 'obs', p_observation_id,
            'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN (v_stored ->> 'id')::uuid; END IF;
    END IF;
    INSERT INTO cls.taxonomy_version(taxonomy_id, organization_id, version_label, definition_digest,
        published_at, status, valid_from, valid_to, valid_from_open, valid_to_open, supersedes_id,
        observation_id, decision_id, recorded_at)
    VALUES (p_taxonomy_id, p_organization_id, p_version_label, p_definition_digest::char(64),
        p_published_at, COALESCE(p_status,'published'), p_valid_from, p_valid_to,
        COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false), p_supersedes_id,
        p_observation_id, p_decision_id, COALESCE(p_recorded_at, clock_timestamp()))
    RETURNING id INTO v_id;
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, jsonb_build_object('id', v_id));
    END IF;
    RETURN v_id;
END $$;

CREATE FUNCTION cls.create_taxonomy_category(
    p_token text, p_organization_id uuid, p_taxonomy_version_id uuid, p_code text,
    p_name text, p_definition text, p_ordinal integer, p_parent_category_id uuid DEFAULT NULL,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'cls.create_taxonomy_category:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_id uuid;
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'taxonomy_category', p_taxonomy_version_id::text, 'not_applicable', 'canonical');
    IF NOT EXISTS (SELECT 1 FROM cls.taxonomy_version WHERE id = p_taxonomy_version_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'taxonomy_version_not_found', ERRCODE = '23503';
    END IF;
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'version', p_taxonomy_version_id,
            'code', p_code, 'name', p_name, 'definition', p_definition, 'ordinal', p_ordinal,
            'parent', p_parent_category_id, 'obs', p_observation_id, 'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN (v_stored ->> 'id')::uuid; END IF;
    END IF;
    INSERT INTO cls.taxonomy_category(taxonomy_version_id, organization_id, code, name, definition,
        ordinal, parent_category_id, observation_id, decision_id, recorded_at)
    VALUES (p_taxonomy_version_id, p_organization_id, p_code, p_name, p_definition,
        p_ordinal, p_parent_category_id, p_observation_id, p_decision_id,
        COALESCE(p_recorded_at, clock_timestamp()))
    RETURNING id INTO v_id;
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, jsonb_build_object('id', v_id));
    END IF;
    RETURN v_id;
END $$;

-- ============================================================
-- prg operations
-- ============================================================
CREATE FUNCTION prg.create_classifier_entry(
    p_token text, p_organization_id uuid, p_classifier_key text, p_classifier_version text,
    p_code text, p_name text, p_level_code text, p_standard_id uuid DEFAULT NULL,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'prg.create_classifier_entry:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_id uuid;
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'classifier_entry', p_classifier_key, 'not_applicable', 'canonical');
    IF NOT EXISTS (SELECT 1 FROM prg.education_level WHERE code = p_level_code) THEN
        RAISE EXCEPTION USING MESSAGE = 'unknown_education_level', ERRCODE = '23503';
    END IF;
    IF p_standard_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM prg.education_standard WHERE id = p_standard_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'standard_not_found', ERRCODE = '23503';
    END IF;
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'key', p_classifier_key,
            'version', p_classifier_version, 'code', p_code, 'name', p_name, 'level', p_level_code,
            'standard', p_standard_id, 'obs', p_observation_id, 'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN (v_stored ->> 'id')::uuid; END IF;
    END IF;
    INSERT INTO prg.classifier_entry(organization_id, classifier_key, classifier_version, code,
        name, level_code, standard_id, observation_id, decision_id, recorded_at)
    VALUES (p_organization_id, p_classifier_key, p_classifier_version, p_code, p_name,
        p_level_code, p_standard_id, p_observation_id, p_decision_id,
        COALESCE(p_recorded_at, clock_timestamp()))
    RETURNING id INTO v_id;
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, jsonb_build_object('id', v_id));
    END IF;
    RETURN v_id;
END $$;

CREATE FUNCTION prg.create_direction(
    p_token text, p_organization_id uuid, p_level_code text, p_official_code text, p_name text,
    p_classifier_entry_id uuid DEFAULT NULL, p_qualification_label_observed text DEFAULT NULL,
    p_status text DEFAULT 'active',
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'prg.create_direction:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_entity uuid;
    v_version uuid;
    v_result jsonb;
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'direction', 'new', 'not_applicable', 'canonical');
    IF NOT EXISTS (SELECT 1 FROM core.organization WHERE id = p_organization_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'organization_not_found', ERRCODE = '23503';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM prg.education_level WHERE code = p_level_code) THEN
        RAISE EXCEPTION USING MESSAGE = 'unknown_education_level', ERRCODE = '23503';
    END IF;
    IF p_classifier_entry_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM prg.classifier_entry WHERE id = p_classifier_entry_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'classifier_entry_not_found', ERRCODE = '23503';
    END IF;
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'level', p_level_code,
            'code', p_official_code, 'name', p_name, 'classifier', p_classifier_entry_id,
            'qualification', p_qualification_label_observed, 'status', p_status,
            'vf', p_valid_from, 'vt', p_valid_to, 'vfo', p_valid_from_open, 'vto', p_valid_to_open,
            'obs', p_observation_id, 'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    v_entity := gen_random_uuid();
    INSERT INTO prg.direction(id, organization_id) VALUES (v_entity, p_organization_id);
    INSERT INTO idn.identity(entity_kind, entity_id, status) VALUES ('direction', v_entity, 'active');
    INSERT INTO prg.direction_version(entity_id, organization_id, level_code, official_code, name,
        classifier_entry_id, qualification_label_observed, status, valid_from, valid_to,
        valid_from_open, valid_to_open, recorded_at, observation_id, decision_id)
    VALUES (v_entity, p_organization_id, p_level_code, p_official_code, p_name,
        p_classifier_entry_id, p_qualification_label_observed, COALESCE(p_status,'active'),
        p_valid_from, p_valid_to, COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        COALESCE(p_recorded_at, clock_timestamp()), p_observation_id, p_decision_id)
    RETURNING version_id INTO v_version;
    v_result := jsonb_build_object('entity_id', v_entity, 'version_id', v_version);
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;

CREATE FUNCTION prg.add_direction_version(
    p_token text, p_organization_id uuid, p_entity_id uuid, p_level_code text,
    p_official_code text, p_name text, p_classifier_entry_id uuid DEFAULT NULL,
    p_qualification_label_observed text DEFAULT NULL, p_status text DEFAULT 'active',
    p_supersedes_version_id uuid DEFAULT NULL,
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'prg.add_direction_version:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_version uuid;
    v_result jsonb;
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'direction', p_entity_id::text, 'not_applicable', 'canonical');
    IF NOT EXISTS (SELECT 1 FROM prg.direction WHERE id = p_entity_id AND organization_id = p_organization_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'entity_not_found', ERRCODE = '23503';
    END IF;
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'entity', p_entity_id,
            'level', p_level_code, 'code', p_official_code, 'name', p_name, 'classifier', p_classifier_entry_id,
            'qualification', p_qualification_label_observed, 'status', p_status, 'sup', p_supersedes_version_id,
            'vf', p_valid_from, 'vt', p_valid_to, 'vfo', p_valid_from_open, 'vto', p_valid_to_open,
            'obs', p_observation_id, 'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    INSERT INTO prg.direction_version(entity_id, organization_id, level_code, official_code, name,
        classifier_entry_id, qualification_label_observed, status, valid_from, valid_to,
        valid_from_open, valid_to_open, supersedes_version_id, recorded_at, observation_id, decision_id)
    VALUES (p_entity_id, p_organization_id, p_level_code, p_official_code, p_name,
        p_classifier_entry_id, p_qualification_label_observed, COALESCE(p_status,'active'),
        p_valid_from, p_valid_to, COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        p_supersedes_version_id, COALESCE(p_recorded_at, clock_timestamp()), p_observation_id, p_decision_id)
    RETURNING version_id INTO v_version;
    v_result := jsonb_build_object('entity_id', p_entity_id, 'version_id', v_version);
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;

CREATE FUNCTION prg.create_education_standard(
    p_token text, p_organization_id uuid, p_standard_code text, p_version_label text,
    p_standard_name text, p_level_code text, p_document_edition_id uuid DEFAULT NULL,
    p_status text DEFAULT 'active',
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'prg.create_education_standard:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_entity uuid;
    v_version uuid;
    v_result jsonb;
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'education_standard', 'new', 'not_applicable', 'canonical');
    IF NOT EXISTS (SELECT 1 FROM prg.education_level WHERE code = p_level_code) THEN
        RAISE EXCEPTION USING MESSAGE = 'unknown_education_level', ERRCODE = '23503';
    END IF;
    IF p_document_edition_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM prv.document_edition WHERE id = p_document_edition_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'document_edition_not_found', ERRCODE = '23503';
    END IF;
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'code', p_standard_code,
            'version', p_version_label, 'name', p_standard_name, 'level', p_level_code,
            'edition', p_document_edition_id, 'status', p_status,
            'vf', p_valid_from, 'vt', p_valid_to, 'vfo', p_valid_from_open, 'vto', p_valid_to_open,
            'obs', p_observation_id, 'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    v_entity := gen_random_uuid();
    INSERT INTO prg.education_standard(id, standard_code, version_label, organization_id)
    VALUES (v_entity, p_standard_code, p_version_label, p_organization_id);
    INSERT INTO idn.identity(entity_kind, entity_id, status) VALUES ('education_standard', v_entity, 'active');
    INSERT INTO prg.education_standard_version(entity_id, organization_id, standard_code, version_label,
        standard_name, document_edition_id, level_code, status, valid_from, valid_to,
        valid_from_open, valid_to_open, recorded_at, observation_id, decision_id)
    VALUES (v_entity, p_organization_id, p_standard_code, p_version_label, p_standard_name,
        p_document_edition_id, p_level_code, COALESCE(p_status,'active'), p_valid_from, p_valid_to,
        COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        COALESCE(p_recorded_at, clock_timestamp()), p_observation_id, p_decision_id)
    RETURNING version_id INTO v_version;
    v_result := jsonb_build_object('entity_id', v_entity, 'version_id', v_version);
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;

CREATE FUNCTION prg.create_program(
    p_token text, p_organization_id uuid, p_direction_id uuid, p_name text,
    p_program_kind text DEFAULT 'main', p_status text DEFAULT 'active',
    p_first_admission_year integer DEFAULT NULL, p_description text DEFAULT NULL,
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'prg.create_program:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_entity uuid;
    v_version uuid;
    v_result jsonb;
    v_recorded timestamptz := COALESCE(p_recorded_at, clock_timestamp());
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'program', 'new', 'not_applicable', 'canonical');
    IF p_program_kind = 'joint' THEN
        RAISE EXCEPTION USING MESSAGE = 'joint_program_requires_agreement', ERRCODE = '23514';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM prg.direction WHERE id = p_direction_id AND organization_id = p_organization_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'direction_scope_mismatch', ERRCODE = '23514';
    END IF;
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'direction', p_direction_id,
            'name', p_name, 'kind', p_program_kind, 'status', p_status, 'year', p_first_admission_year,
            'description', p_description, 'vf', p_valid_from, 'vt', p_valid_to,
            'vfo', p_valid_from_open, 'vto', p_valid_to_open, 'obs', p_observation_id,
            'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    v_entity := gen_random_uuid();
    INSERT INTO prg.program(id, direction_id) VALUES (v_entity, p_direction_id);
    INSERT INTO idn.identity(entity_kind, entity_id, status) VALUES ('program', v_entity, 'active');
    INSERT INTO prg.program_version(entity_id, organization_id, name, program_kind, status,
        first_admission_year, description, valid_from, valid_to, valid_from_open, valid_to_open,
        recorded_at, observation_id, decision_id)
    VALUES (v_entity, p_organization_id, p_name, COALESCE(p_program_kind,'main'),
        COALESCE(p_status,'active'), p_first_admission_year, p_description, p_valid_from, p_valid_to,
        COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        v_recorded, p_observation_id, p_decision_id)
    RETURNING version_id INTO v_version;
    INSERT INTO prg.program_owner(program_id, organization_id, provenance_organization_id, role,
        observation_id, decision_id, recorded_at)
    VALUES (v_entity, p_organization_id, p_organization_id, 'owner',
        p_observation_id, p_decision_id, v_recorded);
    v_result := jsonb_build_object('entity_id', v_entity, 'version_id', v_version,
        'owner_id', (SELECT id FROM prg.program_owner WHERE program_id = v_entity AND organization_id = p_organization_id AND role = 'owner'));
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;

CREATE FUNCTION prg.add_program_version(
    p_token text, p_organization_id uuid, p_program_id uuid, p_name text,
    p_program_kind text DEFAULT NULL, p_status text DEFAULT 'active',
    p_first_admission_year integer DEFAULT NULL, p_description text DEFAULT NULL,
    p_supersedes_version_id uuid DEFAULT NULL,
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'prg.add_program_version:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_version uuid;
    v_result jsonb;
    v_kind text;
    v_direction uuid;
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'program', p_program_id::text, 'not_applicable', 'canonical');
    SELECT p.direction_id INTO v_direction FROM prg.program p WHERE p.id = p_program_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'entity_not_found', ERRCODE = '23503';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM prg.direction WHERE id = v_direction AND organization_id = p_organization_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'direction_scope_mismatch', ERRCODE = '23514';
    END IF;
    IF p_program_kind IS NULL THEN
        SELECT program_kind INTO v_kind FROM prg.program_version
         WHERE entity_id = p_program_id ORDER BY recorded_at DESC, version_id DESC LIMIT 1;
        v_kind := COALESCE(v_kind, 'main');
    ELSE
        v_kind := p_program_kind;
    END IF;
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'entity', p_program_id,
            'name', p_name, 'kind', v_kind, 'status', p_status, 'year', p_first_admission_year,
            'description', p_description, 'sup', p_supersedes_version_id, 'vf', p_valid_from,
            'vt', p_valid_to, 'vfo', p_valid_from_open, 'vto', p_valid_to_open,
            'obs', p_observation_id, 'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    INSERT INTO prg.program_version(entity_id, organization_id, name, program_kind, status,
        first_admission_year, description, valid_from, valid_to, valid_from_open, valid_to_open,
        supersedes_version_id, recorded_at, observation_id, decision_id)
    VALUES (p_program_id, p_organization_id, p_name, v_kind, COALESCE(p_status,'active'),
        p_first_admission_year, p_description, p_valid_from, p_valid_to,
        COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false), p_supersedes_version_id,
        COALESCE(p_recorded_at, clock_timestamp()), p_observation_id, p_decision_id)
    RETURNING version_id INTO v_version;
    v_result := jsonb_build_object('entity_id', p_program_id, 'version_id', v_version);
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;

CREATE FUNCTION prg.add_program_owner(
    p_token text, p_organization_id uuid, p_program_id uuid, p_owner_organization_id uuid,
    p_role text DEFAULT 'owner', p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'prg.add_program_owner:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_id uuid;
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'program', p_program_id::text, 'not_applicable', 'canonical');
    IF NOT EXISTS (SELECT 1 FROM prg.program WHERE id = p_program_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'program_not_found', ERRCODE = '23503';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM core.organization WHERE id = p_owner_organization_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'organization_not_found', ERRCODE = '23503';
    END IF;
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'program', p_program_id,
            'owner', p_owner_organization_id, 'role', p_role, 'obs', p_observation_id,
            'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN (v_stored ->> 'id')::uuid; END IF;
    END IF;
    INSERT INTO prg.program_owner(program_id, organization_id, provenance_organization_id, role,
        observation_id, decision_id, recorded_at)
    VALUES (p_program_id, p_owner_organization_id, p_organization_id, p_role,
        p_observation_id, p_decision_id, COALESCE(p_recorded_at, clock_timestamp()))
    RETURNING id INTO v_id;
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, jsonb_build_object('id', v_id));
    END IF;
    RETURN v_id;
END $$;

CREATE FUNCTION prg.create_profile(
    p_token text, p_organization_id uuid, p_program_id uuid, p_name text,
    p_profile_code text DEFAULT NULL, p_profile_code_status text DEFAULT 'not_stated',
    p_profile_kind text DEFAULT 'profile', p_status text DEFAULT 'active',
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'prg.create_profile:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_entity uuid;
    v_version uuid;
    v_result jsonb;
    v_direction uuid;
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'profile', 'new', 'not_applicable', 'canonical');
    SELECT direction_id INTO v_direction FROM prg.program WHERE id = p_program_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'program_not_found', ERRCODE = '23503';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM prg.direction WHERE id = v_direction AND organization_id = p_organization_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'program_scope_mismatch', ERRCODE = '23514';
    END IF;
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'program', p_program_id,
            'name', p_name, 'code', p_profile_code, 'code_status', p_profile_code_status,
            'kind', p_profile_kind, 'status', p_status, 'vf', p_valid_from, 'vt', p_valid_to,
            'vfo', p_valid_from_open, 'vto', p_valid_to_open, 'obs', p_observation_id,
            'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    v_entity := gen_random_uuid();
    INSERT INTO prg.profile(id, program_id) VALUES (v_entity, p_program_id);
    INSERT INTO idn.identity(entity_kind, entity_id, status) VALUES ('profile', v_entity, 'active');
    INSERT INTO prg.profile_version(entity_id, program_id, organization_id, name, profile_code,
        profile_code_status, profile_kind, status, valid_from, valid_to, valid_from_open,
        valid_to_open, recorded_at, observation_id, decision_id)
    VALUES (v_entity, p_program_id, p_organization_id, p_name, p_profile_code,
        COALESCE(p_profile_code_status,'not_stated'), COALESCE(p_profile_kind,'profile'),
        COALESCE(p_status,'active'), p_valid_from, p_valid_to,
        COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        COALESCE(p_recorded_at, clock_timestamp()), p_observation_id, p_decision_id)
    RETURNING version_id INTO v_version;
    v_result := jsonb_build_object('entity_id', v_entity, 'version_id', v_version);
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;

CREATE FUNCTION prg.add_profile_version(
    p_token text, p_organization_id uuid, p_profile_id uuid, p_name text,
    p_profile_code text DEFAULT NULL, p_profile_code_status text DEFAULT 'not_stated',
    p_profile_kind text DEFAULT 'profile', p_status text DEFAULT 'active',
    p_supersedes_version_id uuid DEFAULT NULL,
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'prg.add_profile_version:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_program uuid;
    v_version uuid;
    v_result jsonb;
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'profile', p_profile_id::text, 'not_applicable', 'canonical');
    SELECT program_id INTO v_program FROM prg.profile WHERE id = p_profile_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'profile_not_found', ERRCODE = '23503';
    END IF;
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'profile', p_profile_id,
            'name', p_name, 'code', p_profile_code, 'code_status', p_profile_code_status,
            'kind', p_profile_kind, 'status', p_status, 'sup', p_supersedes_version_id,
            'vf', p_valid_from, 'vt', p_valid_to, 'vfo', p_valid_from_open, 'vto', p_valid_to_open,
            'obs', p_observation_id, 'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    INSERT INTO prg.profile_version(entity_id, program_id, organization_id, name, profile_code,
        profile_code_status, profile_kind, status, valid_from, valid_to, valid_from_open,
        valid_to_open, supersedes_version_id, recorded_at, observation_id, decision_id)
    VALUES (p_profile_id, v_program, p_organization_id, p_name, p_profile_code,
        COALESCE(p_profile_code_status,'not_stated'), COALESCE(p_profile_kind,'profile'),
        COALESCE(p_status,'active'), p_valid_from, p_valid_to,
        COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        p_supersedes_version_id, COALESCE(p_recorded_at, clock_timestamp()),
        p_observation_id, p_decision_id)
    RETURNING version_id INTO v_version;
    v_result := jsonb_build_object('entity_id', p_profile_id, 'version_id', v_version);
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;

CREATE FUNCTION prg._copy_joint_participants(
    p_implementation_id uuid, p_agreement_id uuid, p_provenance_org_id uuid,
    p_observation_id uuid, p_decision_id uuid, p_recorded_at timestamptz
) RETURNS void
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    INSERT INTO prg.implementation_participant(implementation_id, organization_id,
        provenance_organization_id, role, access_scope, observation_id, decision_id, recorded_at)
    SELECT DISTINCT p_implementation_id, p.participant_organization_id, p_provenance_org_id,
        CASE WHEN p.role IN ('lead','awarding') THEN 'awarding' ELSE 'partner' END,
        p.access_scope, p_observation_id, p_decision_id, p_recorded_at
      FROM core.joint_agreement_participant p
     WHERE p.agreement_id = p_agreement_id
    ON CONFLICT (implementation_id, organization_id, role) DO NOTHING;
END $$;

CREATE FUNCTION prg._assert_joint_agreement_ready(
    p_program_id uuid, p_joint_agreement_id uuid
) RETURNS void
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_program uuid;
    v_doc int;
    v_participants int;
BEGIN
    SELECT program_id INTO v_program FROM core.joint_agreement WHERE id = p_joint_agreement_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'joint_agreement_not_found', ERRCODE = '23503';
    END IF;
    IF v_program <> p_program_id THEN
        RAISE EXCEPTION USING MESSAGE = 'joint_agreement_program_mismatch', ERRCODE = '23514';
    END IF;
    SELECT count(*) INTO v_doc FROM core.joint_agreement_version
     WHERE entity_id = p_joint_agreement_id AND document_edition_id IS NOT NULL AND status <> 'draft';
    IF v_doc < 1 THEN
        RAISE EXCEPTION USING MESSAGE = 'joint_program_requires_document_edition', ERRCODE = '23514';
    END IF;
    SELECT count(DISTINCT participant_organization_id) INTO v_participants
      FROM core.joint_agreement_participant WHERE agreement_id = p_joint_agreement_id;
    IF v_participants < 2 THEN
        RAISE EXCEPTION USING MESSAGE = 'joint_program_requires_participants', ERRCODE = '23514';
    END IF;
END $$;

CREATE FUNCTION prg.create_implementation(
    p_token text, p_organization_id uuid, p_program_id uuid, p_admission_year integer,
    p_profile_id uuid DEFAULT NULL,
    p_study_form text DEFAULT NULL, p_study_form_status text DEFAULT 'not_stated',
    p_language text DEFAULT NULL, p_language_status text DEFAULT 'not_stated',
    p_delivery_mode text DEFAULT NULL, p_duration_months integer DEFAULT NULL,
    p_duration_text text DEFAULT NULL, p_campus_state text DEFAULT 'unknown',
    p_standard_id uuid DEFAULT NULL, p_standard_state text DEFAULT 'unknown',
    p_joint_agreement_id uuid DEFAULT NULL, p_status text DEFAULT 'active',
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'prg.create_implementation:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_entity uuid;
    v_version uuid;
    v_result jsonb;
    v_direction uuid;
    v_kind text;
    v_recorded timestamptz := COALESCE(p_recorded_at, clock_timestamp());
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'implementation', 'new', 'not_applicable', 'canonical');
    SELECT p.direction_id INTO v_direction FROM prg.program p WHERE p.id = p_program_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'program_not_found', ERRCODE = '23503';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM prg.direction WHERE id = v_direction AND organization_id = p_organization_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'program_scope_mismatch', ERRCODE = '23514';
    END IF;
    SELECT program_kind INTO v_kind FROM prg.program_version
     WHERE entity_id = p_program_id ORDER BY recorded_at DESC, version_id DESC LIMIT 1;
    IF v_kind = 'joint' AND p_joint_agreement_id IS NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'joint_implementation_requires_agreement', ERRCODE = '23514';
    END IF;
    IF p_profile_id IS NOT NULL AND NOT EXISTS (
        SELECT 1 FROM prg.profile WHERE id = p_profile_id AND program_id = p_program_id
    ) THEN
        RAISE EXCEPTION USING MESSAGE = 'profile_program_mismatch', ERRCODE = '23514';
    END IF;
    IF p_joint_agreement_id IS NOT NULL THEN
        PERFORM prg._assert_joint_agreement_ready(p_program_id, p_joint_agreement_id);
    END IF;
    IF p_study_form_status IN ('known','unverified') AND p_study_form IS NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'study_form_status_mismatch', ERRCODE = '23514';
    END IF;
    IF p_study_form IS NOT NULL AND NOT EXISTS (SELECT 1 FROM prg.study_form WHERE code = p_study_form) THEN
        RAISE EXCEPTION USING MESSAGE = 'unknown_study_form', ERRCODE = '23503';
    END IF;
    IF p_standard_state = 'known' AND p_standard_id IS NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'standard_state_mismatch', ERRCODE = '23514';
    END IF;
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'program', p_program_id,
            'year', p_admission_year, 'profile', p_profile_id, 'form', p_study_form,
            'form_status', p_study_form_status, 'language', p_language, 'language_status', p_language_status,
            'delivery', p_delivery_mode, 'duration_months', p_duration_months, 'duration_text', p_duration_text,
            'campus_state', p_campus_state, 'standard', p_standard_id, 'standard_state', p_standard_state,
            'agreement', p_joint_agreement_id, 'status', p_status, 'vf', p_valid_from, 'vt', p_valid_to,
            'vfo', p_valid_from_open, 'vto', p_valid_to_open, 'obs', p_observation_id,
            'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    v_entity := gen_random_uuid();
    INSERT INTO prg.implementation(id, program_id) VALUES (v_entity, p_program_id);
    INSERT INTO idn.identity(entity_kind, entity_id, status) VALUES ('implementation', v_entity, 'active');
    INSERT INTO prg.implementation_version(entity_id, program_id, organization_id, profile_id,
        study_form, study_form_status, language, language_status, delivery_mode, duration_months,
        duration_text, admission_year, campus_state, standard_id, standard_state, joint_agreement_id,
        status, valid_from, valid_to, valid_from_open, valid_to_open, recorded_at, observation_id, decision_id)
    VALUES (v_entity, p_program_id, p_organization_id, p_profile_id,
        p_study_form, COALESCE(p_study_form_status,'not_stated'), p_language,
        COALESCE(p_language_status,'not_stated'), p_delivery_mode, p_duration_months,
        p_duration_text, p_admission_year, COALESCE(p_campus_state,'unknown'), p_standard_id,
        COALESCE(p_standard_state,'unknown'), p_joint_agreement_id, COALESCE(p_status,'active'),
        p_valid_from, p_valid_to, COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        v_recorded, p_observation_id, p_decision_id)
    RETURNING version_id INTO v_version;
    IF p_joint_agreement_id IS NOT NULL THEN
        PERFORM prg._copy_joint_participants(v_entity, p_joint_agreement_id, p_organization_id,
            p_observation_id, p_decision_id, v_recorded);
    END IF;
    v_result := jsonb_build_object('entity_id', v_entity, 'version_id', v_version);
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;

CREATE FUNCTION prg.add_implementation_version(
    p_token text, p_organization_id uuid, p_implementation_id uuid, p_admission_year integer,
    p_profile_id uuid DEFAULT NULL,
    p_study_form text DEFAULT NULL, p_study_form_status text DEFAULT 'not_stated',
    p_language text DEFAULT NULL, p_language_status text DEFAULT 'not_stated',
    p_delivery_mode text DEFAULT NULL, p_duration_months integer DEFAULT NULL,
    p_duration_text text DEFAULT NULL, p_campus_state text DEFAULT 'unknown',
    p_standard_id uuid DEFAULT NULL, p_standard_state text DEFAULT 'unknown',
    p_joint_agreement_id uuid DEFAULT NULL, p_status text DEFAULT 'active',
    p_supersedes_version_id uuid DEFAULT NULL,
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'prg.add_implementation_version:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_program uuid;
    v_version uuid;
    v_result jsonb;
    v_recorded timestamptz := COALESCE(p_recorded_at, clock_timestamp());
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'implementation', p_implementation_id::text, 'not_applicable', 'canonical');
    SELECT program_id INTO v_program FROM prg.implementation WHERE id = p_implementation_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'implementation_not_found', ERRCODE = '23503';
    END IF;
    IF p_profile_id IS NOT NULL AND NOT EXISTS (
        SELECT 1 FROM prg.profile WHERE id = p_profile_id AND program_id = v_program
    ) THEN
        RAISE EXCEPTION USING MESSAGE = 'profile_program_mismatch', ERRCODE = '23514';
    END IF;
    IF (SELECT program_kind FROM prg.program_version
        WHERE entity_id = v_program ORDER BY recorded_at DESC, version_id DESC LIMIT 1) = 'joint'
       AND p_joint_agreement_id IS NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'joint_implementation_requires_agreement', ERRCODE = '23514';
    END IF;
    IF p_joint_agreement_id IS NOT NULL THEN
        PERFORM prg._assert_joint_agreement_ready(v_program, p_joint_agreement_id);
    END IF;
    IF p_study_form_status IN ('known','unverified') AND p_study_form IS NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'study_form_status_mismatch', ERRCODE = '23514';
    END IF;
    IF p_study_form IS NOT NULL AND NOT EXISTS (SELECT 1 FROM prg.study_form WHERE code = p_study_form) THEN
        RAISE EXCEPTION USING MESSAGE = 'unknown_study_form', ERRCODE = '23503';
    END IF;
    IF p_standard_state = 'known' AND p_standard_id IS NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'standard_state_mismatch', ERRCODE = '23514';
    END IF;
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'impl', p_implementation_id,
            'year', p_admission_year, 'profile', p_profile_id, 'form', p_study_form,
            'form_status', p_study_form_status, 'language', p_language, 'language_status', p_language_status,
            'delivery', p_delivery_mode, 'duration_months', p_duration_months, 'duration_text', p_duration_text,
            'campus_state', p_campus_state, 'standard', p_standard_id, 'standard_state', p_standard_state,
            'agreement', p_joint_agreement_id, 'status', p_status, 'sup', p_supersedes_version_id,
            'vf', p_valid_from, 'vt', p_valid_to, 'vfo', p_valid_from_open, 'vto', p_valid_to_open,
            'obs', p_observation_id, 'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    INSERT INTO prg.implementation_version(entity_id, program_id, organization_id, profile_id,
        study_form, study_form_status, language, language_status, delivery_mode, duration_months,
        duration_text, admission_year, campus_state, standard_id, standard_state, joint_agreement_id,
        status, valid_from, valid_to, valid_from_open, valid_to_open, supersedes_version_id,
        recorded_at, observation_id, decision_id)
    VALUES (p_implementation_id, v_program, p_organization_id, p_profile_id,
        p_study_form, COALESCE(p_study_form_status,'not_stated'), p_language,
        COALESCE(p_language_status,'not_stated'), p_delivery_mode, p_duration_months,
        p_duration_text, p_admission_year, COALESCE(p_campus_state,'unknown'), p_standard_id,
        COALESCE(p_standard_state,'unknown'), p_joint_agreement_id, COALESCE(p_status,'active'),
        p_valid_from, p_valid_to, COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        p_supersedes_version_id, v_recorded, p_observation_id, p_decision_id)
    RETURNING version_id INTO v_version;
    IF p_joint_agreement_id IS NOT NULL THEN
        PERFORM prg._copy_joint_participants(p_implementation_id, p_joint_agreement_id, p_organization_id,
            p_observation_id, p_decision_id, v_recorded);
    END IF;
    v_result := jsonb_build_object('entity_id', p_implementation_id, 'version_id', v_version);
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;

CREATE FUNCTION prg.add_program_unit(
    p_token text, p_organization_id uuid, p_program_id uuid, p_org_unit_id uuid,
    p_relation_type text DEFAULT 'delivery',
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'prg.add_program_unit:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_id uuid;
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'program_unit', p_program_id::text, 'not_applicable', 'canonical');
    IF NOT EXISTS (SELECT 1 FROM prg.program WHERE id = p_program_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'program_not_found', ERRCODE = '23503';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM core.org_unit WHERE id = p_org_unit_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'unit_not_found', ERRCODE = '23503';
    END IF;
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'program', p_program_id,
            'unit', p_org_unit_id, 'type', p_relation_type, 'vf', p_valid_from, 'vt', p_valid_to,
            'vfo', p_valid_from_open, 'vto', p_valid_to_open, 'obs', p_observation_id,
            'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN (v_stored ->> 'id')::uuid; END IF;
    END IF;
    INSERT INTO prg.program_unit(program_id, org_unit_id, provenance_organization_id, relation_type,
        valid_from, valid_to, valid_from_open, valid_to_open, observation_id, decision_id, recorded_at)
    VALUES (p_program_id, p_org_unit_id, p_organization_id, COALESCE(p_relation_type,'delivery'),
        p_valid_from, p_valid_to, COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        p_observation_id, p_decision_id, COALESCE(p_recorded_at, clock_timestamp()))
    RETURNING id INTO v_id;
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, jsonb_build_object('id', v_id));
    END IF;
    RETURN v_id;
END $$;

CREATE FUNCTION prg.add_implementation_unit(
    p_token text, p_organization_id uuid, p_implementation_id uuid, p_org_unit_id uuid,
    p_relation_type text DEFAULT 'delivery',
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'prg.add_implementation_unit:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_id uuid;
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'implementation_unit', p_implementation_id::text, 'not_applicable', 'canonical');
    IF NOT EXISTS (SELECT 1 FROM prg.implementation WHERE id = p_implementation_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'implementation_not_found', ERRCODE = '23503';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM core.org_unit WHERE id = p_org_unit_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'unit_not_found', ERRCODE = '23503';
    END IF;
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'impl', p_implementation_id,
            'unit', p_org_unit_id, 'type', p_relation_type, 'vf', p_valid_from, 'vt', p_valid_to,
            'vfo', p_valid_from_open, 'vto', p_valid_to_open, 'obs', p_observation_id,
            'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN (v_stored ->> 'id')::uuid; END IF;
    END IF;
    INSERT INTO prg.implementation_unit(implementation_id, org_unit_id, provenance_organization_id,
        relation_type, valid_from, valid_to, valid_from_open, valid_to_open,
        observation_id, decision_id, recorded_at)
    VALUES (p_implementation_id, p_org_unit_id, p_organization_id, COALESCE(p_relation_type,'delivery'),
        p_valid_from, p_valid_to, COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        p_observation_id, p_decision_id, COALESCE(p_recorded_at, clock_timestamp()))
    RETURNING id INTO v_id;
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, jsonb_build_object('id', v_id));
    END IF;
    RETURN v_id;
END $$;

CREATE FUNCTION prg.add_implementation_campus(
    p_token text, p_organization_id uuid, p_implementation_id uuid, p_campus_id uuid,
    p_relation_role text DEFAULT 'delivery',
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'prg.add_implementation_campus:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_id uuid;
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'implementation_campus', p_implementation_id::text, 'not_applicable', 'canonical');
    IF NOT EXISTS (SELECT 1 FROM prg.implementation WHERE id = p_implementation_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'implementation_not_found', ERRCODE = '23503';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM core.campus WHERE id = p_campus_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'campus_not_found', ERRCODE = '23503';
    END IF;
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'impl', p_implementation_id,
            'campus', p_campus_id, 'role', p_relation_role, 'vf', p_valid_from, 'vt', p_valid_to,
            'vfo', p_valid_from_open, 'vto', p_valid_to_open, 'obs', p_observation_id,
            'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN (v_stored ->> 'id')::uuid; END IF;
    END IF;
    INSERT INTO prg.implementation_campus(implementation_id, campus_id, provenance_organization_id,
        relation_role, valid_from, valid_to, valid_from_open, valid_to_open,
        observation_id, decision_id, recorded_at)
    VALUES (p_implementation_id, p_campus_id, p_organization_id, COALESCE(p_relation_role,'delivery'),
        p_valid_from, p_valid_to, COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        p_observation_id, p_decision_id, COALESCE(p_recorded_at, clock_timestamp()))
    RETURNING id INTO v_id;
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, jsonb_build_object('id', v_id));
    END IF;
    RETURN v_id;
END $$;

CREATE FUNCTION prg.add_implementation_participant(
    p_token text, p_organization_id uuid, p_implementation_id uuid, p_participant_organization_id uuid,
    p_role text DEFAULT 'partner', p_access_scope text DEFAULT NULL,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'prg.add_implementation_participant:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_id uuid;
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'implementation_participant', p_implementation_id::text, 'not_applicable', 'canonical');
    IF NOT EXISTS (SELECT 1 FROM prg.implementation WHERE id = p_implementation_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'implementation_not_found', ERRCODE = '23503';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM core.organization WHERE id = p_participant_organization_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'organization_not_found', ERRCODE = '23503';
    END IF;
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'impl', p_implementation_id,
            'participant', p_participant_organization_id, 'role', p_role, 'scope', p_access_scope,
            'obs', p_observation_id, 'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN (v_stored ->> 'id')::uuid; END IF;
    END IF;
    INSERT INTO prg.implementation_participant(implementation_id, organization_id, provenance_organization_id,
        role, access_scope, observation_id, decision_id, recorded_at)
    VALUES (p_implementation_id, p_participant_organization_id, p_organization_id,
        p_role, p_access_scope, p_observation_id, p_decision_id, COALESCE(p_recorded_at, clock_timestamp()))
    RETURNING id INTO v_id;
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, jsonb_build_object('id', v_id));
    END IF;
    RETURN v_id;
END $$;

CREATE FUNCTION prg.create_program_relation(
    p_token text, p_organization_id uuid, p_source_program_id uuid, p_target_program_id uuid,
    p_relation_type text, p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_status text DEFAULT 'active', p_source_ref text DEFAULT NULL,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'prg.create_program_relation:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_id uuid;
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'program_relation', p_source_program_id::text, 'not_applicable', 'canonical');
    IF NOT EXISTS (SELECT 1 FROM prg.program WHERE id = p_source_program_id)
       OR NOT EXISTS (SELECT 1 FROM prg.program WHERE id = p_target_program_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'program_not_found', ERRCODE = '23503';
    END IF;
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'source', p_source_program_id,
            'target', p_target_program_id, 'type', p_relation_type, 'vf', p_valid_from, 'vt', p_valid_to,
            'vfo', p_valid_from_open, 'vto', p_valid_to_open, 'status', p_status,
            'source_ref', p_source_ref, 'obs', p_observation_id, 'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN (v_stored ->> 'id')::uuid; END IF;
    END IF;
    INSERT INTO prg.program_relation(organization_id, source_program_id, target_program_id, relation_type,
        valid_from, valid_to, valid_from_open, valid_to_open, status, source_ref,
        observation_id, decision_id, recorded_at)
    VALUES (p_organization_id, p_source_program_id, p_target_program_id, p_relation_type,
        p_valid_from, p_valid_to, COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        COALESCE(p_status,'active'), p_source_ref, p_observation_id, p_decision_id,
        COALESCE(p_recorded_at, clock_timestamp()))
    RETURNING id INTO v_id;
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, jsonb_build_object('id', v_id));
    END IF;
    RETURN v_id;
END $$;

CREATE FUNCTION prg.create_joint_program(
    p_token text, p_organization_id uuid, p_direction_id uuid, p_name text,
    p_partner_organization_ids uuid[], p_agreement_title text, p_document_edition_id uuid,
    p_first_admission_year integer DEFAULT NULL, p_description text DEFAULT NULL,
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_status text DEFAULT 'active',
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'prg.create_joint_program:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_program uuid;
    v_program_version uuid;
    v_agreement uuid;
    v_agreement_version uuid;
    v_recorded timestamptz := COALESCE(p_recorded_at, clock_timestamp());
    v_partner uuid;
    v_result jsonb;
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'program', 'new', 'not_applicable', 'canonical');
    IF p_partner_organization_ids IS NULL OR cardinality(p_partner_organization_ids) < 1 THEN
        RAISE EXCEPTION USING MESSAGE = 'joint_program_requires_multiple_owners', ERRCODE = '23514';
    END IF;
    IF p_organization_id = ANY(p_partner_organization_ids) THEN
        RAISE EXCEPTION USING MESSAGE = 'joint_program_invalid_participants', ERRCODE = '23514';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM prg.direction WHERE id = p_direction_id AND organization_id = p_organization_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'direction_scope_mismatch', ERRCODE = '23514';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM prv.document_edition WHERE id = p_document_edition_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'document_edition_not_found', ERRCODE = '23503';
    END IF;
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'direction', p_direction_id,
            'name', p_name, 'partners', p_partner_organization_ids, 'title', p_agreement_title,
            'edition', p_document_edition_id, 'year', p_first_admission_year, 'description', p_description,
            'vf', p_valid_from, 'vt', p_valid_to, 'vfo', p_valid_from_open, 'vto', p_valid_to_open,
            'status', p_status, 'obs', p_observation_id, 'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    v_program := gen_random_uuid();
    INSERT INTO prg.program(id, direction_id) VALUES (v_program, p_direction_id);
    INSERT INTO idn.identity(entity_kind, entity_id, status) VALUES ('program', v_program, 'active');
    INSERT INTO prg.program_version(entity_id, organization_id, name, program_kind, status,
        first_admission_year, description, valid_from, valid_to, valid_from_open, valid_to_open,
        recorded_at, observation_id, decision_id)
    VALUES (v_program, p_organization_id, p_name, 'joint', COALESCE(p_status,'active'),
        p_first_admission_year, p_description, p_valid_from, p_valid_to,
        COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        v_recorded, p_observation_id, p_decision_id)
    RETURNING version_id INTO v_program_version;
    INSERT INTO prg.program_owner(program_id, organization_id, provenance_organization_id, role,
        observation_id, decision_id, recorded_at)
    VALUES (v_program, p_organization_id, p_organization_id, 'lead',
        p_observation_id, p_decision_id, v_recorded);
    FOREACH v_partner IN ARRAY p_partner_organization_ids LOOP
        IF NOT EXISTS (SELECT 1 FROM core.organization WHERE id = v_partner) THEN
            RAISE EXCEPTION USING MESSAGE = 'organization_not_found', ERRCODE = '23503';
        END IF;
        INSERT INTO prg.program_owner(program_id, organization_id, provenance_organization_id, role,
            observation_id, decision_id, recorded_at)
        VALUES (v_program, v_partner, p_organization_id, 'partner',
            p_observation_id, p_decision_id, v_recorded);
    END LOOP;
    v_agreement := gen_random_uuid();
    INSERT INTO core.joint_agreement(id, organization_id, program_id)
    VALUES (v_agreement, p_organization_id, v_program);
    INSERT INTO idn.identity(entity_kind, entity_id, status) VALUES ('joint_agreement', v_agreement, 'active');
    INSERT INTO core.joint_agreement_version(entity_id, organization_id, title, document_edition_id,
        status, valid_from, valid_to, valid_from_open, valid_to_open, recorded_at,
        observation_id, decision_id)
    VALUES (v_agreement, p_organization_id, p_agreement_title, p_document_edition_id,
        'active', p_valid_from, p_valid_to, COALESCE(p_valid_from_open,false),
        COALESCE(p_valid_to_open,false), v_recorded, p_observation_id, p_decision_id)
    RETURNING version_id INTO v_agreement_version;
    INSERT INTO core.joint_agreement_participant(organization_id, provenance_organization_id,
        agreement_id, participant_organization_id, role, access_scope,
        observation_id, decision_id, recorded_at)
    VALUES (p_organization_id, p_organization_id, v_agreement, p_organization_id, 'lead', 'lead',
        p_observation_id, p_decision_id, v_recorded);
    FOREACH v_partner IN ARRAY p_partner_organization_ids LOOP
        INSERT INTO core.joint_agreement_participant(organization_id, provenance_organization_id,
            agreement_id, participant_organization_id, role, access_scope,
            observation_id, decision_id, recorded_at)
        VALUES (p_organization_id, p_organization_id, v_agreement, v_partner, 'partner', 'partner',
            p_observation_id, p_decision_id, v_recorded);
    END LOOP;
    v_result := jsonb_build_object('entity_id', v_program, 'version_id', v_program_version,
        'agreement_id', v_agreement, 'agreement_version_id', v_agreement_version);
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;

-- ============================================================
-- Security posture
-- ============================================================
REVOKE ALL ON ALL TABLES IN SCHEMA cls, prg FROM PUBLIC, andromeda_db2_importer, andromeda_db2_editor, andromeda_db2_reviewer, andromeda_db2_reader, andromeda_db2_service;
REVOKE ALL ON ALL SEQUENCES IN SCHEMA cls, prg FROM PUBLIC, andromeda_db2_importer, andromeda_db2_editor, andromeda_db2_reviewer, andromeda_db2_reader, andromeda_db2_service;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA cls, prg FROM PUBLIC;

DO $$
DECLARE
    t text;
BEGIN
    FOREACH t IN ARRAY ARRAY[
        'education_level','study_form',
        'taxonomy','taxonomy_version','taxonomy_category','classifier_entry','education_standard',
        'education_standard_version','direction','direction_version','program','program_version',
        'program_owner','profile','profile_version','implementation','implementation_version',
        'program_unit','implementation_unit','implementation_campus','implementation_participant',
        'program_relation'
    ] LOOP
        IF to_regclass(format('cls.%I', t)) IS NOT NULL THEN
            EXECUTE format('ALTER TABLE cls.%I ENABLE ROW LEVEL SECURITY', t);
        END IF;
        IF to_regclass(format('prg.%I', t)) IS NOT NULL THEN
            EXECUTE format('ALTER TABLE prg.%I ENABLE ROW LEVEL SECURITY', t);
        END IF;
    END LOOP;
END $$;

GRANT EXECUTE ON FUNCTION cls.create_taxonomy(text,uuid,text,text,text,text,text,uuid,uuid,text,timestamptz) TO andromeda_db2_editor;
GRANT EXECUTE ON FUNCTION cls.create_taxonomy_version(text,uuid,uuid,text,text,timestamptz,text,date,date,boolean,boolean,uuid,uuid,uuid,text,timestamptz) TO andromeda_db2_editor;
GRANT EXECUTE ON FUNCTION cls.create_taxonomy_category(text,uuid,uuid,text,text,text,integer,uuid,uuid,uuid,text,timestamptz) TO andromeda_db2_editor;
GRANT EXECUTE ON FUNCTION prg.create_classifier_entry(text,uuid,text,text,text,text,text,uuid,uuid,uuid,text,timestamptz) TO andromeda_db2_editor;
GRANT EXECUTE ON FUNCTION prg.create_direction(text,uuid,text,text,text,uuid,text,text,date,date,boolean,boolean,uuid,uuid,text,timestamptz) TO andromeda_db2_editor;
GRANT EXECUTE ON FUNCTION prg.add_direction_version(text,uuid,uuid,text,text,text,uuid,text,text,uuid,date,date,boolean,boolean,uuid,uuid,text,timestamptz) TO andromeda_db2_editor;
GRANT EXECUTE ON FUNCTION prg.create_education_standard(text,uuid,text,text,text,text,uuid,text,date,date,boolean,boolean,uuid,uuid,text,timestamptz) TO andromeda_db2_editor;
GRANT EXECUTE ON FUNCTION prg.create_program(text,uuid,uuid,text,text,text,integer,text,date,date,boolean,boolean,uuid,uuid,text,timestamptz) TO andromeda_db2_editor;
GRANT EXECUTE ON FUNCTION prg.add_program_version(text,uuid,uuid,text,text,text,integer,text,uuid,date,date,boolean,boolean,uuid,uuid,text,timestamptz) TO andromeda_db2_editor;
GRANT EXECUTE ON FUNCTION prg.add_program_owner(text,uuid,uuid,uuid,text,uuid,uuid,text,timestamptz) TO andromeda_db2_editor;
GRANT EXECUTE ON FUNCTION prg.create_profile(text,uuid,uuid,text,text,text,text,text,date,date,boolean,boolean,uuid,uuid,text,timestamptz) TO andromeda_db2_editor;
GRANT EXECUTE ON FUNCTION prg.add_profile_version(text,uuid,uuid,text,text,text,text,text,uuid,date,date,boolean,boolean,uuid,uuid,text,timestamptz) TO andromeda_db2_editor;
GRANT EXECUTE ON FUNCTION prg.create_implementation(text,uuid,uuid,integer,uuid,text,text,text,text,text,integer,text,text,uuid,text,uuid,text,date,date,boolean,boolean,uuid,uuid,text,timestamptz) TO andromeda_db2_editor;
GRANT EXECUTE ON FUNCTION prg.add_implementation_version(text,uuid,uuid,integer,uuid,text,text,text,text,text,integer,text,text,uuid,text,uuid,text,uuid,date,date,boolean,boolean,uuid,uuid,text,timestamptz) TO andromeda_db2_editor;
GRANT EXECUTE ON FUNCTION prg.add_program_unit(text,uuid,uuid,uuid,text,date,date,boolean,boolean,uuid,uuid,text,timestamptz) TO andromeda_db2_editor;
GRANT EXECUTE ON FUNCTION prg.add_implementation_unit(text,uuid,uuid,uuid,text,date,date,boolean,boolean,uuid,uuid,text,timestamptz) TO andromeda_db2_editor;
GRANT EXECUTE ON FUNCTION prg.add_implementation_campus(text,uuid,uuid,uuid,text,date,date,boolean,boolean,uuid,uuid,text,timestamptz) TO andromeda_db2_editor;
GRANT EXECUTE ON FUNCTION prg.add_implementation_participant(text,uuid,uuid,uuid,text,text,uuid,uuid,text,timestamptz) TO andromeda_db2_editor;
GRANT EXECUTE ON FUNCTION prg.create_program_relation(text,uuid,uuid,uuid,text,date,date,boolean,boolean,text,text,uuid,uuid,text,timestamptz) TO andromeda_db2_editor;
GRANT EXECUTE ON FUNCTION prg.create_joint_program(text,uuid,uuid,text,uuid[],text,uuid,integer,text,date,date,boolean,boolean,text,uuid,uuid,text,timestamptz) TO andromeda_db2_editor;
