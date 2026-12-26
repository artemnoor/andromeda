-- The 0024 input hash describes the actual adapter output, including its
-- raw detail labels. Preserve that input and the original evidence verbatim.
-- Use a single conversion both for new quantities and for legacy portal reads.
CREATE FUNCTION cur._semester_metrics(entries jsonb) RETURNS jsonb
LANGUAGE plpgsql IMMUTABLE STRICT SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    q record;
    canonical text;
    expected_unit text;
    result jsonb := '[]'::jsonb;
BEGIN
    FOR q IN SELECT * FROM jsonb_to_recordset(entries)
             AS item(measure text,unit text,state text,value numeric) LOOP
        canonical := NULL;
        -- A historic PLX projection repeated the same two summary columns
        -- in detail, while the PDF projection mislabeled a second copy of
        -- credits. Neither a missing summary nor a mismatch is a duplicate.
        IF (q.measure='credits' AND q.unit IN ('academic','academic_hour','academic_hours',
                                             'clock','clock_hour','clock_hours'))
           OR (q.measure='з.е.' AND q.unit='ZET') THEN
            canonical := 'credits';
            expected_unit := 'ZET';
        ELSIF q.measure='Итого' THEN
            canonical := 'hours';
            expected_unit := q.unit;
        END IF;
        IF canonical IS NOT NULL THEN
            PERFORM cur.check(EXISTS(
                SELECT FROM jsonb_to_recordset(entries)
                  AS m(measure text,unit text,state text,value numeric)
                WHERE m.measure=canonical AND m.unit=expected_unit
                  AND m.state=q.state AND m.value IS NOT DISTINCT FROM q.value
            ),'quantity_alias_mismatch');
            CONTINUE;
        END IF;
        IF q.measure IN ('lecture_source_units','lab_source_units','practice_source_units') THEN
            -- A value in the source grid is not a semester contact-hour total.
            -- Other documents are needed to establish the applicable multiplier.
            PERFORM cur.check(q.unit IN ('academic','source','unknown'),'quantity_scale');
            q.unit := 'source';
        ELSIF q.measure='hours' THEN
            PERFORM cur.check(q.unit NOT IN ('ZET','ECTS'),'quantity_scale');
        END IF;
        result := result || jsonb_build_array(to_jsonb(q));
    END LOOP;
    RETURN result;
END $$;
REVOKE ALL ON FUNCTION cur._semester_metrics(jsonb) FROM PUBLIC;

-- Same edition identity and conflict semantics as 0024. Only the quantity
-- projection changes. Never modify previous delivery receipts.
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

-- A pre-existing 0024 edition may still have the raw quantity rows.
-- Apply the same idempotent validation on portal reads without rewriting it.
CREATE OR REPLACE FUNCTION portal.terms(o uuid, edition uuid) RETURNS jsonb
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
    SELECT coalesce(jsonb_object_agg(locator,terms),'{}'::jsonb) FROM (
      SELECT t.locator,jsonb_agg(jsonb_build_object(
        'semester',t.semester,'control_state',t.control_state,
        'controls',coalesce((SELECT jsonb_agg(k.kind ORDER BY k.position) FROM cur.control k
            WHERE (k.organization_id,k.edition_id,k.locator,k.ordinal)=(o,edition,t.locator,t.ordinal)),'[]'::jsonb),
        'quantities',cur._semester_metrics(coalesce((SELECT jsonb_agg(jsonb_build_object('measure',q.measure,'unit',q.unit,
            'state',q.state,'value',q.value) ORDER BY q.measure,q.unit) FROM cur.quantity q
            WHERE (q.organization_id,q.edition_id,q.locator,q.ordinal)=(o,edition,t.locator,t.ordinal)),'[]'::jsonb))
        ) ORDER BY t.ordinal) AS terms
        FROM cur.occurrence t WHERE t.organization_id=o AND t.edition_id=edition GROUP BY t.locator
    ) AS by_item
$$;
