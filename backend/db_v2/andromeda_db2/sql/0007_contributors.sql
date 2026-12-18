-- Insertion already takes the release row lock. Remember foreign owners as
-- contributions are made, so a sequence of N inserts need not scan N² entries.
-- This is a lower bound. Whole-release operations also re-resolve live ownership.
CREATE TABLE pub.release_contributor (
    release_id uuid NOT NULL REFERENCES pub.release(id),
    organization_id uuid NOT NULL REFERENCES core.organization(id),
    PRIMARY KEY (release_id, organization_id)
);
ALTER TABLE pub.release_contributor ENABLE ROW LEVEL SECURITY;
CREATE TRIGGER contributor_immutable BEFORE UPDATE OR DELETE ON pub.release_contributor
    FOR EACH ROW EXECUTE FUNCTION prv.immutable_row();

INSERT INTO pub.release_contributor
SELECT DISTINCT e.release_id, x
  FROM pub.release_manifest_entry e JOIN pub.release r ON r.id = e.release_id
 CROSS JOIN LATERAL unnest(pub.entry_owner_orgs(e.component_kind, e.row_version_ref)) x
 WHERE x <> r.scope_org_id;

CREATE FUNCTION pub._remember_contributor() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    INSERT INTO pub.release_contributor
    SELECT NEW.release_id, x FROM pub.release r
     CROSS JOIN LATERAL unnest(pub.entry_owner_orgs(NEW.component_kind, NEW.row_version_ref)) x
     WHERE r.id = NEW.release_id AND x <> r.scope_org_id
    ON CONFLICT DO NOTHING;
    RETURN NEW;
END $$;
CREATE TRIGGER record_contributor AFTER INSERT ON pub.release_manifest_entry
    FOR EACH ROW EXECUTE FUNCTION pub._remember_contributor();

CREATE FUNCTION pub._draft_orgs(r pub.release) RETURNS uuid[]
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp
AS $$
    SELECT ARRAY(
        SELECT organization_id FROM pub.release_contributor WHERE release_id = r.id
        UNION
        SELECT x::uuid FROM jsonb_array_elements_text(
            CASE WHEN r.coverage_kind = 'bounded'
                 THEN pub._normalize_exact_coverage(r.coverage_criteria)->'scope_org_ids' END) x
        ORDER BY 1)
$$;

CREATE FUNCTION pub._manifest_orgs(p_release_id uuid) RETURNS uuid[]
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp
AS $$
    SELECT ARRAY(
        SELECT scope_org_id FROM pub.release WHERE id = p_release_id
        UNION
        SELECT unnest(pub.entry_owner_orgs(e.component_kind, e.row_version_ref))
          FROM pub.release_manifest_entry e WHERE e.release_id = p_release_id
        ORDER BY 1)
$$;

CREATE OR REPLACE FUNCTION pub.release_required_orgs(p_release_id uuid) RETURNS uuid[]
LANGUAGE plpgsql STABLE SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    r pub.release%ROWTYPE;
BEGIN
    SELECT * INTO r FROM pub.release WHERE id = p_release_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'release_not_found', ERRCODE = '23503';
    END IF;
    RETURN ARRAY(
        SELECT unnest(pub._manifest_orgs(r.id))
        UNION
        SELECT unnest(pub._draft_orgs(r))
        ORDER BY 1);
END $$;
REVOKE ALL ON FUNCTION pub._remember_contributor(), pub._draft_orgs(pub.release),
    pub._manifest_orgs(uuid) FROM PUBLIC;
