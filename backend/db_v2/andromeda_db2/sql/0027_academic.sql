-- Append-only observations. A snapshot replaces only the preceding detail snapshot,
-- never the source edition, its coverage or a classification decision.
CREATE TABLE cur.edition_detail (
    organization_id uuid NOT NULL,
    observation_id uuid NOT NULL,
    edition_id uuid NOT NULL,
    document_id uuid NOT NULL,
    at_revision bigint NOT NULL CHECK (at_revision > 0),
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    actor_id uuid NOT NULL REFERENCES gov.actor(id),
    review text NOT NULL CHECK (gov._review_text(review)),
    fingerprint text NOT NULL CHECK (fingerprint ~ '^[0-9a-f]{64}$'),
    kind text NOT NULL CHECK (kind IN ('snapshot','run')),
    title text CHECK (title IS NULL OR gov._review_text(title)),
    title_locator text CHECK (title_locator IS NULL OR gov._review_text(title_locator)),
    CHECK ((title IS NULL) = (title_locator IS NULL)),
    CHECK (kind='snapshot' OR title IS NULL),
    PRIMARY KEY (organization_id,observation_id),
    UNIQUE (organization_id,edition_id,observation_id),
    UNIQUE (organization_id,at_revision),
    FOREIGN KEY (organization_id,edition_id) REFERENCES cur.edition(organization_id,id),
    FOREIGN KEY (organization_id,document_id) REFERENCES cur.document(organization_id,id)
);
CREATE INDEX edition_detail_history ON cur.edition_detail(organization_id,edition_id,kind,at_revision DESC);

CREATE TABLE cur.block_detail (
    organization_id uuid NOT NULL,
    edition_id uuid NOT NULL,
    observation_id uuid NOT NULL,
    block_key text NOT NULL,
    block_kind text NOT NULL CHECK (block_kind IN ('compulsory','variable','elective','practice',
        'research','final_attestation','physical_education','other')),
    name text NOT NULL CHECK (gov._review_text(name)),
    ordinal integer NOT NULL CHECK (ordinal > 0),
    parent_key text,
    credits_range text CHECK (credits_range IS NULL OR gov._review_text(credits_range)),
    source_locator text NOT NULL CHECK (gov._review_text(source_locator)),
    PRIMARY KEY (organization_id,edition_id,observation_id,block_key),
    UNIQUE NULLS NOT DISTINCT (organization_id,edition_id,observation_id,parent_key,ordinal),
    FOREIGN KEY (organization_id,edition_id,observation_id)
        REFERENCES cur.edition_detail(organization_id,edition_id,observation_id),
    FOREIGN KEY (organization_id,edition_id,block_key)
        REFERENCES cur.block(organization_id,edition_id,block_key),
    FOREIGN KEY (organization_id,edition_id,observation_id,parent_key)
        REFERENCES cur.block_detail(organization_id,edition_id,observation_id,block_key)
);

CREATE TABLE cur.choice_group_detail (
    organization_id uuid NOT NULL,
    edition_id uuid NOT NULL,
    observation_id uuid NOT NULL,
    group_key text NOT NULL,
    name text NOT NULL CHECK (gov._review_text(name)),
    source_locator text NOT NULL CHECK (gov._review_text(source_locator)),
    PRIMARY KEY (organization_id,edition_id,observation_id,group_key),
    FOREIGN KEY (organization_id,edition_id,observation_id)
        REFERENCES cur.edition_detail(organization_id,edition_id,observation_id),
    FOREIGN KEY (organization_id,edition_id,group_key)
        REFERENCES cur.choice_group(organization_id,edition_id,group_key)
);

CREATE TABLE cur.discipline_identity (
    organization_id uuid NOT NULL,
    id uuid NOT NULL,
    first_observation_id uuid NOT NULL,
    canonical_name text NOT NULL CHECK (gov._review_text(canonical_name)),
    discipline_kind text NOT NULL CHECK (discipline_kind IN
        ('discipline','module','practice','research','final_attestation','other')),
    identity_basis text NOT NULL CHECK (identity_basis IN ('content','stable_id','review')),
    basis_ref text NOT NULL CHECK (gov._review_text(basis_ref) AND lower(btrim(basis_ref))<>lower(btrim(canonical_name))),
    PRIMARY KEY (organization_id,id),
    FOREIGN KEY (organization_id,first_observation_id) REFERENCES cur.edition_detail(organization_id,observation_id)
);

CREATE TABLE cur.component_detail (
    organization_id uuid NOT NULL,
    edition_id uuid NOT NULL,
    observation_id uuid NOT NULL,
    locator text NOT NULL,
    component_kind text NOT NULL CHECK (component_kind IN
        ('discipline','practice','research','final_attestation','coursework','other')),
    ordinal integer NOT NULL CHECK (ordinal > 0),
    identity_status text NOT NULL CHECK (identity_status IN ('unique','ambiguous','unverified')),
    discipline_id uuid,
    CHECK ((identity_status='unique') = (discipline_id IS NOT NULL)),
    PRIMARY KEY (organization_id,edition_id,observation_id,locator),
    UNIQUE (organization_id,edition_id,observation_id,ordinal),
    FOREIGN KEY (organization_id,edition_id,observation_id)
        REFERENCES cur.edition_detail(organization_id,edition_id,observation_id),
    FOREIGN KEY (organization_id,edition_id,locator) REFERENCES cur.element(organization_id,edition_id,locator),
    FOREIGN KEY (organization_id,edition_id,locator) REFERENCES cur.content_version(organization_id,edition_id,locator),
    FOREIGN KEY (organization_id,discipline_id) REFERENCES cur.discipline_identity(organization_id,id)
);

CREATE TABLE cur.classification_run (
    organization_id uuid NOT NULL,
    edition_id uuid NOT NULL,
    run_ref uuid NOT NULL,
    taxonomy_version_id uuid NOT NULL REFERENCES cls.taxonomy_version(id),
    algorithm text NOT NULL CHECK (gov._review_text(algorithm)),
    method_kind text NOT NULL CHECK (method_kind IN ('manual','rule','model','hybrid')),
    provider_and_model text CHECK (provider_and_model IS NULL OR gov._review_text(provider_and_model)),
    input_sha256 text NOT NULL CHECK (input_sha256 ~ '^[0-9a-f]{64}$'),
    result_sha256 text CHECK (result_sha256 ~ '^[0-9a-f]{64}$'),
    started_at timestamptz NOT NULL CHECK (isfinite(started_at)),
    completed_at timestamptz CHECK (isfinite(completed_at) AND completed_at>=started_at),
    status text NOT NULL CHECK (status IN ('completed','partial','failed','cancelled')),
    CHECK (status NOT IN ('failed','cancelled') OR result_sha256 IS NULL),
    cost_amount numeric(14,8) CHECK (cost_amount>=0 AND cost_amount<'Infinity'::numeric),
    cost_currency text CHECK (cost_currency ~ '^[A-Z]{3}$'),
    CHECK ((cost_amount IS NULL)=(cost_currency IS NULL)),
    PRIMARY KEY (organization_id,run_ref),
    FOREIGN KEY (organization_id,edition_id,run_ref)
        REFERENCES cur.edition_detail(organization_id,edition_id,observation_id)
);

CREATE TABLE cur.classification_run_result (
    organization_id uuid NOT NULL,
    sequence bigint NOT NULL,
    run_ref uuid NOT NULL,
    confidence numeric(6,5) CHECK (confidence BETWEEN 0 AND 1),
    PRIMARY KEY (organization_id,sequence),
    FOREIGN KEY (organization_id,sequence) REFERENCES cur.classification(organization_id,sequence),
    FOREIGN KEY (organization_id,run_ref) REFERENCES cur.classification_run(organization_id,run_ref)
);
CREATE INDEX classification_run_links ON cur.classification_run_result(organization_id,run_ref);

DO $$
DECLARE tab text;
BEGIN
    FOREACH tab IN ARRAY ARRAY['edition_detail','block_detail','choice_group_detail','discipline_identity','component_detail',
                               'classification_run','classification_run_result'] LOOP
        EXECUTE format('ALTER TABLE cur.%I ENABLE ROW LEVEL SECURITY',tab);
        EXECUTE format('REVOKE ALL ON cur.%I FROM PUBLIC',tab);
        EXECUTE format('CREATE TRIGGER immutable BEFORE UPDATE OR DELETE ON cur.%I
                        FOR EACH ROW EXECUTE FUNCTION prv.immutable_row()',tab);
    END LOOP;
END $$;

-- Reject unknown fields and coercion (for instance a JSON object used as a title).
CREATE FUNCTION cur.detail_shape(body jsonb, strings text[], integers text[], arrays text[])
RETURNS void LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    PERFORM cur.check(jsonb_typeof(body)='object' AND NOT EXISTS (
        SELECT FROM jsonb_each(body) x WHERE NOT (
            (x.key=ANY(strings) AND jsonb_typeof(x.value)='string') OR
            (x.key=ANY(integers) AND jsonb_typeof(x.value)='number' AND x.value::text ~ '^[1-9][0-9]*$') OR
            (x.key=ANY(arrays) AND jsonb_typeof(x.value)='array')
        )
    ),'invalid_detail_fields');
END $$;

CREATE FUNCTION cur.record_snapshot(o uuid, e uuid, obs uuid, body jsonb)
RETURNS void LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
DECLARE item jsonb;
BEGIN
    PERFORM cur.detail_shape(body, ARRAY['kind','title','title_locator','review'], '{}', ARRAY['blocks','components','choice_groups']);
    PERFORM cur.check(body ?& ARRAY['blocks','components'], 'detail_arrays_required');
    -- Empty arrays and no title deliberately withdraw all previously published details.
    PERFORM cur.detail_shape(value, ARRAY['block_key','block_kind','name','parent_key','credits_range','source_locator'],
                             ARRAY['ordinal'],'{}') FROM jsonb_array_elements(body->'blocks');
    INSERT INTO cur.block_detail
        SELECT o,e,obs,b.block_key,b.block_kind,b.name,b.ordinal,b.parent_key,b.credits_range,b.source_locator
        FROM jsonb_to_recordset(body->'blocks') b(block_key text,block_kind text,name text,ordinal integer,
            parent_key text,credits_range text,source_locator text);
    PERFORM cur.check((
        WITH RECURSIVE tree(key) AS (
            SELECT block_key FROM cur.block_detail WHERE (organization_id,edition_id,observation_id)=(o,e,obs)
              AND parent_key IS NULL
            UNION ALL
            SELECT b.block_key FROM tree JOIN cur.block_detail b ON b.parent_key=tree.key
            WHERE (b.organization_id,b.edition_id,b.observation_id)=(o,e,obs)
        ) SELECT count(*)=jsonb_array_length(body->'blocks') FROM tree
    ),'block_cycle');

    -- Only explicit titles belong in a snapshot. Missing names stay absent.
    PERFORM cur.detail_shape(value, ARRAY['group_key','name','source_locator'], '{}','{}')
        FROM jsonb_array_elements(body->'choice_groups');
    INSERT INTO cur.choice_group_detail
        SELECT o,e,obs,g.group_key,g.name,g.source_locator
        FROM jsonb_to_recordset(body->'choice_groups') g(group_key text,name text,source_locator text);
    PERFORM cur.check(NOT EXISTS (
        SELECT FROM cur.choice_group_detail d JOIN cur.choice_group g USING(organization_id,edition_id,group_key)
        WHERE (d.organization_id,d.edition_id,d.observation_id)=(o,e,obs)
          AND gov._review_text(g.locator) AND d.source_locator<>g.locator
    ),'choice_group_source_mismatch');

    FOR item IN SELECT value FROM jsonb_array_elements(body->'components') LOOP
        PERFORM cur.detail_shape(item, ARRAY['locator','component_kind','identity_status','discipline_id',
             'canonical_name','discipline_kind','identity_basis','basis_ref'], ARRAY['ordinal'],'{}');
        PERFORM cur.check(EXISTS(
            SELECT FROM cur.content_version c JOIN cur.edition v ON (v.organization_id,v.id)=(c.organization_id,c.edition_id)
            WHERE (c.organization_id,c.edition_id,c.locator)=(o,e,item->>'locator')
              AND c.source_document_id=v.document_id AND c.source_locator=c.locator
        ),'invalid_component_source');
        IF item->>'identity_status'='unique' THEN
            INSERT INTO cur.discipline_identity
                VALUES(o,(item->>'discipline_id')::uuid,obs,item->>'canonical_name',item->>'discipline_kind',
                    item->>'identity_basis',item->>'basis_ref') ON CONFLICT DO NOTHING;
            PERFORM cur.check(EXISTS(
                SELECT FROM cur.discipline_identity d
                WHERE (d.organization_id,d.id)=(o,(item->>'discipline_id')::uuid)
                  AND (d.canonical_name,d.discipline_kind,d.identity_basis,d.basis_ref)=
                      (item->>'canonical_name',item->>'discipline_kind',item->>'identity_basis',item->>'basis_ref')
            ),'discipline_identity_conflict');
        ELSE
            PERFORM cur.check(NOT item ?| ARRAY['discipline_id','canonical_name','discipline_kind','identity_basis',
                                               'basis_ref'],'unresolved_discipline');
        END IF;
        INSERT INTO cur.component_detail VALUES(o,e,obs,item->>'locator',item->>'component_kind',
            (item->>'ordinal')::integer,item->>'identity_status',(item->>'discipline_id')::uuid);
    END LOOP;
END $$;

CREATE FUNCTION cur.record_classification_run(o uuid, e uuid, obs uuid, doc uuid, body jsonb)
RETURNS void LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    r cur.classification_run%ROWTYPE;
    linked integer;
BEGIN
    PERFORM cur.detail_shape(body, ARRAY['kind','review','taxonomy_version_id','algorithm','method_kind',
        'provider_and_model','input_sha256','result_sha256','started_at','completed_at','status','cost_amount','cost_currency'],'{}',ARRAY['results']);
    PERFORM cur.check(body ? 'results','missing_results');
    PERFORM cur.check(NOT body ? 'cost_amount' OR body->>'cost_amount' ~ '^(0|[1-9][0-9]{0,5})([.][0-9]{1,8})?$',
                      'invalid_cost_amount');
    PERFORM cur.detail_shape(value,ARRAY['confidence','input_sha256'],ARRAY['sequence'],'{}')
        FROM jsonb_array_elements(body->'results');
    PERFORM cur.check(NOT EXISTS(
        SELECT FROM jsonb_array_elements(body->'results')
        WHERE value ? 'confidence' AND value->>'confidence' !~ '^(0([.][0-9]{1,5})?|1([.]0{1,5})?)$'
    ),'invalid_confidence');
    PERFORM cur.check(NOT EXISTS(
        SELECT FROM jsonb_each_text(body) x WHERE x.key IN ('started_at','completed_at')
          AND x.value !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}([.][0-9]{1,6})?(Z|[+-][0-9]{2}:[0-9]{2})$'
    ),'absolute_run_time_required');
    PERFORM cur.check(EXISTS(
        SELECT FROM cls.taxonomy_version t WHERE (t.organization_id,t.id)=(o,(body->>'taxonomy_version_id')::uuid)
            AND t.status='published'
    ),'unpublished_or_foreign_taxonomy');
    INSERT INTO cur.classification_run VALUES(o,e,obs,(body->>'taxonomy_version_id')::uuid,body->>'algorithm',
        body->>'method_kind',body->>'provider_and_model',body->>'input_sha256',body->>'result_sha256',
        (body->>'started_at')::timestamptz,(body->>'completed_at')::timestamptz,body->>'status',
        (body->>'cost_amount')::numeric,body->>'cost_currency') RETURNING * INTO r;
    PERFORM cur.check(coalesce(r.completed_at,r.started_at)<=clock_timestamp(), 'future_run');
    PERFORM cur.check((r.status IN ('completed','partial'))=(jsonb_array_length(body->'results')>0),
                      'run_status_result_mismatch');
    INSERT INTO cur.classification_run_result
      SELECT o,c.sequence,obs,(x.value->>'confidence')::numeric
      FROM jsonb_array_elements(body->'results') x
      JOIN cur.classification c ON (c.organization_id,c.sequence)=(o,(x.value->>'sequence')::bigint)
      JOIN cur.editorial_event v USING(organization_id,sequence)
      JOIN cur.content_version cv ON (cv.organization_id,cv.edition_id,cv.locator)=(o,e,c.plan_locator)
      WHERE (c.edition_id,c.document_id,c.locator)=(e,doc,cv.source_locator)
        AND cv.source_document_id=doc
        AND (c.taxonomy_version_id,c.algorithm,c.input_sha256)=(r.taxonomy_version_id,r.algorithm,coalesce(x.value->>'input_sha256',r.input_sha256))
        AND coalesce(r.completed_at,r.started_at)<=v.recorded_at
        AND v.kind='classification' AND v.action='accept' AND NOT EXISTS(
            SELECT FROM cur.editorial_event later
            WHERE (later.organization_id,later.kind,later.subject_key)=(o,v.kind,v.subject_key)
              AND later.sequence>v.sequence
        );
    GET DIAGNOSTICS linked = ROW_COUNT;
    PERFORM cur.check(linked=jsonb_array_length(body->'results'),'classification_run_mismatch');
END $$;

CREATE FUNCTION cur.observe_detail(t text, o uuid, expected json, obs uuid, e uuid, doc uuid, digest text, evidence json)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    who uuid;
    rev bigint;
    prior cur.edition_detail%ROWTYPE;
    body jsonb;
    signature text;
    response jsonb;
BEGIN
    who := cur.authorize(t,'decide',o,'catalog',o::text);
    PERFORM cur.check(evidence::text IS JSON OBJECT WITH UNIQUE KEYS,'invalid_detail_object');
    body := evidence::jsonb;
    signature := cur.hash(jsonb_build_array(e,doc,digest,body));
    SELECT revision INTO STRICT rev FROM cur.head WHERE organization_id=o FOR UPDATE;
    SELECT * INTO prior FROM cur.edition_detail WHERE (organization_id,observation_id)=(o,obs);
    IF FOUND THEN
        PERFORM cur.check(prior.fingerprint=signature AND prior.actor_id=who,'immutable_detail_conflict');
        response := jsonb_build_object('status','recorded','replayed',true,'observation_id',obs,'revision',prior.at_revision);
    ELSIF cur.json_revision(expected)<>rev THEN
        response := jsonb_build_object('status','stale','revision',rev);
    ELSE
        PERFORM cur.check(EXISTS(
            SELECT FROM cur.edition v JOIN cur.document d ON (d.organization_id,d.id)=(v.organization_id,v.document_id)
            WHERE (v.organization_id,v.id,d.id,d.sha256)=(o,e,doc,digest) AND v.coverage='parsed'
              AND (d.scope_plan IS NULL OR (d.scope_plan,d.scope_cohort)=(v.plan_key,v.cohort))
              AND cur.has_current_document(o,doc,rev)
              AND NOT EXISTS(SELECT FROM cur.edition newer
                  WHERE (newer.organization_id,newer.supersedes_id)=(o,e))
        ),'invalid_detail_edition');
        INSERT INTO cur.edition_detail(organization_id,observation_id,edition_id,document_id,at_revision,
            actor_id,review,fingerprint,kind,title,title_locator)
          VALUES(o,obs,e,doc,rev+1,who,body->>'review',signature,body->>'kind',body->>'title',body->>'title_locator');
        IF body->>'kind'='snapshot' THEN
            PERFORM cur.record_snapshot(o,e,obs,body);
        ELSE
            PERFORM cur.record_classification_run(o,e,obs,doc,body);
        END IF;
        UPDATE cur.head SET revision=rev+1 WHERE organization_id=o;
        response := jsonb_build_object('status','recorded','replayed',false,'observation_id',obs,'revision',rev+1);
    END IF;
    PERFORM cur.authorize(t,'decide',o,'catalog',o::text);
    RETURN response;
END $$;

CREATE FUNCTION cur.choice_details(o uuid,e uuid,obs uuid)
RETURNS jsonb LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
    SELECT coalesce(jsonb_agg(jsonb_build_object('group_key',g.group_key,'name',g.name,
                          'source_locator',g.source_locator) ORDER BY g.group_key),'[]'::jsonb)
    FROM cur.choice_group_detail g WHERE (g.organization_id,g.edition_id,g.observation_id)=(o,e,obs)
$$;

-- No historical parameter on the reader path. Use the same release cut for the
-- route and the last complete observation, even if a concurrent publish finishes.
CREATE FUNCTION cur.current_answer_with_groups(t text,o uuid,plan text,role_name text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE result jsonb;
BEGIN
    PERFORM cur.authorize(t,'read',o,'release',o::text);
    result := cur.snapshot(o,NULL,plan,role_name);
    IF result->>'status'='ready' THEN
        result := result || jsonb_build_object('group_details',(
            SELECT coalesce(jsonb_object_agg(s.edition_id,cur.choice_details(o,s.edition_id,s.observation_id)),
                            '{}'::jsonb)
            FROM jsonb_array_elements(result->'editions') v
            CROSS JOIN LATERAL (
                SELECT d.edition_id,d.observation_id FROM cur.edition_detail d
                WHERE (d.organization_id,d.edition_id,d.kind)=(o,(v.value->>'id')::uuid,'snapshot')
                  AND d.at_revision<=(result->>'revision')::bigint
                ORDER BY d.at_revision DESC LIMIT 1
            ) s
        ));
    END IF;
    PERFORM cur.authorize(t,'read',o,'release',o::text);
    RETURN result;
END $$;
REVOKE ALL ON FUNCTION cur.choice_details(uuid,uuid,uuid),
    cur.current_answer_with_groups(text,uuid,text,text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION cur.current_answer_with_groups(text,uuid,text,text) TO andromeda_db2_reader;

CREATE FUNCTION cur.detail_projection(o uuid, e uuid, historical uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SET search_path=pg_catalog,pg_temp SET timezone='UTC' AS $$
DECLARE
    anchor jsonb;
    edition jsonb;
    rev bigint;
    details jsonb;
    runs jsonb;
BEGIN
    -- Reuse the publication algorithm, including revoked events and replaced sources.
    anchor := cur.snapshot(o,historical,(SELECT plan_key FROM cur.edition WHERE (organization_id,id)=(o,e)),NULL);
    IF anchor->>'status'<>'ready' THEN RETURN anchor; END IF;
    SELECT value INTO edition FROM jsonb_array_elements(anchor->'editions') WHERE value->>'id'=e::text;
    IF NOT FOUND THEN RETURN '{"status":"unavailable"}'::jsonb; END IF;
    rev := (anchor->>'revision')::bigint;
    SELECT jsonb_build_object(
        'observation_id',s.observation_id,'recorded_at',s.recorded_at,'at_revision',s.at_revision,
        'title',s.title,'title_locator',s.title_locator,
        'choice_groups',cur.choice_details(o,e,s.observation_id),
        'blocks',coalesce((
            SELECT jsonb_agg(to_jsonb(b)-ARRAY['organization_id','edition_id','observation_id']
                             ORDER BY b.parent_key NULLS FIRST,b.ordinal)
            FROM cur.block_detail b WHERE (b.organization_id,b.observation_id)=(o,s.observation_id)
        ),'[]'::jsonb),
        'components',coalesce((
            SELECT jsonb_agg((to_jsonb(c)-ARRAY['organization_id','edition_id','observation_id']) ||
                jsonb_build_object('identity',to_jsonb(d)-ARRAY['organization_id']) ORDER BY c.ordinal)
            FROM cur.component_detail c LEFT JOIN cur.discipline_identity d
              ON (d.organization_id,d.id)=(o,c.discipline_id)
            WHERE (c.organization_id,c.observation_id)=(o,s.observation_id)
        ),'[]'::jsonb))
      INTO details FROM cur.edition_detail s
      WHERE (s.organization_id,s.edition_id,s.kind)=(o,e,'snapshot') AND s.at_revision<=rev
      ORDER BY s.at_revision DESC LIMIT 1;
    SELECT coalesce(jsonb_agg((to_jsonb(r)-ARRAY['organization_id','edition_id']) ||
                jsonb_build_object('recorded_at',s.recorded_at,'at_revision',s.at_revision,
                                   'cost_amount',r.cost_amount::text,'results',coalesce(links.results,'[]'::jsonb))
                ORDER BY s.at_revision),'[]'::jsonb)
      INTO runs FROM cur.classification_run r JOIN cur.edition_detail s
        ON (s.organization_id,s.observation_id)=(r.organization_id,r.run_ref)
      CROSS JOIN LATERAL (
          SELECT jsonb_agg(jsonb_build_object('sequence',l.sequence,'run_ref',r.run_ref,
              'plan_locator',c.value->>'plan_locator','category_id',c.value->>'category_id',
              'input_sha256',c.value->>'input_sha256','confidence',l.confidence::text,
              'review_status',c.value->>'review_status') ORDER BY l.sequence) AS results
          FROM cur.classification_run_result l JOIN jsonb_array_elements(edition->'classifications') c
            ON l.sequence=(c.value->>'sequence')::bigint
          WHERE (l.organization_id,l.run_ref)=(o,r.run_ref)
      ) links
      WHERE (r.organization_id,r.edition_id)=(o,e) AND s.at_revision<=rev
        AND (links.results IS NOT NULL OR (historical IS NOT NULL AND r.status IN ('failed','cancelled')));
    RETURN jsonb_build_object('status','ready','release',anchor->'release','revision',rev,
        'edition_id',e,'document_id',edition->'document_id','sha256',edition->'sha256',
        'snapshot',details,'runs',runs);
END $$;

CREATE FUNCTION cur.read_detail(t text,o uuid,e uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE result jsonb;
BEGIN
    PERFORM cur.authorize(t,'read',o,'release',o::text);
    result := cur.detail_projection(o,e,NULL);
    PERFORM cur.authorize(t,'read',o,'release',o::text);
    RETURN result;
END $$;

CREATE FUNCTION cur.review_detail(t text,o uuid,e uuid,historical uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE result jsonb;
BEGIN
    PERFORM cur.authorize(t,'decide',o,'catalog',o::text);
    PERFORM cur.check(historical IS NOT NULL,'release_required');
    result := cur.detail_projection(o,e,historical);
    PERFORM cur.authorize(t,'decide',o,'catalog',o::text);
    RETURN result;
END $$;

REVOKE ALL ON FUNCTION cur.detail_shape(jsonb,text[],text[],text[]),
    cur.record_snapshot(uuid,uuid,uuid,jsonb),cur.record_classification_run(uuid,uuid,uuid,uuid,jsonb),
    cur.detail_projection(uuid,uuid,uuid),
    cur.observe_detail(text,uuid,json,uuid,uuid,uuid,text,json),
    cur.read_detail(text,uuid,uuid),cur.review_detail(text,uuid,uuid,uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION cur.read_detail(text,uuid,uuid) TO andromeda_db2_reader;
GRANT EXECUTE ON FUNCTION cur.observe_detail(text,uuid,json,uuid,uuid,uuid,text,json),
    cur.review_detail(text,uuid,uuid,uuid) TO andromeda_db2_reviewer;
