-- Private editorial supplement to the compiled admission catalog. A newer
-- catalog document can change the endpoints and must never inherit these rows.
CREATE TABLE adm.detail_revision (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    c uuid NOT NULL,
    catalog_version bigint NOT NULL CHECK (catalog_version = 0),
    kind text NOT NULL CHECK (kind IN
        ('stage','pool','exam','participation','rule','achievement','exception','relation')),
    target_digest text NOT NULL CHECK (target_digest ~ '^[0-9a-f]{64}$'),
    revision bigint NOT NULL CHECK (revision > 0),
    previous_id uuid,
    withdrawn boolean NOT NULL,
    observation_id uuid NOT NULL UNIQUE REFERENCES prv.observation(id),
    decision_id uuid NOT NULL UNIQUE REFERENCES gov.editorial_decision(id),
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    FOREIGN KEY (c,catalog_version) REFERENCES adm.catalog_version(c,version),
    UNIQUE (c,id),
    UNIQUE (c,kind,target_digest,id),
    UNIQUE (c,kind,target_digest,revision),
    FOREIGN KEY (c,kind,target_digest,previous_id)
        REFERENCES adm.detail_revision(c,kind,target_digest,id),
    CHECK ((revision=1) = (previous_id IS NULL)),
    CHECK (NOT withdrawn OR previous_id IS NOT NULL)
);

CREATE TABLE adm.stage_detail (
    c uuid NOT NULL,
    detail_id uuid PRIMARY KEY,
    stage uuid NOT NULL,
    label text NOT NULL CHECK (gov._review_text(label)),
    stage_kind text NOT NULL CHECK (stage_kind IN ('submission','exam','publication','enrollment','other')),
    FOREIGN KEY (c,detail_id) REFERENCES adm.detail_revision(c,id),
    FOREIGN KEY (c,stage) REFERENCES adm.campaign_stage(c,id)
);

CREATE TABLE adm.pool_detail (
    c uuid NOT NULL,
    detail_id uuid PRIMARY KEY,
    pool uuid NOT NULL,
    scope_level text NOT NULL CHECK (gov._review_text(scope_level)),
    FOREIGN KEY (c,detail_id) REFERENCES adm.detail_revision(c,id),
    FOREIGN KEY (c,pool) REFERENCES adm.competition_pool(c,id)
);

CREATE TABLE adm.exam_detail (
    c uuid NOT NULL,
    detail_id uuid PRIMARY KEY,
    exam uuid NOT NULL,
    code text NOT NULL CHECK (gov._review_text(code)),
    name text NOT NULL CHECK (gov._review_text(name)),
    FOREIGN KEY (c,detail_id) REFERENCES adm.detail_revision(c,id),
    FOREIGN KEY (c,exam) REFERENCES adm.entrance_exam(c,id)
);

CREATE TABLE adm.participation_detail (
    c uuid NOT NULL,
    detail_id uuid PRIMARY KEY,
    offering uuid NOT NULL,
    pool uuid NOT NULL,
    relation_type text NOT NULL CHECK (relation_type IN ('competes_in_pool','reserved_pool','quota_pool','other')),
    status text NOT NULL CHECK (status IN ('active','terminated','unknown')),
    FOREIGN KEY (c,detail_id) REFERENCES adm.detail_revision(c,id),
    FOREIGN KEY (c,offering,pool) REFERENCES adm.offering_pool_participation(c,offering,pool)
);

CREATE TABLE adm.rule_detail (
    c uuid NOT NULL,
    detail_id uuid PRIMARY KEY,
    pool uuid NOT NULL,
    version_label text NOT NULL CHECK (gov._review_text(version_label)),
    FOREIGN KEY (c,detail_id) REFERENCES adm.detail_revision(c,id),
    FOREIGN KEY (c,pool) REFERENCES adm.requirement_rule_set(c,pool)
);

CREATE TABLE adm.achievement_detail (
    c uuid NOT NULL,
    detail_id uuid PRIMARY KEY,
    pool uuid NOT NULL,
    achievement_code text NOT NULL CHECK (gov._review_text(achievement_code)),
    achievement_name text NOT NULL CHECK (gov._review_text(achievement_name)),
    rule_version text NOT NULL CHECK (gov._review_text(rule_version)),
    additional_points integer CHECK (additional_points>=0),
    FOREIGN KEY (c,detail_id) REFERENCES adm.detail_revision(c,id),
    FOREIGN KEY (c,pool) REFERENCES adm.achievement_rule(c,pool)
);

CREATE TABLE adm.exception_detail (
    c uuid NOT NULL,
    detail_id uuid PRIMARY KEY,
    pool uuid NOT NULL,
    basis uuid NOT NULL,
    justification text NOT NULL CHECK (gov._review_text(justification)),
    FOREIGN KEY (c,detail_id) REFERENCES adm.detail_revision(c,id),
    FOREIGN KEY (c,pool,basis) REFERENCES adm.rule_exception(c,pool,basis)
);

CREATE TABLE adm.relation_detail (
    c uuid NOT NULL,
    detail_id uuid PRIMARY KEY,
    a uuid NOT NULL,
    b uuid NOT NULL,
    basis text NOT NULL CHECK (gov._review_text(basis)),
    FOREIGN KEY (c,detail_id) REFERENCES adm.detail_revision(c,id),
    FOREIGN KEY (c,a,b) REFERENCES adm.allocation_relation(c,a,b)
);

SELECT ext._protect(oid) FROM pg_class WHERE relnamespace='adm'::regnamespace
    AND relname IN ('detail_revision','stage_detail','pool_detail','exam_detail',
        'participation_detail','rule_detail','achievement_detail','exception_detail','relation_detail');
REVOKE ALL ON adm.detail_revision,adm.stage_detail,adm.pool_detail,adm.exam_detail,
    adm.participation_detail,adm.rule_detail,adm.achievement_detail,adm.exception_detail,
    adm.relation_detail FROM PUBLIC,andromeda_db2_reader,andromeda_db2_editor,
    andromeda_db2_reviewer,andromeda_db2_importer;

-- The caller holds a lock on the campaign. Lock the exact activation, not any
-- reactivation of the same release. The compiled rows belong to version zero.
CREATE FUNCTION adm._detail_basis(o uuid,k uuid) RETURNS adm.catalog_version
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
DECLARE v adm.catalog_version; academic uuid;
BEGIN
    SELECT cv.* INTO v
      FROM adm.catalog_version cv JOIN adm.campaign x ON x.id=cv.c
      JOIN pub.release_activation a ON a.id=cv.activation
      WHERE cv.c=k AND cv.version=0 AND x.org=o AND NOT x.blocked
        AND cv.release_id=x.basis_release AND a.release_id=cv.release_id
        AND a.channel='adm_catalog' AND a.scope_org_id=o AND a.status='active'
        AND (SELECT count(*)=5 AND bool_and(p.expires>clock_timestamp())
             FROM adm.completeness_proof p WHERE p.c=k)
      FOR SHARE OF a;
    PERFORM adm.ensure(FOUND,'stale_detail_catalog');
    SELECT academic_release INTO academic FROM adm.campaign WHERE id=k;
    IF academic IS NOT NULL THEN
        PERFORM FROM pub.release_activation WHERE release_id=academic AND scope_org_id=o
            AND channel='academic' AND status='active' FOR SHARE;
        PERFORM adm.ensure(FOUND,'stale_detail_academic');
    END IF;
    RETURN v;
END $$;

CREATE FUNCTION adm._detail_observation(o uuid,obs uuid) RETURNS jsonb
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    -- This input contract accepts UTF-8 files or exact one-based NDJSON
    -- lines. Check bytes independently of the observer's own quoted text.
    PERFORM FROM prv.traceable_observation tr JOIN prv.source s ON s.id=tr.source_id
      JOIN prv.document_fragment f ON f.id=tr.fragment_id
      JOIN prv.source_artifact a ON a.id=tr.artifact_id
      WHERE tr.organization_id=o AND tr.id=obs AND s.status='active'
        AND a.storage_status='stored' AND a.sha256 IS NOT NULL
        AND f.locator_value ~ '[^[:space:]]'
        AND CASE
            WHEN f.locator_type='file' THEN a.payload=convert_to(f.quoted_text,'UTF8')
            WHEN f.locator_type='line' AND f.locator_value ~ '^[1-9][0-9]{0,8}$'
                THEN regexp_replace(split_part(convert_from(a.payload,'UTF8'),E'\n',
                     f.locator_value::integer),E'\r$','')=f.quoted_text
            ELSE false END FOR SHARE OF s;
    PERFORM adm.ensure(FOUND,'missing_detail_source');
    RETURN adm.evidence(o,obs);
END $$;

-- Keys are named, lower-case canonical UUIDs. The achievement code is the
-- only textual component of a target. Its case and punctuation are significant.
CREATE FUNCTION adm._detail_check(kind text, target jsonb, fields jsonb) RETURNS void
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
DECLARE keys text[]; attrs text[];
BEGIN
    SELECT string_to_array(k,' '),string_to_array(a,' ') INTO keys,attrs
      FROM (VALUES
        ('stage','stage','label stage_kind'),
        ('pool','pool','scope_level'),
        ('exam','exam','code name'),
        ('participation','offering pool','relation_type status'),
        ('rule','pool','version_label'),
        ('achievement','pool achievement_code','achievement_name rule_version additional_points'),
        ('exception','pool basis','justification'),
        ('relation','a b','basis')
      ) spec(name,k,a) WHERE name=kind;
    PERFORM adm.ensure(FOUND AND jsonb_typeof(target)='object','invalid_detail_kind');
    PERFORM adm.ensure(target ?& keys AND target-keys='{}' AND NOT EXISTS (
        SELECT FROM jsonb_each_text(target) p WHERE jsonb_typeof(target->p.key)<>'string' OR
        CASE WHEN p.key='achievement_code' THEN length(p.value) NOT BETWEEN 1 AND 160
             OR p.value<>btrim(p.value) OR p.value !~ '[^[:space:]]'
             ELSE p.value !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' END
    ),'invalid_detail_target');
    IF fields='null' THEN RETURN; END IF;
    PERFORM adm.ensure(jsonb_typeof(fields)='object','invalid_detail_fields');
    PERFORM adm.ensure(fields ?& attrs AND fields-attrs='{}' AND NOT EXISTS (
        SELECT FROM jsonb_each(fields) p WHERE
        CASE WHEN p.key='additional_points' THEN p.value<>'null' AND
            (jsonb_typeof(p.value)<>'number' OR p.value::text !~ '^[0-9]{1,9}$')
        ELSE jsonb_typeof(p.value)<>'string' OR length(fields->>p.key) NOT BETWEEN 1 AND 2000
            OR (fields->>p.key) !~ '[^[:space:]]' END
    ),'invalid_detail_fields');
END $$;

CREATE FUNCTION adm.register_detail(t text,o uuid,k uuid,obs uuid,reason text) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    reviewer uuid; v adm.catalog_version; j jsonb; target jsonb; f jsonb; typ text;
    addr text; previous adm.detail_revision; existing adm.detail_revision;
    result uuid; accepted uuid; retiring boolean; pool_id uuid;
BEGIN
    reviewer:=adm.authorize(t,'decide',o,k,'detail',k::text);
    PERFORM adm.ensure(gov._review_text(reason) AND length(reason)<=2000,'missing_detail_basis');
    PERFORM FROM adm.campaign WHERE id=k AND org=o FOR UPDATE;
    PERFORM adm.ensure(FOUND,'missing_scope');
    v:=adm._detail_basis(o,k);
    j:=adm._detail_observation(o,obs);
    PERFORM adm.ensure(j->>'format'='adm-detail-1' AND j->>'owner'=o::text
      AND j->>'campaign'=k::text AND j->>'release'=v.release_id::text
      AND j ?& ARRAY['previous','fields','target','kind']
      AND j-ARRAY['format','owner','campaign','release','kind','target','fields','previous']='{}',
      'invalid_detail_envelope');
    target:=j->'target';
    f:=j->'fields';
    typ:=j->>'kind';
    PERFORM adm._detail_check(typ,target,f);
    addr:=adm.hash(target);
    SELECT * INTO existing FROM adm.detail_revision WHERE observation_id=obs;
    IF FOUND THEN
        PERFORM adm.ensure(EXISTS (SELECT FROM gov.editorial_decision d WHERE d.id=existing.decision_id
            AND d.actor_id=reviewer AND d.rationale=reason AND d.status='effective'),
            'detail_replay_conflict');
        result:=existing.id;
    ELSE
        SELECT * INTO previous FROM adm.detail_revision r
          WHERE r.c=k AND r.kind=typ AND r.target_digest=addr ORDER BY revision DESC LIMIT 1;
        PERFORM adm.ensure(j->'previous'=coalesce(to_jsonb(previous.id),'null'::jsonb),'stale_detail_revision');
        retiring:=f='null';
        PERFORM adm.ensure(NOT retiring OR previous.withdrawn IS FALSE,'no_active_detail');
        INSERT INTO gov.editorial_decision(organization_id,decision_kind,actor_id,rationale,
            target_refs,evidence_refs,before_value,after_value)
        VALUES(o,CASE WHEN retiring THEN 'retract' WHEN previous.id IS NULL THEN 'accept' ELSE 'correct' END,
            reviewer,reason,ARRAY[k::text,v.release_id::text,typ,target::text],ARRAY[obs::text],
            previous.observation_id::text,obs::text) RETURNING id INTO accepted;
        INSERT INTO adm.detail_revision(c,catalog_version,kind,target_digest,revision,
            previous_id,withdrawn,observation_id,decision_id)
        VALUES(k,v.version,typ,addr,coalesce(previous.revision,0)+1,previous.id,retiring,obs,accepted)
        RETURNING id INTO result;

        pool_id:=(target->>'pool')::uuid;
        IF NOT retiring THEN
            CASE typ
                WHEN 'stage' THEN
                    PERFORM adm.ensure(NOT EXISTS(SELECT FROM adm.campaign_stage s
                        WHERE s.c=k AND s.id=(target->>'stage')::uuid AND s.action='apply'
                        AND f->>'stage_kind'<>'submission'),'inconsistent_application_stage');
                    INSERT INTO adm.stage_detail VALUES(k,result,(target->>'stage')::uuid,
                        f->>'label',f->>'stage_kind');
                WHEN 'pool' THEN
                    INSERT INTO adm.pool_detail VALUES(k,result,pool_id,f->>'scope_level');
                WHEN 'exam' THEN
                    INSERT INTO adm.exam_detail VALUES(k,result,(target->>'exam')::uuid,
                        f->>'code',f->>'name');
                WHEN 'participation' THEN
                    INSERT INTO adm.participation_detail VALUES(k,result,(target->>'offering')::uuid,
                        pool_id,f->>'relation_type',f->>'status');
                WHEN 'rule' THEN
                    INSERT INTO adm.rule_detail VALUES(k,result,pool_id,f->>'version_label');
                WHEN 'achievement' THEN
                    INSERT INTO adm.achievement_detail VALUES(k,result,pool_id,target->>'achievement_code',
                        f->>'achievement_name',f->>'rule_version',(f->>'additional_points')::integer);
                WHEN 'exception' THEN
                    INSERT INTO adm.exception_detail VALUES(k,result,pool_id,(target->>'basis')::uuid,
                        f->>'justification');
                WHEN 'relation' THEN
                    INSERT INTO adm.relation_detail VALUES(k,result,(target->>'a')::uuid,
                        (target->>'b')::uuid,f->>'basis');
            END CASE;
        END IF;
    END IF;
    PERFORM adm.authorize(t,'decide',o,k,'detail',k::text);
    PERFORM adm._detail_basis(o,k);
    RETURN result;
END $$;

-- The editor receives the same typed columns as were inserted, together with
-- the immutable source coordinates. A withdrawal has no asserted values.
CREATE FUNCTION adm._detail_row(r adm.detail_revision) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path=pg_catalog,pg_temp SET timezone='UTC' AS $$
DECLARE fields jsonb; meta jsonb;
BEGIN
    IF NOT r.withdrawn THEN
        CASE r.kind
            WHEN 'stage' THEN SELECT to_jsonb(x) INTO fields FROM adm.stage_detail x WHERE detail_id=r.id;
            WHEN 'pool' THEN SELECT to_jsonb(x) INTO fields FROM adm.pool_detail x WHERE detail_id=r.id;
            WHEN 'exam' THEN SELECT to_jsonb(x) INTO fields FROM adm.exam_detail x WHERE detail_id=r.id;
            WHEN 'participation' THEN SELECT to_jsonb(x) INTO fields FROM adm.participation_detail x WHERE detail_id=r.id;
            WHEN 'rule' THEN SELECT to_jsonb(x) INTO fields FROM adm.rule_detail x WHERE detail_id=r.id;
            WHEN 'achievement' THEN SELECT to_jsonb(x) INTO fields FROM adm.achievement_detail x WHERE detail_id=r.id;
            WHEN 'exception' THEN SELECT to_jsonb(x) INTO fields FROM adm.exception_detail x WHERE detail_id=r.id;
            WHEN 'relation' THEN SELECT to_jsonb(x) INTO fields FROM adm.relation_detail x WHERE detail_id=r.id;
        END CASE;
        PERFORM adm.ensure(fields IS NOT NULL,'missing_typed_detail');
    END IF;
    SELECT jsonb_build_object('edition',f.edition_id,'locator_type',f.locator_type,'locator',f.locator_value,
        'fragment',f.id,'source',a.source_id,'artifact',a.id,'sha256',a.sha256,
        'target',o.raw_value::jsonb->'target','observation_digest',o.raw_value_digest)
      INTO STRICT meta FROM prv.observation o JOIN prv.document_fragment f ON f.id=o.fragment_id
      JOIN prv.source_artifact a ON a.id=o.artifact_id WHERE o.id=r.observation_id;
    RETURN to_jsonb(r)||meta||jsonb_build_object('value',fields-ARRAY['c','detail_id']);
END $$;

CREATE FUNCTION adm.read_details(t text,o uuid,k uuid,historical_id uuid DEFAULT NULL) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE v adm.catalog_version; entry adm.detail_revision; items jsonb:='[]'; response jsonb;
BEGIN
    PERFORM adm.authorize(t,'publish',o,k,'detail',k::text);
    PERFORM FROM adm.campaign WHERE id=k AND org=o FOR SHARE;
    PERFORM adm.ensure(FOUND,'missing_scope');
    IF historical_id IS NOT NULL THEN
        SELECT * INTO entry FROM adm.detail_revision WHERE c=k AND id=historical_id;
        PERFORM adm.ensure(FOUND,'missing_detail_revision');
        SELECT * INTO STRICT v FROM adm.catalog_version WHERE c=k AND version=entry.catalog_version;
        items:=jsonb_build_array(adm._detail_row(entry));
    ELSE
        v:=adm._detail_basis(o,k);
        FOR entry IN
            SELECT DISTINCT ON (kind,target_digest) * FROM adm.detail_revision
            WHERE c=k ORDER BY kind,target_digest,revision DESC
        LOOP
            IF NOT entry.withdrawn THEN
                PERFORM adm._detail_observation(o,entry.observation_id);
                PERFORM adm.ensure(EXISTS(SELECT FROM gov.editorial_decision d
                    WHERE d.id=entry.decision_id AND d.organization_id=o AND d.status='effective'),
                    'stale_detail_decision');
                items:=items||jsonb_build_array(adm._detail_row(entry));
            END IF;
        END LOOP;
    END IF;
    response:=jsonb_build_object('mode',CASE WHEN historical_id IS NULL THEN 'current' ELSE 'historical' END,
        'owner',o,'campaign',k,'release',v.release_id,'activation',v.activation,
        'valid_from',v.valid_from,'valid_to',v.valid_to,'items',items);
    PERFORM adm.authorize(t,'publish',o,k,'detail',k::text);
    IF historical_id IS NULL THEN PERFORM adm._detail_basis(o,k); END IF;
    RETURN response;
END $$;

REVOKE ALL ON FUNCTION adm._detail_basis(uuid,uuid),adm._detail_observation(uuid,uuid),
    adm._detail_check(text,jsonb,jsonb),adm._detail_row(adm.detail_revision),
    adm.register_detail(text,uuid,uuid,uuid,text),adm.read_details(text,uuid,uuid,uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION adm.register_detail(text,uuid,uuid,uuid,text) TO andromeda_db2_reviewer;
GRANT EXECUTE ON FUNCTION adm.read_details(text,uuid,uuid,uuid) TO andromeda_db2_editor;
