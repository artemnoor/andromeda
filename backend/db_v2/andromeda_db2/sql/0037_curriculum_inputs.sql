-- A 0036 control stores text only. Its original JSON type cannot be
-- reconstructed from a label or an edition digest. Never guess or backfill.
-- Serialize the audit with both writers for the duration of the upgrade.
LOCK TABLE cur.control, cur.classification_run IN SHARE ROW EXCLUSIVE MODE;
DO $$
BEGIN
    PERFORM cur.check(NOT EXISTS (
        SELECT FROM cur.control
        WHERE NOT gov._review_text(kind)
           OR (source_locator IS NOT NULL AND NOT gov._review_text(source_locator))
    ), 'legacy_invalid_control_form');
    PERFORM cur.check(NOT EXISTS (
        SELECT FROM cur.classification_run
        WHERE method_kind='model' AND NOT gov._review_text(provider_and_model)
    ), 'legacy_missing_classification_model');
END $$;

-- INV-CUR-005, INV-CLS-003. Replace the 0027 implementations in place,
-- preserving ownership, grants, historical receipts and edition replays.
CREATE OR REPLACE FUNCTION cur.load_edition(o uuid, document_ref uuid, rev bigint, method text, body jsonb)
RETURNS uuid LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v prg.implementation_version%ROWTYPE;
    edition_ref uuid;
    input_fingerprint text := cur.hash(body);
    existing cur.edition%ROWTYPE;
BEGIN
    SELECT * INTO STRICT v FROM prg.implementation_version
      WHERE version_id = (body->>'implementation_version')::uuid AND organization_id = o;
    -- A new delivery can reference a pre-upgrade edition by digest.
    -- Validate before ->> can turn an array, boolean or object into a label.
    -- A source locator is optional. Preserve original labels and order.
    PERFORM cur.check(NOT EXISTS (
        SELECT FROM jsonb_to_recordset(body->'elements') AS x(terms jsonb)
        CROSS JOIN LATERAL jsonb_array_elements(x.terms) AS term(data)
        CROSS JOIN LATERAL jsonb_array_elements(term.data->'controls') AS c(data)
        WHERE jsonb_typeof(c.data->'kind') IS DISTINCT FROM 'string'
           OR NOT gov._review_text(c.data->>'kind')
           OR (c.data->>'locator' IS NOT NULL AND (
               jsonb_typeof(c.data->'locator') <> 'string'
               OR NOT gov._review_text(c.data->>'locator')))
    ), 'invalid_control_form');
    SELECT * INTO existing FROM cur.edition
      WHERE organization_id=o AND plan_key=body->>'plan' AND cohort=(body->>'cohort')::integer
        AND document_id=document_ref;
    IF FOUND THEN
        PERFORM cur.check(existing.normalized_sha256 = input_fingerprint AND existing.adapter = method,
                          'immutable_edition_conflict');
        RETURN existing.id;
    END IF;
    INSERT INTO cur.plan VALUES (o, body->>'plan', v.program_id) ON CONFLICT DO NOTHING;
    INSERT INTO cur.edition (organization_id, plan_key, document_id, implementation_version_id,
        cohort, coverage, adapter, normalized_sha256, at_revision, valid_from, valid_to, supersedes_id)
    VALUES (o, body->>'plan', document_ref, v.version_id, (body->>'cohort')::integer,
        body->>'coverage', method, input_fingerprint, rev, (body->>'valid_from')::date, (body->>'valid_to')::date, (body->>'supersedes')::uuid)
    RETURNING id INTO edition_ref;
    INSERT INTO cur.block SELECT DISTINCT o, edition_ref, x.block
      FROM jsonb_to_recordset(body->'elements') AS x(block text);
    INSERT INTO cur.choice_group
      SELECT o, edition_ref, x.key, x.locator, x.minimum, x.maximum
      FROM jsonb_to_recordset(body->'groups') AS x(key text, locator text, minimum integer, maximum integer);
    INSERT INTO cur.discipline
      SELECT o, edition_ref, x.locator, x.code
      FROM jsonb_to_recordset(body->'elements') AS x(locator text, code text, kind text) WHERE x.kind='item';
    INSERT INTO cur.content_version
      SELECT o, edition_ref, x.locator, x.title, document_ref, x.locator
      FROM jsonb_to_recordset(body->'elements') AS x(locator text, title text, kind text) WHERE x.kind='item';
    INSERT INTO cur.element (organization_id, edition_id, locator, block_key, group_key,
                            parent_locator, discipline_locator, kind, scope, title, observation, selectable)
      SELECT o, edition_ref, x.locator, x.block, x.choice, x.parent,
             CASE WHEN x.kind='item' THEN x.locator END, x.kind, x.scope, x.title,
             coalesce(row.value->'observation', '{}'), coalesce(x.selectable, false)
      FROM jsonb_array_elements(body->'elements') AS row(value)
      CROSS JOIN LATERAL jsonb_to_record(row.value) AS x(locator text, block text, choice text,
             parent text, kind text, scope text, title text, selectable boolean);
    PERFORM cur.check(NOT EXISTS (
        SELECT FROM cur.element e LEFT JOIN cur.element p ON
          (p.organization_id, p.edition_id, p.group_key, p.locator) =
          (e.organization_id, e.edition_id, e.group_key, e.parent_locator)
        WHERE (e.organization_id, e.edition_id) = (o, edition_ref) AND e.parent_locator IS NOT NULL
          AND p.kind IS DISTINCT FROM 'bundle'
    ), 'invalid_bundle_parent');
    PERFORM cur.check(NOT EXISTS (
        WITH RECURSIVE ancestors(start_at, next_at) AS (
            SELECT locator, parent_locator FROM cur.element
              WHERE (organization_id, edition_id)=(o, edition_ref) AND parent_locator IS NOT NULL
            UNION
            SELECT a.start_at, e.parent_locator FROM ancestors a JOIN cur.element e ON
                (e.organization_id,e.edition_id,e.locator)=(o,edition_ref,a.next_at)
                WHERE e.parent_locator IS NOT NULL
        )
        SELECT FROM ancestors WHERE start_at=next_at
    ), 'bundle_cycle');
    INSERT INTO cur.occurrence
      SELECT o, edition_ref, x.locator, term.n, (term.data->>'semester')::integer, term.data->>'control_state'
      FROM jsonb_to_recordset(body->'elements') AS x(locator text, terms jsonb)
      CROSS JOIN LATERAL jsonb_array_elements(x.terms) WITH ORDINALITY AS term(data,n);
    INSERT INTO cur.quantity
      SELECT o, edition_ref, x.locator, term.n, q.measure, q.unit, q.state, q.value
      FROM jsonb_to_recordset(body->'elements') AS x(locator text, terms jsonb)
      CROSS JOIN LATERAL jsonb_array_elements(x.terms) WITH ORDINALITY AS term(data,n)
      CROSS JOIN LATERAL jsonb_to_recordset(cur._semester_metrics(term.data->'quantities')) AS q(measure text, unit text, state text, value numeric);
    INSERT INTO cur.control
      SELECT o, edition_ref, x.locator, term.n, c.n, c.data->>'kind', c.data->>'locator'
      FROM jsonb_to_recordset(body->'elements') AS x(locator text, terms jsonb)
      CROSS JOIN LATERAL jsonb_array_elements(x.terms) WITH ORDINALITY AS term(data,n)
      CROSS JOIN LATERAL jsonb_array_elements(term.data->'controls') WITH ORDINALITY AS c(data,n);
    PERFORM cur.check(NOT EXISTS (
        SELECT FROM cur.occurrence e WHERE (e.organization_id,e.edition_id)=(o,edition_ref)
          AND (e.control_state='observed') IS DISTINCT FROM
              EXISTS(SELECT FROM cur.control c WHERE (c.organization_id,c.edition_id,c.locator,c.ordinal)
                =(e.organization_id,e.edition_id,e.locator,e.ordinal))
    ), 'control_state_conflict');
    PERFORM cur.check((body->>'coverage'='parsed') = EXISTS(
        SELECT FROM cur.occurrence WHERE (organization_id,edition_id)=(o,edition_ref)
    ), 'curriculum_coverage_conflict');
    RETURN edition_ref;
END $$;

CREATE OR REPLACE FUNCTION cur.record_classification_run(o uuid, e uuid, obs uuid, doc uuid, body jsonb)
RETURNS void LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    r cur.classification_run%ROWTYPE;
    linked integer;
BEGIN
    PERFORM cur.detail_shape(body, ARRAY['kind','review','taxonomy_version_id','algorithm','method_kind',
        'provider_and_model','input_sha256','result_sha256','started_at','completed_at','status','cost_amount','cost_currency'],'{}',ARRAY['results']);
    -- Identify a model run independently of the algorithm.
    PERFORM cur.check(body->>'method_kind' IS DISTINCT FROM 'model'
                      OR gov._review_text(body->>'provider_and_model'), 'missing_classification_model');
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
