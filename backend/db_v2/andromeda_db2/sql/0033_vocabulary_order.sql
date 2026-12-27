CREATE OR REPLACE FUNCTION ext.publish_vocabulary(t text,o uuid,key text,axis text,title text,description_text text,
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
    -- Follow the review and installation order before locking the owner.
    -- A single transaction may publish and approve the new vocabulary.
    PERFORM gov._advance_epoch('domain_registry');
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
-- Preserve the 0012 signature, privileges, replay checks and typed payload.
CREATE OR REPLACE FUNCTION ext.put_revision(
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

    -- Writers and reviewers must lock the registry before the type
    -- pointer. The deferred binding still verifies the review and the
    -- exact vocabulary at commit. A retry above creates no new binding.
    -- Concurrent writers can hold this shared lock together.
    PERFORM FROM gov.mutation_epoch WHERE scope='domain_registry' FOR SHARE;
    IF NOT FOUND THEN RAISE EXCEPTION 'mutation_epoch_missing' USING ERRCODE='23514'; END IF;

    -- Lock the version pointer through COMMIT. Replays above remain legal
    -- under their original contract even after an additive upgrade.
    PERFORM 1 FROM ext.domain_type WHERE kind=p_kind AND current_version=p_schema_version FOR SHARE;
    IF NOT FOUND
    THEN RAISE EXCEPTION 'superseded_contract' USING ERRCODE='23514'; END IF;
    -- Every retry still requires the current owners' permissions above.
    -- Only a new command consumes the target as a live dependency. Check
    -- its state after waiting for the registry, with the lineage lock held.
    FOR dep IN SELECT DISTINCT kind,id FROM jsonb_to_recordset(edges) x(kind text,id uuid)
               ORDER BY kind,id LOOP
        IF NOT EXISTS (SELECT FROM idn.identity i WHERE i.entity_kind=dep.kind
                         AND i.entity_id=dep.id AND i.status='active')
           OR (dep.kind=p_kind AND dep.id=subject_id)
           OR EXISTS (SELECT FROM idn.identity_redirect l
                       WHERE l.from_kind=dep.kind AND l.from_id=dep.id AND l.active
                         AND l.valid_from<=clock_timestamp()
                         AND (l.valid_to IS NULL OR l.valid_to>clock_timestamp()))
        THEN RAISE EXCEPTION 'invalid_reference_target' USING ERRCODE='23514'; END IF;
    END LOOP;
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
