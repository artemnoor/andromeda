-- Do not involve the cross-domain projection when serializing a single
-- academic subject. Preserve the 0005 serializer for structural records,
-- including the original fallbacks and legacy release read path.
ALTER FUNCTION pub.canonical_entry(text,uuid) RENAME TO _structural_entry;
CREATE FUNCTION pub.canonical_entry(p_kind text,p_ref uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path=pg_catalog,pg_temp AS $$
DECLARE v_json jsonb;
BEGIN
    IF p_kind<>'joint_agreement' AND EXISTS (SELECT FROM idn.builtin_writer WHERE kind=p_kind) THEN
        SELECT canonical_json INTO v_json FROM prv.academic_version_catalog
         WHERE kind=p_kind AND version_id=p_ref;
        IF NOT FOUND THEN RAISE EXCEPTION 'canonical_entry_missing' USING ERRCODE='23503'; END IF;
        RETURN v_json;
    END IF;
    RETURN pub._structural_entry(p_kind,p_ref);
END $$;
REVOKE ALL ON FUNCTION pub.canonical_entry, pub._structural_entry FROM PUBLIC;

-- PG16 can estimate a materialized CTE of 1,459 supporting links at one
-- row, putting the evidence_link lookup inside a document-chain scan for
-- every link. Prefer set joins only within this set-valued validation.
-- Predicate, source-chain and receipt checks remain exactly those of 0010.
ALTER FUNCTION pub._collect_provenance_errors(uuid) SET enable_nestloop=off;

-- A release needs just one version per subject. Never backfill IDs into
-- older manifests. Drafts that predate 0012 still consult the authoritative
-- resolver for their old entries. New manifests use a bounded index lookup.
-- The verification path still independently resolves all live subjects.
ALTER TABLE pub.release_manifest_entry ADD COLUMN subject_ref uuid;
CREATE UNIQUE INDEX manifest_subject_idx
  ON pub.release_manifest_entry(release_id,component_kind,subject_ref);

CREATE FUNCTION pub._manifest_subject() RETURNS trigger
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    NEW.subject_ref:=pub.entry_entity_id(NEW.component_kind,NEW.row_version_ref);
    IF EXISTS (
        SELECT FROM pub.release_manifest_entry e WHERE e.release_id=NEW.release_id
           AND e.component_kind=NEW.component_kind AND e.subject_ref=NEW.subject_ref
    ) OR EXISTS (
        SELECT FROM pub.release_manifest_entry e WHERE e.release_id=NEW.release_id
           AND e.component_kind=NEW.component_kind AND e.subject_ref IS NULL
           AND pub.entry_entity_id(e.component_kind,e.row_version_ref)=NEW.subject_ref
    ) THEN RAISE EXCEPTION 'manifest_duplicate_entity_version' USING ERRCODE='23514'; END IF;
    RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION pub._manifest_subject FROM PUBLIC;
CREATE TRIGGER manifest_subject BEFORE INSERT ON pub.release_manifest_entry
    FOR EACH ROW EXECUTE FUNCTION pub._manifest_subject();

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

-- Resolve live ownership once for each distinct designation owner and
-- subject, even when a release includes thousands of their names. The
-- designation branch of prv._canonical_direct_orgs uses exactly these
-- three attributes. Keep the existing resolver, including its treatment
-- of unknown kinds, missing rows and joint owners. Other components stay
-- separate. This does not cache authority across statements.
CREATE OR REPLACE FUNCTION pub._manifest_orgs(p_release_id uuid) RETURNS uuid[]
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
 WITH representatives AS MATERIALIZED (
    SELECT DISTINCT ON (d.organization_id,d.subject_kind,d.subject_id,
                        CASE WHEN d.id IS NULL THEN e.row_version_ref END)
           e.row_version_ref AS ref
      FROM pub.release_manifest_entry e LEFT JOIN core.entity_designation d ON d.id=e.row_version_ref
     WHERE e.release_id=p_release_id AND e.component_kind='designation'
 )
 SELECT ARRAY(
    SELECT scope_org_id FROM pub.release WHERE id=p_release_id
    UNION
    SELECT unnest(pub.entry_owner_orgs(e.component_kind,e.row_version_ref))
      FROM pub.release_manifest_entry e
     WHERE e.release_id=p_release_id AND e.component_kind<>'designation'
    UNION
    SELECT unnest(pub.entry_owner_orgs('designation',ref)) FROM representatives
    ORDER BY 1)
$$;

-- Full releases have no extra organization array. The contributors are
-- already unique by (release_id, organization_id). Only the exact bounded
-- case needs to normalize a union of two independent sources.
CREATE OR REPLACE FUNCTION pub._draft_orgs(r pub.release) RETURNS uuid[]
LANGUAGE plpgsql STABLE SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    IF r.coverage_kind='bounded' AND r.coverage_criteria->>'selection'='exact-v1' THEN
        RETURN ARRAY(
            SELECT organization_id FROM pub.release_contributor WHERE release_id=r.id
            UNION SELECT x::uuid FROM jsonb_array_elements_text(r.coverage_criteria->'scope_org_ids') x
            ORDER BY 1);
    END IF;
    RETURN ARRAY(SELECT organization_id FROM pub.release_contributor
                  WHERE release_id=r.id ORDER BY organization_id);
END $$;
