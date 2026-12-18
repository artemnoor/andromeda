-- One trusted, statically typed projection per additional domain. Never execute
-- SQL supplied by a caller. A migration composes adapters using UNION ALL.
CREATE VIEW pub.domain_revision WITH (security_invoker=true) AS
SELECT NULL::text channel, NULL::text kind, NULL::uuid version_id, NULL::uuid entity_id,
       NULL::uuid root_org, NULL::uuid[] owners, NULL::date valid_from, NULL::date valid_to,
       NULL::boolean valid_from_open, NULL::boolean valid_to_open, NULL::timestamptz recorded_at,
       NULL::uuid supersedes_version_id, NULL::uuid observation_id, NULL::uuid decision_id,
       NULL::jsonb fields, NULL::jsonb dependencies
 WHERE false;
REVOKE ALL ON pub.domain_revision FROM PUBLIC;

CREATE FUNCTION pub._domain_row(k text, ref uuid) RETURNS pub.domain_revision
LANGUAGE plpgsql STABLE SET search_path=pg_catalog,pg_temp AS $$
DECLARE d pub.domain_revision;
BEGIN
    SELECT * INTO STRICT d FROM pub.domain_revision WHERE kind=k AND version_id=ref;
    IF k !~ '^ext_[a-z][a-z_]*$' OR d.channel IS NULL OR d.channel='academic'
       OR d.entity_id IS NULL OR d.root_org IS NULL OR d.owners IS NULL
       OR array_ndims(d.owners) IS DISTINCT FROM 1 OR array_position(d.owners,NULL) IS NOT NULL
       OR NOT d.root_org=ANY(d.owners)
       OR EXISTS (SELECT FROM unnest(d.owners) o WHERE NOT EXISTS (SELECT FROM core.organization WHERE id=o))
       OR d.recorded_at IS NULL OR d.valid_from_open IS NULL OR d.valid_to_open IS NULL
       OR (d.valid_from_open AND d.valid_from IS NOT NULL) OR (d.valid_to_open AND d.valid_to IS NOT NULL)
       OR d.valid_from>d.valid_to OR jsonb_typeof(d.fields) IS DISTINCT FROM 'object'
       OR jsonb_typeof(d.dependencies) IS DISTINCT FROM 'array'
       OR EXISTS (SELECT FROM jsonb_to_recordset(d.dependencies) dep(kind text,id uuid)
                   WHERE dep.kind IS NULL OR dep.id IS NULL)
       OR NOT EXISTS (SELECT FROM prv.observation o JOIN gov.editorial_decision ed
                       ON ed.organization_id=o.organization_id
                      WHERE o.id=d.observation_id AND ed.id=d.decision_id AND o.organization_id=d.root_org)
    THEN RAISE EXCEPTION 'invalid_domain_revision' USING ERRCODE='23514'; END IF;
    RETURN d;
END $$;

-- Existing academic serializers remain available for old manifests. Only the
-- reserved ext_ namespace may enter the domain adapter.
ALTER FUNCTION pub.entry_entity_id(text,uuid) RENAME TO _academic_entity;
ALTER FUNCTION pub.entry_owner_orgs(text,uuid) RENAME TO _academic_owners;

ALTER FUNCTION pub.entry_references(text,uuid) RENAME TO _academic_edges;
ALTER FUNCTION pub.manifest_content(text,uuid) RENAME TO _academic_content;

CREATE FUNCTION pub.entry_entity_id(p_kind text,p_ref uuid) RETURNS uuid
LANGUAGE plpgsql STABLE SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    IF left(p_kind,4)='ext_' THEN RETURN (pub._domain_row(p_kind,p_ref)).entity_id; END IF;
    RETURN pub._academic_entity(p_kind,p_ref);
END $$;

CREATE FUNCTION pub.entry_owner_orgs(p_kind text,p_ref uuid) RETURNS uuid[]
LANGUAGE plpgsql STABLE SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    IF left(p_kind,4)='ext_' THEN RETURN (pub._domain_row(p_kind,p_ref)).owners; END IF;
    RETURN pub._academic_owners(p_kind,p_ref);
END $$;

-- One set-valued projection for scalar receipts and structural evidence.
-- Keep it inlineable so a whole release does not invoke a full union per row.
CREATE VIEW pub.academic_period WITH (security_invoker=true) AS
SELECT kind,version_id,entity_id,recorded_at,supersedes_version_id,
       valid_from,valid_to,valid_from_open,valid_to_open,observation_id,decision_id,canonical_json->'fields' AS receipt_fields
  FROM prv.version_catalog
UNION ALL
SELECT 'joint_agreement',version_id,entity_id,recorded_at,supersedes_version_id,
       valid_from,valid_to,valid_from_open,valid_to_open,observation_id,decision_id,NULL::jsonb FROM core.joint_agreement_version
UNION ALL
SELECT 'classifier_entry',id,id,recorded_at,NULL::uuid,
       valid_from,valid_to,valid_from_open,valid_to_open,observation_id,decision_id,NULL::jsonb FROM prg.classifier_entry
UNION ALL
SELECT 'designation',id,id,recorded_at,NULL::uuid,
       valid_from,valid_to,valid_from_open,valid_to_open,observation_id,decision_id,NULL::jsonb FROM core.entity_designation
UNION ALL
SELECT 'org_relation',id,id,recorded_at,NULL::uuid,
       valid_from,valid_to,valid_from_open,valid_to_open,observation_id,decision_id,NULL::jsonb FROM core.org_relation
UNION ALL
SELECT 'program_owner',id,id,recorded_at,NULL::uuid,
       valid_from,valid_to,valid_from_open,valid_to_open,observation_id,decision_id,NULL::jsonb FROM prg.program_owner
UNION ALL
SELECT 'program_unit',id,id,recorded_at,NULL::uuid,
       valid_from,valid_to,valid_from_open,valid_to_open,observation_id,decision_id,NULL::jsonb FROM prg.program_unit
UNION ALL
SELECT 'implementation_unit',id,id,recorded_at,NULL::uuid,
       valid_from,valid_to,valid_from_open,valid_to_open,observation_id,decision_id,NULL::jsonb FROM prg.implementation_unit
UNION ALL
SELECT 'implementation_campus',id,id,recorded_at,NULL::uuid,
       valid_from,valid_to,valid_from_open,valid_to_open,observation_id,decision_id,NULL::jsonb FROM prg.implementation_campus
UNION ALL
SELECT 'implementation_participant',id,id,recorded_at,NULL::uuid,
       valid_from,valid_to,valid_from_open,valid_to_open,observation_id,decision_id,NULL::jsonb FROM prg.implementation_participant
UNION ALL
SELECT 'program_relation',id,id,recorded_at,NULL::uuid,
       valid_from,valid_to,valid_from_open,valid_to_open,observation_id,decision_id,NULL::jsonb FROM prg.program_relation;
REVOKE ALL ON pub.academic_period FROM PUBLIC;

CREATE VIEW pub.entry_basis WITH (security_invoker=true) AS
SELECT kind,version_id,observation_id,decision_id,receipt_fields FROM pub.academic_period
UNION ALL SELECT kind,version_id,observation_id,decision_id,NULL::jsonb FROM pub.domain_revision;
REVOKE ALL ON pub.entry_basis FROM PUBLIC;

CREATE OR REPLACE FUNCTION pub.entry_provenance(p_kind text,p_ref uuid)
RETURNS TABLE(observation_id uuid,decision_id uuid)
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
 SELECT b.observation_id,b.decision_id FROM pub.entry_basis b WHERE b.kind=p_kind AND b.version_id=p_ref
$$;

CREATE FUNCTION pub.entry_references(p_kind text,p_ref uuid)
RETURNS TABLE(ref_kind text,ref_id uuid)
-- A component typically references a handful of subjects. This estimate
-- avoids multiplying the recursive frontier by 1000 in the join planner.
-- It is not a limit on the number of partners or dependencies.
LANGUAGE plpgsql STABLE ROWS 4 SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    IF left(p_kind,4)='ext_' THEN
        RETURN QUERY SELECT DISTINCT x.kind,x.id FROM
            jsonb_to_recordset((pub._domain_row(p_kind,p_ref)).dependencies) x(kind text,id uuid);
    ELSE RETURN QUERY SELECT * FROM pub._academic_edges(p_kind,p_ref); END IF;
END $$;

CREATE FUNCTION pub.manifest_content(p_kind text,p_ref uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path=pg_catalog,pg_temp SET TimeZone='UTC' SET DateStyle='ISO, YMD' AS $$
DECLARE d pub.domain_revision;
BEGIN
    IF left(p_kind,4)='ext_' THEN
        d:=pub._domain_row(p_kind,p_ref);
        RETURN to_jsonb(d)-'recorded_at'-'dependencies';
    END IF;
    RETURN pub._academic_content(p_kind,p_ref);
END $$;
REVOKE ALL ON FUNCTION pub.entry_entity_id(text,uuid),pub.entry_owner_orgs(text,uuid),
 pub.entry_provenance(text,uuid),pub.entry_references(text,uuid),pub.manifest_content(text,uuid),
 pub._domain_row(text,uuid) FROM PUBLIC;

-- Topics are derived from the validated publication event, never from user JSON.
CREATE FUNCTION pub._channel_topic() RETURNS trigger
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
DECLARE ev pub.publication_event;
BEGIN
    SELECT * INTO STRICT ev FROM pub.publication_event WHERE id=NEW.publication_event_id;
    IF ev.channel !~ '^[a-z][a-z0-9_]*$' THEN
        RAISE EXCEPTION 'invalid_publication_channel' USING ERRCODE='23514';
    END IF;
    NEW.topic:=ev.channel||'.release.'||CASE ev.event_type
        WHEN 'published' THEN 'activated' ELSE ev.event_type END;
    RETURN NEW;
END $$;
CREATE TRIGGER outbox_channel BEFORE INSERT ON pub.outbox_event
 FOR EACH ROW EXECUTE FUNCTION pub._channel_topic();
REVOKE ALL ON FUNCTION pub._channel_topic() FROM PUBLIC;

-- Freeze the timezone policy only for NEW rows. 0006/0008 writers used
-- their session settings. Re-render those only in an attested environment.
-- These two legacy projections depend on mutable data outside the version.
-- Capture just those bytes. Never manufacture a payload for an older release.
ALTER TABLE pub.release_manifest_entry ADD COLUMN frozen_content jsonb;
ALTER TABLE pub.release_manifest_entry ADD COLUMN writer_zone text CHECK (writer_zone='UTC');
ALTER TABLE pub.release_manifest_entry ALTER COLUMN writer_zone SET DEFAULT 'UTC';

CREATE OR REPLACE FUNCTION pub._entry_content(e pub.release_manifest_entry) RETURNS jsonb
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
 SELECT CASE
   WHEN e.canonicalization_version=1 THEN pub._legacy_content(e.component_kind,e.row_version_ref,e.recorded_at)
   WHEN e.writer_zone IS NULL THEN pub._academic_content(e.component_kind,e.row_version_ref)
   WHEN e.component_kind IN ('joint_agreement','org_relation') THEN e.frozen_content
   ELSE pub.manifest_content(e.component_kind,e.row_version_ref) END
$$;

CREATE OR REPLACE FUNCTION pub._current_entry_only() RETURNS trigger
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    IF NEW.writer_zone IS DISTINCT FROM 'UTC' OR NEW.canonicalization_version<>2 OR EXISTS (
        SELECT FROM pub.release_manifest_entry WHERE release_id=NEW.release_id AND canonicalization_version=1
    ) THEN RAISE EXCEPTION 'legacy_successor_required' USING ERRCODE='23514'; END IF;
    NEW.frozen_content:=NULL;
    IF NEW.component_kind IN ('joint_agreement','org_relation') THEN
        NEW.frozen_content:=pub.manifest_content(NEW.component_kind,NEW.row_version_ref);
        IF prv.json_digest(NEW.frozen_content) IS DISTINCT FROM NEW.content_digest THEN
            RAISE EXCEPTION 'manifest_capture_mismatch' USING ERRCODE='23514';
        END IF;
    END IF;
    RETURN NEW;
END $$;
