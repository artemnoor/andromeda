-- Compatibility is based on actual use before the migration, not merely
-- the existence of a type or the absence of an editorial decision.
LOCK TABLE ext.revision, ext.extension_definition IN SHARE ROW EXCLUSIVE MODE;

CREATE TABLE ext.pre_registry_usage (
    kind text NOT NULL,
    schema_version integer NOT NULL,
    version_id uuid NOT NULL,
    PRIMARY KEY (kind,schema_version,version_id),
    FOREIGN KEY (version_id,kind,schema_version)
        REFERENCES ext.revision(version_id,kind,schema_version)
);
SELECT ext._protect('ext.pre_registry_usage'::regclass);
REVOKE ALL ON ext.pre_registry_usage FROM PUBLIC;

-- One immutable witness per old schema, principal and owner set. The
-- referenced revision retains the underlying provenance and decision.
INSERT INTO ext.pre_registry_usage(kind,schema_version,version_id)
SELECT DISTINCT ON (r.kind,r.schema_version,r.organization_id,r.owners)
    r.kind,r.schema_version,r.version_id
FROM ext.revision r
WHERE NOT EXISTS (
    SELECT FROM ext.extension_definition d
    WHERE d.kind=r.kind AND d.organization_id=ANY(r.owners)
)
ORDER BY r.kind,r.schema_version,r.organization_id,r.owners,r.ordinal,r.version_id;

-- Reviews are already serialized by the domain_registry epoch. Replayed
-- commands return the historic receipt before any insert reaches this gate.
CREATE FUNCTION ext._definition_transition() RETURNS trigger
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
DECLARE prior ext.extension_definition;
BEGIN
    SELECT * INTO prior FROM ext.extension_definition
    WHERE organization_id=NEW.organization_id AND kind=NEW.kind
    ORDER BY event_no DESC LIMIT 1;
    IF NEW.status='archived' THEN
        PERFORM cur.check(FOUND AND prior.status='approved'
            AND prior.schema_version=NEW.schema_version
            AND prior.extension_kind=NEW.extension_kind, 'invalid_definition_transition');
    ELSIF FOUND AND prior.schema_version=NEW.schema_version THEN
        PERFORM cur.check(prior.status<>'archived'
            AND (prior.status<>'approved' OR (NEW.status='approved'
                AND prior.extension_kind=NEW.extension_kind
                AND prior.definition=NEW.definition)), 'invalid_definition_transition');
    END IF;
    RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION ext._definition_transition FROM PUBLIC;
CREATE TRIGGER definition_transition BEFORE INSERT ON ext.extension_definition
    FOR EACH ROW EXECUTE FUNCTION ext._definition_transition();

CREATE OR REPLACE FUNCTION ext._bind_definition() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE m uuid; cfg ext.extension_definition; fields jsonb;
BEGIN
    -- Block review changes until the binding or the compatible legacy
    -- revision commits. Stale repeatable-read writers have to retry.
    PERFORM FROM gov.mutation_epoch WHERE scope='domain_registry' FOR SHARE;
    IF NOT EXISTS (
        SELECT FROM ext.extension_definition
        WHERE organization_id=ANY(NEW.owners) AND kind=NEW.kind
    ) AND EXISTS (
        SELECT FROM ext.pre_registry_usage w JOIN ext.revision r
            USING (version_id,kind,schema_version)
        WHERE w.kind=NEW.kind AND w.schema_version=NEW.schema_version
            AND r.organization_id=NEW.organization_id
            AND r.owners @> NEW.owners AND NEW.owners @> r.owners
    ) THEN RETURN NULL; END IF;
    PERFORM cur.check(current_setting('transaction_isolation')='read committed','requires read committed');
    fields:=ext._fields_at(NEW.kind,NEW.schema_version,NEW.version_id);
    PERFORM cur.check(fields IS NOT NULL,'missing_typed_payload');
    FOR m IN SELECT DISTINCT x FROM unnest(NEW.owners) x ORDER BY x LOOP
        PERFORM FROM core.organization WHERE id=m FOR SHARE;
        SELECT * INTO cfg FROM ext.extension_definition
          WHERE organization_id=m AND kind=NEW.kind ORDER BY event_no DESC LIMIT 1;
        PERFORM cur.check(FOUND AND cfg.status='approved' AND cfg.schema_version=NEW.schema_version,
            'definition_not_approved');
        PERFORM cur.check(NOT EXISTS (
            SELECT FROM ext.field_vocabulary link JOIN ext.vocabulary b USING(vocabulary_id)
            WHERE link.definition_id=cfg.definition_id AND (
                EXISTS (SELECT FROM ext.vocabulary newer
                     WHERE newer.organization_id IS NOT DISTINCT FROM b.organization_id
                       AND newer.vocabulary_key=b.vocabulary_key AND newer.version>b.version)
                OR (fields ? link.field_key AND NOT EXISTS (
                     SELECT FROM ext.vocabulary_value value WHERE value.vocabulary_id=link.vocabulary_id
                       AND value.code=fields->>link.field_key))
            )
        ),'stale_or_unknown_vocabulary_code');
        INSERT INTO ext.definition_binding(version_id,kind,schema_version,organization_id,definition_id)
            VALUES(NEW.version_id,NEW.kind,NEW.schema_version,m,cfg.definition_id);
    END LOOP;
    RETURN NULL;
END $$;
REVOKE ALL ON FUNCTION ext._bind_definition FROM PUBLIC;
