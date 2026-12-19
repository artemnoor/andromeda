-- Validate the JSON boundary before a PostgreSQL cast could convert, discard
-- or round an input. An array preserves caller order; the dependency set does not.
CREATE FUNCTION ext._checked_edges(defs jsonb,fields jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path=pg_catalog,pg_temp SET TimeZone='UTC'
 SET DateStyle='ISO, YMD' AS $$
DECLARE
    f record;
    t text;
    value jsonb;
    raw text;
    edges jsonb:='[]';
    extra text;
BEGIN
    IF jsonb_typeof(fields) IS DISTINCT FROM 'object' OR fields='{}' THEN
        RAISE EXCEPTION 'expected_nonempty_object' USING ERRCODE='23514';
    END IF;
    SELECT key INTO extra FROM jsonb_object_keys(fields) key WHERE NOT defs?key ORDER BY key LIMIT 1;
    IF FOUND THEN RAISE EXCEPTION 'unknown_field: %',extra USING ERRCODE='23514'; END IF;
    FOR f IN SELECT * FROM jsonb_each(defs) ORDER BY key LOOP
        t:=f.value->>'type';
        value:=fields->f.key;
        raw:=fields->>f.key;
        IF value IS NULL THEN
            IF coalesce((f.value->>'required')::boolean,true) THEN
                RAISE EXCEPTION 'missing_field: %',f.key USING ERRCODE='23514';
            END IF;
            CONTINUE;
        END IF;
        IF value='null' OR (CASE
            WHEN t='boolean' THEN jsonb_typeof(value)<>'boolean'
            WHEN t='integer' THEN jsonb_typeof(value)<>'number' OR raw !~ '^-?(0|[1-9][0-9]*)$'
            WHEN t='decimal' THEN jsonb_typeof(value) NOT IN ('number','string')
                                   OR raw !~ '^-?(0|[1-9][0-9]*)(\.[0-9]+)?$'
            WHEN t IN ('references','texts') THEN jsonb_typeof(value)<>'array' OR value='[]'
            ELSE jsonb_typeof(value)<>'string' OR raw !~ '[^[:space:]]'
            END)
        THEN RAISE EXCEPTION 'invalid_field_type: % expects %',f.key,t USING ERRCODE='23514'; END IF;
        BEGIN
            CASE t
            WHEN 'integer','decimal' THEN
                IF t='integer' THEN PERFORM raw::bigint; END IF;
                IF raw::numeric < (f.value->>'min')::numeric OR raw::numeric > (f.value->>'max')::numeric THEN
                    RAISE EXCEPTION 'out_of_range: %',f.key USING ERRCODE='23514';
                END IF;
            WHEN 'text' THEN
                IF length(raw)>(f.value->>'max_length')::integer THEN
                    RAISE EXCEPTION 'field_too_long: %',f.key USING ERRCODE='23514';
                END IF;
            WHEN 'enum' THEN
                IF NOT (f.value->'values')?raw THEN
                    RAISE EXCEPTION 'invalid_choice: %',f.key USING ERRCODE='23514';
                END IF;
            WHEN 'date' THEN
                IF raw !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' OR raw::date::text<>raw THEN
                    RAISE EXCEPTION 'invalid_date: %',f.key USING ERRCODE='23514';
                END IF;
            WHEN 'instant' THEN
                IF raw !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}T([01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9](\.[0-9]{1,6})?(Z|[+-]([01][0-9]|2[0-3]):[0-5][0-9])$'
                   OR NOT isfinite(raw::timestamptz) THEN
                    RAISE EXCEPTION 'invalid_instant: %',f.key USING ERRCODE='23514';
                END IF;
            WHEN 'uuid','reference' THEN
                IF lower(raw)<>raw::uuid::text THEN
                    RAISE EXCEPTION 'invalid_uuid: %',f.key USING ERRCODE='23514';
                END IF;
                IF t='reference' THEN
                    edges:=edges||jsonb_build_object('kind',f.value->>'target','id',raw::uuid);
                END IF;
            WHEN 'references','texts' THEN
                IF EXISTS (SELECT FROM jsonb_array_elements(value) x
                           WHERE jsonb_typeof(x)<>'string' OR (x#>>'{}') !~ '[^[:space:]]'
                              OR length(x#>>'{}')>(f.value->>'max_length')::integer) THEN
                    RAISE EXCEPTION 'invalid_element: %',f.key USING ERRCODE='23514';
                END IF;
                IF t='references' THEN
                    IF EXISTS (SELECT FROM jsonb_array_elements_text(value) x
                               GROUP BY x::uuid HAVING count(*)>1 OR bool_or(lower(x)<>x::uuid::text)) THEN
                        RAISE EXCEPTION 'invalid_reference_set: %',f.key USING ERRCODE='23514';
                    END IF;
                    SELECT edges||jsonb_agg(jsonb_build_object('kind',f.value->>'target','id',x::uuid))
                      INTO edges FROM jsonb_array_elements_text(value) x;
                END IF;
            ELSE NULL;
            END CASE;
        EXCEPTION WHEN data_exception THEN
            RAISE EXCEPTION 'invalid_field_value: % expects %',f.key,t USING ERRCODE='23514';
        END;
    END LOOP;
    FOR f IN SELECT x.* FROM jsonb_each(defs) x WHERE x.value?'after' AND fields?x.key LOOP
        t:=f.value->>'type';
        raw:=fields->>(f.value->>'after');
        IF raw IS NULL OR NOT (CASE t
            WHEN 'date' THEN (fields->>f.key)::date > raw::date
            WHEN 'instant' THEN (fields->>f.key)::timestamptz > raw::timestamptz
            ELSE (fields->>f.key)::numeric > raw::numeric END) THEN
            RAISE EXCEPTION 'expected_after: % > %',f.key,f.value->>'after' USING ERRCODE='23514';
        END IF;
    END LOOP;
    RETURN edges;
END $$;

-- Canonicalize through the declared row type. Equal instants, UUIDs and
-- decimal values must give the same replay key and the same claim digest.
-- Source spelling remains in the observation, outside this canonical projection.
CREATE FUNCTION ext._typed(cfg ext.contract,fields jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path=pg_catalog,pg_temp SET TimeZone='UTC'
 SET DateStyle='ISO, YMD' AS $$
DECLARE result jsonb;
BEGIN
    EXECUTE format('SELECT ext._encode(v) FROM jsonb_populate_record(NULL::ext.%I,$1) v',
                   cfg.kind||'_v'||cfg.schema_version::text) INTO result USING fields;
    RETURN (SELECT jsonb_object_agg(k,CASE WHEN jsonb_typeof(x)='number'
                 THEN to_jsonb(trim_scale(x::numeric)) ELSE x END) FROM jsonb_each(result) t(k,x));
END $$;
REVOKE ALL ON FUNCTION ext._typed FROM PUBLIC;

-- All calls, including a replay, re-authorize the root, previous owners,
-- explicitly named partners and every link. A caller never supplies owners
-- for a dependency. A declared partner can only increase the required scope.
CREATE FUNCTION ext.put_revision(
    p_token text,p_organization_id uuid,p_kind text,p_fields jsonb,
    p_observation_id uuid,p_decision_id uuid,p_key text,p_schema_version integer,
    p_entity_id uuid DEFAULT NULL,p_supersedes_version_id uuid DEFAULT NULL,
    p_valid_from date DEFAULT NULL,p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false,p_valid_to_open boolean DEFAULT false,
    p_partners uuid[] DEFAULT '{}',p_source_id uuid DEFAULT NULL,p_change_id uuid DEFAULT NULL,
    p_expected_spec jsonb DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp
 SET TimeZone='UTC' SET DateStyle='ISO, YMD' AS $$
DECLARE
    cfg ext.contract;
    ch text:=ext._module(p_kind);
    subject_id uuid:=coalesce(p_entity_id,prv.deterministic_uuid(
        'ext.subject:'||p_organization_id::text||':'||p_kind,p_key));
    vid uuid:=prv.deterministic_uuid('ext.revision:'||p_organization_id::text||':'||p_kind,p_key);
    scope_key text:='ext.put_revision:'||p_organization_id::text||':'||p_kind;
    is_split boolean:=p_source_id IS NOT NULL OR p_change_id IS NOT NULL;
    attached uuid[];
    owners uuid[];
    former uuid[];
    edges jsonb;
    typed jsonb;
    dep record;
    seq bigint;
    instant timestamptz;
    stored jsonb;
    tab text;
BEGIN
    PERFORM gov.require_permission(p_token,'edit',p_organization_id,ch,p_kind,
        subject_id::text,'not_applicable','canonical');
    SELECT * INTO cfg FROM ext.contract WHERE kind=p_kind AND schema_version=p_schema_version;
    IF NOT FOUND THEN RAISE EXCEPTION 'unknown_contract' USING ERRCODE='23503'; END IF;
    -- An adapter may carry a different declaration under the same name.
    -- Compare in the authorized write itself, even on an idempotent retry.
    IF p_expected_spec IS NOT NULL AND p_expected_spec IS DISTINCT FROM
        jsonb_build_object('kind',p_kind,'channel',ch,'version',p_schema_version,'fields',cfg.fields)
    THEN RAISE EXCEPTION 'contract_mismatch: % v%',p_kind,p_schema_version USING ERRCODE='23514'; END IF;
    IF nullif(btrim(p_key),'') IS NULL OR p_organization_id IS NULL
       OR p_partners IS NULL OR coalesce(array_ndims(p_partners),1)<>1
       OR array_position(p_partners,NULL) IS NOT NULL
       OR p_organization_id=ANY(p_partners)
       OR (SELECT count(*) FROM core.organization WHERE id=ANY(p_partners))<>cardinality(p_partners)
       OR (is_split AND (p_entity_id IS NULL OR p_source_id IS NULL OR p_change_id IS NULL))
       OR ((is_split OR p_entity_id IS NULL) AND p_supersedes_version_id IS NOT NULL)
    THEN RAISE EXCEPTION 'invalid_revision_scope' USING ERRCODE='23514'; END IF;
    IF is_split THEN
        PERFORM idn._require_split_target(p_token,p_organization_id,p_kind,p_source_id,p_change_id,p_entity_id);
    ELSE
        PERFORM pg_advisory_xact_lock_shared(hashtextextended('idn:identity:mutation',0));
        PERFORM idn._check_lineage_snapshot();
    END IF;
    edges:=ext._checked_edges(cfg.fields,p_fields);
    owners:=ARRAY[p_organization_id]||p_partners;
    FOR dep IN SELECT DISTINCT kind,id FROM jsonb_to_recordset(edges) x(kind text,id uuid)
               ORDER BY kind,id LOOP
        attached:=ext.owner_orgs(dep.kind,dep.id);
        PERFORM gov.authorize_joint(p_token,'edit',attached,ext._module(dep.kind),
            dep.kind,dep.id::text,'not_applicable','canonical');
        IF NOT EXISTS (SELECT FROM idn.identity i WHERE i.entity_kind=dep.kind
                         AND i.entity_id=dep.id AND i.status='active')
           OR (dep.kind=p_kind AND dep.id=subject_id)
           OR EXISTS (SELECT FROM idn.identity_redirect l
                       WHERE l.from_kind=dep.kind AND l.from_id=dep.id AND l.active
                         AND l.valid_from<=clock_timestamp()
                         AND (l.valid_to IS NULL OR l.valid_to>clock_timestamp()))
        THEN RAISE EXCEPTION 'invalid_reference_target' USING ERRCODE='23514'; END IF;
        owners:=owners||attached;
    END LOOP;
    owners:=ARRAY(SELECT DISTINCT x FROM unnest(owners) x ORDER BY x);
    -- Serialize writers for the same subject. UNIQUE(kind,entity_id,ordinal)
    -- also stops a stale repeatable-read snapshot from committing a fork.
    PERFORM 1 FROM ext.subject WHERE kind=p_kind AND id=subject_id
                  AND organization_id=p_organization_id FOR UPDATE;
    IF NOT FOUND AND p_entity_id IS NOT NULL AND NOT is_split THEN
        RAISE EXCEPTION 'permission_denied' USING ERRCODE='42501';
    END IF;
    former:=ext.owner_orgs(p_kind,subject_id);
    PERFORM gov.authorize_joint(p_token,'edit',owners||former,ch,p_kind,
        subject_id::text,'not_applicable','canonical');
    typed:=ext._typed(cfg,p_fields);
    stored:=ing.idempotent_lookup(scope_key,p_key,prv.json_digest(jsonb_build_array(
        p_kind,p_schema_version,typed,p_entity_id,p_supersedes_version_id,p_observation_id,
        p_decision_id,p_valid_from,p_valid_to,p_valid_from_open,p_valid_to_open,
        ARRAY(SELECT x FROM unnest(p_partners) x ORDER BY x),p_source_id,p_change_id)));
    IF stored IS NOT NULL THEN RETURN stored; END IF;

    -- Lock the version pointer through COMMIT. Replays above remain legal
    -- under their original contract even after an additive upgrade.
    PERFORM 1 FROM ext.domain_type WHERE kind=p_kind AND current_version=p_schema_version FOR SHARE;
    IF NOT FOUND
    THEN RAISE EXCEPTION 'superseded_contract' USING ERRCODE='23514'; END IF;
    IF p_entity_id IS NULL THEN
        INSERT INTO idn.identity(entity_kind,entity_id) VALUES(p_kind,subject_id);
    END IF;
    IF p_entity_id IS NULL OR is_split THEN
        INSERT INTO ext.subject(kind,id,organization_id) VALUES(p_kind,subject_id,p_organization_id);
    ELSIF NOT EXISTS (SELECT FROM idn.identity WHERE entity_kind=p_kind AND entity_id=subject_id AND status='active')
       OR EXISTS (SELECT FROM idn.identity_redirect l
                   WHERE l.from_kind=p_kind AND l.from_id=subject_id AND l.active
                     AND l.valid_from<=clock_timestamp() AND (l.valid_to IS NULL OR l.valid_to>clock_timestamp()))
    THEN RAISE EXCEPTION 'inactive_subject' USING ERRCODE='23514'; END IF;

    SELECT coalesce(max(ordinal),0)+1,greatest(clock_timestamp(),max(recorded_at)+interval '1 microsecond')
      INTO seq,instant FROM ext.revision WHERE kind=p_kind AND entity_id=subject_id;
    PERFORM prv.require_provenance(p_observation_id,p_decision_id,p_organization_id,instant);
    IF p_valid_from>=p_valid_to OR NOT isfinite(p_valid_from) OR NOT isfinite(p_valid_to)
       OR p_valid_from_open IS NULL OR p_valid_to_open IS NULL
       OR (p_valid_from_open AND p_valid_from IS NOT NULL) OR (p_valid_to_open AND p_valid_to IS NOT NULL)
    THEN RAISE EXCEPTION 'invalid_interval' USING ERRCODE='23514'; END IF;
    -- Roots partition business time. Corrections can replace a subset of
    -- their parent. Their siblings must be disjoint, so the residual days
    -- of an ancestor can be corrected without rewriting or splitting it.
    -- Unknown ends reserve the conservative outer span for collision checks.
    IF p_supersedes_version_id IS NOT NULL AND NOT EXISTS (
        SELECT FROM ext.revision r WHERE r.kind=p_kind AND r.entity_id=subject_id
          AND r.version_id=p_supersedes_version_id
          AND daterange(r.valid_from,r.valid_to,'[)') @> daterange(p_valid_from,p_valid_to,'[)'))
    THEN RAISE EXCEPTION 'invalid_predecessor' USING ERRCODE='23514'; END IF;
    IF EXISTS (SELECT FROM ext.revision r WHERE r.kind=p_kind AND r.entity_id=subject_id
         AND r.supersedes_version_id IS NOT DISTINCT FROM p_supersedes_version_id
         AND daterange(r.valid_from,r.valid_to,'[)') && daterange(p_valid_from,p_valid_to,'[)'))
    THEN RAISE EXCEPTION 'domain_period_overlap' USING ERRCODE='23P01'; END IF;
    INSERT INTO ext.revision(version_id,kind,schema_version,entity_id,organization_id,ordinal,owners,
        observation_id,decision_id,valid_from,valid_to,valid_from_open,valid_to_open,recorded_at,supersedes_version_id)
    VALUES(vid,p_kind,p_schema_version,subject_id,p_organization_id,seq,owners,p_observation_id,p_decision_id,
           p_valid_from,p_valid_to,p_valid_from_open,p_valid_to_open,instant,p_supersedes_version_id);
    INSERT INTO ext.edge(version_id,ref_kind,ref_id)
        SELECT DISTINCT vid,kind,id FROM jsonb_to_recordset(edges) x(kind text,id uuid);

    -- Identifier comes from the immutable, owner-only registry. All payload
    -- values and header keys are bound parameters, never parts of SQL text.
    tab:=cfg.kind||'_v'||cfg.schema_version::text;
    EXECUTE format('INSERT INTO ext.%1$I SELECT * FROM jsonb_populate_record(NULL::ext.%1$I,$1)',tab)
        USING typed||jsonb_build_object('version_id',vid,'kind',p_kind,'schema_version',p_schema_version);
    stored:=jsonb_build_object('kind',p_kind,'entity_id',subject_id,'version_id',vid,
        'schema_version',p_schema_version,'schema_digest',cfg.schema_digest,'ordinal',seq,
        'recorded_at',instant,'change_id',p_change_id);
    PERFORM ing.idempotent_finish(scope_key,p_key,stored);
    RETURN stored;
END $$;
REVOKE ALL ON FUNCTION ext.put_revision,ext._checked_edges FROM PUBLIC;
GRANT EXECUTE ON FUNCTION ext.put_revision TO andromeda_db2_editor;

-- Discovery exposes only reviewed type metadata for an authorized module.
CREATE FUNCTION ext.describe(p_token text,p_organization_id uuid,p_kind text,
                             p_schema_version integer DEFAULT NULL) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE ch text:=ext._module(p_kind); result jsonb;
BEGIN
    PERFORM gov.require_permission(p_token,'edit',p_organization_id,ch,p_kind,
        'contract','not_applicable','canonical');
    SELECT jsonb_build_object('kind',kind,'channel',ch,'version',schema_version,
               'fields',fields,'schema_digest',schema_digest)
      INTO result FROM ext.contract WHERE kind=p_kind
       AND (p_schema_version IS NULL OR schema_version=p_schema_version)
      ORDER BY schema_version DESC LIMIT 1;
    IF NOT FOUND THEN RAISE EXCEPTION 'unknown_contract' USING ERRCODE='23503'; END IF;
    RETURN result;
END $$;
REVOKE ALL ON FUNCTION ext.describe FROM PUBLIC;
GRANT EXECUTE ON FUNCTION ext.describe TO andromeda_db2_editor;
