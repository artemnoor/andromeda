-- Platform headers are common. Each contract has its own typed payload
-- table. Only reviewed migrations running as owner install a contract.
-- Operations spanning several rows need a write conflict on stale MVCC
-- snapshots. Distinct scopes never serialize one another. Only successful
-- transactions advance these counters. Neither counter describes event time.
CREATE TABLE gov.mutation_epoch (
    scope text PRIMARY KEY,
    epoch bigint NOT NULL
);
INSERT INTO gov.mutation_epoch VALUES ('identity_lineage',0),('domain_registry',0);
ALTER TABLE gov.mutation_epoch ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON gov.mutation_epoch FROM PUBLIC;
CREATE FUNCTION gov._advance_epoch(p_scope text) RETURNS void
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    UPDATE gov.mutation_epoch SET epoch=epoch+1 WHERE scope=p_scope;
    IF NOT FOUND THEN RAISE EXCEPTION 'mutation_epoch_missing' USING ERRCODE='23514'; END IF;
END $$;
REVOKE ALL ON FUNCTION gov._advance_epoch FROM PUBLIC;

CREATE SCHEMA ext;
REVOKE ALL ON SCHEMA ext FROM PUBLIC;
GRANT USAGE ON SCHEMA ext TO andromeda_db2_editor, andromeda_db2_importer, andromeda_db2_reviewer;

CREATE FUNCTION ext._channel_allowed(ch text) RETURNS boolean
LANGUAGE sql IMMUTABLE SET search_path=pg_catalog,pg_temp AS $$
 SELECT ch ~ '^[a-z][a-z0-9_]{0,39}$' AND ch NOT IN (
   'academic','ingestion','publication','governance','administration','identity',
   'core','platform','not_applicable','unknown','omitted','unrestricted')
$$;
CREATE TABLE ext.domain_type (
    kind text PRIMARY KEY CHECK (kind ~ '^ext_[a-z][a-z0-9_]{0,39}$'),
    channel text NOT NULL CHECK (ext._channel_allowed(channel)),
    current_version integer NOT NULL
);
CREATE TABLE ext.contract (
    kind text NOT NULL REFERENCES ext.domain_type(kind),
    schema_version integer NOT NULL CHECK (schema_version > 0),
    fields jsonb NOT NULL CHECK (jsonb_typeof(fields)='object' AND fields <> '{}'),
    schema_digest text NOT NULL CHECK (schema_digest ~ '^[0-9a-f]{64}$'),
    PRIMARY KEY (kind,schema_version)
);
-- Also used by trusted, manually projected domains. A structural field
-- requires the revision's evidence. It never exempts a registered scalar.
CREATE TABLE ext.structural_field (
    kind text NOT NULL CHECK (kind ~ '^ext_[a-z][a-z0-9_]*$'),
    field_key text NOT NULL CHECK (field_key ~ '^[a-z][a-z0-9_]*$'),
    PRIMARY KEY (kind,field_key)
);
CREATE TABLE ext.subject (
    kind text NOT NULL REFERENCES ext.domain_type(kind),
    id uuid NOT NULL,
    organization_id uuid NOT NULL REFERENCES core.organization(id),
    PRIMARY KEY (kind,id),
    UNIQUE (kind,id,organization_id),
    FOREIGN KEY (kind,id) REFERENCES idn.identity(entity_kind,entity_id)
);
CREATE INDEX ext_subject_org_idx ON ext.subject(organization_id,kind,id);
CREATE TABLE ext.revision (
    version_id uuid PRIMARY KEY,
    kind text NOT NULL,
    schema_version integer NOT NULL,
    entity_id uuid NOT NULL,
    organization_id uuid NOT NULL,
    ordinal bigint NOT NULL CHECK (ordinal > 0),
    owners uuid[] NOT NULL CHECK (array_ndims(owners)=1 AND cardinality(owners)>0
        AND array_position(owners,NULL) IS NULL AND organization_id=ANY(owners)),
    observation_id uuid NOT NULL REFERENCES prv.observation(id),
    decision_id uuid NOT NULL REFERENCES gov.editorial_decision(id),
    valid_from date CHECK (isfinite(valid_from)),
    valid_to date CHECK (isfinite(valid_to)),
    valid_from_open boolean NOT NULL,
    valid_to_open boolean NOT NULL,
    recorded_at timestamptz NOT NULL CHECK (isfinite(recorded_at)),
    supersedes_version_id uuid,
    CHECK (valid_from < valid_to),
    CHECK (NOT valid_from_open OR valid_from IS NULL),
    CHECK (NOT valid_to_open OR valid_to IS NULL),
    CHECK (supersedes_version_id IS DISTINCT FROM version_id),
    UNIQUE (kind,entity_id,ordinal),
    UNIQUE (kind,entity_id,version_id),
    UNIQUE (version_id,kind,schema_version),
    FOREIGN KEY (kind,schema_version) REFERENCES ext.contract(kind,schema_version),
    FOREIGN KEY (kind,entity_id,organization_id) REFERENCES ext.subject(kind,id,organization_id),
    FOREIGN KEY (kind,entity_id,supersedes_version_id) REFERENCES ext.revision(kind,entity_id,version_id)
);
CREATE INDEX ext_predecessor_idx ON ext.revision(supersedes_version_id);
CREATE INDEX ext_revision_scope_idx ON ext.revision(organization_id,kind,recorded_at);
CREATE TABLE ext.edge (
    version_id uuid NOT NULL REFERENCES ext.revision(version_id),
    ref_kind text NOT NULL,
    ref_id uuid NOT NULL,
    PRIMARY KEY (version_id,ref_kind,ref_id),
    FOREIGN KEY (ref_kind,ref_id) REFERENCES idn.identity(entity_kind,entity_id)
);
CREATE INDEX ext_edge_target_idx ON ext.edge(ref_kind,ref_id);

CREATE FUNCTION ext._protect(tab regclass) RETURNS void
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    EXECUTE format('ALTER TABLE %s ENABLE ROW LEVEL SECURITY',tab);
    EXECUTE format('CREATE TRIGGER immutable BEFORE UPDATE OR DELETE ON %s
                    FOR EACH ROW EXECUTE FUNCTION prv.immutable_row()',tab);
END $$;
SELECT ext._protect(oid) FROM pg_class WHERE relnamespace='ext'::regnamespace
    AND relkind='r' AND relname<>'domain_type';
ALTER TABLE ext.domain_type ENABLE ROW LEVEL SECURITY;
-- The type name and channel never change. The installed version pointer
-- supplies a physical write conflict for stale concurrent writers.
CREATE FUNCTION ext._advance_type() RETURNS trigger
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    IF TG_OP='DELETE' OR NEW.kind<>OLD.kind OR NEW.channel<>OLD.channel
       OR NEW.current_version<>OLD.current_version+1 THEN
        RAISE EXCEPTION 'immutable_contract' USING ERRCODE='55000';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER advance_type BEFORE UPDATE OR DELETE ON ext.domain_type
  FOR EACH ROW EXECUTE FUNCTION ext._advance_type();

-- Payload is a derived projection, never storage. Install regenerates only
-- this view from the complete registry. A manual adapter remains independent.
CREATE VIEW ext.payload WITH (security_invoker=true) AS
 SELECT NULL::uuid version_id, NULL::jsonb fields WHERE false;
CREATE VIEW ext.projected WITH (security_invoker=true) AS
SELECT t.channel,r.kind,r.version_id,r.entity_id,r.organization_id AS root_org,r.owners,
       r.valid_from,r.valid_to,r.valid_from_open,r.valid_to_open,r.recorded_at,
       r.supersedes_version_id,r.observation_id,r.decision_id,p.fields,
       coalesce((SELECT jsonb_agg(jsonb_build_object('kind',e.ref_kind,'id',e.ref_id)
                                     ORDER BY e.ref_kind COLLATE "C",e.ref_id)
                   FROM ext.edge e WHERE e.version_id=r.version_id),'[]') AS dependencies
  FROM ext.revision r JOIN ext.domain_type t USING(kind)
  JOIN ext.payload p USING(version_id);
CREATE VIEW pub.domain_catalog WITH (security_invoker=true) AS
 SELECT * FROM pub.domain_revision
 UNION ALL SELECT * FROM ext.projected;
REVOKE ALL ON pub.domain_catalog FROM PUBLIC;

-- Views bound to the old OID (notably pub.academic_period) deliberately keep
-- their academic scope. Canonical readers and receipt validation use the union.
ALTER VIEW prv.version_catalog RENAME TO academic_version_catalog;
CREATE VIEW prv.version_catalog WITH (security_invoker=true) AS
 SELECT * FROM prv.academic_version_catalog
 UNION ALL
 SELECT d.kind,d.version_id,d.entity_id,d.root_org,d.valid_from,d.valid_to,
        d.valid_from_open,d.valid_to_open,d.recorded_at,d.supersedes_version_id,
        d.observation_id,d.decision_id,
        jsonb_build_object('version_id',d.version_id,'entity_id',d.entity_id,
           'organization_id',d.root_org,'fields',d.fields,'valid_from',d.valid_from,
           'valid_to',d.valid_to,'valid_from_open',d.valid_from_open,'valid_to_open',d.valid_to_open,
           'recorded_at',d.recorded_at,'supersedes_version_id',d.supersedes_version_id)
   FROM pub.domain_catalog d;
REVOKE ALL ON prv.version_catalog FROM PUBLIC;

CREATE FUNCTION ext.owner_orgs(p_kind text,p_entity_id uuid) RETURNS uuid[]
LANGUAGE plpgsql STABLE SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    IF left(p_kind,4) <> 'ext_' THEN
        RETURN prv.canonical_owner_orgs(p_kind,p_entity_id);
    END IF;
    -- All historical owners protect writes and lineage lookups. Publication
    -- uses the exact frozen owners of the selected revision.
    RETURN ARRAY(SELECT DISTINCT owner_id FROM ext.revision r,
                      LATERAL unnest(r.owners) owner_id
                  WHERE r.kind=p_kind AND r.entity_id=p_entity_id ORDER BY owner_id);
END $$;
REVOKE ALL ON FUNCTION ext.owner_orgs(text,uuid) FROM PUBLIC;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA ext FROM PUBLIC;
REVOKE ALL ON ALL TABLES IN SCHEMA ext FROM PUBLIC;

-- Legacy identity APIs are shared. Unknown extensions receive no implicit
-- academic grant, even when a manual projection has rows under that name.
CREATE FUNCTION ext._module(kind text) RETURNS text
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
 SELECT CASE WHEN left($1,4)='ext_' THEN (SELECT t.channel FROM ext.domain_type t WHERE t.kind=$1)
             ELSE 'academic' END
$$;
REVOKE ALL ON FUNCTION ext._module(text) FROM PUBLIC;
