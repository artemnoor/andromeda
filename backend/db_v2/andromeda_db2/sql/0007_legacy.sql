-- 0007: versioned evidence, not a rewrite of 0005 manifest bytes.
-- Both old writers used entry_schema_version='1'. The transaction that installed
-- the v2 writer already left a durable boundary in db2_meta. Use server-side
-- entry timestamps, including for drafts redeclared or extended under 0006.
-- Never select a weaker algorithm by trying alternatives until a digest matches.
ALTER TABLE pub.release_manifest_entry
    ADD COLUMN canonicalization_version smallint NOT NULL DEFAULT 2
    CHECK (canonicalization_version IN (1, 2));
ALTER TABLE pub.release_manifest_entry DISABLE TRIGGER release_manifest_entry_mutation_guard;
DO $$
DECLARE
    v_boundary timestamptz;
BEGIN
    SELECT recorded_at INTO STRICT v_boundary
      FROM db2_meta.remediation_0006_report
     WHERE check_name = 'legacy_release_coverage_undeclared' AND table_name = 'pub.release';
    UPDATE pub.release_manifest_entry SET canonicalization_version = 1
     WHERE recorded_at < v_boundary;
END $$;
ALTER TABLE pub.release_manifest_entry ENABLE TRIGGER release_manifest_entry_mutation_guard;

-- Keep the timezone used for the old writer (the database's migration timezone)
-- fixed even on connections that override TimeZone. A different original session
-- timezone cannot be recovered in general and must produce a mismatch.
CREATE FUNCTION pub._legacy_content(p_kind text, p_ref uuid, p_at timestamptz)
RETURNS jsonb LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
SET TimeZone FROM CURRENT
AS $$
DECLARE
    v_json jsonb := pub.canonical_entry(p_kind, p_ref);
BEGIN
    IF p_kind = 'joint_agreement' THEN
        -- 0005 aggregated participants at entry creation, not at read time.
        v_json := jsonb_set(v_json, '{fields,participants}', (
            SELECT COALESCE(jsonb_agg(jsonb_build_object(
                'organization_id', p.participant_organization_id, 'role', p.role,
                'access_scope', p.access_scope)
                ORDER BY p.participant_organization_id, p.role), '[]'::jsonb)
              FROM core.joint_agreement_participant p
             WHERE p.agreement_id = (v_json->>'agreement_id')::uuid AND p.recorded_at <= p_at));
    END IF;
    RETURN v_json;
END $$;

CREATE FUNCTION pub._entry_content(e pub.release_manifest_entry)
RETURNS jsonb LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT CASE e.canonicalization_version
        WHEN 1 THEN pub._legacy_content(e.component_kind, e.row_version_ref, e.recorded_at)
        WHEN 2 THEN pub.manifest_content(e.component_kind, e.row_version_ref)
    END
$$;

-- The original digest envelope includes immutable entry_schema_version and
-- references. The dispatch tag is outside that envelope; freeze it at INSERT.
CREATE FUNCTION pub._current_entry_only() RETURNS trigger LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    IF NEW.canonicalization_version <> 2 OR EXISTS (
        SELECT 1 FROM pub.release_manifest_entry
         WHERE release_id = NEW.release_id AND canonicalization_version = 1
    ) THEN
        RAISE EXCEPTION USING MESSAGE = 'legacy_successor_required', ERRCODE = '23514';
    END IF;
    RETURN NEW;
END $$;
CREATE INDEX release_legacy_entry_idx ON pub.release_manifest_entry(release_id)
    WHERE canonicalization_version = 1;
CREATE TRIGGER require_current_entry BEFORE INSERT ON pub.release_manifest_entry
    FOR EACH ROW EXECUTE FUNCTION pub._current_entry_only();

-- 0006 allowed reference INSERTs on a sealed release via owner SQL.
CREATE FUNCTION pub._draft_reference_only() RETURNS trigger LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    PERFORM 1 FROM pub.release_manifest_entry e JOIN pub.release r ON r.id = e.release_id
     WHERE e.id = NEW.entry_id AND r.status = 'draft' AND e.canonicalization_version = 2
       FOR UPDATE OF r;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'manifest_immutable', ERRCODE = '55000';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER require_draft_reference BEFORE INSERT ON pub.release_manifest_reference
    FOR EACH ROW EXECUTE FUNCTION pub._draft_reference_only();

CREATE OR REPLACE FUNCTION pub._collect_manifest_errors(
    p_release_id uuid, p_policy_key text, p_policy_version text, p_val_release_org uuid
) RETURNS text[]
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_errors text[] := '{}';
    v_policy pub.publication_policy%ROWTYPE;
    v_entry pub.release_manifest_entry%ROWTYPE;
    v_actual jsonb;
    v_digest char(64);
    v_refs jsonb;
    v_computed jsonb;
    v_part text[];
    v_missing text[];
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
    -- A legacy draft may be inspected or replayed. A successor must
    -- acquire fresh proof under the current writer and validator.
    IF EXISTS (SELECT 1 FROM pub.release r JOIN pub.release_manifest_entry e ON e.release_id = r.id
                WHERE r.id = p_release_id AND r.status = 'draft' AND e.canonicalization_version = 1) THEN
        v_errors := array_append(v_errors, 'legacy_successor_required');
    END IF;
    FOR v_entry IN
        SELECT * FROM pub.release_manifest_entry
         WHERE release_id = p_release_id
         ORDER BY component_kind, row_version_ref
    LOOP
        BEGIN
            v_actual := pub._entry_content(v_entry);
            v_digest := prv.json_digest(v_actual);
        EXCEPTION WHEN OTHERS THEN
            v_errors := array_append(v_errors, 'manifest_unknown_or_missing_entry:' ||
                v_entry.component_kind || ':' || v_entry.row_version_ref::text);
            CONTINUE;
        END;
        IF v_digest IS DISTINCT FROM v_entry.content_digest THEN
            v_errors := array_append(v_errors, 'entry_digest_mismatch:' ||
                v_entry.component_kind || ':' || v_entry.row_version_ref::text);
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
            v_errors := array_append(v_errors, 'manifest_reference_mismatch:' ||
                v_entry.component_kind || ':' || v_entry.row_version_ref::text);
        END IF;
    END LOOP;

    -- Reference closure, set-based against manifest entity ids.
    WITH entries AS MATERIALIZED (
        SELECT e.component_kind, e.row_version_ref,
               pub.entry_entity_id(e.component_kind, e.row_version_ref) AS entity_id
          FROM pub.release_manifest_entry e
         WHERE e.release_id = p_release_id
    ),
    refs AS (
        SELECT e.component_kind, e.row_version_ref, x.ref_kind, x.ref_id
          FROM entries e
          CROSS JOIN LATERAL pub.entry_references(e.component_kind, e.row_version_ref) x
    )
    SELECT COALESCE(array_agg(DISTINCT 'manifest_reference_not_closed:' || r.component_kind || ':' ||
                              r.row_version_ref::text || '->' || r.ref_kind || ':' || r.ref_id::text), '{}')
      INTO v_part
      FROM refs r
      LEFT JOIN entries m ON m.component_kind = r.ref_kind AND m.entity_id = r.ref_id
     WHERE m.entity_id IS NULL;
    v_errors := v_errors || v_part;

    WITH entries AS MATERIALIZED (
        SELECT e.component_kind, e.row_version_ref,
               pub.entry_entity_id(e.component_kind, e.row_version_ref) AS entity_id
          FROM pub.release_manifest_entry e
         WHERE e.release_id = p_release_id
    ),
    refs AS (
        SELECT e.component_kind, e.row_version_ref, x.ref_kind, x.ref_id
          FROM entries e
          CROSS JOIN LATERAL pub.entry_references(e.component_kind, e.row_version_ref) x
    )
    SELECT COALESCE(array_agg(DISTINCT 'manifest_ambiguous_reference:' || r.component_kind || ':' ||
                              r.row_version_ref::text || '->' || r.ref_kind || ':' || r.ref_id::text), '{}')
      INTO v_part
      FROM (
        SELECT r.component_kind, r.row_version_ref, r.ref_kind, r.ref_id, count(*) AS cnt
          FROM refs r
          JOIN entries m ON m.component_kind = r.ref_kind AND m.entity_id = r.ref_id
         GROUP BY r.component_kind, r.row_version_ref, r.ref_kind, r.ref_id
        HAVING count(*) > 1
      ) r;
    v_errors := v_errors || v_part;

    -- Global duplicate-version rule for versioned canonical entities.
    SELECT COALESCE(array_agg('manifest_duplicate_entity_version:' || d.component_kind || ':' || d.entity_id::text), '{}')
      INTO v_part
      FROM (
        SELECT e.component_kind,
               pub.entry_entity_id(e.component_kind, e.row_version_ref) AS entity_id,
               count(DISTINCT e.row_version_ref) AS cnt
          FROM pub.release_manifest_entry e
         WHERE e.release_id = p_release_id
           AND e.component_kind IN ('organization','external_organization','org_unit','campus','direction',
               'education_standard','program','profile','implementation','taxonomy_version','taxonomy_category')
         GROUP BY e.component_kind, pub.entry_entity_id(e.component_kind, e.row_version_ref)
        HAVING count(DISTINCT e.row_version_ref) > 1
      ) d;
    v_errors := v_errors || v_part;

    SELECT COALESCE(array_agg('manifest_incomplete:' || x), '{}')
      INTO v_missing
      FROM unnest(v_policy.required_components) x
     WHERE NOT EXISTS (SELECT 1 FROM pub.release_manifest_entry e
                        WHERE e.release_id = p_release_id AND e.component_kind = x);
    v_errors := v_errors || v_missing;
    RETURN v_errors;
END $$;

CREATE OR REPLACE FUNCTION pub.add_release_entry(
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
    v_owners uuid[];
    v_orgs uuid[];
    v_entity uuid;
BEGIN
    PERFORM pg_advisory_xact_lock(hashtextextended('pub:release:' || p_release_id::text, 0));
    SELECT * INTO v_release FROM pub.release WHERE id = p_release_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'release_not_found', ERRCODE = '23503';
    END IF;
    PERFORM gov.require_permission(p_token, 'edit', v_release.scope_org_id, 'publication',
        'release', p_release_id::text, v_release.release_key, 'canonical');
    IF v_release.status <> 'draft' THEN
        RAISE EXCEPTION USING MESSAGE = 'release_immutable', ERRCODE = '55000';
    END IF;
    v_owners := pub.entry_owner_orgs(p_component_kind, p_row_version_ref);
    IF v_owners IS NULL OR cardinality(v_owners) = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'missing_organization_scope', ERRCODE = '42501';
    END IF;
    v_owners := v_owners || pub._draft_orgs(v_release);
    SELECT array_agg(DISTINCT x ORDER BY x) INTO v_orgs
      FROM unnest(v_owners || ARRAY[v_release.scope_org_id]) x WHERE x IS NOT NULL;
    PERFORM gov.authorize_joint(p_token, 'edit', v_orgs, 'publication',
        'release_entry', p_component_kind || ':' || p_row_version_ref::text, v_release.release_key, 'canonical');
    SELECT id, content_digest, prv.json_digest(pub._entry_content(e))
      INTO v_entry, v_existing, v_digest FROM pub.release_manifest_entry e
     WHERE release_id = p_release_id AND component_kind = p_component_kind
       AND row_version_ref = p_row_version_ref;
    IF FOUND THEN
        IF v_existing IS DISTINCT FROM v_digest THEN
            RAISE EXCEPTION USING MESSAGE = 'entry_digest_mismatch', ERRCODE = '23514';
        END IF;
        RETURN v_entry;
    END IF;
    IF p_component_kind IN ('organization','external_organization','org_unit','campus','direction',
            'education_standard','program','profile','implementation','taxonomy_version','taxonomy_category') THEN
        v_entity := pub.entry_entity_id(p_component_kind, p_row_version_ref);
        IF EXISTS (
            SELECT 1
              FROM prv.version_catalog vc
              JOIN pub.release_manifest_entry e
                ON e.release_id = p_release_id AND e.component_kind = vc.kind
               AND e.row_version_ref = vc.version_id
             WHERE vc.kind = p_component_kind
               AND vc.entity_id = v_entity
               AND vc.version_id <> p_row_version_ref
             LIMIT 1
        ) THEN
            RAISE EXCEPTION USING MESSAGE = 'manifest_duplicate_entity_version', ERRCODE = '23514';
        END IF;
    END IF;
    v_digest := prv.json_digest(pub.manifest_content(p_component_kind, p_row_version_ref));
    INSERT INTO pub.release_manifest_entry(release_id, component_kind, row_version_ref,
        scope_org_id, content_digest, entry_schema_version, required)
    VALUES (p_release_id, p_component_kind, p_row_version_ref, v_release.scope_org_id,
        v_digest, '1', true)
    RETURNING id INTO v_entry;
    INSERT INTO pub.release_manifest_reference(entry_id, referenced_kind, referenced_ref)
    SELECT v_entry, x.ref_kind, x.ref_id
      FROM pub.entry_references(p_component_kind, p_row_version_ref) x
    ON CONFLICT DO NOTHING;
    RETURN v_entry;
END $$;

CREATE OR REPLACE FUNCTION pub._release_payload(p_release_id uuid) RETURNS jsonb
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT jsonb_build_object(
        'id', r.id, 'scope_org_id', r.scope_org_id, 'channel', r.channel,
        'release_key', r.release_key, 'status', r.status,
        'manifest_digest', r.manifest_digest,
        'source_bundle_digest', r.source_bundle_digest,
        'created_at', r.created_at, 'validated_at', r.validated_at,
        'coverage_kind', r.coverage_kind,
        'coverage_criteria', r.coverage_criteria,
        'coverage', jsonb_build_object(
            'kind', r.coverage_kind,
            'criteria', r.coverage_criteria,
            'declared', r.coverage_kind IN ('full','bounded')),
        'coverage_report', (SELECT v.coverage_report FROM pub.release_validation v
                             WHERE v.release_id = r.id AND v.validation_status = 'passed'
                             ORDER BY v.validated_at DESC, v.id DESC LIMIT 1),
        'entries', COALESCE((
            SELECT jsonb_agg(jsonb_build_object(
                'component_kind', e.component_kind, 'row_version_ref', e.row_version_ref,
                'entity_id', (c.canonical ->> 'entity_id')::uuid,
                'content_digest', e.content_digest,
                'canonicalization_version', e.canonicalization_version,
                'canonical', c.canonical)
                ORDER BY e.component_kind, e.row_version_ref)
            FROM pub.release_manifest_entry e
            CROSS JOIN LATERAL (SELECT pub._entry_content(e) AS canonical) c
            WHERE e.release_id = r.id), '[]'::jsonb))
      FROM pub.release r WHERE r.id = p_release_id
$$;

-- 0005 allowed only passed -> revoked with immutable errors, but its CHECK
-- required a nonempty error list after revocation. Keep the passed report intact.
ALTER TABLE pub.release_validation DROP CONSTRAINT release_validation_check;
ALTER TABLE pub.release_validation ADD CONSTRAINT validation_result_errors
    CHECK (validation_status = 'revoked'
           OR ((validation_status = 'passed') = (cardinality(errors) = 0)));

CREATE OR REPLACE FUNCTION pub.release_validation_insert_guard() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    IF NEW.manifest_digest !~ '^[0-9a-f]{64}$' THEN
        RAISE EXCEPTION USING MESSAGE = 'digest_mismatch', ERRCODE = '23514';
    END IF;
    IF NEW.validation_status = 'revoked' OR NEW.revoked_at IS NOT NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_validation_state', ERRCODE = '23514';
    END IF;
    RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION pub.verify_release(p_token text, p_release_id uuid) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_release pub.release%ROWTYPE;
    v_validation pub.release_validation%ROWTYPE;
    v_errors text[];
    v_digest char(64);
    v_count int;
    v_integrity boolean;
    v_coverage boolean;
    v_versions smallint[];
BEGIN
    SELECT * INTO v_release FROM pub.release WHERE id = p_release_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'release_not_found', ERRCODE = '23503';
    END IF;
    PERFORM gov.authorize_joint(p_token, 'read', pub.release_required_orgs(p_release_id), 'publication',
        'release', p_release_id::text, v_release.release_key, 'published');
    SELECT * INTO v_validation FROM pub.release_validation
     WHERE release_id = p_release_id AND validation_status IN ('passed', 'revoked')
     ORDER BY validated_at DESC, id DESC LIMIT 1;
    IF NOT FOUND THEN
        RETURN jsonb_build_object('valid', false, 'errors', jsonb_build_array('validation_missing'));
    END IF;
    v_errors := '{}';
    IF v_validation.validation_status = 'revoked' OR v_validation.revoked_at IS NOT NULL THEN
        v_errors := array_append(v_errors, 'validation_revoked');
    END IF;
    v_digest := pub.compute_manifest_digest(p_release_id);
    v_errors := v_errors || pub._collect_manifest_errors(p_release_id, v_validation.policy_key,
        v_validation.policy_version, v_release.scope_org_id);
    v_errors := v_errors || pub._collect_provenance_errors(p_release_id);
    IF v_release.manifest_digest IS DISTINCT FROM v_digest THEN
        v_errors := array_append(v_errors, 'manifest_digest_mismatch');
    END IF;
    IF v_validation.manifest_digest IS DISTINCT FROM v_digest THEN
        v_errors := array_append(v_errors, 'validation_manifest_mismatch');
    END IF;
    -- Historical byte integrity is independent of today's coverage,
    -- dependency and receipt policy. Keep all current errors visible.
    IF EXISTS (SELECT 1 FROM pub.release_activation a
                WHERE a.release_id = p_release_id AND a.manifest_digest IS DISTINCT FROM v_digest) THEN
        v_errors := array_append(v_errors, 'activation_manifest_mismatch');
    END IF;
    v_integrity := NOT EXISTS (
        SELECT 1 FROM unnest(v_errors) err
         WHERE split_part(err, ':', 1) IN (
            'manifest_digest_mismatch', 'validation_manifest_mismatch',
            'activation_manifest_mismatch', 'entry_digest_mismatch',
            'manifest_unknown_or_missing_entry', 'manifest_empty',
            'policy_missing_or_inactive'));
    v_coverage := v_validation.validation_status = 'passed' AND v_validation.revoked_at IS NULL;
    IF v_validation.coverage_report IS NULL
       OR (v_release.coverage_kind = 'bounded'
           AND pub._normalize_exact_coverage(v_release.coverage_criteria) IS NULL)
       OR COALESCE(v_validation.coverage_report ->> 'status', '') <> 'passed' THEN
        v_coverage := false;
        v_errors := array_append(v_errors, 'coverage_unverified');
    END IF;
    IF v_validation.coverage_kind IS DISTINCT FROM v_release.coverage_kind
       OR v_validation.coverage_criteria IS DISTINCT FROM v_release.coverage_criteria THEN
        v_coverage := false;
        v_errors := array_append(v_errors, 'coverage_kind_mismatch');
    END IF;
    SELECT count(*), array_agg(DISTINCT canonicalization_version ORDER BY canonicalization_version)
      INTO v_count, v_versions FROM pub.release_manifest_entry WHERE release_id = p_release_id;
    RETURN jsonb_build_object('valid', cardinality(v_errors) = 0,
        'manifest_digest', v_digest, 'entries_checked', v_count,
        'errors', to_jsonb(v_errors), 'status', v_release.status,
        'entry_count', v_count, 'coverage_kind', v_release.coverage_kind,
        'coverage_verified', v_coverage, 'integrity_verified', v_integrity,
        'canonicalization_versions', v_versions);
END $$;

CREATE OR REPLACE FUNCTION pub.create_release(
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
    -- A predecessor is a cross-object reference even if no entries are copied.
    -- Lock its composition and authorize before any cached result can escape.
    IF p_supersedes_release_id IS NOT NULL THEN
        PERFORM pg_advisory_xact_lock(hashtextextended('pub:release:' || p_supersedes_release_id::text, 0));
        PERFORM 1 FROM pub.release s WHERE s.id = p_supersedes_release_id
                  AND s.scope_org_id = p_organization_id AND s.channel = p_channel FOR UPDATE;
        IF NOT FOUND THEN
            RAISE EXCEPTION USING MESSAGE = 'invalid_supersedes_release', ERRCODE = '23503';
        END IF;
        PERFORM gov.authorize_joint(p_token, 'edit', pub.release_required_orgs(p_supersedes_release_id),
            'publication', 'release', p_supersedes_release_id::text,
            (SELECT release_key FROM pub.release WHERE id = p_supersedes_release_id), 'canonical');
    END IF;
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'channel', p_channel,
            'key', p_release_key, 'bundle', p_source_bundle_digest, 'sup', p_supersedes_release_id));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN (v_stored ->> 'id')::uuid; END IF;
    END IF;
    INSERT INTO pub.release(scope_org_id, channel, release_key, source_bundle_digest,
        supersedes_release_id, created_by, coverage_kind, coverage_criteria, coverage_declared_at)
    VALUES (p_organization_id, p_channel, p_release_key, p_source_bundle_digest,
        p_supersedes_release_id, v_actor, 'full', '{}'::jsonb, clock_timestamp())
    RETURNING id INTO v_id;
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, jsonb_build_object('id', v_id));
    END IF;
    RETURN v_id;
END $$;

-- Convert only through the normal, authorized writer. No coverage report,
-- decision, receipt, validation or activation is inherited from the source.
CREATE FUNCTION pub.create_successor(
    p_token text, p_source_id uuid, p_release_key text, p_idempotency_key text DEFAULT NULL
) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_source pub.release%ROWTYPE;
    v_scope text := 'pub.create_successor:' || p_source_id::text;
    v_digest char(64);
    v_prior jsonb;
    v_id uuid;
    e pub.release_manifest_entry%ROWTYPE;
BEGIN
    PERFORM pg_advisory_xact_lock(hashtextextended('pub:release:' || p_source_id::text, 0));
    SELECT * INTO STRICT v_source FROM pub.release WHERE id = p_source_id FOR UPDATE;
    PERFORM gov.authorize_joint(p_token, 'edit', pub.release_required_orgs(p_source_id),
        'publication', 'release', p_source_id::text, v_source.release_key, 'canonical');
    PERFORM gov.require_permission(p_token, 'edit', v_source.scope_org_id,
        'publication', 'release', p_release_key, 'not_applicable', 'canonical');
    v_digest := pub.compute_manifest_digest(p_source_id);
    IF v_source.status <> 'draft' AND (
        v_source.manifest_digest IS DISTINCT FROM v_digest
        OR NOT EXISTS (SELECT 1 FROM pub.release_validation v WHERE v.release_id = p_source_id
                        AND v.validation_status = 'passed' AND v.manifest_digest = v_digest)
    ) THEN
        RAISE EXCEPTION USING MESSAGE = 'manifest_digest_mismatch', ERRCODE = '23514';
    END IF;
    IF p_idempotency_key IS NOT NULL THEN
        v_prior := ing.idempotent_lookup(v_scope, p_idempotency_key, prv.json_digest(
            jsonb_build_object('source', p_source_id, 'key', p_release_key, 'manifest', v_digest)));
        IF v_prior IS NOT NULL THEN RETURN (v_prior->>'id')::uuid; END IF;
    END IF;
    v_id := pub.create_release(p_token, v_source.scope_org_id, v_source.channel,
                               p_release_key, v_source.source_bundle_digest, p_source_id);
    FOR e IN SELECT * FROM pub.release_manifest_entry WHERE release_id = p_source_id
             ORDER BY component_kind, row_version_ref
    LOOP
        IF e.content_digest IS DISTINCT FROM prv.json_digest(pub._entry_content(e)) THEN
            RAISE EXCEPTION USING MESSAGE = 'entry_digest_mismatch', ERRCODE = '23514';
        END IF;
        PERFORM pub.add_release_entry(p_token, v_id, e.component_kind, e.row_version_ref);
    END LOOP;
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, jsonb_build_object('id', v_id));
    END IF;
    RETURN v_id;
END $$;
REVOKE ALL ON FUNCTION pub.create_successor(text,uuid,text,text),
    pub._legacy_content(text,uuid,timestamptz), pub._entry_content(pub.release_manifest_entry),
    pub._current_entry_only(), pub._draft_reference_only() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pub.create_successor(text,uuid,text,text) TO andromeda_db2_editor;

-- 0006 chose the first scope. Preserve both the previous assignment and
-- all surviving candidate evidence. No lexical ordering can prove ownership.
CREATE TABLE db2_meta.legacy_claim_review (
    claim_id uuid PRIMARY KEY REFERENCES prv.claim(id),
    previous_assignment uuid,
    candidate_orgs uuid[] NOT NULL,
    previous_link_assignments jsonb NOT NULL,
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE TABLE db2_meta.legacy_claim_resolution (
    claim_id uuid PRIMARY KEY REFERENCES db2_meta.legacy_claim_review(claim_id),
    replacement_id uuid NOT NULL UNIQUE REFERENCES prv.claim(id),
    decision_id uuid NOT NULL UNIQUE REFERENCES gov.editorial_decision(id),
    actor_id uuid NOT NULL REFERENCES gov.actor(id),
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    CHECK (claim_id <> replacement_id)
);
ALTER TABLE db2_meta.legacy_claim_review ENABLE ROW LEVEL SECURITY;
ALTER TABLE db2_meta.legacy_claim_resolution ENABLE ROW LEVEL SECURITY;
CREATE TRIGGER review_immutable BEFORE UPDATE OR DELETE ON db2_meta.legacy_claim_review
    FOR EACH ROW EXECUTE FUNCTION prv.immutable_row();
CREATE TRIGGER resolution_immutable BEFORE UPDATE OR DELETE ON db2_meta.legacy_claim_resolution
    FOR EACH ROW EXECUTE FUNCTION prv.immutable_row();

LOCK TABLE prv.claim, prv.claim_scope, prv.evidence_link IN ACCESS EXCLUSIVE MODE;
WITH candidates AS (
    SELECT claim_id, scope_id AS org FROM prv.claim_scope WHERE scope_kind = 'organization'
    UNION SELECT c.id, o.organization_id FROM prv.claim c JOIN prv.observation o ON o.id = c.observation_id
    UNION SELECT el.claim_id, o.organization_id FROM prv.evidence_link el JOIN prv.observation o ON o.id = el.observation_id
    UNION SELECT el.claim_id, f.organization_id FROM prv.evidence_link el JOIN prv.document_fragment f ON f.id = el.fragment_id
), by_claim AS (
    SELECT claim_id, array_agg(org ORDER BY org) AS orgs FROM candidates
     WHERE org IS NOT NULL GROUP BY claim_id
)
INSERT INTO db2_meta.legacy_claim_review(claim_id, previous_assignment, candidate_orgs, previous_link_assignments)
SELECT c.id, c.organization_id, COALESCE(b.orgs, '{}'::uuid[]),
       COALESCE((SELECT jsonb_object_agg(el.id::text, el.organization_id)
                   FROM prv.evidence_link el WHERE el.claim_id = c.id), '{}'::jsonb)
  FROM prv.claim c LEFT JOIN by_claim b ON b.claim_id = c.id
 WHERE c.organization_id IS NULL OR b.orgs IS DISTINCT FROM ARRAY[c.organization_id]
    OR EXISTS (SELECT 1 FROM prv.evidence_link el WHERE el.claim_id = c.id
                AND el.organization_id IS DISTINCT FROM c.organization_id);

ALTER TABLE prv.claim DISABLE TRIGGER claim_immutable;
ALTER TABLE prv.evidence_link DISABLE TRIGGER evidence_link_immutable;
UPDATE prv.claim c SET organization_id = NULL
  FROM db2_meta.legacy_claim_review q WHERE q.claim_id = c.id;
UPDATE prv.evidence_link e SET organization_id = NULL
  FROM db2_meta.legacy_claim_review q WHERE q.claim_id = e.claim_id;
ALTER TABLE prv.claim ENABLE TRIGGER claim_immutable;
ALTER TABLE prv.evidence_link ENABLE TRIGGER evidence_link_immutable;

-- The original evidence is never relabelled. Review links a newly supported
-- claim for the same predicate to the quarantined one, with all scopes present.
CREATE FUNCTION prv.resolve_legacy_claim(
    p_token text, p_claim_id uuid, p_replacement_id uuid, p_decision_id uuid
) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    q db2_meta.legacy_claim_review%ROWTYPE;
    c prv.claim%ROWTYPE;
    v_actor uuid;
BEGIN
    SELECT * INTO STRICT q FROM db2_meta.legacy_claim_review WHERE claim_id = p_claim_id;
    SELECT * INTO STRICT c FROM prv.claim WHERE id = p_replacement_id;
    IF c.organization_id IS NULL OR NOT c.organization_id = ANY(q.candidate_orgs) THEN
        RAISE EXCEPTION USING MESSAGE = 'scope_mismatch', ERRCODE = '23514';
    END IF;
    v_actor := prv.require_owner_action(p_token, 'decide', c.subject_kind, c.subject_id,
        array_remove(q.candidate_orgs || ARRAY[q.previous_assignment], NULL), 'provenance',
        'claim', p_claim_id::text, 'not_applicable', 'canonical');
    IF NOT EXISTS (
        SELECT 1 FROM prv.claim old
        JOIN gov.editorial_decision d ON d.id = p_decision_id
        JOIN prv.evidence_link el ON el.claim_id = p_replacement_id
        WHERE old.id = p_claim_id AND old.subject_kind = c.subject_kind
          AND old.subject_id = c.subject_id AND old.predicate = c.predicate
          AND c.claim_status IN ('candidate', 'accepted') AND c.recorded_at >= q.recorded_at
          AND el.observation_id = c.observation_id AND el.organization_id = c.organization_id
          AND EXISTS (SELECT 1 FROM prv.supporting_evidence se WHERE se.id = el.id)
          AND d.organization_id = c.organization_id AND d.status = 'effective'
          AND d.decision_kind = 'resolve' AND d.actor_id = v_actor
          AND d.target_refs @> ARRAY[p_claim_id::text, p_replacement_id::text]
          AND d.evidence_refs @> ARRAY[el.id::text] AND d.recorded_at >= el.recorded_at
    ) THEN
        RAISE EXCEPTION USING MESSAGE = 'legacy_resolution_missing_basis', ERRCODE = '23514';
    END IF;
    PERFORM prv.require_provenance(c.observation_id, p_decision_id, c.organization_id, clock_timestamp());
    INSERT INTO db2_meta.legacy_claim_resolution(claim_id, replacement_id, decision_id, actor_id)
    VALUES (p_claim_id, p_replacement_id, p_decision_id, v_actor);
    RETURN p_replacement_id;
END $$;
REVOKE ALL ON FUNCTION prv.resolve_legacy_claim(text,uuid,uuid,uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION prv.resolve_legacy_claim(text,uuid,uuid,uuid) TO andromeda_db2_reviewer;
