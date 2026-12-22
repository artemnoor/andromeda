CREATE FUNCTION cur.load_edition(o uuid, document_ref uuid, rev bigint, method text, body jsonb)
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
      CROSS JOIN LATERAL jsonb_to_recordset(term.data->'quantities') AS q(measure text, unit text, state text, value numeric);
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

CREATE FUNCTION cur.receive(t text, o uuid, key text, metadata jsonb, content bytea, body jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    document_ref uuid;
    predecessor uuid;
    document_added boolean := false;
    revision_now bigint;
    accepted text := 'accepted';
    issue_code text;
    checksum text := encode(sha256(content), 'hex');
    input_fingerprint text := cur.hash(jsonb_build_array(metadata, checksum, body));
    edi jsonb;
    prior cur.delivery%ROWTYPE;
    delivered jsonb := '[]';
    document_row cur.document%ROWTYPE;
BEGIN
    PERFORM cur.check(key IS NOT NULL AND btrim(key)<>'' AND octet_length(content)>0
      AND length(metadata->>'source_key')>0 AND length(metadata->>'edition')>0
      AND jsonb_typeof(body->'editions')='array', 'invalid_delivery');
    PERFORM cur.authorize(t, 'ingest', o, 'delivery', key);
    INSERT INTO cur.head (organization_id, revision) VALUES (o, 0) ON CONFLICT DO NOTHING;
    SELECT revision INTO STRICT revision_now FROM cur.head WHERE organization_id=o FOR UPDATE;
    SELECT * INTO prior FROM cur.delivery
      WHERE (organization_id,delivery_key,cur.delivery.fingerprint)=(o,key,input_fingerprint);
    IF FOUND THEN
        RETURN jsonb_build_object('status',prior.status,'replayed',true,'issue',prior.issue,
                                  'document',prior.document_id,'sha256',checksum,
                                  'editions',prior.edition_refs);
    END IF;
    IF EXISTS(SELECT FROM cur.delivery WHERE organization_id=o AND delivery_key=key) THEN
        issue_code := 'delivery_key_conflict';
    ELSIF checksum IS DISTINCT FROM metadata->>'sha256' THEN
        issue_code := 'hash_mismatch';
    ELSE
        issue_code := body->>'issue';
    END IF;
    IF issue_code IS NULL THEN
        SELECT * INTO document_row FROM cur.document WHERE organization_id=o
          AND source_key=metadata->>'source_key' AND edition=metadata->>'edition';
        IF FOUND AND (document_row.sha256,document_row.origin,document_row.media_type,document_row.publisher,
                      document_row.scope_plan,document_row.scope_cohort)
                     IS DISTINCT FROM (checksum,metadata->>'origin',metadata->>'media_type',metadata->>'publisher',
                                       metadata->>'scope_plan',(metadata->>'scope_cohort')::integer) THEN
            issue_code := 'document_version_conflict';
        ELSE
            document_ref := document_row.id;
            IF document_ref IS NULL THEN
                SELECT id INTO predecessor FROM cur.document WHERE organization_id=o AND source_key=metadata->>'source_key'
                  ORDER BY at_revision DESC LIMIT 1;
                IF predecessor IS DISTINCT FROM (metadata->>'supersedes')::uuid THEN
                    issue_code := 'document_predecessor_mismatch';
                ELSE
                    INSERT INTO cur.document(organization_id,publisher,source_key,edition,media_type,origin,observed_at,
                                             sha256,payload,at_revision,supersedes_id,scope_plan,scope_cohort)
                      VALUES (o, metadata->>'publisher',metadata->>'source_key',metadata->>'edition',metadata->>'media_type',
                              metadata->>'origin',(metadata->>'observed_at')::timestamptz,checksum,content,revision_now+1,predecessor,
                              metadata->>'scope_plan',(metadata->>'scope_cohort')::integer)
                      RETURNING id INTO document_ref;
                    document_added := true;
                END IF;
            END IF;
            IF issue_code IS NULL THEN
                FOR edi IN SELECT value FROM jsonb_array_elements(body->'editions') LOOP
                    delivered := delivered || jsonb_build_array(jsonb_build_object(
                        'id',cur.load_edition(o, document_ref, revision_now+1, body->>'adapter', edi),
                        'plan',edi->>'plan','cohort',(edi->>'cohort')::integer));
                END LOOP;
                IF document_added OR EXISTS (SELECT FROM cur.edition WHERE organization_id=o AND at_revision=revision_now+1) THEN
                    UPDATE cur.head SET revision=revision_now+1 WHERE organization_id=o;
                END IF;
            END IF;
        END IF;
    END IF;
    IF issue_code IS NOT NULL THEN
        accepted := 'quarantined';
    END IF;
    PERFORM cur.authorize(t, 'ingest', o, 'delivery', key);
    INSERT INTO cur.delivery(organization_id,delivery_key,fingerprint,document_id,status,issue,edition_refs,observed_sha256)
      VALUES (o,key,input_fingerprint,document_ref,accepted,issue_code,delivered,checksum);
    RETURN jsonb_build_object('status',accepted,'replayed',false,'issue',issue_code,
                              'document',document_ref,'sha256',checksum,'editions',delivered);
END $$;

ALTER TABLE cur.element ADD COLUMN selectable boolean NOT NULL DEFAULT false
    CHECK (NOT selectable OR group_key IS NOT NULL AND parent_locator IS NULL);

REVOKE ALL ON FUNCTION cur.receive(text,uuid,text,jsonb,bytea,jsonb) FROM PUBLIC;
GRANT USAGE ON SCHEMA cur TO andromeda_db2_reader,andromeda_db2_editor,andromeda_db2_importer,andromeda_db2_reviewer;
GRANT EXECUTE ON FUNCTION cur.receive(text,uuid,text,jsonb,bytea,jsonb) TO andromeda_db2_importer;
