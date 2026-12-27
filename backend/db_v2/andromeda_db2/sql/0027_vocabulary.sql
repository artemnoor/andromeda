-- Versioned, localized vocabularies. Global editions are migration-owned.
-- A scoped reviewer can publish or archive an edition only for its owner.
CREATE TABLE ext.vocabulary (
    vocabulary_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id uuid REFERENCES core.organization(id),
    vocabulary_key text NOT NULL CHECK (vocabulary_key ~ '^[a-z][a-z0-9_]{0,62}$'),
    family text NOT NULL CHECK (family IN
        ('unit_type','education_level','funding','quota','category','basis','assessment','custom')),
    name text NOT NULL CHECK (gov._review_text(name)),
    description text NOT NULL CHECK (gov._review_text(description)),
    version integer NOT NULL CHECK (version>0),
    status text NOT NULL CHECK (status IN ('active','archived')),
    decision_id uuid UNIQUE REFERENCES gov.editorial_decision(id),
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    CHECK ((organization_id IS NULL)=(decision_id IS NULL)),
    UNIQUE NULLS NOT DISTINCT (organization_id,vocabulary_key,version),
    UNIQUE (vocabulary_id,family)
);
CREATE TABLE ext.vocabulary_value (
    value_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    vocabulary_id uuid NOT NULL,
    family text NOT NULL,
    code text NOT NULL CHECK (code ~ '^[A-Za-z0-9][A-Za-z0-9_.-]{0,99}$'),
    label text NOT NULL CHECK (gov._review_text(label)),
    description text CHECK (description IS NULL OR gov._review_text(description)),
    ordinal integer NOT NULL CHECK (ordinal>0),
    scope_kind text CHECK (scope_kind IN ('federal','regional','organization','campaign','other')),
    sensitive boolean,
    basis_kind text CHECK (basis_kind IN ('general_competition','bvi','special_right',
        'separate_quota','target_quota','transfer','other')),
    assessment_kind text CHECK (assessment_kind IN ('exam','pass','graded_pass','coursework',
        'project','state_exam','thesis','other')),
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    UNIQUE (vocabulary_id,code),
    UNIQUE (vocabulary_id,ordinal),
    FOREIGN KEY (vocabulary_id,family) REFERENCES ext.vocabulary(vocabulary_id,family),
    CHECK (family NOT IN ('unit_type','education_level') OR description IS NOT NULL),
    CHECK ((family='quota')=(scope_kind IS NOT NULL)),
    CHECK ((family='category')=(sensitive IS NOT NULL)),
    CHECK ((family='basis')=(basis_kind IS NOT NULL)),
    CHECK ((family='assessment')=(assessment_kind IS NOT NULL))
);
-- A declaration qualifies a specific installed physical schema, it cannot
-- add fields to it. Relations and their targets follow the registry's FKs.
CREATE TABLE ext.extension_definition (
    definition_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id uuid NOT NULL REFERENCES core.organization(id),
    kind text NOT NULL,
    schema_version integer NOT NULL,
    event_no integer NOT NULL CHECK (event_no>0),
    extension_kind text NOT NULL CHECK (extension_kind IN ('entity_type','relation_type')),
    definition text NOT NULL CHECK (gov._review_text(definition)),
    status text NOT NULL CHECK (status IN ('approved','rejected','archived')),
    decision_id uuid NOT NULL UNIQUE REFERENCES gov.editorial_decision(id),
    descriptor_digest text NOT NULL CHECK (descriptor_digest ~ '^[0-9a-f]{64}$'),
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    FOREIGN KEY (kind,schema_version) REFERENCES ext.contract(kind,schema_version),
    UNIQUE(organization_id,kind,event_no),
    UNIQUE(definition_id,organization_id,kind,schema_version)
);
CREATE TABLE ext.applies_to (
    definition_id uuid NOT NULL REFERENCES ext.extension_definition(definition_id),
    subject_kind text NOT NULL CHECK (gov._review_text(subject_kind)),
    PRIMARY KEY (definition_id,subject_kind)
);
CREATE TABLE ext.field_vocabulary (
    definition_id uuid NOT NULL REFERENCES ext.extension_definition(definition_id),
    field_key text NOT NULL,
    vocabulary_id uuid NOT NULL REFERENCES ext.vocabulary(vocabulary_id),
    PRIMARY KEY (definition_id,field_key)
);
CREATE TABLE ext.definition_binding (
    version_id uuid NOT NULL,
    kind text NOT NULL,
    schema_version integer NOT NULL,
    organization_id uuid NOT NULL,
    definition_id uuid NOT NULL,
    PRIMARY KEY(version_id,organization_id),
    FOREIGN KEY(version_id,kind,schema_version) REFERENCES ext.revision(version_id,kind,schema_version),
    FOREIGN KEY(definition_id,organization_id,kind,schema_version)
       REFERENCES ext.extension_definition(definition_id,organization_id,kind,schema_version)
);
SELECT ext._protect(oid) FROM pg_class WHERE relnamespace='ext'::regnamespace
  AND relkind='r' AND relname IN ('vocabulary','vocabulary_value','extension_definition',
        'applies_to','field_vocabulary','definition_binding');

-- Preserve the actual shipped labels. This seed does not add academic facts.
INSERT INTO ext.vocabulary(vocabulary_id,vocabulary_key,family,name,description,version,status)
 SELECT prv.deterministic_uuid('vocabulary.global.v1',key),key,key,title,description,1,'active'
 FROM (VALUES
    ('unit_type','Тип подразделения','Типы подразделений из core.org_unit_type'),
    ('education_level','Уровень образования','Уровни из prg.education_level')
 ) types(key,title,description);
INSERT INTO ext.vocabulary_value(value_id,vocabulary_id,family,code,label,description,ordinal)
 SELECT prv.deterministic_uuid('vocabulary.'||b.family||'.v1',v.code),
        b.vocabulary_id,b.family,v.code,v.name,v.description,
        row_number() OVER (PARTITION BY b.family ORDER BY v.code COLLATE "C")
 FROM ext.vocabulary b JOIN (
    SELECT 'unit_type'::text family,code,name,description FROM core.org_unit_type
    UNION ALL SELECT 'education_level',code,name,description FROM prg.education_level
 ) v ON v.family=b.family;

CREATE FUNCTION ext._lexicon_actor(t text,op text,o uuid,object_kind text,key text)
RETURNS uuid LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
DECLARE lease bigint;
BEGIN
    PERFORM cur.check(current_setting('transaction_isolation')='read committed','requires read committed');
    lease:=gov.capture_lease(t,o);
    PERFORM gov.emit_gate(t,lease,op,o,'academic',object_kind,key,'not_applicable','canonical');
    RETURN gov.require_permission(t,op,o,'academic',object_kind,key,'not_applicable','canonical');
END $$;
REVOKE ALL ON FUNCTION ext._lexicon_actor FROM PUBLIC;

CREATE FUNCTION ext.publish_vocabulary(t text,o uuid,key text,axis text,title text,description_text text,
    previous integer,entries jsonb,reason text,cmd uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    a uuid:=ext._lexicon_actor(t,'decide',o,'vocabulary',key);
    scope_key text:='vocabulary:'||o::text||':'||a::text;
    fingerprint text:=cur.hash(jsonb_build_array(key,axis,title,description_text,previous,entries,reason));
    result jsonb; vid uuid:=gen_random_uuid(); d uuid; old ext.vocabulary;
    state text:=CASE WHEN entries IS NULL THEN 'archived' ELSE 'active' END;
BEGIN
    PERFORM cur.check(cmd IS NOT NULL AND gov._review_text(reason) AND length(reason)<=2000 AND previous>=0,'invalid_vocabulary_version');
    result:=ing.idempotent_lookup(scope_key,cmd::text,fingerprint);
    IF result IS NOT NULL THEN RETURN result; END IF;
    PERFORM FROM core.organization WHERE id=o FOR NO KEY UPDATE;
    SELECT * INTO old FROM ext.vocabulary WHERE organization_id=o AND vocabulary_key=key
        ORDER BY version DESC LIMIT 1;
    PERFORM cur.check(coalesce(old.version,0)=previous AND (previous=0 OR old.family=axis),
        'stale_vocabulary');
    IF entries IS NULL THEN
        PERFORM cur.check(old.status='active','not_active');
    ELSE
        PERFORM cur.check(jsonb_typeof(entries)='array' AND entries<>'[]','vocabulary_empty');
        PERFORM cur.check(NOT EXISTS (
            SELECT FROM jsonb_array_elements(entries) item WHERE jsonb_typeof(item)<>'object'
            OR item-ARRAY['code','label','description','ordinal','sensitive','scope_kind',
                'assessment_kind','basis_kind']<>'{}'::jsonb
            OR NOT (item ?& ARRAY['code','label','ordinal'])
            OR EXISTS (SELECT FROM jsonb_each(item) attr WHERE
                jsonb_typeof(attr.value)<>CASE attr.key WHEN 'ordinal' THEN 'number'
                    WHEN 'sensitive' THEN 'boolean' ELSE 'string' END)
            OR item->>'ordinal' !~ '^[1-9][0-9]{0,8}$'
        ),'invalid_vocabulary_entry');
    END IF;
    d:=gov.create_decision(t,o,'accept',ARRAY['vocabulary:'||vid::text],reason,
        '{}'::text[],old.vocabulary_id::text,fingerprint,NULL);
    INSERT INTO ext.vocabulary(vocabulary_id,organization_id,vocabulary_key,family,name,
        description,version,status,decision_id)
        VALUES(vid,o,key,axis,title,description_text,previous+1,state,d);
    INSERT INTO ext.vocabulary_value(vocabulary_id,family,code,label,description,ordinal,
        scope_kind,sensitive,basis_kind,assessment_kind)
        SELECT vid,axis,x.code,x.label,x.description,x.ordinal,x.scope_kind,x.sensitive,
               x.basis_kind,x.assessment_kind
        FROM jsonb_to_recordset(coalesce(entries,'[]'::jsonb))
        AS x(code text,label text,description text,ordinal integer,scope_kind text,
             sensitive boolean,basis_kind text,assessment_kind text);
    result:=jsonb_build_object('vocabulary_id',vid,'version',previous+1,'status',state,'decision_id',d);
    PERFORM ing.idempotent_finish(scope_key,cmd::text,result);
    RETURN result;
END $$;
REVOKE ALL ON FUNCTION ext.publish_vocabulary FROM PUBLIC;
GRANT EXECUTE ON FUNCTION ext.publish_vocabulary TO andromeda_db2_reviewer;

CREATE FUNCTION prv.read_vocabulary(t text,o uuid,key text,edition integer,global_scope boolean)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp SET TimeZone='UTC' AS $$
DECLARE b ext.vocabulary;
BEGIN
    PERFORM ext._lexicon_actor(t,'read',o,'vocabulary',key);
    PERFORM cur.check(global_scope IS NOT NULL AND (edition IS NULL OR edition>0),'invalid_scope');
    SELECT * INTO b FROM ext.vocabulary WHERE vocabulary_key=key AND
        (global_scope AND organization_id IS NULL OR NOT global_scope AND organization_id=o)
        AND (edition IS NULL OR version=edition) ORDER BY version DESC LIMIT 1;
    IF NOT FOUND THEN RETURN NULL; END IF;
    RETURN to_jsonb(b)||jsonb_build_object('values',coalesce((
        SELECT jsonb_agg(jsonb_strip_nulls(to_jsonb(x)) ORDER BY ordinal)
        FROM ext.vocabulary_value x WHERE vocabulary_id=b.vocabulary_id
    ),'[]'::jsonb));
END $$;
REVOKE ALL ON FUNCTION prv.read_vocabulary FROM PUBLIC;
GRANT EXECUTE ON FUNCTION prv.read_vocabulary TO andromeda_db2_reader;

-- A reviewer opts a kind into the stricter contract for this organization.
-- Thereafter every version, including a new physical schema, needs approval.
CREATE FUNCTION ext.review_definition(t text,o uuid,k text,sv integer,previous integer,shape text,
    meaning text,verdict text,vocabularies jsonb,reason text,cmd uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    a uuid:=ext._lexicon_actor(t,'decide',o,'extension_definition',k);
    scope_key text:='definition:'||o::text||':'||a::text;
    fingerprint text; current_event integer; result jsonb;
    def_id uuid:=gen_random_uuid(); d uuid; c ext.contract; b ext.vocabulary; link record;
BEGIN
    PERFORM cur.check(cmd IS NOT NULL AND gov._review_text(reason) AND length(reason)<=2000 AND previous>=0 AND sv>0 AND
        jsonb_typeof(vocabularies)='object' AND verdict IN ('approved','archived','rejected'),
        'invalid_definition_review');
    fingerprint:=cur.hash(jsonb_build_array(k,sv,previous,shape,meaning,verdict,vocabularies));
    result:=ing.idempotent_lookup(scope_key,cmd::text,cur.hash(jsonb_build_array(fingerprint,reason)));
    IF result IS NOT NULL THEN RETURN result; END IF;
    PERFORM gov._advance_epoch('domain_registry');
    PERFORM FROM ext.domain_type WHERE kind=k AND current_version=sv FOR UPDATE;
    PERFORM cur.check(FOUND,'superseded_contract');
    SELECT * INTO STRICT c FROM ext.contract WHERE (kind,schema_version)=(k,sv);
    PERFORM FROM core.organization WHERE id=o FOR SHARE;
    SELECT coalesce(max(event_no),0) INTO current_event FROM ext.extension_definition
      WHERE organization_id=o AND kind=k;
    PERFORM cur.check(current_event=previous,'stale_definition');
    IF shape='relation_type' THEN
        PERFORM cur.check(EXISTS (SELECT FROM jsonb_each(c.fields) x
             WHERE x.value->>'type' IN ('reference','references')
               AND coalesce((x.value->>'required')::boolean,true)),'missing_relation_target');
    END IF;
    d:=gov.create_decision(t,o,CASE WHEN verdict='approved' THEN 'accept' ELSE 'reject' END,
        ARRAY['definition:'||def_id::text],reason,ARRAY[c.schema_digest],NULL,fingerprint,NULL);
    INSERT INTO ext.extension_definition(definition_id,organization_id,kind,schema_version,event_no,
        extension_kind,definition,status,decision_id,descriptor_digest)
        VALUES(def_id,o,k,sv,previous+1,shape,meaning,verdict,d,fingerprint);
    INSERT INTO ext.applies_to(definition_id,subject_kind)
        SELECT def_id,'organization' UNION
        SELECT def_id,value->>'target' FROM jsonb_each(c.fields)
            WHERE value->>'type' IN ('reference','references');
    FOR link IN SELECT * FROM jsonb_each_text(vocabularies) LOOP
        PERFORM cur.check((c.fields->link.key->>'type') IN ('text','enum'),'wrong_vocabulary_field');
        SELECT * INTO b FROM ext.vocabulary
         WHERE vocabulary_id=link.value::uuid AND (organization_id=o OR organization_id IS NULL);
        PERFORM cur.check(FOUND AND b.status='active' AND NOT EXISTS (
            SELECT FROM ext.vocabulary newer WHERE newer.organization_id IS NOT DISTINCT FROM b.organization_id
              AND newer.vocabulary_key=b.vocabulary_key AND newer.version>b.version
        ),'unavailable_vocabulary');
        INSERT INTO ext.field_vocabulary(definition_id,field_key,vocabulary_id)
            VALUES(def_id,link.key,b.vocabulary_id);
    END LOOP;
    result:=jsonb_build_object('definition_id',def_id,'event',previous+1,'status',verdict,'decision_id',d);
    PERFORM ing.idempotent_finish(scope_key,cmd::text,result);
    RETURN result;
END $$;
REVOKE ALL ON FUNCTION ext.review_definition FROM PUBLIC;
GRANT EXECUTE ON FUNCTION ext.review_definition TO andromeda_db2_reviewer;

CREATE FUNCTION ext._bind_definition() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE m uuid; cfg ext.extension_definition; fields jsonb;
BEGIN
    -- Older migration-installed contracts keep their original governed
    -- decision path until a reviewer enrolls one of the owners.
    IF current_setting('transaction_isolation')<>'read committed' THEN
        PERFORM FROM gov.mutation_epoch WHERE scope='domain_registry' FOR SHARE;
    END IF;
    IF NOT EXISTS (SELECT FROM ext.extension_definition
        WHERE organization_id=ANY(NEW.owners) AND kind=NEW.kind) THEN RETURN NULL; END IF;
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
CREATE CONSTRAINT TRIGGER pin_definition AFTER INSERT ON ext.revision
    DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION ext._bind_definition();

CREATE FUNCTION prv.definition_history(t text,o uuid,k text,through_event integer)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp SET TimeZone='UTC' AS $$
BEGIN
    PERFORM ext._lexicon_actor(t,'read',o,'extension_definition',k);
    PERFORM cur.check(through_event IS NULL OR EXISTS (SELECT FROM ext.extension_definition
        WHERE organization_id=o AND kind=k AND event_no=through_event),'unknown_definition');
    RETURN coalesce((
        SELECT jsonb_agg(to_jsonb(d)||jsonb_build_object(
            'schema_digest',c.schema_digest,
            'applies_to',(SELECT jsonb_agg(subject_kind ORDER BY subject_kind)
                         FROM ext.applies_to WHERE definition_id=d.definition_id),
            'vocabularies',coalesce((SELECT jsonb_object_agg(field_key,vocabulary_id)
                FROM ext.field_vocabulary WHERE definition_id=d.definition_id),'{}'::jsonb)
        ) ORDER BY d.event_no)
        FROM ext.extension_definition d JOIN ext.contract c USING(kind,schema_version)
        WHERE d.organization_id=o AND d.kind=k AND (through_event IS NULL OR d.event_no<=through_event)
    ),'[]'::jsonb);
END $$;
REVOKE ALL ON FUNCTION prv.definition_history FROM PUBLIC;
GRANT EXECUTE ON FUNCTION prv.definition_history TO andromeda_db2_reader;
