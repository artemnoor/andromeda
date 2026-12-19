-- This closed vocabulary is the only source of SQL types. Application roles
-- can neither run DDL nor supply expressions, identifiers or cast targets.
CREATE FUNCTION ext._sql_type(t text) RETURNS text LANGUAGE sql IMMUTABLE
SET search_path=pg_catalog,pg_temp AS $$
 SELECT CASE t WHEN 'text' THEN 'text' WHEN 'enum' THEN 'text'
   WHEN 'integer' THEN 'bigint' WHEN 'decimal' THEN 'numeric'
   WHEN 'boolean' THEN 'boolean' WHEN 'date' THEN 'date'
   WHEN 'instant' THEN 'timestamptz' WHEN 'uuid' THEN 'uuid'
   WHEN 'reference' THEN 'uuid' WHEN 'references' THEN 'uuid[]'
   WHEN 'texts' THEN 'text[]' END
$$;

CREATE FUNCTION ext._value_type(t text) RETURNS text LANGUAGE sql IMMUTABLE
SET search_path=pg_catalog,pg_temp AS $$
 SELECT CASE WHEN t IN ('integer','decimal') THEN 'number'
             WHEN t IN ('date','boolean') THEN t
             WHEN t IN ('references','texts') THEN 'json' ELSE 'text' END
$$;

-- Optional absent fields are omitted. An explicit JSON null is rejected at
-- input so it cannot be confused with a domain assertion of unknown status.
CREATE FUNCTION ext._encode(v anyelement) RETURNS jsonb
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp SET TimeZone='UTC'
 SET DateStyle='ISO, YMD' AS $$
 SELECT jsonb_strip_nulls(to_jsonb(v)-ARRAY['version_id','kind','schema_version'])
$$;

CREATE FUNCTION ext._check_field(k text,n text,f jsonb) RETURNS void
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
DECLARE t text:=f->>'type';
BEGIN
    IF n !~ '^[a-z][a-z0-9_]{0,47}$'
       OR n IN ('kind','version_id','schema_version','tableoid','xmin','xmax','cmin','cmax','ctid')
       OR jsonb_typeof(f) IS DISTINCT FROM 'object' OR ext._sql_type(t) IS NULL
       OR f-ARRAY['type','required','evidence','target','values','min','max','max_length','description','after']<>'{}'
       OR (f?'after' AND (t NOT IN ('date','instant','decimal','integer')
                           OR jsonb_typeof(f->'after')<>'string'))
       OR (f?'required' AND jsonb_typeof(f->'required')<>'boolean')
       OR (f?'description' AND jsonb_typeof(f->'description')<>'string')
       OR (f?'evidence' AND (f->>'evidence' IN ('fact','row')) IS NOT TRUE)
       OR (t IN ('reference','references'))<>(f?'target')
       OR (f?'target' AND jsonb_typeof(f->'target')<>'string')
       OR (f?'target' AND ((f->>'target') ~ '^[a-z][a-z0-9_]{0,47}$') IS NOT TRUE)
       OR (t='enum')<>(f?'values')
       OR (f?'min' AND (t NOT IN ('integer','decimal') OR jsonb_typeof(f->'min')<>'number'))
       OR (f?'max' AND (t NOT IN ('integer','decimal') OR jsonb_typeof(f->'max')<>'number'))
       OR (f?'max_length' AND (t NOT IN ('text','texts') OR jsonb_typeof(f->'max_length')<>'number'
           OR f->>'max_length' !~ '^[1-9][0-9]{0,8}$'))
    THEN RAISE EXCEPTION 'invalid_field_contract: %.%',k,n USING ERRCODE='23514'; END IF;
    IF f?'min' AND f?'max' AND (f->>'min')::numeric>(f->>'max')::numeric THEN
        RAISE EXCEPTION 'invalid_field_range: %.%',k,n USING ERRCODE='23514';
    END IF;
    IF t='integer' AND EXISTS (
        SELECT FROM jsonb_each_text(f) b WHERE b.key IN ('min','max')
          AND (b.value !~ '^-?(0|[1-9][0-9]*)$'
               OR b.value::numeric NOT BETWEEN -9223372036854775808 AND 9223372036854775807)
    ) THEN RAISE EXCEPTION 'expected_int64_range: %.%',k,n USING ERRCODE='23514'; END IF;
    IF t='enum' AND (jsonb_typeof(f->'values')<>'array' OR f->'values'='[]' OR EXISTS (
        SELECT FROM jsonb_array_elements(f->'values') x
        GROUP BY x HAVING count(*)>1 OR jsonb_typeof(x)<>'string' OR (x#>>'{}') !~ '[^[:space:]]'
    )) THEN RAISE EXCEPTION 'invalid_enum: %.%',k,n USING ERRCODE='23514'; END IF;
    IF f?'target' AND left(f->>'target',4)<>'ext_' AND NOT EXISTS (
        SELECT FROM idn.builtin_writer w WHERE w.kind=f->>'target'
    ) THEN RAISE EXCEPTION 'unknown_reference_kind: %.% -> %',k,n,f->>'target' USING ERRCODE='23503'; END IF;
    IF left(f->>'target',4)='ext_' AND f->>'target'<>k AND NOT EXISTS (
        SELECT FROM ext.domain_type t WHERE t.kind=f->>'target'
    ) THEN RAISE EXCEPTION 'install_reference_first: %.%',k,n USING ERRCODE='23503'; END IF;
END $$;

-- Owner-only, transactional and replayable. Every version is a separate
-- typed table. The first implementation accepts additive evolution. A
-- semantic change needs a distinct field or a reviewed domain migration.
CREATE FUNCTION ext.install(spec jsonb) RETURNS text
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
    projection text;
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
    -- Rebuilding the projection must see all other committed types.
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
    SELECT string_agg(format('SELECT x.version_id,ext._encode(x) AS fields FROM ext.%I x',
                      c.kind||'_v'||c.schema_version::text),' UNION ALL '
                      ORDER BY c.kind COLLATE "C",c.schema_version)
      INTO projection FROM ext.contract c;
    EXECUTE 'CREATE OR REPLACE VIEW ext.payload WITH (security_invoker=true) AS '||projection;
    INSERT INTO pub.publication_policy(policy_key,policy_version,channel,validator_version,
                                       required_components,sealed_digest)
    VALUES(k,v::text,ch,'typed-v1',ARRAY[k],
           pub.compute_policy_digest(k,v::text,ch,'typed-v1',ARRAY[k]));
    RETURN digest;
END $$;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA ext FROM PUBLIC;
