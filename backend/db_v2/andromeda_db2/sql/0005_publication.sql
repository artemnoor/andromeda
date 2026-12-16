-- Andromeda DB 2.0 Stage 05.1 — 0005 publication, trusted policy, release manifest/activation

CREATE SCHEMA pub;
GRANT USAGE ON SCHEMA pub TO andromeda_db2_importer, andromeda_db2_editor, andromeda_db2_reviewer, andromeda_db2_reader, andromeda_db2_service;

-- ============================================================
-- trusted versioned publication policy
-- ============================================================
CREATE TABLE pub.publication_policy (
    policy_key text NOT NULL,
    policy_version text NOT NULL,
    channel text NOT NULL,
    validator_version text NOT NULL,
    required_components text[] NOT NULL CHECK (cardinality(required_components) > 0),
    sealed_digest char(64) NOT NULL,
    status text NOT NULL DEFAULT 'active' CHECK (status IN ('active','archived')),
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (policy_key, policy_version)
);
CREATE TRIGGER publication_policy_immutable BEFORE UPDATE OR DELETE ON pub.publication_policy
    FOR EACH ROW EXECUTE FUNCTION prv.immutable_row();

CREATE FUNCTION pub.compute_policy_digest(
    p_policy_key text, p_policy_version text, p_channel text,
    p_validator_version text, p_required_components text[]
) RETURNS char(64)
LANGUAGE sql IMMUTABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT prv.json_digest(jsonb_build_object(
        'policy_key', p_policy_key, 'policy_version', p_policy_version, 'channel', p_channel,
        'validator_version', p_validator_version,
        'required_components', (SELECT jsonb_agg(x ORDER BY x) FROM unnest(p_required_components) x)))
$$;

INSERT INTO pub.publication_policy(policy_key, policy_version, channel, validator_version,
    required_components, sealed_digest, status)
SELECT 'academic-core-05.1', '1', 'academic', 'stage05.1-v1',
       ARRAY['organization','campus','org_unit','direction','program','profile','implementation',
             'program_owner','program_unit','implementation_unit','implementation_campus',
             'designation','org_relation','taxonomy_version','taxonomy_category'],
       pub.compute_policy_digest('academic-core-05.1', '1', 'academic', 'stage05.1-v1',
             ARRAY['organization','campus','org_unit','direction','program','profile','implementation',
             'program_owner','program_unit','implementation_unit','implementation_campus',
             'designation','org_relation','taxonomy_version','taxonomy_category']),
       'active';

-- ============================================================
-- release tables
-- ============================================================
CREATE TABLE pub.release (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    scope_org_id uuid NOT NULL REFERENCES core.organization(id),
    channel text NOT NULL CHECK (length(btrim(channel)) > 0),
    release_key text NOT NULL CHECK (length(btrim(release_key)) > 0),
    manifest_digest char(64),
    source_bundle_digest char(64),
    supersedes_release_id uuid REFERENCES pub.release(id),
    status text NOT NULL DEFAULT 'draft' CHECK (status IN ('draft','validated','archived','retracted')),
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    validated_at timestamptz,
    created_by uuid NOT NULL REFERENCES gov.actor(id),
    UNIQUE (scope_org_id, channel, release_key),
    CHECK (status = 'draft' OR manifest_digest IS NOT NULL)
);

CREATE FUNCTION pub.release_insert_guard() RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    IF NEW.status <> 'draft' OR NEW.manifest_digest IS NOT NULL OR NEW.validated_at IS NOT NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'release_must_start_as_draft', ERRCODE = '23514';
    END IF;
    IF NEW.source_bundle_digest IS NOT NULL AND NEW.source_bundle_digest !~ '^[0-9a-f]{64}$' THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_digest', ERRCODE = '23514';
    END IF;
    RETURN NEW;
END $$;
CREATE FUNCTION pub.release_mutation_guard() RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION USING MESSAGE = 'release_immutable_delete', ERRCODE = '55000';
    END IF;
    IF (to_jsonb(OLD) - 'status' - 'manifest_digest' - 'validated_at')
       IS DISTINCT FROM (to_jsonb(NEW) - 'status' - 'manifest_digest' - 'validated_at') THEN
        RAISE EXCEPTION USING MESSAGE = 'release_immutable', ERRCODE = '55000';
    END IF;
    IF OLD.status = 'draft' AND NEW.status = 'validated' THEN
        IF NEW.manifest_digest IS NULL OR NEW.validated_at IS NULL THEN
            RAISE EXCEPTION USING MESSAGE = 'invalid_release_transition', ERRCODE = '23514';
        END IF;
        RETURN NEW;
    END IF;
    IF OLD.status = 'validated' AND NEW.status IN ('archived','retracted') THEN
        IF NEW.manifest_digest IS DISTINCT FROM OLD.manifest_digest OR NEW.validated_at IS DISTINCT FROM OLD.validated_at THEN
            RAISE EXCEPTION USING MESSAGE = 'release_immutable', ERRCODE = '55000';
        END IF;
        RETURN NEW;
    END IF;
    RAISE EXCEPTION USING MESSAGE = 'invalid_release_transition', ERRCODE = '23514';
END $$;
CREATE TRIGGER release_insert_guard BEFORE INSERT ON pub.release
    FOR EACH ROW EXECUTE FUNCTION pub.release_insert_guard();
CREATE TRIGGER release_mutation_guard BEFORE UPDATE OR DELETE ON pub.release
    FOR EACH ROW EXECUTE FUNCTION pub.release_mutation_guard();

CREATE TABLE pub.release_manifest_entry (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    release_id uuid NOT NULL REFERENCES pub.release(id),
    component_kind text NOT NULL CHECK (length(btrim(component_kind)) > 0),
    row_version_ref uuid NOT NULL,
    scope_org_id uuid NOT NULL REFERENCES core.organization(id),
    content_digest char(64) NOT NULL,
    entry_schema_version text NOT NULL DEFAULT '1',
    required boolean NOT NULL DEFAULT true,
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    UNIQUE (release_id, component_kind, row_version_ref)
);
CREATE TABLE pub.release_manifest_reference (
    entry_id uuid NOT NULL REFERENCES pub.release_manifest_entry(id),
    referenced_kind text NOT NULL,
    referenced_ref uuid NOT NULL,
    PRIMARY KEY (entry_id, referenced_kind, referenced_ref)
);

CREATE FUNCTION pub.manifest_entry_insert_guard() RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_status text;
BEGIN
    SELECT status INTO v_status FROM pub.release WHERE id = NEW.release_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'release_not_found', ERRCODE = '23503';
    END IF;
    IF v_status <> 'draft' THEN
        RAISE EXCEPTION USING MESSAGE = 'manifest_immutable', ERRCODE = '55000';
    END IF;
    IF NEW.content_digest !~ '^[0-9a-f]{64}$' THEN
        RAISE EXCEPTION USING MESSAGE = 'digest_mismatch', ERRCODE = '23514';
    END IF;
    RETURN NEW;
END $$;
CREATE FUNCTION pub.manifest_entry_mutation_guard() RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    RAISE EXCEPTION USING MESSAGE = 'manifest_immutable', ERRCODE = '55000';
END $$;
CREATE TRIGGER release_manifest_entry_insert_guard BEFORE INSERT ON pub.release_manifest_entry
    FOR EACH ROW EXECUTE FUNCTION pub.manifest_entry_insert_guard();
CREATE TRIGGER release_manifest_entry_mutation_guard BEFORE UPDATE OR DELETE ON pub.release_manifest_entry
    FOR EACH ROW EXECUTE FUNCTION pub.manifest_entry_mutation_guard();
CREATE TRIGGER release_manifest_reference_immutable BEFORE UPDATE OR DELETE ON pub.release_manifest_reference
    FOR EACH ROW EXECUTE FUNCTION prv.immutable_row();

CREATE TABLE pub.release_validation (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    release_id uuid NOT NULL REFERENCES pub.release(id),
    manifest_digest char(64) NOT NULL,
    validation_status text NOT NULL CHECK (validation_status IN ('passed','failed','revoked')),
    validator_version text NOT NULL,
    policy_key text NOT NULL,
    policy_version text NOT NULL,
    manifest_entry_count integer NOT NULL CHECK (manifest_entry_count >= 0),
    required_component_count integer NOT NULL CHECK (required_component_count >= 0),
    checks jsonb NOT NULL DEFAULT '[]',
    errors text[] NOT NULL DEFAULT '{}',
    validated_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    actor_id uuid NOT NULL REFERENCES gov.actor(id),
    decision_id uuid NOT NULL REFERENCES gov.editorial_decision(id),
    revoked_at timestamptz,
    supersedes_id uuid REFERENCES pub.release_validation(id),
    FOREIGN KEY (policy_key, policy_version) REFERENCES pub.publication_policy(policy_key, policy_version),
    CHECK ((validation_status = 'passed') = (cardinality(errors) = 0)),
    CHECK (validation_status <> 'revoked' OR revoked_at IS NOT NULL)
);
CREATE FUNCTION pub.release_validation_insert_guard() RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    IF NEW.manifest_digest !~ '^[0-9a-f]{64}$' THEN
        RAISE EXCEPTION USING MESSAGE = 'digest_mismatch', ERRCODE = '23514';
    END IF;
    IF NEW.validation_status <> 'passed' AND NEW.revoked_at IS NOT NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_validation_state', ERRCODE = '23514';
    END IF;
    RETURN NEW;
END $$;
CREATE FUNCTION pub.release_validation_mutation_guard() RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION USING MESSAGE = 'validation_immutable_delete', ERRCODE = '55000';
    END IF;
    IF (to_jsonb(OLD) - 'validation_status' - 'revoked_at')
       IS DISTINCT FROM (to_jsonb(NEW) - 'validation_status' - 'revoked_at') THEN
        RAISE EXCEPTION USING MESSAGE = 'validation_immutable', ERRCODE = '55000';
    END IF;
    IF NOT (OLD.validation_status = 'passed' AND OLD.revoked_at IS NULL
            AND NEW.validation_status = 'revoked' AND NEW.revoked_at IS NOT NULL) THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_validation_transition', ERRCODE = '23514';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER release_validation_insert_guard BEFORE INSERT ON pub.release_validation
    FOR EACH ROW EXECUTE FUNCTION pub.release_validation_insert_guard();
CREATE TRIGGER release_validation_mutation_guard BEFORE UPDATE OR DELETE ON pub.release_validation
    FOR EACH ROW EXECUTE FUNCTION pub.release_validation_mutation_guard();

CREATE TABLE pub.release_activation (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    release_id uuid NOT NULL REFERENCES pub.release(id),
    validation_id uuid NOT NULL REFERENCES pub.release_validation(id),
    channel text NOT NULL,
    scope_org_id uuid NOT NULL REFERENCES core.organization(id),
    activated_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    deactivated_at timestamptz,
    actor_id uuid NOT NULL REFERENCES gov.actor(id),
    reason text,
    status text NOT NULL DEFAULT 'active' CHECK (status IN ('active','completed','cancelled')),
    manifest_digest char(64) NOT NULL,
    previous_activation_id uuid REFERENCES pub.release_activation(id),
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    CHECK ((status = 'active') = (deactivated_at IS NULL)),
    CHECK (manifest_digest ~ '^[0-9a-f]{64}$')
);
CREATE UNIQUE INDEX release_activation_one_active
    ON pub.release_activation(channel, scope_org_id) WHERE status = 'active';
CREATE FUNCTION pub.release_activation_insert_guard() RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_val pub.release_validation%ROWTYPE;
    v_rel pub.release%ROWTYPE;
BEGIN
    SELECT * INTO v_val FROM pub.release_validation WHERE id = NEW.validation_id;
    IF NOT FOUND OR v_val.validation_status <> 'passed' OR v_val.revoked_at IS NOT NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'validation_missing', ERRCODE = '23514';
    END IF;
    SELECT * INTO v_rel FROM pub.release WHERE id = NEW.release_id;
    IF NOT FOUND OR v_rel.status <> 'validated' OR v_rel.scope_org_id <> NEW.scope_org_id
       OR v_rel.channel <> NEW.channel THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_release_state', ERRCODE = '23514';
    END IF;
    IF v_val.release_id <> NEW.release_id OR v_val.manifest_digest <> NEW.manifest_digest
       OR v_rel.manifest_digest <> NEW.manifest_digest THEN
        RAISE EXCEPTION USING MESSAGE = 'validation_manifest_mismatch', ERRCODE = '23514';
    END IF;
    RETURN NEW;
END $$;
CREATE FUNCTION pub.release_activation_mutation_guard() RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION USING MESSAGE = 'activation_immutable_delete', ERRCODE = '55000';
    END IF;
    IF (to_jsonb(OLD) - 'status' - 'deactivated_at') IS DISTINCT FROM (to_jsonb(NEW) - 'status' - 'deactivated_at') THEN
        RAISE EXCEPTION USING MESSAGE = 'activation_immutable', ERRCODE = '55000';
    END IF;
    IF NOT (OLD.status = 'active' AND OLD.deactivated_at IS NULL
            AND NEW.status IN ('completed','cancelled') AND NEW.deactivated_at IS NOT NULL) THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_activation_transition', ERRCODE = '23514';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER release_activation_insert_guard BEFORE INSERT ON pub.release_activation
    FOR EACH ROW EXECUTE FUNCTION pub.release_activation_insert_guard();
CREATE TRIGGER release_activation_mutation_guard BEFORE UPDATE OR DELETE ON pub.release_activation
    FOR EACH ROW EXECUTE FUNCTION pub.release_activation_mutation_guard();

CREATE TABLE pub.publication_event (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    release_id uuid REFERENCES pub.release(id),
    activation_id uuid REFERENCES pub.release_activation(id),
    channel text NOT NULL,
    scope_org_id uuid NOT NULL REFERENCES core.organization(id),
    event_type text NOT NULL CHECK (event_type IN ('published','retracted','rollback')),
    actor_id uuid NOT NULL REFERENCES gov.actor(id),
    decision_id uuid REFERENCES gov.editorial_decision(id),
    reason text,
    manifest_digest char(64) NOT NULL,
    occurred_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE TRIGGER publication_event_immutable BEFORE UPDATE OR DELETE ON pub.publication_event
    FOR EACH ROW EXECUTE FUNCTION prv.immutable_row();

CREATE TABLE pub.outbox_event (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    publication_event_id uuid NOT NULL REFERENCES pub.publication_event(id),
    topic text NOT NULL,
    payload jsonb NOT NULL,
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    processed_at timestamptz
);
CREATE TRIGGER outbox_event_immutable BEFORE UPDATE OR DELETE ON pub.outbox_event
    FOR EACH ROW EXECUTE FUNCTION prv.immutable_row();

-- ============================================================
-- canonical entry / reference / provenance helpers
-- ============================================================
CREATE FUNCTION pub.canonical_entry(p_kind text, p_ref uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_json jsonb;
BEGIN
    IF p_kind IN ('organization','external_organization','org_unit','campus','direction',
                  'education_standard','program','profile','implementation','taxonomy_version',
                  'taxonomy_category') THEN
        SELECT canonical_json INTO v_json FROM prv.version_catalog
         WHERE kind = p_kind AND version_id = p_ref;
        IF NOT FOUND THEN
            RAISE EXCEPTION USING MESSAGE = 'canonical_entry_missing', ERRCODE = '23503';
        END IF;
        RETURN v_json;
    END IF;
    IF p_kind = 'designation' THEN
        SELECT jsonb_build_object('version_id', d.id, 'entity_id', d.id,
            'organization_id', d.organization_id,
            'fields', jsonb_build_object('subject_kind', d.subject_kind, 'subject_id', d.subject_id,
                'designation_value', d.designation_value, 'designation_kind', d.designation_kind,
                'language', d.language, 'status', d.status, 'supersedes_id', d.supersedes_id),
            'valid_from', d.valid_from, 'valid_to', d.valid_to,
            'valid_from_open', d.valid_from_open, 'valid_to_open', d.valid_to_open,
            'recorded_at', d.recorded_at, 'supersedes_version_id', NULL::uuid)
          INTO v_json FROM core.entity_designation d WHERE d.id = p_ref;
    ELSIF p_kind = 'org_relation' THEN
        SELECT jsonb_build_object('version_id', r.id, 'entity_id', r.id,
            'organization_id', r.organization_id,
            'fields', jsonb_build_object('relation_kind', r.relation_kind, 'from_kind', r.from_kind,
                'from_id', r.from_id, 'to_kind', r.to_kind, 'to_id', r.to_id,
                'target_unknown', r.target_unknown, 'verification_status', r.verification_status,
                'note', r.note, 'retracted_at', r.retracted_at),
            'valid_from', r.valid_from, 'valid_to', r.valid_to,
            'valid_from_open', r.valid_from_open, 'valid_to_open', r.valid_to_open,
            'recorded_at', r.recorded_at, 'supersedes_version_id', r.supersedes_id)
          INTO v_json FROM core.org_relation r WHERE r.id = p_ref;
    ELSIF p_kind = 'joint_agreement' THEN
        SELECT jsonb_build_object('version_id', v.version_id, 'entity_id', v.entity_id,
            'agreement_id', v.entity_id, 'program_id', a.program_id,
            'organization_id', v.organization_id,
            'fields', jsonb_build_object('title', v.title, 'document_edition_id', v.document_edition_id,
                'status', v.status,
                'participants', COALESCE((SELECT jsonb_agg(jsonb_build_object(
                    'organization_id', p.participant_organization_id, 'role', p.role, 'access_scope', p.access_scope)
                    ORDER BY p.participant_organization_id, p.role)
                    FROM core.joint_agreement_participant p WHERE p.agreement_id = a.id), '[]'::jsonb)),
            'valid_from', v.valid_from, 'valid_to', v.valid_to,
            'valid_from_open', v.valid_from_open, 'valid_to_open', v.valid_to_open,
            'recorded_at', v.recorded_at, 'supersedes_version_id', v.supersedes_version_id)
          INTO v_json
          FROM core.joint_agreement_version v JOIN core.joint_agreement a ON a.id = v.entity_id
         WHERE v.version_id = p_ref;
    ELSIF p_kind = 'classifier_entry' THEN
        SELECT jsonb_build_object('version_id', c.id, 'entity_id', c.id,
            'organization_id', c.organization_id,
            'fields', jsonb_build_object('classifier_key', c.classifier_key,
                'classifier_version', c.classifier_version, 'code', c.code, 'name', c.name,
                'level_code', c.level_code, 'standard_id', c.standard_id),
            'valid_from', c.valid_from, 'valid_to', c.valid_to,
            'valid_from_open', c.valid_from_open, 'valid_to_open', c.valid_to_open,
            'recorded_at', c.recorded_at, 'supersedes_version_id', NULL::uuid)
          INTO v_json FROM prg.classifier_entry c WHERE c.id = p_ref;
    ELSIF p_kind = 'program_owner' THEN
        SELECT jsonb_build_object('version_id', o.id, 'entity_id', o.id,
            'organization_id', o.provenance_organization_id,
            'fields', jsonb_build_object('program_id', o.program_id,
                'owner_organization_id', o.organization_id, 'role', o.role),
            'valid_from', o.valid_from, 'valid_to', o.valid_to,
            'valid_from_open', o.valid_from_open, 'valid_to_open', o.valid_to_open,
            'recorded_at', o.recorded_at, 'supersedes_version_id', NULL::uuid)
          INTO v_json FROM prg.program_owner o WHERE o.id = p_ref;
    ELSIF p_kind = 'program_unit' THEN
        SELECT jsonb_build_object('version_id', u.id, 'entity_id', u.id,
            'organization_id', u.provenance_organization_id,
            'fields', jsonb_build_object('program_id', u.program_id, 'org_unit_id', u.org_unit_id,
                'relation_type', u.relation_type),
            'valid_from', u.valid_from, 'valid_to', u.valid_to,
            'valid_from_open', u.valid_from_open, 'valid_to_open', u.valid_to_open,
            'recorded_at', u.recorded_at, 'supersedes_version_id', NULL::uuid)
          INTO v_json FROM prg.program_unit u WHERE u.id = p_ref;
    ELSIF p_kind = 'implementation_unit' THEN
        SELECT jsonb_build_object('version_id', u.id, 'entity_id', u.id,
            'organization_id', u.provenance_organization_id,
            'fields', jsonb_build_object('implementation_id', u.implementation_id,
                'org_unit_id', u.org_unit_id, 'relation_type', u.relation_type),
            'valid_from', u.valid_from, 'valid_to', u.valid_to,
            'valid_from_open', u.valid_from_open, 'valid_to_open', u.valid_to_open,
            'recorded_at', u.recorded_at, 'supersedes_version_id', NULL::uuid)
          INTO v_json FROM prg.implementation_unit u WHERE u.id = p_ref;
    ELSIF p_kind = 'implementation_campus' THEN
        SELECT jsonb_build_object('version_id', c.id, 'entity_id', c.id,
            'organization_id', c.provenance_organization_id,
            'fields', jsonb_build_object('implementation_id', c.implementation_id,
                'campus_id', c.campus_id, 'relation_role', c.relation_role),
            'valid_from', c.valid_from, 'valid_to', c.valid_to,
            'valid_from_open', c.valid_from_open, 'valid_to_open', c.valid_to_open,
            'recorded_at', c.recorded_at, 'supersedes_version_id', NULL::uuid)
          INTO v_json FROM prg.implementation_campus c WHERE c.id = p_ref;
    ELSIF p_kind = 'implementation_participant' THEN
        SELECT jsonb_build_object('version_id', p.id, 'entity_id', p.id,
            'organization_id', p.provenance_organization_id,
            'fields', jsonb_build_object('implementation_id', p.implementation_id,
                'participant_organization_id', p.organization_id, 'role', p.role,
                'access_scope', p.access_scope),
            'valid_from', p.valid_from, 'valid_to', p.valid_to,
            'valid_from_open', p.valid_from_open, 'valid_to_open', p.valid_to_open,
            'recorded_at', p.recorded_at, 'supersedes_version_id', NULL::uuid)
          INTO v_json FROM prg.implementation_participant p WHERE p.id = p_ref;
    ELSIF p_kind = 'program_relation' THEN
        SELECT jsonb_build_object('version_id', r.id, 'entity_id', r.id,
            'organization_id', r.organization_id,
            'fields', jsonb_build_object('source_program_id', r.source_program_id,
                'target_program_id', r.target_program_id, 'relation_type', r.relation_type,
                'status', r.status, 'source_ref', r.source_ref),
            'valid_from', r.valid_from, 'valid_to', r.valid_to,
            'valid_from_open', r.valid_from_open, 'valid_to_open', r.valid_to_open,
            'recorded_at', r.recorded_at, 'supersedes_version_id', NULL::uuid)
          INTO v_json FROM prg.program_relation r WHERE r.id = p_ref;
    ELSE
        RAISE EXCEPTION USING MESSAGE = 'manifest_unknown_component', ERRCODE = '22023';
    END IF;
    IF v_json IS NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'canonical_entry_missing', ERRCODE = '23503';
    END IF;
    RETURN v_json;
END $$;

CREATE FUNCTION pub.entry_entity_id(p_kind text, p_ref uuid) RETURNS uuid
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_id uuid;
BEGIN
    IF p_kind IN ('organization','external_organization','org_unit','campus','direction',
                  'education_standard','program','profile','implementation','taxonomy_version',
                  'taxonomy_category') THEN
        SELECT entity_id INTO v_id FROM prv.version_catalog WHERE kind = p_kind AND version_id = p_ref;
    ELSIF p_kind IN ('designation','org_relation','program_owner','program_unit',
                     'implementation_unit','implementation_campus','implementation_participant',
                     'program_relation','classifier_entry') THEN
        v_id := p_ref;
    ELSIF p_kind = 'joint_agreement' THEN
        SELECT entity_id INTO v_id FROM core.joint_agreement_version WHERE version_id = p_ref;
    END IF;
    IF v_id IS NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'canonical_entry_missing', ERRCODE = '23503';
    END IF;
    RETURN v_id;
END $$;

CREATE FUNCTION pub.entry_provenance(p_kind text, p_ref uuid)
RETURNS TABLE(observation_id uuid, decision_id uuid)
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    IF p_kind IN ('organization','external_organization','org_unit','campus','direction',
                  'education_standard','program','profile','implementation','taxonomy_version',
                  'taxonomy_category') THEN
        RETURN QUERY SELECT vc.observation_id, vc.decision_id FROM prv.version_catalog vc
                     WHERE vc.kind = p_kind AND vc.version_id = p_ref;
    ELSIF p_kind = 'designation' THEN
        RETURN QUERY SELECT d.observation_id, d.decision_id FROM core.entity_designation d WHERE d.id = p_ref;
    ELSIF p_kind = 'org_relation' THEN
        RETURN QUERY SELECT r.observation_id, r.decision_id FROM core.org_relation r WHERE r.id = p_ref;
    ELSIF p_kind = 'joint_agreement' THEN
        RETURN QUERY SELECT v.observation_id, v.decision_id FROM core.joint_agreement_version v WHERE v.version_id = p_ref;
    ELSIF p_kind = 'classifier_entry' THEN
        RETURN QUERY SELECT c.observation_id, c.decision_id FROM prg.classifier_entry c WHERE c.id = p_ref;
    ELSIF p_kind = 'program_owner' THEN
        RETURN QUERY SELECT o.observation_id, o.decision_id FROM prg.program_owner o WHERE o.id = p_ref;
    ELSIF p_kind = 'program_unit' THEN
        RETURN QUERY SELECT u.observation_id, u.decision_id FROM prg.program_unit u WHERE u.id = p_ref;
    ELSIF p_kind = 'implementation_unit' THEN
        RETURN QUERY SELECT u.observation_id, u.decision_id FROM prg.implementation_unit u WHERE u.id = p_ref;
    ELSIF p_kind = 'implementation_campus' THEN
        RETURN QUERY SELECT c.observation_id, c.decision_id FROM prg.implementation_campus c WHERE c.id = p_ref;
    ELSIF p_kind = 'implementation_participant' THEN
        RETURN QUERY SELECT p.observation_id, p.decision_id FROM prg.implementation_participant p WHERE p.id = p_ref;
    ELSIF p_kind = 'program_relation' THEN
        RETURN QUERY SELECT r.observation_id, r.decision_id FROM prg.program_relation r WHERE r.id = p_ref;
    END IF;
END $$;

CREATE FUNCTION pub.entry_references(p_kind text, p_ref uuid)
RETURNS TABLE(ref_kind text, ref_id uuid)
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_entity uuid;
    v_row record;
    v_subject_kind text;
    v_subject_id uuid;
    v_agreement uuid;
BEGIN
    IF p_kind IN ('organization','external_organization','taxonomy_version','education_standard') THEN
        RETURN;
    ELSIF p_kind = 'campus' THEN
        SELECT organization_id INTO v_entity FROM prv.version_catalog WHERE kind='campus' AND version_id=p_ref;
        RETURN QUERY SELECT 'organization'::text, v_entity;
    ELSIF p_kind = 'org_unit' THEN
        SELECT organization_id INTO v_entity FROM prv.version_catalog WHERE kind='org_unit' AND version_id=p_ref;
        RETURN QUERY SELECT 'organization'::text, v_entity;
    ELSIF p_kind = 'direction' THEN
        SELECT organization_id AS organization_id,
               (canonical_json -> 'fields' ->> 'classifier_entry_id')::uuid AS classifier_entry_id
          INTO v_row FROM prv.version_catalog WHERE kind='direction' AND version_id=p_ref;
        RETURN QUERY SELECT 'organization'::text, v_row.organization_id;
        IF v_row.classifier_entry_id IS NOT NULL THEN
            RETURN QUERY SELECT 'classifier_entry'::text, v_row.classifier_entry_id;
        END IF;
    ELSIF p_kind = 'program' THEN
        SELECT d.direction_id INTO v_entity FROM prv.version_catalog vc
          JOIN prg.program d ON d.id = vc.entity_id
         WHERE vc.kind='program' AND vc.version_id=p_ref;
        RETURN QUERY SELECT 'direction'::text, v_entity;
    ELSIF p_kind = 'profile' THEN
        SELECT pr.program_id INTO v_entity FROM prv.version_catalog vc
          JOIN prg.profile pr ON pr.id = vc.entity_id
         WHERE vc.kind='profile' AND vc.version_id=p_ref;
        RETURN QUERY SELECT 'program'::text, v_entity;
    ELSIF p_kind = 'implementation' THEN
        SELECT canonical_json -> 'fields' AS fields INTO v_row FROM prv.version_catalog
         WHERE kind='implementation' AND version_id=p_ref;
        RETURN QUERY SELECT 'program'::text, (v_row.fields ->> 'program_id')::uuid;
        IF v_row.fields ->> 'profile_id' IS NOT NULL THEN
            RETURN QUERY SELECT 'profile'::text, (v_row.fields ->> 'profile_id')::uuid;
        END IF;
        IF v_row.fields ->> 'standard_id' IS NOT NULL THEN
            RETURN QUERY SELECT 'education_standard'::text, (v_row.fields ->> 'standard_id')::uuid;
        END IF;
        IF v_row.fields ->> 'joint_agreement_id' IS NOT NULL THEN
            RETURN QUERY SELECT 'joint_agreement'::text, (v_row.fields ->> 'joint_agreement_id')::uuid;
        END IF;
    ELSIF p_kind = 'taxonomy_category' THEN
        SELECT canonical_json -> 'fields' AS fields INTO v_row FROM prv.version_catalog
         WHERE kind='taxonomy_category' AND version_id=p_ref;
        RETURN QUERY SELECT 'taxonomy_version'::text, (v_row.fields ->> 'taxonomy_version_id')::uuid;
        IF v_row.fields ->> 'parent_category_id' IS NOT NULL THEN
            RETURN QUERY SELECT 'taxonomy_category'::text, (v_row.fields ->> 'parent_category_id')::uuid;
        END IF;
    ELSIF p_kind = 'designation' THEN
        SELECT subject_kind, subject_id INTO v_subject_kind, v_subject_id FROM core.entity_designation WHERE id=p_ref;
        IF v_subject_kind IN ('organization','org_unit','direction','program','profile','implementation','campus','external_organization') THEN
            RETURN QUERY SELECT v_subject_kind, v_subject_id;
        END IF;
    ELSIF p_kind = 'org_relation' THEN
        SELECT from_kind, from_id, to_kind, to_id INTO v_row FROM core.org_relation WHERE id=p_ref;
        RETURN QUERY SELECT v_row.from_kind, v_row.from_id;
        IF v_row.to_id IS NOT NULL THEN
            RETURN QUERY SELECT v_row.to_kind, v_row.to_id;
        END IF;
    ELSIF p_kind = 'program_owner' THEN
        SELECT program_id, organization_id INTO v_row FROM prg.program_owner WHERE id=p_ref;
        RETURN QUERY SELECT 'program'::text, v_row.program_id;
        RETURN QUERY SELECT 'organization'::text, v_row.organization_id;
    ELSIF p_kind = 'program_unit' THEN
        SELECT program_id, org_unit_id INTO v_row FROM prg.program_unit WHERE id=p_ref;
        RETURN QUERY SELECT 'program'::text, v_row.program_id;
        RETURN QUERY SELECT 'org_unit'::text, v_row.org_unit_id;
    ELSIF p_kind = 'implementation_unit' THEN
        SELECT implementation_id, org_unit_id INTO v_row FROM prg.implementation_unit WHERE id=p_ref;
        RETURN QUERY SELECT 'implementation'::text, v_row.implementation_id;
        RETURN QUERY SELECT 'org_unit'::text, v_row.org_unit_id;
    ELSIF p_kind = 'implementation_campus' THEN
        SELECT implementation_id, campus_id INTO v_row FROM prg.implementation_campus WHERE id=p_ref;
        RETURN QUERY SELECT 'implementation'::text, v_row.implementation_id;
        RETURN QUERY SELECT 'campus'::text, v_row.campus_id;
    ELSIF p_kind = 'implementation_participant' THEN
        SELECT implementation_id, organization_id INTO v_row FROM prg.implementation_participant WHERE id=p_ref;
        RETURN QUERY SELECT 'implementation'::text, v_row.implementation_id;
        RETURN QUERY SELECT 'organization'::text, v_row.organization_id;
    ELSIF p_kind = 'program_relation' THEN
        SELECT source_program_id, target_program_id INTO v_row FROM prg.program_relation WHERE id=p_ref;
        RETURN QUERY SELECT 'program'::text, v_row.source_program_id;
        RETURN QUERY SELECT 'program'::text, v_row.target_program_id;
    ELSIF p_kind = 'joint_agreement' THEN
        SELECT a.id, a.program_id INTO v_agreement, v_entity
          FROM core.joint_agreement_version v JOIN core.joint_agreement a ON a.id = v.entity_id
         WHERE v.version_id = p_ref;
        IF v_agreement IS NULL THEN
            RAISE EXCEPTION USING MESSAGE = 'canonical_entry_missing', ERRCODE = '23503';
        END IF;
        RETURN QUERY SELECT 'program'::text, v_entity;
        RETURN QUERY SELECT 'organization'::text, (SELECT organization_id FROM core.joint_agreement WHERE id = v_agreement);
        RETURN QUERY SELECT DISTINCT 'organization'::text, p.participant_organization_id
                      FROM core.joint_agreement_participant p WHERE p.agreement_id = v_agreement;
    ELSIF p_kind = 'classifier_entry' THEN
        SELECT standard_id INTO v_entity FROM prg.classifier_entry WHERE id=p_ref;
        IF v_entity IS NOT NULL THEN
            RETURN QUERY SELECT 'education_standard'::text, v_entity;
        END IF;
    ELSE
        RAISE EXCEPTION USING MESSAGE = 'manifest_unknown_component', ERRCODE = '22023';
    END IF;
END $$;

CREATE FUNCTION pub.compute_manifest_digest(p_release_id uuid) RETURNS char(64)
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT prv.json_digest(jsonb_build_object('entries', COALESCE(jsonb_agg(
        jsonb_build_object(
            'kind', e.component_kind, 'ref', e.row_version_ref, 'scope', e.scope_org_id,
            'digest', e.content_digest, 'schema', e.entry_schema_version, 'required', e.required,
            'references', COALESCE((SELECT jsonb_agg(jsonb_build_object(
                    'kind', r.referenced_kind, 'ref', r.referenced_ref)
                    ORDER BY r.referenced_kind, r.referenced_ref)
                FROM pub.release_manifest_reference r WHERE r.entry_id = e.id), '[]'::jsonb))
        ORDER BY e.component_kind, e.row_version_ref), '[]'::jsonb)))
      FROM pub.release_manifest_entry e
     WHERE e.release_id = p_release_id
$$;

CREATE FUNCTION pub.release_required_orgs(p_release_id uuid) RETURNS uuid[]
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_orgs uuid[];
    v_seed uuid;
BEGIN
    SELECT scope_org_id INTO v_seed FROM pub.release WHERE id = p_release_id;
    IF v_seed IS NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'release_not_found', ERRCODE = '23503';
    END IF;
    WITH orgs AS (
        SELECT v_seed AS organization_id
        UNION
        SELECT po.organization_id
          FROM pub.release_manifest_entry e
          JOIN prv.version_catalog vc ON vc.kind = e.component_kind AND vc.version_id = e.row_version_ref
          JOIN prg.program_owner po ON po.program_id = vc.entity_id
         WHERE e.release_id = p_release_id AND e.component_kind = 'program'
        UNION
        SELECT ip.organization_id
          FROM pub.release_manifest_entry e
          JOIN prv.version_catalog vc ON vc.kind = e.component_kind AND vc.version_id = e.row_version_ref
          JOIN prg.implementation_participant ip ON ip.implementation_id = vc.entity_id
         WHERE e.release_id = p_release_id AND e.component_kind = 'implementation'
        UNION
        SELECT ja.organization_id
          FROM pub.release_manifest_entry e
          JOIN core.joint_agreement_version v ON v.version_id = e.row_version_ref
          JOIN core.joint_agreement ja ON ja.id = v.entity_id
         WHERE e.release_id = p_release_id AND e.component_kind = 'joint_agreement'
        UNION
        SELECT jp.participant_organization_id
          FROM pub.release_manifest_entry e
          JOIN core.joint_agreement_version v ON v.version_id = e.row_version_ref
          JOIN core.joint_agreement_participant jp ON jp.agreement_id = v.entity_id
         WHERE e.release_id = p_release_id AND e.component_kind = 'joint_agreement'
    )
    SELECT array_agg(DISTINCT organization_id ORDER BY organization_id) INTO v_orgs FROM orgs;
    RETURN COALESCE(v_orgs, ARRAY[v_seed]);
END $$;

CREATE FUNCTION pub._collect_manifest_errors(
    p_release_id uuid, p_policy_key text, p_policy_version text, p_val_release_org uuid
) RETURNS text[]
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_errors text[] := '{}';
    v_policy pub.publication_policy%ROWTYPE;
    v_entry record;
    v_ref record;
    v_actual jsonb;
    v_actual_digest char(64);
    v_ref_count int;
    v_missing text;
    v_refs jsonb;
    v_computed jsonb;
    v_manifest_map jsonb := '{}'::jsonb;
    v_key text;
BEGIN
    SELECT * INTO v_policy FROM pub.publication_policy
     WHERE policy_key = p_policy_key AND policy_version = p_policy_version;
    IF NOT FOUND OR v_policy.status <> 'active' THEN
        RETURN array_append(v_errors, 'policy_missing_or_inactive');
    END IF;
    IF v_policy.sealed_digest <> pub.compute_policy_digest(v_policy.policy_key, v_policy.policy_version,
            v_policy.channel, v_policy.validator_version, v_policy.required_components) THEN
        v_errors := array_append(v_errors, 'policy_integrity_mismatch');
    END IF;
    IF v_policy.channel <> (SELECT channel FROM pub.release WHERE id = p_release_id) THEN
        v_errors := array_append(v_errors, 'policy_channel_mismatch');
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pub.release_manifest_entry WHERE release_id = p_release_id) THEN
        v_errors := array_append(v_errors, 'manifest_empty');
        RETURN v_errors;
    END IF;
    -- Precompute per-entry canonical JSON/digest/references and the manifest entity map once.
    FOR v_entry IN
        SELECT * FROM pub.release_manifest_entry WHERE release_id = p_release_id ORDER BY component_kind, row_version_ref
    LOOP
        BEGIN
            v_actual := pub.canonical_entry(v_entry.component_kind, v_entry.row_version_ref);
            v_actual_digest := prv.json_digest(v_actual);
        EXCEPTION WHEN OTHERS THEN
            v_errors := array_append(v_errors, 'manifest_unknown_or_missing_entry:' || v_entry.component_kind || ':' || v_entry.row_version_ref::text);
            CONTINUE;
        END;
        v_key := v_entry.component_kind || '|' || (v_actual ->> 'entity_id');
        v_manifest_map := jsonb_set(v_manifest_map, ARRAY[v_key],
            to_jsonb(COALESCE((v_manifest_map ->> v_key)::int, 0) + 1), true);
        IF v_actual_digest IS DISTINCT FROM v_entry.content_digest THEN
            v_errors := array_append(v_errors, 'entry_digest_mismatch:' || v_entry.component_kind || ':' || v_entry.row_version_ref::text);
        END IF;
        SELECT COALESCE(jsonb_agg(jsonb_build_object('kind', r.referenced_kind, 'ref', r.referenced_ref)
                ORDER BY r.referenced_kind, r.referenced_ref), '[]'::jsonb)
          INTO v_refs
          FROM pub.release_manifest_reference r WHERE r.entry_id = v_entry.id;
        SELECT COALESCE(jsonb_agg(jsonb_build_object('kind', x.ref_kind, 'ref', x.ref_id)
                ORDER BY x.ref_kind, x.ref_id), '[]'::jsonb)
          INTO v_computed
          FROM pub.entry_references(v_entry.component_kind, v_entry.row_version_ref) x;
        IF v_refs IS DISTINCT FROM v_computed THEN
            v_errors := array_append(v_errors, 'manifest_reference_mismatch:' || v_entry.component_kind || ':' || v_entry.row_version_ref::text);
        END IF;
    END LOOP;
    -- Reference closure against the precomputed manifest entity map.
    FOR v_entry IN
        SELECT * FROM pub.release_manifest_entry WHERE release_id = p_release_id ORDER BY component_kind, row_version_ref
    LOOP
        FOR v_ref IN SELECT ref_kind, ref_id FROM pub.entry_references(v_entry.component_kind, v_entry.row_version_ref) LOOP
            v_key := v_ref.ref_kind || '|' || v_ref.ref_id::text;
            v_ref_count := COALESCE((v_manifest_map ->> v_key)::int, 0);
            IF v_ref_count = 0 THEN
                v_errors := array_append(v_errors, 'manifest_reference_not_closed:' || v_entry.component_kind || ':' || v_entry.row_version_ref::text
                    || '->' || v_ref.ref_kind || ':' || v_ref.ref_id::text);
            ELSIF v_ref_count > 1 THEN
                v_errors := array_append(v_errors, 'manifest_ambiguous_reference:' || v_entry.component_kind || ':' || v_entry.row_version_ref::text
                    || '->' || v_ref.ref_kind || ':' || v_ref.ref_id::text);
            END IF;
        END LOOP;
    END LOOP;
    FOREACH v_missing IN ARRAY v_policy.required_components LOOP
        IF NOT EXISTS (SELECT 1 FROM pub.release_manifest_entry
                       WHERE release_id = p_release_id AND component_kind = v_missing) THEN
            v_errors := array_append(v_errors, 'manifest_incomplete:' || v_missing);
        END IF;
    END LOOP;
    RETURN v_errors;
END $$;

CREATE FUNCTION pub._collect_provenance_errors(p_release_id uuid) RETURNS text[]
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_errors text[] := '{}';
    v_entry record;
    v_prov record;
BEGIN
    FOR v_entry IN SELECT * FROM pub.release_manifest_entry WHERE release_id = p_release_id LOOP
        SELECT * INTO v_prov FROM pub.entry_provenance(v_entry.component_kind, v_entry.row_version_ref);
        IF NOT FOUND OR v_prov.observation_id IS NULL OR v_prov.decision_id IS NULL THEN
            v_errors := array_append(v_errors, 'entry_missing_provenance:' || v_entry.component_kind || ':' || v_entry.row_version_ref::text);
            CONTINUE;
        END IF;
        IF NOT EXISTS (
            SELECT 1 FROM prv.observation o
            JOIN prv.source_artifact a ON a.id = o.artifact_id
            JOIN prv.source s ON s.id = a.source_id
            WHERE o.id = v_prov.observation_id AND o.extraction_status = 'ok'
        ) THEN
            v_errors := array_append(v_errors, 'entry_provenance_chain_broken:' || v_entry.component_kind || ':' || v_entry.row_version_ref::text);
        END IF;
        IF NOT EXISTS (
            SELECT 1 FROM gov.editorial_decision d WHERE d.id = v_prov.decision_id
              AND d.status = 'effective' AND length(btrim(d.rationale)) > 0
        ) THEN
            v_errors := array_append(v_errors, 'entry_decision_invalid:' || v_entry.component_kind || ':' || v_entry.row_version_ref::text);
        END IF;
    END LOOP;
    RETURN v_errors;
END $$;

-- ============================================================
-- release operations
-- ============================================================
CREATE FUNCTION pub.create_release(
    p_token text, p_organization_id uuid, p_channel text, p_release_key text,
    p_source_bundle_digest text DEFAULT NULL, p_supersedes_release_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'pub.create_release:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_actor uuid;
    v_id uuid;
BEGIN
    v_actor := gov.require_permission(p_token, 'edit', p_organization_id, 'publication',
        'release', p_release_key, 'not_applicable', 'canonical');
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'channel', p_channel,
            'key', p_release_key, 'bundle', p_source_bundle_digest, 'sup', p_supersedes_release_id));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN (v_stored ->> 'id')::uuid; END IF;
    END IF;
    INSERT INTO pub.release(scope_org_id, channel, release_key, source_bundle_digest,
        supersedes_release_id, created_by)
    VALUES (p_organization_id, p_channel, p_release_key, p_source_bundle_digest,
        p_supersedes_release_id, v_actor)
    RETURNING id INTO v_id;
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, jsonb_build_object('id', v_id));
    END IF;
    RETURN v_id;
END $$;

CREATE FUNCTION pub.add_release_entry(
    p_token text, p_release_id uuid, p_component_kind text, p_row_version_ref uuid
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_release pub.release%ROWTYPE;
    v_entry uuid;
    v_digest char(64);
    v_existing char(64);
    v_ref record;
BEGIN
    SELECT * INTO v_release FROM pub.release WHERE id = p_release_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'release_not_found', ERRCODE = '23503';
    END IF;
    PERFORM gov.require_permission(p_token, 'edit', v_release.scope_org_id, 'publication',
        'release', p_release_id::text, v_release.release_key, 'canonical');
    IF v_release.status <> 'draft' THEN
        RAISE EXCEPTION USING MESSAGE = 'release_immutable', ERRCODE = '55000';
    END IF;
    v_digest := prv.json_digest(pub.canonical_entry(p_component_kind, p_row_version_ref));
    SELECT id, content_digest INTO v_entry, v_existing FROM pub.release_manifest_entry
     WHERE release_id = p_release_id AND component_kind = p_component_kind
       AND row_version_ref = p_row_version_ref;
    IF FOUND THEN
        IF v_existing <> v_digest THEN
            RAISE EXCEPTION USING MESSAGE = 'entry_digest_mismatch', ERRCODE = '23514';
        END IF;
        RETURN v_entry;
    END IF;
    INSERT INTO pub.release_manifest_entry(release_id, component_kind, row_version_ref,
        scope_org_id, content_digest, entry_schema_version, required)
    VALUES (p_release_id, p_component_kind, p_row_version_ref, v_release.scope_org_id,
        v_digest, '1', true)
    RETURNING id INTO v_entry;
    FOR v_ref IN SELECT ref_kind, ref_id FROM pub.entry_references(p_component_kind, p_row_version_ref) LOOP
        INSERT INTO pub.release_manifest_reference(entry_id, referenced_kind, referenced_ref)
        VALUES (v_entry, v_ref.ref_kind, v_ref.ref_id)
        ON CONFLICT DO NOTHING;
    END LOOP;
    RETURN v_entry;
END $$;

CREATE FUNCTION pub.validate_release(
    p_token text, p_release_id uuid, p_policy_key text, p_policy_version text,
    p_decision_id uuid, p_idempotency_key text DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text;
    v_digest char(64);
    v_stored jsonb;
    v_release pub.release%ROWTYPE;
    v_policy pub.publication_policy%ROWTYPE;
    v_actor uuid;
    v_errors text[] := '{}';
    v_manifest_digest char(64);
    v_entry_count int;
    v_required_count int;
    v_validation uuid;
    v_checks jsonb;
    v_result jsonb;
    v_err text;
BEGIN
    SELECT * INTO v_release FROM pub.release WHERE id = p_release_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'release_not_found', ERRCODE = '23503';
    END IF;
    v_actor := gov.require_permission(p_token, 'decide', v_release.scope_org_id, 'publication',
        'release', p_release_id::text, v_release.release_key, 'canonical');
    IF NOT EXISTS (SELECT 1 FROM gov.editorial_decision d
                   WHERE d.id = p_decision_id AND d.organization_id = v_release.scope_org_id
                     AND d.status = 'effective'
                     AND d.decision_kind IN ('accept','publish','correct','other')) THEN
        RAISE EXCEPTION USING MESSAGE = 'missing_decision', ERRCODE = '23503';
    END IF;
    v_scope := 'pub.validate_release:' || v_release.scope_org_id::text;
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('release', p_release_id,
            'policy', p_policy_key, 'pv', p_policy_version, 'dec', p_decision_id));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    PERFORM pg_advisory_xact_lock(hashtextextended('pub:release:' || p_release_id::text, 0));
    SELECT * INTO v_release FROM pub.release WHERE id = p_release_id FOR UPDATE;
    IF v_release.status <> 'draft' THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_release_transition', ERRCODE = '23514';
    END IF;
    SELECT * INTO v_policy FROM pub.publication_policy
     WHERE policy_key = p_policy_key AND policy_version = p_policy_version;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'policy_missing_or_inactive', ERRCODE = '23503';
    END IF;
    v_manifest_digest := pub.compute_manifest_digest(p_release_id);
    SELECT count(*), count(*) FILTER (WHERE required) INTO v_entry_count, v_required_count
      FROM pub.release_manifest_entry WHERE release_id = p_release_id;
    v_errors := pub._collect_manifest_errors(p_release_id, p_policy_key, p_policy_version, v_release.scope_org_id);
    v_errors := v_errors || pub._collect_provenance_errors(p_release_id);
    v_checks := jsonb_build_array(
        jsonb_build_object('check','policy_digest','ok', NOT ('policy_integrity_mismatch' = ANY(v_errors))),
        jsonb_build_object('check','manifest_digest','digest',v_manifest_digest),
        jsonb_build_object('check','entries','count',v_entry_count),
        jsonb_build_object('check','required_components','count',v_required_count,
            'policy_required', v_policy.required_components),
        jsonb_build_object('check','reference_closure','ok', NOT EXISTS (
            SELECT 1 FROM unnest(v_errors) e WHERE e LIKE 'manifest_reference%' OR e LIKE 'manifest_ambiguous%')),
        jsonb_build_object('check','provenance','ok', NOT EXISTS (
            SELECT 1 FROM unnest(v_errors) e WHERE e LIKE 'entry_%')),
        jsonb_build_object('check','entry_digests','ok', NOT EXISTS (
            SELECT 1 FROM unnest(v_errors) e WHERE e LIKE 'entry_digest_mismatch:%')));
    IF cardinality(v_errors) = 0 THEN
        UPDATE pub.release SET status = 'validated', manifest_digest = v_manifest_digest,
            validated_at = clock_timestamp()
         WHERE id = p_release_id;
        INSERT INTO pub.release_validation(release_id, manifest_digest, validation_status,
            validator_version, policy_key, policy_version, manifest_entry_count,
            required_component_count, checks, errors, actor_id, decision_id)
        VALUES (p_release_id, v_manifest_digest, 'passed', v_policy.validator_version,
            p_policy_key, p_policy_version, v_entry_count, v_required_count, v_checks, '{}',
            v_actor, p_decision_id)
        RETURNING id INTO v_validation;
        v_result := jsonb_build_object('status','passed','validation_id',v_validation,
            'manifest_digest',v_manifest_digest,'entry_count',v_entry_count,'errors','[]'::jsonb);
    ELSE
        INSERT INTO pub.release_validation(release_id, manifest_digest, validation_status,
            validator_version, policy_key, policy_version, manifest_entry_count,
            required_component_count, checks, errors, actor_id, decision_id)
        VALUES (p_release_id, v_manifest_digest, 'failed', v_policy.validator_version,
            p_policy_key, p_policy_version, v_entry_count, v_required_count, v_checks, v_errors,
            v_actor, p_decision_id)
        RETURNING id INTO v_validation;
        v_result := jsonb_build_object('status','failed','validation_id',v_validation,
            'manifest_digest',v_manifest_digest,'entry_count',v_entry_count,
            'errors',to_jsonb(v_errors));
    END IF;
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;

CREATE FUNCTION pub.activate_release(
    p_token text, p_release_id uuid, p_reason text DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_release pub.release%ROWTYPE;
    v_validation pub.release_validation%ROWTYPE;
    v_actor uuid;
    v_orgs uuid[];
    v_scope text;
    v_digest char(64);
    v_stored jsonb;
    v_prev record;
    v_activation uuid;
    v_event uuid;
    v_errors text[];
    v_digest_check char(64);
    v_result jsonb;
    v_now timestamptz := clock_timestamp();
BEGIN
    SELECT * INTO v_release FROM pub.release WHERE id = p_release_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'release_not_found', ERRCODE = '23503';
    END IF;
    v_orgs := pub.release_required_orgs(p_release_id);
    v_actor := gov.authorize_joint(p_token, 'publish', v_orgs, 'publication',
        'release', p_release_id::text, v_release.release_key, 'published');
    v_scope := 'pub.activate_release:' || p_release_id::text;
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('release', p_release_id, 'reason', p_reason));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    PERFORM pg_advisory_xact_lock(hashtextextended('pub:activate:' || v_release.channel || ':' || v_release.scope_org_id::text, 0));
    SELECT * INTO v_release FROM pub.release WHERE id = p_release_id FOR UPDATE;
    IF v_release.status <> 'validated' THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_release_state', ERRCODE = '23514';
    END IF;
    SELECT * INTO v_validation FROM pub.release_validation
     WHERE release_id = p_release_id AND validation_status = 'passed' AND revoked_at IS NULL
       AND manifest_digest = v_release.manifest_digest
     ORDER BY validated_at DESC, id DESC LIMIT 1;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'validation_missing', ERRCODE = '23514';
    END IF;
    v_digest_check := pub.compute_manifest_digest(p_release_id);
    IF v_digest_check <> v_release.manifest_digest THEN
        RAISE EXCEPTION USING MESSAGE = 'digest_mismatch', ERRCODE = '23514';
    END IF;
    v_errors := pub._collect_manifest_errors(p_release_id, v_validation.policy_key,
        v_validation.policy_version, v_release.scope_org_id);
    v_errors := v_errors || pub._collect_provenance_errors(p_release_id);
    IF cardinality(v_errors) > 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'validation_superseded', DETAIL = array_to_string(v_errors, '; '), ERRCODE = '23514';
    END IF;
    SELECT * INTO v_prev FROM pub.release_activation
     WHERE channel = v_release.channel AND scope_org_id = v_release.scope_org_id AND status = 'active'
     FOR UPDATE;
    IF FOUND THEN
        UPDATE pub.release_activation
           SET status = 'completed', deactivated_at = v_now
         WHERE id = v_prev.id;
    END IF;
    INSERT INTO pub.release_activation(release_id, validation_id, channel, scope_org_id,
        activated_at, actor_id, reason, status, manifest_digest, previous_activation_id)
    VALUES (p_release_id, v_validation.id, v_release.channel, v_release.scope_org_id,
        v_now, v_actor, p_reason, 'active', v_release.manifest_digest,
        CASE WHEN v_prev.id IS NOT NULL THEN v_prev.id ELSE NULL END)
    RETURNING id INTO v_activation;
    INSERT INTO pub.publication_event(release_id, activation_id, channel, scope_org_id,
        event_type, actor_id, decision_id, reason, manifest_digest)
    VALUES (p_release_id, v_activation, v_release.channel, v_release.scope_org_id,
        'published', v_actor, v_validation.decision_id, p_reason, v_release.manifest_digest)
    RETURNING id INTO v_event;
    INSERT INTO pub.outbox_event(publication_event_id, topic, payload)
    VALUES (v_event, 'academic.release.activated',
        jsonb_build_object('release_id', p_release_id, 'activation_id', v_activation,
            'channel', v_release.channel, 'scope_org_id', v_release.scope_org_id,
            'manifest_digest', v_release.manifest_digest, 'release_key', v_release.release_key));
    v_result := jsonb_build_object('activation_id', v_activation, 'release_id', p_release_id,
        'manifest_digest', v_release.manifest_digest, 'validation_id', v_validation.id,
        'release_key', v_release.release_key, 'previous_activation_id', v_prev.id);
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;

CREATE FUNCTION pub.retract_release(
    p_token text, p_release_id uuid, p_reason text, p_decision_id uuid,
    p_idempotency_key text DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_release pub.release%ROWTYPE;
    v_actor uuid;
    v_orgs uuid[];
    v_scope text;
    v_digest char(64);
    v_stored jsonb;
    v_act record;
    v_event uuid;
    v_now timestamptz := clock_timestamp();
    v_result jsonb;
BEGIN
    SELECT * INTO v_release FROM pub.release WHERE id = p_release_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'release_not_found', ERRCODE = '23503';
    END IF;
    v_orgs := pub.release_required_orgs(p_release_id);
    v_actor := gov.authorize_joint(p_token, 'publish', v_orgs, 'publication',
        'release', p_release_id::text, v_release.release_key, 'published');
    IF p_reason IS NULL OR btrim(p_reason) = '' THEN
        RAISE EXCEPTION USING MESSAGE = 'missing_reason', ERRCODE = '23514';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM gov.editorial_decision d
                   WHERE d.id = p_decision_id AND d.organization_id = v_release.scope_org_id
                     AND d.status = 'effective' AND d.decision_kind = 'retract') THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_decision', ERRCODE = '23503';
    END IF;
    v_scope := 'pub.retract_release:' || p_release_id::text;
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('release', p_release_id,
            'reason', p_reason, 'dec', p_decision_id));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    PERFORM pg_advisory_xact_lock(hashtextextended('pub:activate:' || v_release.channel || ':' || v_release.scope_org_id::text, 0));
    SELECT * INTO v_release FROM pub.release WHERE id = p_release_id FOR UPDATE;
    SELECT * INTO v_act FROM pub.release_activation
     WHERE release_id = p_release_id AND status = 'active' AND channel = v_release.channel
       AND scope_org_id = v_release.scope_org_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'release_not_active', ERRCODE = '23514';
    END IF;
    UPDATE pub.release_activation SET status = 'cancelled', deactivated_at = v_now WHERE id = v_act.id;
    UPDATE pub.release SET status = 'retracted' WHERE id = p_release_id;
    INSERT INTO pub.publication_event(release_id, activation_id, channel, scope_org_id,
        event_type, actor_id, decision_id, reason, manifest_digest)
    VALUES (p_release_id, v_act.id, v_release.channel, v_release.scope_org_id,
        'retracted', v_actor, p_decision_id, p_reason, v_release.manifest_digest)
    RETURNING id INTO v_event;
    INSERT INTO pub.outbox_event(publication_event_id, topic, payload)
    VALUES (v_event, 'academic.release.retracted',
        jsonb_build_object('release_id', p_release_id, 'activation_id', v_act.id,
            'channel', v_release.channel, 'scope_org_id', v_release.scope_org_id,
            'manifest_digest', v_release.manifest_digest, 'reason', p_reason));
    v_result := jsonb_build_object('release_id', p_release_id, 'activation_id', v_act.id,
        'status', 'retracted');
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;

CREATE FUNCTION pub._release_payload(p_release_id uuid) RETURNS jsonb
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT jsonb_build_object(
        'id', r.id, 'scope_org_id', r.scope_org_id, 'channel', r.channel,
        'release_key', r.release_key, 'status', r.status,
        'manifest_digest', r.manifest_digest,
        'source_bundle_digest', r.source_bundle_digest,
        'created_at', r.created_at, 'validated_at', r.validated_at,
        'entries', COALESCE((
            SELECT jsonb_agg(jsonb_build_object(
                'component_kind', e.component_kind, 'row_version_ref', e.row_version_ref,
                'entity_id', (c.canonical ->> 'entity_id')::uuid,
                'content_digest', e.content_digest,
                'canonical', c.canonical)
                ORDER BY e.component_kind, e.row_version_ref)
            FROM pub.release_manifest_entry e
            CROSS JOIN LATERAL (SELECT pub.canonical_entry(e.component_kind, e.row_version_ref) AS canonical) c
            WHERE e.release_id = r.id), '[]'::jsonb))
      FROM pub.release r WHERE r.id = p_release_id
$$;

CREATE FUNCTION pub.verify_release(p_token text, p_release_id uuid) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_release pub.release%ROWTYPE;
    v_validation pub.release_validation%ROWTYPE;
    v_errors text[];
    v_digest char(64);
    v_count int;
BEGIN
    SELECT * INTO v_release FROM pub.release WHERE id = p_release_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'release_not_found', ERRCODE = '23503';
    END IF;
    PERFORM gov.authorize_joint(p_token, 'read', pub.release_required_orgs(p_release_id), 'publication',
        'release', p_release_id::text, v_release.release_key, 'published');
    SELECT * INTO v_validation FROM pub.release_validation
     WHERE release_id = p_release_id AND validation_status = 'passed'
     ORDER BY validated_at DESC, id DESC LIMIT 1;
    IF NOT FOUND THEN
        RETURN jsonb_build_object('valid', false, 'errors', jsonb_build_array('validation_missing'));
    END IF;
    v_digest := pub.compute_manifest_digest(p_release_id);
    v_errors := pub._collect_manifest_errors(p_release_id, v_validation.policy_key,
        v_validation.policy_version, v_release.scope_org_id);
    v_errors := v_errors || pub._collect_provenance_errors(p_release_id);
    IF v_release.manifest_digest <> v_digest THEN
        v_errors := array_append(v_errors, 'manifest_digest_mismatch');
    END IF;
    SELECT count(*) INTO v_count FROM pub.release_manifest_entry WHERE release_id = p_release_id;
    RETURN jsonb_build_object('valid', cardinality(v_errors) = 0,
        'manifest_digest', v_digest, 'entries_checked', v_count,
        'errors', to_jsonb(v_errors), 'status', v_release.status,
        'entry_count', v_count);
END $$;

CREATE FUNCTION pub.read_release(p_token text, p_release_id uuid) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_release pub.release%ROWTYPE;
BEGIN
    SELECT * INTO v_release FROM pub.release WHERE id = p_release_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'release_not_found', ERRCODE = '23503';
    END IF;
    PERFORM gov.authorize_joint(p_token, 'read', pub.release_required_orgs(p_release_id), 'publication',
        'release', p_release_id::text, v_release.release_key, 'published');
    IF v_release.status = 'draft' THEN
        RAISE EXCEPTION USING MESSAGE = 'release_not_published', ERRCODE = '23514';
    END IF;
    RETURN pub._release_payload(p_release_id);
END $$;

CREATE FUNCTION pub.read_active_release(
    p_token text, p_organization_id uuid, p_channel text
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_act pub.release_activation%ROWTYPE;
    v_payload jsonb;
BEGIN
    SELECT * INTO v_act FROM pub.release_activation
     WHERE channel = p_channel AND scope_org_id = p_organization_id AND status = 'active';
    IF NOT FOUND THEN
        PERFORM gov.require_permission(p_token, 'read', p_organization_id, 'publication',
            'release', 'active', p_channel, 'published');
        RETURN jsonb_build_object('status', 'no_active_release');
    END IF;
    v_payload := pub.read_release(p_token, v_act.release_id);
    RETURN v_payload || jsonb_build_object('active_activation_id', v_act.id,
        'activated_at', v_act.activated_at, 'activation_status', v_act.status);
END $$;

CREATE FUNCTION pub.read_release_at(
    p_token text, p_organization_id uuid, p_channel text, p_at timestamptz
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_act pub.release_activation%ROWTYPE;
    v_payload jsonb;
BEGIN
    IF p_at IS NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'missing_time', ERRCODE = '22023';
    END IF;
    SELECT * INTO v_act FROM pub.release_activation
     WHERE channel = p_channel AND scope_org_id = p_organization_id
       AND activated_at <= p_at AND (deactivated_at IS NULL OR p_at < deactivated_at)
     ORDER BY activated_at DESC, id DESC LIMIT 1;
    IF NOT FOUND THEN
        PERFORM gov.require_permission(p_token, 'read', p_organization_id, 'publication',
            'release', 'historical', p_channel, 'published');
        RETURN jsonb_build_object('status', 'no_active_release_at_time', 'as_of', p_at);
    END IF;
    v_payload := pub.read_release(p_token, v_act.release_id);
    RETURN v_payload || jsonb_build_object('activation_id', v_act.id,
        'activated_at', v_act.activated_at, 'deactivated_at', v_act.deactivated_at,
        'as_of', p_at);
END $$;

CREATE FUNCTION prg.read_joint_implementation(
    p_token text, p_implementation_id uuid
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_program uuid;
    v_orgs uuid[];
    v_payload jsonb;
BEGIN
    SELECT program_id INTO v_program FROM prg.implementation WHERE id = p_implementation_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'implementation_not_found', ERRCODE = '23503';
    END IF;
    SELECT array_agg(DISTINCT x) INTO v_orgs FROM (
        SELECT organization_id x FROM prg.program_owner WHERE program_id = v_program
        UNION
        SELECT organization_id FROM prg.implementation_participant WHERE implementation_id = p_implementation_id
        UNION
        SELECT organization_id FROM prg.implementation_version WHERE entity_id = p_implementation_id
    ) s;
    IF v_orgs IS NULL OR cardinality(v_orgs) = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'missing_organization_scope', ERRCODE = '42501';
    END IF;
    PERFORM gov.authorize_joint(p_token, 'read', v_orgs, 'academic',
        'implementation', p_implementation_id::text, 'not_applicable', 'canonical');
    SELECT jsonb_build_object(
        'implementation_id', i.id, 'program_id', i.program_id,
        'organizations', to_jsonb(v_orgs),
        'versions', COALESCE((SELECT jsonb_agg(jsonb_build_object(
            'version_id', v.version_id, 'admission_year', v.admission_year,
            'study_form', v.study_form, 'study_form_status', v.study_form_status,
            'language', v.language, 'language_status', v.language_status,
            'campus_state', v.campus_state, 'standard_state', v.standard_state,
            'joint_agreement_id', v.joint_agreement_id)
            ORDER BY v.recorded_at DESC)
            FROM prg.implementation_version v WHERE v.entity_id = i.id), '[]'::jsonb),
        'participants', COALESCE((SELECT jsonb_agg(jsonb_build_object(
            'organization_id', p.organization_id, 'role', p.role, 'access_scope', p.access_scope)
            ORDER BY p.organization_id, p.role)
            FROM prg.implementation_participant p WHERE p.implementation_id = i.id), '[]'::jsonb))
      INTO v_payload
      FROM prg.implementation i WHERE i.id = p_implementation_id;
    RETURN v_payload;
END $$;

-- ============================================================
-- Security posture
-- ============================================================
REVOKE ALL ON ALL TABLES IN SCHEMA pub FROM PUBLIC, andromeda_db2_importer, andromeda_db2_editor, andromeda_db2_reviewer, andromeda_db2_reader, andromeda_db2_service;
REVOKE ALL ON ALL SEQUENCES IN SCHEMA pub FROM PUBLIC, andromeda_db2_importer, andromeda_db2_editor, andromeda_db2_reviewer, andromeda_db2_reader, andromeda_db2_service;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA pub, prg FROM PUBLIC;

DO $$
DECLARE
    t text;
BEGIN
    FOREACH t IN ARRAY ARRAY[
        'publication_policy','release','release_manifest_entry','release_manifest_reference',
        'release_validation','release_activation','publication_event','outbox_event'
    ] LOOP
        EXECUTE format('ALTER TABLE pub.%I ENABLE ROW LEVEL SECURITY', t);
    END LOOP;
END $$;

GRANT EXECUTE ON FUNCTION pub.create_release(text,uuid,text,text,text,uuid,text) TO andromeda_db2_editor;
GRANT EXECUTE ON FUNCTION pub.add_release_entry(text,uuid,text,uuid) TO andromeda_db2_editor;
GRANT EXECUTE ON FUNCTION pub.validate_release(text,uuid,text,text,uuid,text) TO andromeda_db2_reviewer;
GRANT EXECUTE ON FUNCTION pub.activate_release(text,uuid,text,text) TO andromeda_db2_editor;
GRANT EXECUTE ON FUNCTION pub.retract_release(text,uuid,text,uuid,text) TO andromeda_db2_editor;
GRANT EXECUTE ON FUNCTION pub.read_release(text,uuid) TO andromeda_db2_reader;
GRANT EXECUTE ON FUNCTION pub.read_active_release(text,uuid,text) TO andromeda_db2_reader;
GRANT EXECUTE ON FUNCTION pub.read_release_at(text,uuid,text,timestamptz) TO andromeda_db2_reader;
GRANT EXECUTE ON FUNCTION pub.verify_release(text,uuid) TO andromeda_db2_reader;
GRANT EXECUTE ON FUNCTION prg.read_joint_implementation(text,uuid) TO andromeda_db2_reader;
