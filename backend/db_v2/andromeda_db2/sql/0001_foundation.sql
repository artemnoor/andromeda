-- Andromeda DB 2.0 Stage 05.1 — 0001 foundation
-- Schemas: gov (authorization), ing (idempotency/runs/quarantine), idn (identity registry), prv (provenance).
-- All objects are created by andromeda_db2_owner; application roles receive only EXECUTE on selected functions.

CREATE SCHEMA gov;
CREATE SCHEMA ing;
CREATE SCHEMA idn;
CREATE SCHEMA prv;

GRANT USAGE ON SCHEMA gov, ing, idn, prv TO andromeda_db2_importer, andromeda_db2_editor, andromeda_db2_reviewer, andromeda_db2_reader, andromeda_db2_service;

-- ============================================================
-- Common digest helper
-- ============================================================
CREATE FUNCTION prv.json_digest(value jsonb) RETURNS char(64)
LANGUAGE sql IMMUTABLE STRICT
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT encode(sha256(convert_to(value::text, 'UTF8')), 'hex')
$$;

CREATE FUNCTION prv.text_digest(value text) RETURNS char(64)
LANGUAGE sql IMMUTABLE STRICT
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT encode(sha256(convert_to(value, 'UTF8')), 'hex')
$$;

-- ============================================================
-- gov: actors, roles, permissions, decisions, grants, sessions
-- ============================================================
CREATE TABLE gov.actor (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    actor_kind text NOT NULL CHECK (actor_kind IN ('visitor','user','university_representative','editor','administrator','service')),
    external_subject_ref text,
    display_name text,
    status text NOT NULL DEFAULT 'active' CHECK (status IN ('active','blocked','anonymous','unknown')),
    created_at timestamptz NOT NULL DEFAULT clock_timestamp()
);

CREATE TABLE gov.role (
    code text PRIMARY KEY,
    name text NOT NULL,
    description text NOT NULL DEFAULT '',
    scope_kind text NOT NULL DEFAULT 'organization' CHECK (scope_kind IN ('global','organization','program','surface'))
);

CREATE TABLE gov.permission (
    code text PRIMARY KEY,
    operation text NOT NULL CHECK (operation IN ('read','propose','review','decide','publish','administer','ingest','edit','other')),
    object_scope text NOT NULL,
    description text NOT NULL DEFAULT ''
);

CREATE TABLE gov.role_permission (
    role_code text NOT NULL REFERENCES gov.role(code),
    permission_code text NOT NULL REFERENCES gov.permission(code),
    PRIMARY KEY (role_code, permission_code)
);

CREATE TABLE gov.editorial_decision (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id uuid NOT NULL,
    decision_kind text NOT NULL CHECK (decision_kind IN ('accept','reject','resolve','correct','merge','split','unmerge','publish','retract','rename','recode','other')),
    actor_id uuid NOT NULL REFERENCES gov.actor(id),
    decided_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    rationale text NOT NULL CHECK (length(btrim(rationale)) > 0),
    target_refs text[] NOT NULL DEFAULT '{}',
    evidence_refs text[] NOT NULL DEFAULT '{}',
    before_value text,
    after_value text,
    status text NOT NULL DEFAULT 'effective' CHECK (status IN ('effective','reverted')),
    idempotency_key text,
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp()
);

CREATE UNIQUE INDEX editorial_decision_idempotency
    ON gov.editorial_decision (organization_id, decision_kind, idempotency_key)
    WHERE idempotency_key IS NOT NULL;

CREATE FUNCTION gov.editorial_decision_immutable() RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    RAISE EXCEPTION USING MESSAGE = 'immutable_decision', ERRCODE = '55000';
END $$;
CREATE TRIGGER editorial_decision_immutable
    BEFORE UPDATE OR DELETE ON gov.editorial_decision
    FOR EACH ROW EXECUTE FUNCTION gov.editorial_decision_immutable();

CREATE TABLE gov.server_session (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    token_hash bytea NOT NULL UNIQUE CHECK (length(token_hash) = 32),
    principal_role name NOT NULL,
    actor_id uuid NOT NULL REFERENCES gov.actor(id),
    roles text[] NOT NULL DEFAULT '{}',
    authorization_version bigint NOT NULL,
    issued_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    expires_at timestamptz NOT NULL,
    revoked_at timestamptz,
    CHECK (expires_at > issued_at)
);

CREATE TABLE gov.access_epoch (
    scope_key text PRIMARY KEY,
    epoch bigint NOT NULL DEFAULT 0,
    updated_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
INSERT INTO gov.access_epoch(scope_key, epoch) VALUES ('global', 0);

CREATE TABLE gov.permission_grant (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    actor_id uuid REFERENCES gov.actor(id),
    role_code text REFERENCES gov.role(code),
    permission_code text NOT NULL REFERENCES gov.permission(code),
    organization_scope_kind text NOT NULL CHECK (organization_scope_kind IN ('explicit','unrestricted','not_applicable','unknown')),
    organization_scope_value text,
    module_scope_kind text NOT NULL CHECK (module_scope_kind IN ('explicit','unrestricted','not_applicable','unknown')),
    module_scope_value text,
    object_scope_kind text NOT NULL CHECK (object_scope_kind IN ('explicit','unrestricted','not_applicable','unknown')),
    object_scope_value text,
    operation_scope_kind text NOT NULL CHECK (operation_scope_kind IN ('explicit','unrestricted','not_applicable','unknown')),
    operation_scope_value text,
    release_scope_kind text NOT NULL CHECK (release_scope_kind IN ('explicit','unrestricted','not_applicable','unknown')),
    release_scope_value text,
    data_status_scope_kind text NOT NULL CHECK (data_status_scope_kind IN ('explicit','unrestricted','not_applicable','unknown')),
    data_status_scope_value text,
    valid_from date,
    valid_to date,
    valid_from_open boolean NOT NULL DEFAULT false,
    valid_to_open boolean NOT NULL DEFAULT false,
    status text NOT NULL DEFAULT 'active' CHECK (status IN ('active','revoked','expired')),
    authorization_version bigint NOT NULL DEFAULT 1,
    granted_by uuid NOT NULL REFERENCES gov.actor(id),
    decision_id uuid NOT NULL REFERENCES gov.editorial_decision(id),
    revoked_at timestamptz,
    revoked_by uuid REFERENCES gov.actor(id),
    revoke_reason text,
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    CHECK ((actor_id IS NOT NULL) <> (role_code IS NOT NULL)),
    CHECK (permission_code IN ('read','ingest','edit','review','decide','publish','administer')),
    CHECK (NOT valid_from_open OR valid_from IS NULL),
    CHECK (NOT valid_to_open OR valid_to IS NULL),
    CHECK (valid_from IS NULL OR valid_to IS NULL OR valid_from <= valid_to),
    CHECK ((organization_scope_kind = 'explicit') = (organization_scope_value IS NOT NULL)),
    CHECK ((module_scope_kind = 'explicit') = (module_scope_value IS NOT NULL)),
    CHECK ((object_scope_kind = 'explicit') = (object_scope_value IS NOT NULL)),
    CHECK ((operation_scope_kind = 'explicit') = (operation_scope_value IS NOT NULL)),
    CHECK ((release_scope_kind = 'explicit') = (release_scope_value IS NOT NULL)),
    CHECK ((data_status_scope_kind = 'explicit') = (data_status_scope_value IS NOT NULL)),
    CHECK (status <> 'revoked' OR (revoked_at IS NOT NULL AND revoked_by IS NOT NULL AND revoke_reason IS NOT NULL))
);

CREATE TABLE gov.access_audit (
    id bigserial PRIMARY KEY,
    actor_id uuid,
    operation text,
    organization_id uuid,
    module text,
    object_ref text,
    allowed boolean NOT NULL,
    reason text,
    at timestamptz NOT NULL DEFAULT clock_timestamp()
);

INSERT INTO gov.role(code, name, description) VALUES
    ('importer', 'Importer', 'Raw source ingestion and quarantine'),
    ('editor', 'Editor', 'Canonical editorial operations'),
    ('reviewer', 'Reviewer', 'Review and decision operations'),
    ('reader', 'Reader', 'Read published and canonical data'),
    ('service', 'Service', 'Service and administrative operations'),
    ('admin', 'Administrator', 'Access administration');

INSERT INTO gov.permission(code, operation, object_scope, description) VALUES
    ('read', 'read', 'academic', 'Read access'),
    ('ingest', 'ingest', 'ingestion', 'Raw ingestion'),
    ('edit', 'edit', 'academic', 'Edit canonical data through operations'),
    ('review', 'review', 'academic', 'Review'),
    ('decide', 'decide', 'academic', 'Editorial decisions'),
    ('publish', 'publish', 'publication', 'Release validation and activation'),
    ('administer', 'administer', 'access', 'Grant and revoke');

INSERT INTO gov.role_permission(role_code, permission_code) VALUES
    ('importer','ingest'),
    ('editor','read'),('editor','edit'),('editor','publish'),
    ('reviewer','read'),('reviewer','review'),('reviewer','decide'),
    ('reader','read'),
    ('service','read'),('service','administer'),
    ('admin','administer');

-- Session resolution uses the database-authenticated session_user and a server-issued opaque token.
CREATE FUNCTION gov._resolve_session(token text)
RETURNS TABLE(session_id uuid, actor_id uuid, roles text[], authorization_version bigint, principal_role name)
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    rec record;
BEGIN
    IF token IS NULL OR length(token) = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_server_identity', ERRCODE = '28000';
    END IF;
    SELECT s.id, s.actor_id, s.roles, s.authorization_version, s.principal_role, a.status
      INTO rec
      FROM gov.server_session s
      JOIN gov.actor a ON a.id = s.actor_id
     WHERE s.token_hash = sha256(convert_to(token, 'UTF8'))
       AND s.principal_role = session_user
       AND s.expires_at > clock_timestamp()
       AND s.revoked_at IS NULL
       AND a.status = 'active';
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_server_identity', ERRCODE = '28000';
    END IF;
    RETURN QUERY SELECT rec.id, rec.actor_id, rec.roles, rec.authorization_version, rec.principal_role;
END $$;

CREATE FUNCTION gov.ensure_epoch(organization_id uuid) RETURNS bigint
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v bigint;
BEGIN
    IF organization_id IS NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'missing_organization_scope', ERRCODE = '22023';
    END IF;
    INSERT INTO gov.access_epoch(scope_key, epoch)
        VALUES ('org:' || organization_id::text, 0)
        ON CONFLICT (scope_key) DO NOTHING;
    SELECT epoch INTO v FROM gov.access_epoch WHERE scope_key = 'org:' || organization_id::text;
    RETURN v;
END $$;

CREATE FUNCTION gov.ensure_global_epoch() RETURNS bigint
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v bigint;
BEGIN
    INSERT INTO gov.access_epoch(scope_key, epoch) VALUES ('global', 0)
        ON CONFLICT (scope_key) DO NOTHING;
    SELECT epoch INTO v FROM gov.access_epoch WHERE scope_key = 'global';
    RETURN v;
END $$;

CREATE FUNCTION gov.current_epoch(organization_id uuid) RETURNS bigint
LANGUAGE sql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT gov.ensure_global_epoch()
$$;

CREATE FUNCTION gov._scope_matches(kind text, value text, request text) RETURNS boolean
LANGUAGE sql IMMUTABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT CASE kind
        WHEN 'explicit' THEN value IS NOT DISTINCT FROM request
        WHEN 'unrestricted' THEN request IS NOT NULL AND btrim(request) <> ''
        WHEN 'not_applicable' THEN request = 'not_applicable'
        ELSE false
    END
$$;

CREATE FUNCTION gov._request_invalid(value text) RETURNS boolean
LANGUAGE sql IMMUTABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT value IS NULL OR btrim(value) = '' OR lower(value) IN ('unknown','omitted')
$$;

CREATE FUNCTION gov._access_reason(
    p_token text, p_operation text, p_org_id uuid, p_module text,
    p_object_kind text, p_object_key text, p_release_key text, p_data_status text
) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    s record;
    epoch bigint;
    req_org text;
    req_module text;
    req_object text;
    req_release text;
    req_status text;
    req_operation text;
    g record;
    any_matching boolean := false;
    any_revoked boolean := false;
    any_expired boolean := false;
    any_future boolean := false;
    any_unknown_period boolean := false;
    any_scope_denied boolean := false;
    today date := (clock_timestamp() AT TIME ZONE 'UTC')::date;
BEGIN
    BEGIN
        SELECT * INTO s FROM gov._resolve_session(p_token);
    EXCEPTION WHEN OTHERS THEN
        RETURN 'invalid_server_identity';
    END;

    IF p_org_id IS NULL OR p_operation IS NULL OR gov._request_invalid(p_operation)
       OR gov._request_invalid(p_module) OR gov._request_invalid(p_object_kind)
       OR gov._request_invalid(p_object_key) OR p_release_key IS NULL
       OR gov._request_invalid(p_release_key) OR p_data_status IS NULL
       OR gov._request_invalid(p_data_status) THEN
        RETURN 'missing_context_or_unknown_scope';
    END IF;

    epoch := gov.ensure_global_epoch();
    IF epoch > 0 AND s.authorization_version <> epoch THEN
        RETURN 'authorization_version_mismatch';
    END IF;

    req_org := p_org_id::text;
    req_operation := p_operation;
    req_module := p_module;
    req_object := p_object_kind || ':' || p_object_key;
    req_release := p_release_key;
    req_status := p_data_status;

    FOR g IN
        SELECT * FROM gov.permission_grant pg
         WHERE pg.status IN ('active','revoked','expired')
           AND ((pg.actor_id IS NOT NULL AND pg.actor_id = s.actor_id)
                OR (pg.role_code IS NOT NULL AND pg.role_code = ANY(s.roles)))
           AND pg.permission_code = p_operation
    LOOP
        any_matching := true;
        IF g.status = 'revoked' OR g.revoked_at IS NOT NULL THEN
            any_revoked := true;
            CONTINUE;
        END IF;
        IF g.status <> 'active' THEN
            any_revoked := true;
            CONTINUE;
        END IF;
        -- Unknown boundary without explicit open flag denies (fail closed).
        IF (g.valid_from IS NULL AND NOT g.valid_from_open)
           OR (g.valid_to IS NULL AND NOT g.valid_to_open) THEN
            any_unknown_period := true;
            CONTINUE;
        END IF;
        IF g.valid_from IS NOT NULL AND today < g.valid_from THEN
            any_future := true;
            CONTINUE;
        END IF;
        IF g.valid_to_open AND g.valid_to IS NULL THEN
            NULL; -- explicit open end
        ELSIF g.valid_to IS NOT NULL AND today >= g.valid_to THEN
            any_expired := true;
            CONTINUE;
        END IF;
        IF g.valid_to IS NOT NULL AND g.valid_from IS NOT NULL AND g.valid_from >= g.valid_to THEN
            any_expired := true;
            CONTINUE;
        END IF;
        IF gov._scope_matches(g.organization_scope_kind, g.organization_scope_value, req_org)
           AND gov._scope_matches(g.module_scope_kind, g.module_scope_value, req_module)
           AND gov._scope_matches(g.object_scope_kind, g.object_scope_value, req_object)
           AND gov._scope_matches(g.operation_scope_kind, g.operation_scope_value, req_operation)
           AND gov._scope_matches(g.release_scope_kind, g.release_scope_value, req_release)
           AND gov._scope_matches(g.data_status_scope_kind, g.data_status_scope_value, req_status) THEN
            RETURN NULL; -- allowed
        END IF;
        any_scope_denied := true;
    END LOOP;

    IF any_scope_denied THEN RETURN 'scope_denied'; END IF;
    IF any_revoked THEN RETURN 'grant_revoked'; END IF;
    IF any_future THEN RETURN 'grant_not_yet_valid'; END IF;
    IF any_expired THEN RETURN 'grant_expired'; END IF;
    IF any_unknown_period THEN RETURN 'grant_period_unknown'; END IF;
    IF NOT any_matching THEN RETURN 'permission_denied'; END IF;
    RETURN 'permission_denied';
END $$;

CREATE FUNCTION gov.access_decision(
    p_token text, p_operation text, p_org_id uuid, p_module text,
    p_object_kind text, p_object_key text, p_release_key text, p_data_status text
) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    reason text;
BEGIN
    reason := gov._access_reason(p_token, p_operation, p_org_id, p_module,
        p_object_kind, p_object_key, p_release_key, p_data_status);
    IF reason IS NULL THEN RETURN 'allowed'; END IF;
    RETURN reason;
END $$;

CREATE FUNCTION gov.access_allowed(
    p_token text, p_operation text, p_org_id uuid, p_module text,
    p_object_kind text, p_object_key text, p_release_key text, p_data_status text
) RETURNS boolean
LANGUAGE sql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT gov.access_decision(p_token, p_operation, p_org_id, p_module,
        p_object_kind, p_object_key, p_release_key, p_data_status) = 'allowed'
$$;

CREATE FUNCTION gov.require_permission(
    p_token text, p_operation text, p_org_id uuid, p_module text,
    p_object_kind text, p_object_key text, p_release_key text, p_data_status text
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    s record;
    reason text;
BEGIN
    SELECT * INTO s FROM gov._resolve_session(p_token);
    reason := gov._access_reason(p_token, p_operation, p_org_id, p_module,
        p_object_kind, p_object_key, p_release_key, p_data_status);
    IF reason IS NOT NULL THEN
        INSERT INTO gov.access_audit(actor_id, operation, organization_id, module, object_ref, allowed, reason)
        VALUES (s.actor_id, p_operation, p_org_id, p_module, p_object_kind || ':' || p_object_key, false, reason);
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = reason, ERRCODE = '42501';
    END IF;
    RETURN s.actor_id;
END $$;

CREATE FUNCTION gov.authorize_joint(
    p_token text, p_operation text, p_org_ids uuid[], p_module text,
    p_object_kind text, p_object_key text, p_release_key text, p_data_status text
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    org uuid;
    actor uuid;
BEGIN
    IF p_org_ids IS NULL OR cardinality(p_org_ids) = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'missing_organization_scope', ERRCODE = '42501';
    END IF;
    FOREACH org IN ARRAY p_org_ids LOOP
        actor := gov.require_permission(p_token, p_operation, org, p_module,
            p_object_kind, p_object_key, p_release_key, p_data_status);
    END LOOP;
    RETURN actor;
END $$;

CREATE FUNCTION gov.parse_scope_descriptor(description text)
RETURNS TABLE(kind text, value text)
LANGUAGE plpgsql IMMUTABLE
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    IF description IS NULL OR btrim(description) = '' OR lower(description) = 'unknown' OR lower(description) = 'omitted' THEN
        RETURN QUERY SELECT 'unknown'::text, NULL::text;
        RETURN;
    END IF;
    IF lower(description) IN ('unrestricted','not_applicable') THEN
        RETURN QUERY SELECT lower(description), NULL::text;
        RETURN;
    END IF;
    IF description LIKE 'explicit:%' AND length(substr(description, 10)) > 0 THEN
        RETURN QUERY SELECT 'explicit'::text, substr(description, 10);
        RETURN;
    END IF;
    RAISE EXCEPTION USING MESSAGE = 'invalid_scope_descriptor', ERRCODE = '22023';
END $$;

CREATE FUNCTION gov._grant_epoch_sync() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    key text;
    old_key text;
BEGIN
    -- Grant creation does not invalidate existing server sessions; revocation/state
    -- changes bump the global authorization epoch fail-closed.
    IF TG_OP = 'INSERT' THEN
        RETURN NEW;
    END IF;
    key := 'org:' || COALESCE(CASE WHEN TG_OP = 'DELETE' THEN OLD.organization_scope_value ELSE NEW.organization_scope_value END, 'global');
    IF TG_OP = 'UPDATE' THEN
        old_key := 'org:' || COALESCE(OLD.organization_scope_value, 'global');
    END IF;
    IF TG_OP = 'UPDATE' AND old_key IS DISTINCT FROM key THEN
        PERFORM pg_advisory_xact_lock(hashtextextended('gov:access:' || old_key, 0));
        INSERT INTO gov.access_epoch(scope_key, epoch) VALUES (old_key, 0)
            ON CONFLICT (scope_key) DO NOTHING;
        UPDATE gov.access_epoch SET epoch = epoch + 1, updated_at = clock_timestamp() WHERE scope_key = old_key;
    END IF;
    PERFORM pg_advisory_xact_lock(hashtextextended('gov:access:' || key, 0));
    INSERT INTO gov.access_epoch(scope_key, epoch) VALUES (key, 1)
        ON CONFLICT (scope_key) DO UPDATE SET epoch = gov.access_epoch.epoch + 1, updated_at = clock_timestamp();
    INSERT INTO gov.access_epoch(scope_key, epoch) VALUES ('global', 1)
        ON CONFLICT (scope_key) DO UPDATE SET epoch = gov.access_epoch.epoch + 1, updated_at = clock_timestamp();
    RETURN COALESCE(NEW, OLD);
END $$;
CREATE TRIGGER permission_grant_epoch_sync
    AFTER INSERT OR UPDATE OR DELETE ON gov.permission_grant
    FOR EACH ROW EXECUTE FUNCTION gov._grant_epoch_sync();

CREATE FUNCTION gov.create_decision(
    p_token text, p_organization_id uuid, p_decision_kind text,
    p_target_refs text[], p_rationale text,
    p_evidence_refs text[] DEFAULT '{}', p_before_value text DEFAULT NULL,
    p_after_value text DEFAULT NULL, p_idempotency_key text DEFAULT NULL
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    actor uuid;
    existing gov.editorial_decision%ROWTYPE;
    decision_id uuid;
BEGIN
    actor := gov.require_permission(p_token, 'decide', p_organization_id, 'academic',
        'decision', 'global', 'not_applicable', 'canonical');
    IF p_decision_kind IS NULL OR p_rationale IS NULL OR btrim(p_rationale) = '' THEN
        RAISE EXCEPTION USING MESSAGE = 'missing_basis', ERRCODE = '23514';
    END IF;
    IF p_idempotency_key IS NOT NULL THEN
        SELECT * INTO existing FROM gov.editorial_decision
         WHERE organization_id = p_organization_id
           AND decision_kind = p_decision_kind
           AND idempotency_key = p_idempotency_key;
        IF FOUND THEN
            IF existing.rationale IS DISTINCT FROM p_rationale
               OR existing.target_refs IS DISTINCT FROM COALESCE(p_target_refs, '{}')
               OR existing.evidence_refs IS DISTINCT FROM COALESCE(p_evidence_refs, '{}') THEN
                RAISE EXCEPTION USING MESSAGE = 'idempotency_conflict', ERRCODE = '23514';
            END IF;
            RETURN existing.id;
        END IF;
    END IF;
    INSERT INTO gov.editorial_decision(organization_id, decision_kind, actor_id, rationale,
        target_refs, evidence_refs, before_value, after_value, idempotency_key)
    VALUES (p_organization_id, p_decision_kind, actor, p_rationale,
        COALESCE(p_target_refs, '{}'), COALESCE(p_evidence_refs, '{}'),
        p_before_value, p_after_value, p_idempotency_key)
    RETURNING id INTO decision_id;
    RETURN decision_id;
END $$;

CREATE FUNCTION gov.create_grant(
    p_token text, p_admin_organization_id uuid,
    p_organization_scope text, p_module_scope text, p_object_scope text,
    p_operation_scope text, p_release_scope text, p_data_status_scope text,
    p_actor_id uuid, p_role_code text, p_permission_code text,
    p_valid_from date, p_valid_to date, p_valid_from_open boolean, p_valid_to_open boolean,
    p_decision_id uuid
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    actor uuid;
    org_kind text; org_val text;
    mod_kind text; mod_val text;
    obj_kind text; obj_val text;
    op_kind text; op_val text;
    rel_kind text; rel_val text;
    st_kind text; st_val text;
    grant_id uuid;
BEGIN
    actor := gov.require_permission(p_token, 'administer', p_admin_organization_id, 'access',
        'grant', 'global', 'not_applicable', 'canonical');
    IF (p_actor_id IS NULL) = (p_role_code IS NULL) THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_grant_subject', ERRCODE = '23514';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM gov.permission WHERE code = p_permission_code) THEN
        RAISE EXCEPTION USING MESSAGE = 'unknown_permission', ERRCODE = '23503';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM gov.editorial_decision WHERE id = p_decision_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'missing_decision', ERRCODE = '23503';
    END IF;
    SELECT kind, value INTO org_kind, org_val FROM gov.parse_scope_descriptor(p_organization_scope);
    SELECT kind, value INTO mod_kind, mod_val FROM gov.parse_scope_descriptor(p_module_scope);
    SELECT kind, value INTO obj_kind, obj_val FROM gov.parse_scope_descriptor(p_object_scope);
    SELECT kind, value INTO op_kind, op_val FROM gov.parse_scope_descriptor(p_operation_scope);
    SELECT kind, value INTO rel_kind, rel_val FROM gov.parse_scope_descriptor(p_release_scope);
    SELECT kind, value INTO st_kind, st_val FROM gov.parse_scope_descriptor(p_data_status_scope);
    INSERT INTO gov.permission_grant(
        actor_id, role_code, permission_code,
        organization_scope_kind, organization_scope_value,
        module_scope_kind, module_scope_value,
        object_scope_kind, object_scope_value,
        operation_scope_kind, operation_scope_value,
        release_scope_kind, release_scope_value,
        data_status_scope_kind, data_status_scope_value,
        valid_from, valid_to, valid_from_open, valid_to_open,
        granted_by, decision_id)
    VALUES (p_actor_id, p_role_code, p_permission_code,
        org_kind, org_val, mod_kind, mod_val, obj_kind, obj_val,
        op_kind, op_val, rel_kind, rel_val, st_kind, st_val,
        p_valid_from, p_valid_to, COALESCE(p_valid_from_open, false), COALESCE(p_valid_to_open, false),
        actor, p_decision_id)
    RETURNING id INTO grant_id;
    RETURN grant_id;
END $$;

CREATE FUNCTION gov.revoke_grant(
    p_token text, p_admin_organization_id uuid, p_grant_id uuid, p_reason text
) RETURNS bigint
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    actor uuid;
    g gov.permission_grant%ROWTYPE;
    scope_key text;
    new_epoch bigint;
BEGIN
    actor := gov.require_permission(p_token, 'administer', p_admin_organization_id, 'access',
        'grant', p_grant_id::text, 'not_applicable', 'canonical');
    IF p_reason IS NULL OR btrim(p_reason) = '' THEN
        RAISE EXCEPTION USING MESSAGE = 'missing_reason', ERRCODE = '23514';
    END IF;
    SELECT * INTO g FROM gov.permission_grant WHERE id = p_grant_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'grant_not_found', ERRCODE = '23503';
    END IF;
    scope_key := 'org:' || COALESCE(g.organization_scope_value, 'global');
    PERFORM pg_advisory_xact_lock(hashtextextended('gov:access:' || scope_key, 0));
    IF g.status = 'revoked' THEN
        RETURN gov.ensure_global_epoch();
    END IF;
    UPDATE gov.permission_grant
       SET status = 'revoked', revoked_at = clock_timestamp(), revoked_by = actor, revoke_reason = p_reason
     WHERE id = p_grant_id;
    INSERT INTO gov.access_audit(actor_id, operation, organization_id, module, object_ref, allowed, reason)
        VALUES (actor, 'revoke_grant', p_admin_organization_id, 'access', p_grant_id::text, true, p_reason);
    RETURN gov.ensure_global_epoch();
END $$;

CREATE FUNCTION gov.capture_lease(p_token text, p_organization_id uuid) RETURNS bigint
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    s record;
    epoch bigint;
BEGIN
    SELECT * INTO s FROM gov._resolve_session(p_token);
    epoch := gov.ensure_global_epoch();
    IF s.authorization_version <> epoch THEN
        RAISE EXCEPTION USING MESSAGE = 'emit_denied_stale_epoch', ERRCODE = '42501';
    END IF;
    RETURN epoch;
END $$;

CREATE FUNCTION gov.emit_gate(
    p_token text, p_lease_epoch bigint, p_operation text, p_org_id uuid, p_module text,
    p_object_kind text, p_object_key text, p_release_key text, p_data_status text
) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    s record;
    epoch bigint;
    reason text;
BEGIN
    IF current_setting('transaction_isolation') <> 'read committed' THEN
        RAISE EXCEPTION USING MESSAGE = 'emit_denied_isolation', ERRCODE = '25001';
    END IF;
    IF p_org_id IS NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'emit_denied_access', DETAIL = 'missing_organization_scope', ERRCODE = '42501';
    END IF;
    PERFORM pg_advisory_xact_lock_shared(hashtextextended('gov:access:org:' || p_org_id::text, 0));
    SELECT * INTO s FROM gov._resolve_session(p_token);
    epoch := gov.ensure_global_epoch();
    IF p_lease_epoch IS NULL OR p_lease_epoch <> epoch OR s.authorization_version <> epoch THEN
        RAISE EXCEPTION USING MESSAGE = 'emit_denied_stale_epoch', ERRCODE = '42501';
    END IF;
    reason := gov._access_reason(p_token, p_operation, p_org_id, p_module,
        p_object_kind, p_object_key, p_release_key, p_data_status);
    IF reason IS NOT NULL THEN
        IF reason = 'grant_revoked' THEN
            RAISE EXCEPTION USING MESSAGE = 'emit_denied_revoked', DETAIL = reason, ERRCODE = '42501';
        END IF;
        RAISE EXCEPTION USING MESSAGE = 'emit_denied_access', DETAIL = reason, ERRCODE = '42501';
    END IF;
    RETURN true;
END $$;

-- ============================================================
-- idn: base identity registry (used by provenance claims and all canonical owners)
-- ============================================================
CREATE TABLE idn.identity (
    entity_kind text NOT NULL,
    entity_id uuid NOT NULL,
    status text NOT NULL DEFAULT 'active' CHECK (status IN ('active','merged')),
    merged_into_kind text,
    merged_into_id uuid,
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (entity_kind, entity_id),
    CHECK ((status = 'merged') = (merged_into_id IS NOT NULL)),
    CHECK (merged_into_kind IS NULL OR merged_into_kind = entity_kind),
    CHECK (merged_into_id IS NULL OR merged_into_id <> entity_id)
);

CREATE FUNCTION idn.identity_guard() RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION USING MESSAGE = 'identity_delete_forbidden', ERRCODE = '55000';
    END IF;
    IF TG_OP = 'UPDATE' THEN
        IF NEW.entity_kind <> OLD.entity_kind OR NEW.entity_id <> OLD.entity_id THEN
            RAISE EXCEPTION USING MESSAGE = 'identity_key_immutable', ERRCODE = '55000';
        END IF;
        IF NEW.merged_into_id IS NOT NULL THEN
            IF NEW.merged_into_id = NEW.entity_id THEN
                RAISE EXCEPTION USING MESSAGE = 'identity_cycle', ERRCODE = '23514';
            END IF;
            IF NOT EXISTS (SELECT 1 FROM idn.identity
                           WHERE entity_kind = NEW.entity_kind AND entity_id = NEW.merged_into_id) THEN
                RAISE EXCEPTION USING MESSAGE = 'entity_not_found', ERRCODE = '23503';
            END IF;
        END IF;
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER identity_guard
    BEFORE UPDATE OR DELETE ON idn.identity
    FOR EACH ROW EXECUTE FUNCTION idn.identity_guard();

-- ============================================================
-- ing: idempotency record + functions
-- ============================================================
CREATE TABLE ing.idempotency_record (
    scope text NOT NULL,
    idempotency_key text NOT NULL,
    payload_digest char(64) NOT NULL,
    state text NOT NULL CHECK (state IN ('in_progress','completed','failed')),
    result_ref text,
    result_json jsonb,
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    completed_at timestamptz,
    PRIMARY KEY (scope, idempotency_key)
);

CREATE FUNCTION ing.idempotent_lookup(p_scope text, p_key text, p_digest text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    rec ing.idempotency_record%ROWTYPE;
    inserted int;
BEGIN
    IF p_key IS NULL OR btrim(p_key) = '' THEN
        RETURN NULL;
    END IF;
    IF p_digest IS NULL OR p_digest !~ '^[0-9a-f]{64}$' THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_digest', ERRCODE = '22023';
    END IF;
    INSERT INTO ing.idempotency_record(scope, idempotency_key, payload_digest, state)
        VALUES (p_scope, p_key, p_digest, 'in_progress')
        ON CONFLICT (scope, idempotency_key) DO NOTHING;
    GET DIAGNOSTICS inserted = ROW_COUNT;
    IF inserted > 0 THEN
        RETURN NULL;
    END IF;
    SELECT * INTO rec FROM ing.idempotency_record
        WHERE scope = p_scope AND idempotency_key = p_key FOR UPDATE;
    IF rec.payload_digest <> p_digest THEN
        RAISE EXCEPTION USING MESSAGE = 'idempotency_conflict', ERRCODE = '23514';
    END IF;
    IF rec.state = 'completed' THEN
        RETURN COALESCE(rec.result_json, '{}'::jsonb);
    END IF;
    IF rec.state = 'failed' THEN
        UPDATE ing.idempotency_record
           SET state = 'in_progress', completed_at = NULL, result_json = NULL
         WHERE scope = p_scope AND idempotency_key = p_key;
        RETURN NULL;
    END IF;
    RAISE EXCEPTION USING MESSAGE = 'idempotency_in_progress', ERRCODE = '40001';
END $$;

CREATE FUNCTION ing.idempotent_finish(p_scope text, p_key text, p_result jsonb) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    IF p_key IS NULL OR btrim(p_key) = '' THEN RETURN; END IF;
    UPDATE ing.idempotency_record
       SET state = 'completed', result_json = p_result, completed_at = clock_timestamp()
     WHERE scope = p_scope AND idempotency_key = p_key AND state = 'in_progress';
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'idempotency_reservation_missing', ERRCODE = '55000';
    END IF;
END $$;

CREATE FUNCTION ing.idempotent_fail(p_scope text, p_key text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    IF p_key IS NULL OR btrim(p_key) = '' THEN RETURN; END IF;
    UPDATE ing.idempotency_record SET state = 'failed'
     WHERE scope = p_scope AND idempotency_key = p_key AND state = 'in_progress';
END $$;

-- ============================================================
-- prv: source, artifact, document, edition, locator, observation, claim, evidence
-- ============================================================
CREATE TABLE prv.source (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    source_key text NOT NULL UNIQUE,
    name text NOT NULL,
    source_type text NOT NULL CHECK (source_type IN ('official_site','registry','document_repository','monitoring','analytics','user_input','other')),
    publisher_kind text NOT NULL DEFAULT 'unknown' CHECK (publisher_kind IN ('organization','external_organization','unknown')),
    publisher_id uuid,
    authority_level text NOT NULL CHECK (authority_level IN ('official_primary','official_secondary','aggregator','unofficial','unknown')),
    status text NOT NULL DEFAULT 'active' CHECK (status IN ('active','archived','unavailable')),
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp()
);

CREATE TRIGGER source_immutable BEFORE UPDATE OR DELETE ON prv.source
    FOR EACH ROW EXECUTE FUNCTION gov.editorial_decision_immutable();

CREATE TABLE prv.source_artifact (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    source_id uuid NOT NULL REFERENCES prv.source(id),
    requested_url text,
    final_url text,
    fetched_at timestamptz NOT NULL,
    content_type text,
    payload bytea,
    sha256 char(64) GENERATED ALWAYS AS (
        CASE WHEN payload IS NULL THEN NULL ELSE encode(sha256(payload), 'hex') END
    ) STORED,
    byte_size integer GENERATED ALWAYS AS (
        CASE WHEN payload IS NULL THEN NULL ELSE octet_length(payload) END
    ) STORED,
    http_status integer,
    storage_status text NOT NULL CHECK (storage_status IN ('stored','omitted_by_request','privacy','not_captured','unavailable')),
    artifact_kind text,
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    CHECK (storage_status <> 'stored' OR payload IS NOT NULL),
    CHECK (payload IS NULL OR storage_status = 'stored')
);

CREATE UNIQUE INDEX source_artifact_digest_identity
    ON prv.source_artifact(source_id, artifact_kind, sha256)
    WHERE sha256 IS NOT NULL;

CREATE TRIGGER source_artifact_immutable BEFORE UPDATE OR DELETE ON prv.source_artifact
    FOR EACH ROW EXECUTE FUNCTION gov.editorial_decision_immutable();

CREATE TABLE prv.document (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    issuer_kind text NOT NULL CHECK (issuer_kind IN ('organization','external_organization','source','unknown')),
    issuer_id uuid,
    title text NOT NULL,
    document_number text,
    series text,
    document_type text NOT NULL,
    language text,
    status text NOT NULL DEFAULT 'active' CHECK (status IN ('draft','active','superseded','cancelled','unknown')),
    valid_from date,
    valid_to date,
    valid_from_open boolean NOT NULL DEFAULT false,
    valid_to_open boolean NOT NULL DEFAULT false,
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    CHECK (NOT valid_from_open OR valid_from IS NULL),
    CHECK (NOT valid_to_open OR valid_to IS NULL),
    CHECK (valid_from IS NULL OR valid_to IS NULL OR valid_from <= valid_to)
);

CREATE UNIQUE INDEX document_number_scoped
    ON prv.document(issuer_kind, COALESCE(issuer_id, '00000000-0000-0000-0000-000000000000'::uuid),
                    COALESCE(series, ''), document_number)
    WHERE document_number IS NOT NULL;

CREATE TRIGGER document_immutable BEFORE UPDATE OR DELETE ON prv.document
    FOR EACH ROW EXECUTE FUNCTION gov.editorial_decision_immutable();

CREATE TABLE prv.document_edition (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    document_id uuid NOT NULL REFERENCES prv.document(id),
    edition_label text,
    approval_date date,
    publication_date date,
    status text NOT NULL DEFAULT 'active' CHECK (status IN ('draft','active','superseded','cancelled','unknown')),
    content_digest char(64),
    supersedes_id uuid REFERENCES prv.document_edition(id),
    replaced_by_id uuid REFERENCES prv.document_edition(id),
    valid_from date,
    valid_to date,
    valid_from_open boolean NOT NULL DEFAULT false,
    valid_to_open boolean NOT NULL DEFAULT false,
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    CHECK (NOT valid_from_open OR valid_from IS NULL),
    CHECK (NOT valid_to_open OR valid_to IS NULL),
    CHECK (valid_from IS NULL OR valid_to IS NULL OR valid_from <= valid_to),
    UNIQUE (document_id, edition_label)
);

CREATE TRIGGER document_edition_immutable BEFORE UPDATE OR DELETE ON prv.document_edition
    FOR EACH ROW EXECUTE FUNCTION gov.editorial_decision_immutable();

CREATE TABLE prv.edition_artifact (
    edition_id uuid NOT NULL REFERENCES prv.document_edition(id),
    artifact_id uuid NOT NULL REFERENCES prv.source_artifact(id),
    role text NOT NULL DEFAULT 'source_copy',
    PRIMARY KEY (edition_id, artifact_id, role)
);
CREATE TRIGGER edition_artifact_immutable BEFORE UPDATE OR DELETE ON prv.edition_artifact
    FOR EACH ROW EXECUTE FUNCTION gov.editorial_decision_immutable();

CREATE TABLE prv.document_fragment (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    edition_id uuid NOT NULL REFERENCES prv.document_edition(id),
    artifact_id uuid REFERENCES prv.source_artifact(id),
    locator_type text NOT NULL CHECK (locator_type IN ('page','row','table','paragraph','anchor','json_pointer','line','file','other')),
    locator_value text NOT NULL,
    quoted_text text,
    fragment_digest char(64),
    availability_status text NOT NULL CHECK (availability_status IN ('available','missing','withheld','not_captured','unverified')),
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    CONSTRAINT document_fragment_identity UNIQUE NULLS NOT DISTINCT
        (edition_id, artifact_id, locator_type, locator_value, fragment_digest)
);

CREATE TRIGGER document_fragment_immutable BEFORE UPDATE OR DELETE ON prv.document_fragment
    FOR EACH ROW EXECUTE FUNCTION gov.editorial_decision_immutable();

CREATE TABLE prv.predicate (
    code text PRIMARY KEY,
    value_type text NOT NULL CHECK (value_type IN ('text','number','boolean','date','json')),
    applicable_kinds text[] NOT NULL CHECK (cardinality(applicable_kinds) > 0),
    field_key text,
    description text NOT NULL DEFAULT ''
);

INSERT INTO prv.predicate(code, value_type, applicable_kinds, field_key, description) VALUES
    ('organization.official_name','text',ARRAY['organization'],'official_name','Organization official name'),
    ('organization.status','text',ARRAY['organization'],'status','Organization status'),
    ('external_organization.legal_name','text',ARRAY['external_organization'],'legal_name','External organization legal name'),
    ('org_unit.name','text',ARRAY['org_unit'],'name','Organizational unit name'),
    ('org_unit.official_code','text',ARRAY['org_unit'],'official_code','Organizational unit code'),
    ('org_unit.status','text',ARRAY['org_unit'],'status','Organizational unit status'),
    ('campus.name','text',ARRAY['campus'],'name','Campus name'),
    ('campus.status','text',ARRAY['campus'],'status','Campus status'),
    ('direction.official_code','text',ARRAY['direction'],'official_code','Direction official code'),
    ('direction.name','text',ARRAY['direction'],'name','Direction name'),
    ('direction.status','text',ARRAY['direction'],'status','Direction status'),
    ('education_standard.standard_code','text',ARRAY['education_standard'],'standard_code','Education standard code'),
    ('program.name','text',ARRAY['program'],'name','Program name'),
    ('program.program_kind','text',ARRAY['program'],'program_kind','Program kind'),
    ('program.status','text',ARRAY['program'],'status','Program status'),
    ('program.first_admission_year','number',ARRAY['program'],'first_admission_year','First admission year'),
    ('profile.name','text',ARRAY['profile'],'name','Profile name'),
    ('profile.profile_code','text',ARRAY['profile'],'profile_code','Profile code'),
    ('implementation.study_form','text',ARRAY['implementation'],'study_form','Implementation study form'),
    ('implementation.language','text',ARRAY['implementation'],'language','Implementation language'),
    ('implementation.admission_year','number',ARRAY['implementation'],'admission_year','Implementation admission year'),
    ('implementation.status','text',ARRAY['implementation'],'status','Implementation status'),
    ('taxonomy_version.version_label','text',ARRAY['taxonomy_version'],'version_label','Taxonomy version label'),
    ('taxonomy_category.code','text',ARRAY['taxonomy_category'],'code','Taxonomy category code'),
    ('canonical.snapshot','json',ARRAY['organization','external_organization','org_unit','campus','direction','education_standard','program','profile','implementation','taxonomy_version','taxonomy_category'],NULL,'Canonical version snapshot for provenance receipt');

CREATE TRIGGER predicate_immutable BEFORE UPDATE OR DELETE ON prv.predicate
    FOR EACH ROW EXECUTE FUNCTION gov.editorial_decision_immutable();

CREATE TABLE prv.observation (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    artifact_id uuid NOT NULL REFERENCES prv.source_artifact(id),
    fragment_id uuid REFERENCES prv.document_fragment(id),
    dataset_name text NOT NULL,
    extraction_method text NOT NULL CHECK (extraction_method IN ('parser','manual','import','api','other')),
    observed_at timestamptz NOT NULL,
    raw_value text,
    raw_value_digest char(64),
    extraction_status text NOT NULL CHECK (extraction_status IN ('ok','partial','failed','not_extracted','quarantined')),
    epistemic_status text NOT NULL DEFAULT 'known' CHECK (epistemic_status IN ('known','unknown','not_stated','not_applicable','contradictory','unverified','extraction_failed','withheld')),
    adapter_version text,
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    CONSTRAINT observation_natural_identity UNIQUE NULLS NOT DISTINCT
        (artifact_id, fragment_id, dataset_name, extraction_method, observed_at, extraction_status, epistemic_status, raw_value_digest)
);

CREATE FUNCTION prv.observation_time_guard() RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    IF NEW.recorded_at < NEW.observed_at THEN
        RAISE EXCEPTION USING MESSAGE = 'temporal_order_violation', ERRCODE = '23514';
    END IF;
    NEW.raw_value_digest := CASE WHEN NEW.raw_value IS NULL THEN NULL
        ELSE encode(sha256(convert_to(NEW.raw_value, 'UTF8')), 'hex') END;
    RETURN NEW;
END $$;
CREATE TRIGGER observation_time_guard BEFORE INSERT ON prv.observation
    FOR EACH ROW EXECUTE FUNCTION prv.observation_time_guard();

CREATE TRIGGER observation_immutable BEFORE UPDATE OR DELETE ON prv.observation
    FOR EACH ROW EXECUTE FUNCTION gov.editorial_decision_immutable();

CREATE TABLE prv.claim (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    subject_kind text NOT NULL,
    subject_id uuid NOT NULL,
    predicate text NOT NULL REFERENCES prv.predicate(code),
    value_text text,
    value_number numeric,
    value_boolean boolean,
    value_date date,
    value_json jsonb,
    epistemic_status text NOT NULL DEFAULT 'known' CHECK (epistemic_status IN ('known','unknown','not_stated','not_applicable','contradictory','unverified','extraction_failed','withheld')),
    claim_status text NOT NULL DEFAULT 'candidate' CHECK (claim_status IN ('candidate','accepted','rejected','conflicted','superseded','retracted')),
    observation_id uuid REFERENCES prv.observation(id),
    version text NOT NULL,
    valid_from date,
    valid_to date,
    valid_from_open boolean NOT NULL DEFAULT false,
    valid_to_open boolean NOT NULL DEFAULT false,
    asserted_at timestamptz,
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    supersedes_id uuid REFERENCES prv.claim(id),
    retracted_at timestamptz,
    FOREIGN KEY (subject_kind, subject_id) REFERENCES idn.identity(entity_kind, entity_id),
    CHECK (NOT valid_from_open OR valid_from IS NULL),
    CHECK (NOT valid_to_open OR valid_to IS NULL),
    CHECK (valid_from IS NULL OR valid_to IS NULL OR valid_from <= valid_to)
);

CREATE FUNCTION prv.claim_guard() RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    ptype text;
    nonnull_count int;
BEGIN
    SELECT value_type INTO ptype FROM prv.predicate WHERE code = NEW.predicate;
    IF ptype IS NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'unknown_predicate', ERRCODE = '23503';
    END IF;
    nonnull_count := (NEW.value_text IS NOT NULL)::int + (NEW.value_number IS NOT NULL)::int
                   + (NEW.value_boolean IS NOT NULL)::int + (NEW.value_date IS NOT NULL)::int
                   + (NEW.value_json IS NOT NULL)::int;
    IF NEW.epistemic_status = 'known' THEN
        IF nonnull_count <> 1 THEN
            RAISE EXCEPTION USING MESSAGE = 'value_type_mismatch', ERRCODE = '23514';
        END IF;
        IF NOT ((ptype = 'text' AND NEW.value_text IS NOT NULL)
             OR (ptype = 'number' AND NEW.value_number IS NOT NULL)
             OR (ptype = 'boolean' AND NEW.value_boolean IS NOT NULL)
             OR (ptype = 'date' AND NEW.value_date IS NOT NULL)
             OR (ptype = 'json' AND NEW.value_json IS NOT NULL)) THEN
            RAISE EXCEPTION USING MESSAGE = 'value_type_mismatch', ERRCODE = '23514';
        END IF;
    ELSE
        IF nonnull_count <> 0 THEN
            RAISE EXCEPTION USING MESSAGE = 'uncertain_value_forbidden', ERRCODE = '23514';
        END IF;
    END IF;
    IF NEW.observation_id IS NOT NULL THEN
        IF NOT EXISTS (SELECT 1 FROM prv.observation WHERE id = NEW.observation_id) THEN
            RAISE EXCEPTION USING MESSAGE = 'observation_not_found', ERRCODE = '23503';
        END IF;
    END IF;
    IF NEW.supersedes_id IS NOT NULL THEN
        IF NOT EXISTS (SELECT 1 FROM prv.claim
                       WHERE id = NEW.supersedes_id
                         AND subject_kind = NEW.subject_kind AND subject_id = NEW.subject_id
                         AND predicate = NEW.predicate) THEN
            RAISE EXCEPTION USING MESSAGE = 'invalid_supersedes', ERRCODE = '23514';
        END IF;
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER claim_guard BEFORE INSERT ON prv.claim
    FOR EACH ROW EXECUTE FUNCTION prv.claim_guard();
CREATE TRIGGER claim_immutable BEFORE UPDATE OR DELETE ON prv.claim
    FOR EACH ROW EXECUTE FUNCTION gov.editorial_decision_immutable();

CREATE TABLE prv.claim_scope (
    id bigserial PRIMARY KEY,
    claim_id uuid NOT NULL REFERENCES prv.claim(id),
    scope_kind text NOT NULL CHECK (scope_kind IN ('organization','program','campus','global','other')),
    scope_id uuid,
    CHECK (scope_kind = 'global' OR scope_id IS NOT NULL),
    CONSTRAINT claim_scope_identity UNIQUE NULLS NOT DISTINCT (claim_id, scope_kind, scope_id)
);
CREATE TRIGGER claim_scope_immutable BEFORE UPDATE OR DELETE ON prv.claim_scope
    FOR EACH ROW EXECUTE FUNCTION gov.editorial_decision_immutable();

CREATE TABLE prv.evidence_link (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    claim_id uuid NOT NULL REFERENCES prv.claim(id),
    observation_id uuid REFERENCES prv.observation(id),
    fragment_id uuid REFERENCES prv.document_fragment(id),
    evidence_role text NOT NULL CHECK (evidence_role IN ('supports','contradicts','mentions','contextualizes')),
    strength text CHECK (strength IN ('primary','secondary','weak','unknown')),
    quoted_text text,
    availability_status text NOT NULL CHECK (availability_status IN ('available','missing','withheld','not_captured','unverified')),
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    CHECK (availability_status <> 'available' OR observation_id IS NOT NULL OR fragment_id IS NOT NULL)
);
CREATE TRIGGER evidence_link_immutable BEFORE UPDATE OR DELETE ON prv.evidence_link
    FOR EACH ROW EXECUTE FUNCTION gov.editorial_decision_immutable();

-- ============================================================
-- Foundation provenance operations (importer role)
-- ============================================================
CREATE FUNCTION prv.register_source(
    p_token text, p_organization_id uuid, p_source_key text, p_name text,
    p_source_type text, p_authority_level text,
    p_publisher_kind text DEFAULT 'unknown', p_publisher_id uuid DEFAULT NULL
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    existing prv.source%ROWTYPE;
    new_id uuid;
BEGIN
    PERFORM gov.require_permission(p_token, 'ingest', p_organization_id, 'ingestion',
        'source', p_source_key, 'not_applicable', 'raw');
    IF p_source_key IS NULL OR btrim(p_source_key) = '' OR p_name IS NULL OR btrim(p_name) = '' THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_source', ERRCODE = '23514';
    END IF;
    IF p_publisher_id IS NOT NULL AND NOT EXISTS (
        SELECT 1 FROM idn.identity WHERE entity_kind = p_publisher_kind AND entity_id = p_publisher_id
    ) THEN
        -- Publisher may be canonicalized later in the same import; store the reference text and validate once resolved.
        NULL;
    END IF;
    SELECT * INTO existing FROM prv.source WHERE source_key = p_source_key;
    IF FOUND THEN
        IF existing.name IS DISTINCT FROM p_name
           OR existing.source_type IS DISTINCT FROM p_source_type
           OR existing.authority_level IS DISTINCT FROM p_authority_level
           OR existing.publisher_kind IS DISTINCT FROM COALESCE(p_publisher_kind, 'unknown')
           OR existing.publisher_id IS DISTINCT FROM p_publisher_id THEN
            RAISE EXCEPTION USING MESSAGE = 'source_conflict', ERRCODE = '23514';
        END IF;
        RETURN existing.id;
    END IF;
    INSERT INTO prv.source(source_key, name, source_type, publisher_kind, publisher_id, authority_level)
    VALUES (p_source_key, p_name, p_source_type, COALESCE(p_publisher_kind, 'unknown'), p_publisher_id, p_authority_level)
    RETURNING id INTO new_id;
    RETURN new_id;
END $$;

CREATE FUNCTION prv.ingest_artifact(
    p_token text, p_organization_id uuid, p_source_id uuid,
    p_requested_url text, p_final_url text, p_fetched_at timestamptz,
    p_content_type text, p_payload bytea, p_storage_status text, p_artifact_kind text
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    existing prv.source_artifact%ROWTYPE;
    new_id uuid;
    digest char(64);
BEGIN
    PERFORM gov.require_permission(p_token, 'ingest', p_organization_id, 'ingestion',
        'artifact', p_source_id::text, 'not_applicable', 'raw');
    IF NOT EXISTS (SELECT 1 FROM prv.source WHERE id = p_source_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'source_not_found', ERRCODE = '23503';
    END IF;
    IF p_storage_status = 'stored' AND p_payload IS NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'missing_payload', ERRCODE = '23514';
    END IF;
    IF p_payload IS NOT NULL THEN
        digest := encode(sha256(p_payload), 'hex');
        SELECT * INTO existing FROM prv.source_artifact
         WHERE source_id = p_source_id AND artifact_kind IS NOT DISTINCT FROM p_artifact_kind
           AND sha256 = digest;
        IF FOUND THEN
            RETURN existing.id;
        END IF;
    END IF;
    INSERT INTO prv.source_artifact(source_id, requested_url, final_url, fetched_at, content_type,
        payload, storage_status, artifact_kind)
    VALUES (p_source_id, p_requested_url, p_final_url, p_fetched_at, p_content_type,
        p_payload, p_storage_status, p_artifact_kind)
    RETURNING id INTO new_id;
    RETURN new_id;
END $$;

CREATE FUNCTION prv.register_document_edition(
    p_token text, p_organization_id uuid, p_artifact_id uuid,
    p_issuer_kind text, p_issuer_id uuid, p_title text, p_document_type text,
    p_document_number text, p_series text, p_language text,
    p_edition_label text, p_publication_date date DEFAULT NULL
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    art prv.source_artifact%ROWTYPE;
    doc_id uuid;
    ed_id uuid;
    existing_ed prv.document_edition%ROWTYPE;
BEGIN
    PERFORM gov.require_permission(p_token, 'ingest', p_organization_id, 'ingestion',
        'document_edition', p_artifact_id::text, 'not_applicable', 'raw');
    SELECT * INTO art FROM prv.source_artifact WHERE id = p_artifact_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'artifact_not_found', ERRCODE = '23503';
    END IF;
    IF art.sha256 IS NULL OR art.storage_status <> 'stored' THEN
        RAISE EXCEPTION USING MESSAGE = 'artifact_payload_missing', ERRCODE = '23514';
    END IF;
    SELECT id INTO doc_id FROM prv.document
     WHERE issuer_kind = p_issuer_kind
       AND issuer_id IS NOT DISTINCT FROM p_issuer_id
       AND title = p_title AND document_type = p_document_type
       AND document_number IS NOT DISTINCT FROM p_document_number
       AND series IS NOT DISTINCT FROM p_series
       AND language IS NOT DISTINCT FROM p_language;
    IF doc_id IS NULL THEN
        INSERT INTO prv.document(issuer_kind, issuer_id, title, document_number, series, document_type, language)
        VALUES (p_issuer_kind, p_issuer_id, p_title, p_document_number, p_series, p_document_type, p_language)
        RETURNING id INTO doc_id;
    END IF;
    SELECT * INTO existing_ed FROM prv.document_edition
     WHERE document_id = doc_id AND edition_label IS NOT DISTINCT FROM p_edition_label;
    IF FOUND THEN
        IF existing_ed.content_digest IS DISTINCT FROM art.sha256 THEN
            RAISE EXCEPTION USING MESSAGE = 'edition_conflict', ERRCODE = '23514';
        END IF;
        RETURN existing_ed.id;
    END IF;
    INSERT INTO prv.document_edition(document_id, edition_label, publication_date, content_digest, status)
    VALUES (doc_id, p_edition_label, p_publication_date, art.sha256, 'active')
    RETURNING id INTO ed_id;
    INSERT INTO prv.edition_artifact(edition_id, artifact_id, role) VALUES (ed_id, p_artifact_id, 'source_copy');
    RETURN ed_id;
END $$;

CREATE FUNCTION prv.record_observation(
    p_token text, p_organization_id uuid, p_artifact_id uuid, p_edition_id uuid,
    p_locator_type text, p_locator_value text, p_raw_value text,
    p_dataset_name text, p_extraction_method text, p_observed_at timestamptz,
    p_extraction_status text, p_epistemic_status text DEFAULT 'known',
    p_adapter_version text DEFAULT NULL, p_availability_status text DEFAULT 'available'
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    frag_id uuid;
    obs_id uuid;
    digest char(64);
    existing_obs prv.observation%ROWTYPE;
BEGIN
    PERFORM gov.require_permission(p_token, 'ingest', p_organization_id, 'ingestion',
        'observation', p_dataset_name, 'not_applicable', 'raw');
    IF p_observed_at IS NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'missing_observed_at', ERRCODE = '22023';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM prv.source_artifact WHERE id = p_artifact_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'artifact_not_found', ERRCODE = '23503';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM prv.document_edition WHERE id = p_edition_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'edition_not_found', ERRCODE = '23503';
    END IF;
    digest := CASE WHEN p_raw_value IS NULL THEN NULL ELSE encode(sha256(convert_to(p_raw_value,'UTF8')), 'hex') END;
    SELECT id INTO frag_id FROM prv.document_fragment
     WHERE edition_id = p_edition_id AND artifact_id = p_artifact_id
       AND locator_type = p_locator_type AND locator_value = p_locator_value
       AND fragment_digest IS NOT DISTINCT FROM digest;
    IF frag_id IS NULL THEN
        INSERT INTO prv.document_fragment(edition_id, artifact_id, locator_type, locator_value,
            quoted_text, fragment_digest, availability_status)
        VALUES (p_edition_id, p_artifact_id, p_locator_type, p_locator_value,
            p_raw_value, digest, COALESCE(p_availability_status, 'available'))
        RETURNING id INTO frag_id;
    END IF;
    SELECT * INTO existing_obs FROM prv.observation
     WHERE artifact_id = p_artifact_id AND fragment_id = frag_id
       AND dataset_name = p_dataset_name AND extraction_method = p_extraction_method
       AND observed_at = p_observed_at AND extraction_status = p_extraction_status
       AND epistemic_status = COALESCE(p_epistemic_status, 'known')
       AND raw_value_digest IS NOT DISTINCT FROM digest;
    IF FOUND THEN
        RETURN existing_obs.id;
    END IF;
    INSERT INTO prv.observation(artifact_id, fragment_id, dataset_name, extraction_method,
        observed_at, raw_value, extraction_status, epistemic_status, adapter_version)
    VALUES (p_artifact_id, frag_id, p_dataset_name, p_extraction_method,
        p_observed_at, p_raw_value, p_extraction_status, COALESCE(p_epistemic_status, 'known'), p_adapter_version)
    RETURNING id INTO obs_id;
    RETURN obs_id;
END $$;

CREATE FUNCTION prv.record_claim(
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
BEGIN
    PERFORM gov.require_permission(p_token, 'ingest', p_organization_id, 'ingestion',
        'claim', p_predicate, 'not_applicable', 'raw');
    IF NOT EXISTS (SELECT 1 FROM idn.identity WHERE entity_kind = p_subject_kind AND entity_id = p_subject_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'subject_not_found', ERRCODE = '23503';
    END IF;
    INSERT INTO prv.claim(subject_kind, subject_id, predicate,
        value_text, value_number, value_boolean, value_date, value_json,
        epistemic_status, observation_id, version, valid_from, valid_to,
        valid_from_open, valid_to_open, supersedes_id, asserted_at)
    VALUES (p_subject_kind, p_subject_id, p_predicate,
        p_value_text, p_value_number, p_value_boolean, p_value_date, p_value_json,
        COALESCE(p_epistemic_status, 'known'), p_observation_id, p_version,
        p_valid_from, p_valid_to, COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        p_supersedes_id, p_asserted_at)
    RETURNING id INTO claim_id;
    INSERT INTO prv.claim_scope(claim_id, scope_kind, scope_id)
    VALUES (claim_id, 'organization', p_organization_id)
    ON CONFLICT DO NOTHING;
    RETURN claim_id;
END $$;

CREATE FUNCTION prv.link_evidence(
    p_token text, p_organization_id uuid, p_claim_id uuid,
    p_observation_id uuid, p_fragment_id uuid, p_evidence_role text,
    p_strength text DEFAULT 'unknown', p_quoted_text text DEFAULT NULL,
    p_availability_status text DEFAULT 'available'
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    link_id uuid;
BEGIN
    PERFORM gov.require_permission(p_token, 'ingest', p_organization_id, 'ingestion',
        'evidence_link', p_claim_id::text, 'not_applicable', 'raw');
    INSERT INTO prv.evidence_link(claim_id, observation_id, fragment_id, evidence_role,
        strength, quoted_text, availability_status)
    VALUES (p_claim_id, p_observation_id, p_fragment_id, p_evidence_role,
        p_strength, p_quoted_text, COALESCE(p_availability_status,'available'))
    RETURNING id INTO link_id;
    RETURN link_id;
END $$;

-- Provenance chain validator used by every canonical write operation.
CREATE FUNCTION prv.require_provenance(
    p_observation_id uuid, p_decision_id uuid, p_organization_id uuid, p_recorded_at timestamptz
) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    obs prv.observation%ROWTYPE;
    dec gov.editorial_decision%ROWTYPE;
BEGIN
    IF p_observation_id IS NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'missing_basis', DETAIL = 'observation_id is required', ERRCODE = '23514';
    END IF;
    IF p_decision_id IS NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'missing_decision', ERRCODE = '23514';
    END IF;
    SELECT * INTO obs FROM prv.observation WHERE id = p_observation_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'observation_not_found', ERRCODE = '23503';
    END IF;
    IF obs.extraction_status <> 'ok' THEN
        RAISE EXCEPTION USING MESSAGE = 'observation_not_accepted', ERRCODE = '23514';
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM prv.source_artifact a
        JOIN prv.source s ON s.id = a.source_id
        WHERE a.id = obs.artifact_id
    ) THEN
        RAISE EXCEPTION USING MESSAGE = 'provenance_chain_broken', ERRCODE = '23503';
    END IF;
    SELECT * INTO dec FROM gov.editorial_decision WHERE id = p_decision_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'missing_decision', ERRCODE = '23503';
    END IF;
    IF dec.status <> 'effective' THEN
        RAISE EXCEPTION USING MESSAGE = 'decision_not_effective', ERRCODE = '23514';
    END IF;
    IF dec.organization_id <> p_organization_id THEN
        RAISE EXCEPTION USING MESSAGE = 'decision_scope_mismatch', ERRCODE = '23514';
    END IF;
    IF p_recorded_at IS NULL OR p_recorded_at < obs.observed_at OR p_recorded_at < obs.recorded_at THEN
        RAISE EXCEPTION USING MESSAGE = 'temporal_order_violation', ERRCODE = '23514';
    END IF;
    IF p_recorded_at < dec.decided_at OR p_recorded_at < dec.recorded_at THEN
        RAISE EXCEPTION USING MESSAGE = 'temporal_order_violation', ERRCODE = '23514';
    END IF;
END $$;

-- ============================================================
-- ing: ingestion runs and quarantine
-- ============================================================
CREATE TABLE ing.ingestion_run (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    run_key text NOT NULL,
    organization_id uuid NOT NULL,
    source_revision text,
    payload_digest char(64) NOT NULL,
    status text NOT NULL CHECK (status IN ('received','running','partial','succeeded','failed','conflict')),
    counts jsonb,
    errors text[],
    result jsonb,
    started_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    finished_at timestamptz,
    UNIQUE (organization_id, run_key)
);

CREATE TABLE ing.quarantine_item (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    run_id uuid NOT NULL REFERENCES ing.ingestion_run(id),
    family text NOT NULL,
    source_line integer NOT NULL CHECK (source_line > 0),
    external_key text,
    reason text NOT NULL,
    raw_payload jsonb NOT NULL,
    observation_id uuid REFERENCES prv.observation(id),
    status text NOT NULL DEFAULT 'open' CHECK (status IN ('open','resolved','dismissed')),
    resolution text,
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    resolved_at timestamptz,
    UNIQUE (run_id, family, source_line, reason)
);

CREATE FUNCTION ing.begin_ingestion_run(
    p_token text, p_organization_id uuid, p_run_key text,
    p_source_revision text, p_payload_digest text
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    actor uuid;
    v_scope text;
    stored jsonb;
    run_id uuid;
    result jsonb;
BEGIN
    actor := gov.require_permission(p_token, 'ingest', p_organization_id, 'ingestion',
        'run', p_run_key, 'not_applicable', 'raw');
    IF p_run_key IS NULL OR btrim(p_run_key) = '' THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_run_key', ERRCODE = '23514';
    END IF;
    IF p_payload_digest IS NULL OR p_payload_digest !~ '^[0-9a-f]{64}$' THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_digest', ERRCODE = '22023';
    END IF;
    v_scope := 'ingestion_run:' || p_organization_id::text;
    stored := ing.idempotent_lookup(v_scope, p_run_key, p_payload_digest);
    IF stored IS NOT NULL THEN
        RETURN stored || jsonb_build_object('replayed', true);
    END IF;
    INSERT INTO ing.ingestion_run(run_key, organization_id, source_revision, payload_digest, status)
    VALUES (p_run_key, p_organization_id, p_source_revision, p_payload_digest, 'running')
    ON CONFLICT (organization_id, run_key) DO UPDATE
        SET source_revision = EXCLUDED.source_revision,
            payload_digest = EXCLUDED.payload_digest,
            status = 'running', counts = NULL, errors = NULL, result = NULL,
            started_at = clock_timestamp(), finished_at = NULL
    RETURNING id INTO run_id;
    UPDATE ing.idempotency_record
       SET result_ref = run_id::text
     WHERE ing.idempotency_record.scope = v_scope AND idempotency_key = p_run_key;
    result := jsonb_build_object('run_id', run_id, 'run_key', p_run_key);
    RETURN result || jsonb_build_object('replayed', false);
END $$;

CREATE FUNCTION ing.finish_ingestion_run(
    p_token text, p_organization_id uuid, p_run_id uuid,
    p_status text, p_counts jsonb, p_errors text[] DEFAULT '{}'
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    run ing.ingestion_run%ROWTYPE;
    v_scope text;
    v_result jsonb;
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'ingestion',
        'run', p_run_id::text, 'not_applicable', 'canonical');
    IF p_status NOT IN ('succeeded','partial','failed','conflict') THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_run_status', ERRCODE = '23514';
    END IF;
    SELECT * INTO run FROM ing.ingestion_run
     WHERE id = p_run_id AND organization_id = p_organization_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'run_not_found', ERRCODE = '23503';
    END IF;
    v_result := jsonb_build_object('run_id', p_run_id, 'run_key', run.run_key, 'status', p_status,
        'counts', COALESCE(p_counts, '{}'::jsonb), 'errors', to_jsonb(COALESCE(p_errors, '{}')));
    UPDATE ing.ingestion_run
       SET status = p_status, counts = COALESCE(p_counts, '{}'::jsonb),
           errors = COALESCE(p_errors, '{}'), result = v_result, finished_at = clock_timestamp()
     WHERE id = p_run_id;
    v_scope := 'ingestion_run:' || p_organization_id::text;
    IF p_status IN ('succeeded','partial') THEN
        UPDATE ing.idempotency_record
           SET state = 'completed', result_json = v_result, completed_at = clock_timestamp()
         WHERE ing.idempotency_record.scope = v_scope AND idempotency_key = run.run_key;
    ELSE
        UPDATE ing.idempotency_record
           SET state = 'failed', result_json = v_result, completed_at = clock_timestamp()
         WHERE ing.idempotency_record.scope = v_scope AND idempotency_key = run.run_key;
    END IF;
    RETURN v_result;
END $$;

CREATE FUNCTION ing.quarantine_row(
    p_token text, p_organization_id uuid, p_run_id uuid, p_family text,
    p_source_line integer, p_external_key text, p_reason text,
    p_raw_payload jsonb, p_observation_id uuid DEFAULT NULL
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    item_id uuid;
BEGIN
    PERFORM gov.require_permission(p_token, 'ingest', p_organization_id, 'ingestion',
        'quarantine', p_family || ':' || p_source_line::text, 'not_applicable', 'raw');
    IF NOT EXISTS (SELECT 1 FROM ing.ingestion_run WHERE id = p_run_id AND organization_id = p_organization_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'run_not_found', ERRCODE = '23503';
    END IF;
    IF p_reason IS NULL OR btrim(p_reason) = '' THEN
        RAISE EXCEPTION USING MESSAGE = 'missing_quarantine_reason', ERRCODE = '23514';
    END IF;
    SELECT id INTO item_id FROM ing.quarantine_item
     WHERE run_id = p_run_id AND family = p_family AND source_line = p_source_line AND reason = p_reason;
    IF FOUND THEN
        RETURN item_id;
    END IF;
    INSERT INTO ing.quarantine_item(run_id, family, source_line, external_key, reason, raw_payload, observation_id)
    VALUES (p_run_id, p_family, p_source_line, p_external_key, p_reason, p_raw_payload, p_observation_id)
    RETURNING id INTO item_id;
    RETURN item_id;
END $$;

-- ============================================================
-- Security posture for foundation
-- ============================================================
REVOKE ALL ON SCHEMA public FROM PUBLIC;
REVOKE ALL ON ALL TABLES IN SCHEMA gov, ing, idn, prv FROM PUBLIC, andromeda_db2_importer, andromeda_db2_editor, andromeda_db2_reviewer, andromeda_db2_reader, andromeda_db2_service;
REVOKE ALL ON ALL SEQUENCES IN SCHEMA gov, ing, idn, prv FROM PUBLIC, andromeda_db2_importer, andromeda_db2_editor, andromeda_db2_reviewer, andromeda_db2_reader, andromeda_db2_service;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA gov, ing, idn, prv FROM PUBLIC;

ALTER TABLE gov.actor ENABLE ROW LEVEL SECURITY;
ALTER TABLE gov.role ENABLE ROW LEVEL SECURITY;
ALTER TABLE gov.permission ENABLE ROW LEVEL SECURITY;
ALTER TABLE gov.role_permission ENABLE ROW LEVEL SECURITY;
ALTER TABLE gov.editorial_decision ENABLE ROW LEVEL SECURITY;
ALTER TABLE gov.server_session ENABLE ROW LEVEL SECURITY;
ALTER TABLE gov.access_epoch ENABLE ROW LEVEL SECURITY;
ALTER TABLE gov.permission_grant ENABLE ROW LEVEL SECURITY;
ALTER TABLE gov.access_audit ENABLE ROW LEVEL SECURITY;
ALTER TABLE ing.idempotency_record ENABLE ROW LEVEL SECURITY;
ALTER TABLE ing.ingestion_run ENABLE ROW LEVEL SECURITY;
ALTER TABLE ing.quarantine_item ENABLE ROW LEVEL SECURITY;
ALTER TABLE idn.identity ENABLE ROW LEVEL SECURITY;
ALTER TABLE prv.source ENABLE ROW LEVEL SECURITY;
ALTER TABLE prv.source_artifact ENABLE ROW LEVEL SECURITY;
ALTER TABLE prv.document ENABLE ROW LEVEL SECURITY;
ALTER TABLE prv.document_edition ENABLE ROW LEVEL SECURITY;
ALTER TABLE prv.edition_artifact ENABLE ROW LEVEL SECURITY;
ALTER TABLE prv.document_fragment ENABLE ROW LEVEL SECURITY;
ALTER TABLE prv.predicate ENABLE ROW LEVEL SECURITY;
ALTER TABLE prv.observation ENABLE ROW LEVEL SECURITY;
ALTER TABLE prv.claim ENABLE ROW LEVEL SECURITY;
ALTER TABLE prv.claim_scope ENABLE ROW LEVEL SECURITY;
ALTER TABLE prv.evidence_link ENABLE ROW LEVEL SECURITY;

GRANT EXECUTE ON FUNCTION gov.access_decision(text,text,uuid,text,text,text,text,text) TO andromeda_db2_importer, andromeda_db2_editor, andromeda_db2_reviewer, andromeda_db2_reader, andromeda_db2_service;
GRANT EXECUTE ON FUNCTION gov.access_allowed(text,text,uuid,text,text,text,text,text) TO andromeda_db2_importer, andromeda_db2_editor, andromeda_db2_reviewer, andromeda_db2_reader, andromeda_db2_service;
GRANT EXECUTE ON FUNCTION gov.require_permission(text,text,uuid,text,text,text,text,text) TO andromeda_db2_importer, andromeda_db2_editor, andromeda_db2_reviewer, andromeda_db2_reader, andromeda_db2_service;
GRANT EXECUTE ON FUNCTION gov.authorize_joint(text,text,uuid[],text,text,text,text,text) TO andromeda_db2_importer, andromeda_db2_editor, andromeda_db2_reviewer, andromeda_db2_reader, andromeda_db2_service;
GRANT EXECUTE ON FUNCTION gov.create_decision(text,uuid,text,text[],text,text[],text,text,text) TO andromeda_db2_reviewer;
GRANT EXECUTE ON FUNCTION gov.create_grant(text,uuid,text,text,text,text,text,text,uuid,text,text,date,date,boolean,boolean,uuid) TO andromeda_db2_service;
GRANT EXECUTE ON FUNCTION gov.revoke_grant(text,uuid,uuid,text) TO andromeda_db2_service;
GRANT EXECUTE ON FUNCTION gov.capture_lease(text,uuid) TO andromeda_db2_importer, andromeda_db2_editor, andromeda_db2_reviewer, andromeda_db2_reader, andromeda_db2_service;
GRANT EXECUTE ON FUNCTION gov.emit_gate(text,bigint,text,uuid,text,text,text,text,text) TO andromeda_db2_importer, andromeda_db2_editor, andromeda_db2_reviewer, andromeda_db2_reader, andromeda_db2_service;
GRANT EXECUTE ON FUNCTION gov.current_epoch(uuid) TO andromeda_db2_importer, andromeda_db2_editor, andromeda_db2_reviewer, andromeda_db2_reader, andromeda_db2_service;

GRANT EXECUTE ON FUNCTION prv.register_source(text,uuid,text,text,text,text,text,uuid) TO andromeda_db2_importer;
GRANT EXECUTE ON FUNCTION prv.ingest_artifact(text,uuid,uuid,text,text,timestamptz,text,bytea,text,text) TO andromeda_db2_importer;
GRANT EXECUTE ON FUNCTION prv.register_document_edition(text,uuid,uuid,text,uuid,text,text,text,text,text,text,date) TO andromeda_db2_importer;
GRANT EXECUTE ON FUNCTION prv.record_observation(text,uuid,uuid,uuid,text,text,text,text,text,timestamptz,text,text,text,text) TO andromeda_db2_importer;
GRANT EXECUTE ON FUNCTION prv.record_claim(text,uuid,text,uuid,text,text,numeric,boolean,date,jsonb,text,uuid,text,date,date,boolean,boolean,uuid,timestamptz) TO andromeda_db2_importer;
GRANT EXECUTE ON FUNCTION prv.link_evidence(text,uuid,uuid,uuid,uuid,text,text,text,text) TO andromeda_db2_importer;
GRANT EXECUTE ON FUNCTION ing.begin_ingestion_run(text,uuid,text,text,text) TO andromeda_db2_importer;
GRANT EXECUTE ON FUNCTION ing.quarantine_row(text,uuid,uuid,text,integer,text,text,jsonb,uuid) TO andromeda_db2_importer;
GRANT EXECUTE ON FUNCTION ing.finish_ingestion_run(text,uuid,uuid,text,jsonb,text[]) TO andromeda_db2_editor;
