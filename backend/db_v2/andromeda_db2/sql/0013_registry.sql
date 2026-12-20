-- Upgrade the live projection in place. Old releases and all payload columns
-- remain immutable. Check the original join before removing its filtering
-- effect. An incomplete loaded database requires review, not a reconstruction.
DO $$
BEGIN
    IF EXISTS (
        SELECT FROM ext.revision r
         WHERE NOT EXISTS (SELECT FROM ext.payload p WHERE p.version_id=r.version_id)
    ) THEN
        RAISE EXCEPTION 'missing_typed_payload' USING ERRCODE='23514';
    END IF;
END $$;

-- The revision, not the current contract, selects storage. Both parts of the
-- table name come from the catalog FK and the ID stays a bind parameter.
-- A point read takes a relation lock only on the selected version's table.
-- Keep the physical record authoritative, including for verification.
CREATE FUNCTION ext._fields_at(k text, v integer, ref uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE STRICT SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    fields jsonb;
BEGIN
    EXECUTE format('SELECT ext._encode(x.*) FROM ext.%I x WHERE x.version_id=$1',
                   k||'_v'||v::text) INTO STRICT fields USING ref;
    RETURN fields;
END $$;
REVOKE ALL ON FUNCTION ext._fields_at(text,integer,uuid) FROM PUBLIC;

CREATE OR REPLACE VIEW ext.payload WITH (security_invoker=true) AS
 SELECT r.version_id,ext._fields_at(r.kind,r.schema_version,r.version_id) AS fields
 FROM ext.revision r;

-- Project directly from the revision so the planner can omit the typed
-- lookup entirely when only time, ownership or dependencies are needed.
CREATE OR REPLACE VIEW ext.projected WITH (security_invoker=true) AS
SELECT t.channel,r.kind,r.version_id,r.entity_id,r.organization_id AS root_org,r.owners,
       r.valid_from,r.valid_to,r.valid_from_open,r.valid_to_open,r.recorded_at,
       r.supersedes_version_id,r.observation_id,r.decision_id,
       ext._fields_at(r.kind,r.schema_version,r.version_id) AS fields,
       coalesce((SELECT jsonb_agg(jsonb_build_object('kind',e.ref_kind,'id',e.ref_id)
                                     ORDER BY e.ref_kind COLLATE "C",e.ref_id)
                   FROM ext.edge e WHERE e.version_id=r.version_id),'[]') AS dependencies
  FROM ext.revision r JOIN ext.domain_type t USING(kind);

-- Same registration, schema compatibility and policy checks as 0012.
-- The live projection no longer needs to be replaced during registration.
CREATE OR REPLACE FUNCTION ext.install(spec jsonb) RETURNS text
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    k text:=spec->>'kind';
    ch text:=spec->>'channel';
    v integer;
    definitions jsonb:=spec->'fields';
    previous ext.contract;
    digest text;
    tab text;
    field record;
    name text;
    evidence text;
    columns_sql text:='';
    anchor text;
    checks_sql text:='';
BEGIN
    IF jsonb_typeof(spec) IS DISTINCT FROM 'object'
       OR spec-ARRAY['kind','channel','version','fields']<>'{}'
       OR (k ~ '^ext_[a-z][a-z0-9_]{0,39}$') IS NOT TRUE
       OR jsonb_typeof(spec->'channel') IS DISTINCT FROM 'string' OR ext._channel_allowed(ch) IS NOT TRUE
       OR jsonb_typeof(spec->'version') IS DISTINCT FROM 'number'
       OR spec->>'version' !~ '^[1-9][0-9]{0,8}$'
       OR jsonb_typeof(definitions) IS DISTINCT FROM 'object' OR definitions='{}'
    THEN RAISE EXCEPTION 'invalid_domain_contract' USING ERRCODE='23514'; END IF;
    v:=(spec->>'version')::integer;
    digest:=prv.json_digest(spec);
    tab:=k||'_v'||v::text;
    SELECT * INTO previous FROM ext.contract WHERE kind=k AND schema_version=v;
    IF FOUND THEN
        IF previous.schema_digest=digest THEN RETURN digest; END IF;
        RAISE EXCEPTION 'contract_conflict: % v%',k,v USING ERRCODE='23514';
    END IF;
    -- Serialize all registry changes, including installs from a stale snapshot.
    PERFORM gov._advance_epoch('domain_registry');
    SELECT * INTO previous FROM ext.contract WHERE kind=k AND schema_version=v;
    IF FOUND THEN
        IF previous.schema_digest=digest THEN RETURN digest; END IF;
        RAISE EXCEPTION 'contract_conflict: % v%',k,v USING ERRCODE='23514';
    END IF;
    SELECT * INTO previous FROM ext.contract WHERE kind=k ORDER BY schema_version DESC LIMIT 1;
    IF coalesce(previous.schema_version,0)+1<>v THEN
        RAISE EXCEPTION 'nonconsecutive_contract: % v%',k,v USING ERRCODE='23514';
    END IF;
    IF v=1 THEN
        IF EXISTS (SELECT FROM pub.domain_revision WHERE kind=k)
           OR EXISTS (SELECT FROM ext.structural_field WHERE kind=k)
           OR EXISTS (SELECT FROM prv.predicate WHERE k=ANY(applicable_kinds))
           OR EXISTS (SELECT FROM idn.identity WHERE entity_kind=k) THEN
            RAISE EXCEPTION 'domain_kind_already_used: %',k USING ERRCODE='23514';
        END IF;
        INSERT INTO ext.domain_type(kind,channel,current_version) VALUES(k,ch,v);
    ELSIF NOT EXISTS (SELECT FROM ext.domain_type WHERE kind=k AND channel=ch)
       OR EXISTS (SELECT FROM jsonb_each(previous.fields) old
                   WHERE definitions->old.key IS DISTINCT FROM old.value)
    THEN RAISE EXCEPTION 'incompatible_contract: % v%',k,v USING ERRCODE='23514'; END IF;

    IF v>1 THEN
        UPDATE ext.domain_type SET current_version=v WHERE kind=k AND current_version=v-1;
        IF NOT FOUND THEN RAISE EXCEPTION 'contract_changed' USING ERRCODE='40001'; END IF;
    END IF;
    FOR field IN SELECT * FROM jsonb_each(definitions) ORDER BY key COLLATE "C" LOOP
        name:=field.key;
        PERFORM ext._check_field(k,name,field.value);
        columns_sql:=columns_sql||format(', %I %s%s',name,ext._sql_type(field.value->>'type'),
            CASE WHEN coalesce((field.value->>'required')::boolean,true) THEN ' NOT NULL' ELSE '' END);
        anchor:=field.value->>'after';
        IF anchor IS NOT NULL THEN
            IF definitions->anchor->>'type' IS DISTINCT FROM field.value->>'type' OR EXISTS (
                WITH RECURSIVE ancestors(n) AS (
                    SELECT anchor UNION
                    SELECT definitions->a.n->>'after' FROM ancestors a WHERE definitions->a.n?'after'
                ) SELECT FROM ancestors WHERE n=name
            ) THEN RAISE EXCEPTION 'invalid_order: %.%',k,name USING ERRCODE='23514'; END IF;
            checks_sql:=checks_sql||format(', CHECK (%1$I IS NULL OR (%2$I IS NOT NULL AND %1$I > %2$I))',
                                            name,anchor);
        END IF;
        IF previous.fields?name THEN CONTINUE; END IF;
        evidence:=coalesce(field.value->>'evidence','fact');
        IF evidence='row' THEN
            INSERT INTO ext.structural_field(kind,field_key) VALUES(k,name);
        ELSE
            INSERT INTO prv.predicate(code,value_type,applicable_kinds,field_key,description)
            VALUES(k||'.'||name,ext._value_type(field.value->>'type'),ARRAY[k],name,
                   coalesce(field.value->>'description',''));
        END IF;
    END LOOP;

    INSERT INTO ext.contract(kind,schema_version,fields,schema_digest) VALUES(k,v,definitions,digest);
    EXECUTE format('CREATE TABLE ext.%I (
        version_id uuid PRIMARY KEY,
        kind text NOT NULL CHECK (kind=%L),
        schema_version integer NOT NULL CHECK (schema_version=%L),
        FOREIGN KEY (version_id,kind,schema_version)
          REFERENCES ext.revision(version_id,kind,schema_version)%s)',tab,k,v,columns_sql||checks_sql);
    PERFORM ext._protect(format('ext.%I',tab)::regclass);
    PERFORM ing._track(format('ext.%I',tab)::regclass);
    INSERT INTO pub.publication_policy(policy_key,policy_version,channel,validator_version,
                                       required_components,sealed_digest)
    VALUES(k,v::text,ch,'typed-v1',ARRAY[k],
           pub.compute_policy_digest(k,v::text,ch,'typed-v1',ARRAY[k]));
    RETURN digest;
END $$;
REVOKE ALL ON FUNCTION ext.install(jsonb) FROM PUBLIC;

-- A candidate column may itself be called x, t or v. Bare table aliases in
-- value expressions then resolve to a scalar column. Pass whole composites
-- in the normalizer, physical projection and primary-key replay.
CREATE OR REPLACE FUNCTION ext._typed(cfg ext.contract,fields jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path=pg_catalog,pg_temp SET TimeZone='UTC'
 SET DateStyle='ISO, YMD' AS $$
DECLARE result jsonb;
BEGIN
    EXECUTE format('SELECT ext._encode(jsonb_populate_record(NULL::ext.%I,$1))',
                   cfg.kind||'_v'||cfg.schema_version::text) INTO result USING fields;
    RETURN (SELECT jsonb_object_agg(k,CASE WHEN jsonb_typeof(x)='number'
                 THEN to_jsonb(trim_scale(x::numeric)) ELSE x END) FROM jsonb_each(result) t(k,x));
END $$;

CREATE OR REPLACE FUNCTION ing._replay_key(rel text, pk jsonb) RETURNS void
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    tab regclass:=rel::regclass;
    predicate text;
    keys text[];
    obj jsonb;
BEGIN
    -- Names are generated by _track, never read from an adapter payload.
    -- Convert only the key, leaving the indexed table columns uncast.
    SELECT string_agg(format('t.%1$I=(jsonb_populate_record(NULL::%2$s,$1)).%1$I',k,tab),' AND '),
           array_agg(k) INTO predicate,keys FROM jsonb_object_keys(pk) k;
    EXECUTE format('SELECT ing._snapshot(t.*) FROM %s t WHERE %s',tab,predicate)
       INTO STRICT obj USING pk;
    PERFORM ing._effect(rel,'REUSE',obj,keys);
END $$;
