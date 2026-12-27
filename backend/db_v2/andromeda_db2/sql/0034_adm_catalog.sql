-- The same price shape applies to initial and amended catalogs.
CREATE OR REPLACE FUNCTION adm.shape(j jsonb,field_name text,allowed text) RETURNS void
LANGUAGE plpgsql IMMUTABLE SET search_path=pg_catalog AS $$
DECLARE x jsonb; names text[]:=string_to_array(allowed,' ');
BEGIN
 IF NOT j ? field_name THEN RETURN; END IF;
 IF field_name='prices' THEN
   names:=array_append(names,'review_status');
 END IF;
 PERFORM adm.ensure(jsonb_typeof(j->field_name)='array','invalid_collection');
 FOR x IN SELECT value FROM jsonb_array_elements(j->field_name) LOOP
   PERFORM adm.ensure(jsonb_typeof(x)='object' AND x-names='{}','unsupported_field');
   PERFORM adm.ensure(NOT EXISTS(SELECT FROM jsonb_each(x) a WHERE
     CASE WHEN a.key='score' AND field_name='statistics' THEN jsonb_typeof(a.value) NOT IN ('number','null')
     WHEN a.key IN ('cap','priority','minimum','score','bonus','capacity','quantity','slot','lo','hi','year','admitted')
       THEN a.value<>'null' AND (jsonb_typeof(a.value)<>'number' OR a.value::text !~ '^[0-9]+$')
     WHEN a.key IN ('inclusive','reusable') THEN jsonb_typeof(a.value) NOT IN ('boolean','null')
     WHEN a.key='amount' THEN jsonb_typeof(a.value) NOT IN ('number','null')
     ELSE jsonb_typeof(a.value) NOT IN ('string','null') END),'invalid_field_type');
   IF field_name='prices' AND x ? 'review_status' THEN
     -- The catalog body is versioned and accessible to the tuition reader.
     -- Keep the review independent of the epistemic state and never include
     -- an amount whose disclosure the decision does not permit.
     PERFORM adm.ensure(x->>'review_status'='accepted' OR (
        x->>'review_status' IN ('unverified','disputed','retracted')
        AND x->>'state'<>'known' AND x->'amount'='null'::jsonb
     ), 'invalid_price_review');
   END IF;
 END LOOP;
END $$;

-- Version zero is materialised by adm.load_catalog. Later versions are
-- immutable documents, so validate their keys and references within that
-- document, without rebuilding or mutating the operational campaign.
CREATE FUNCTION adm._validate_catalog_revision(j jsonb) RETURNS void
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp SET datestyle='ISO, YMD' AS $$
DECLARE
    spec record;
    item jsonb;
    field text;
    required text[];
    owner_id uuid := (j->>'owner')::uuid;
    academic uuid := (j->>'academic_release')::uuid;
BEGIN
    -- register_catalog has checked the envelope, dates, activated release,
    -- prices, deadlines and proof windows. Keep optional fields nullable.
    PERFORM adm.ensure(jsonb_typeof(j->'year')='number'
        AND jsonb_typeof(j->'title')='string' AND gov._review_text(j->>'title'),
        'invalid_catalog_header');

    FOR spec IN SELECT * FROM (VALUES
        ('proofs', 'task corpus reviewed_at expires', ''),
        ('stages', 'id action zone local_day', 'local_time inclusive cutoff'),
        ('resources', 'id kind reusable capacity', 'holder'),
        ('pools', 'id fund label funding scope_id cap', ''),
        ('offerings', 'id scope_id implementation direction study_form', ''),
        ('links', 'offering pool', ''),
        ('allocations', 'id fund quantity state semantics locator', ''),
        ('relations', 'a b kind', ''),
        ('exams', 'id subject channel', ''),
        ('routes', 'pool route cap', ''),
        ('slots', 'pool slot exam minimum priority', ''),
        ('bases', 'pool basis effect cap', ''),
        ('prices', 'pool period currency state', 'amount'),
        ('statistics', 'pool year kind as_of', 'score admitted'),
        ('quotas', 'id lo hi', ''),
        ('members', 'quota pool basis', ''),
        ('channels', 'id sender epoch', '')
    ) AS sections(name,fields,optional) LOOP
        required:=string_to_array(spec.fields,' ');
        PERFORM adm.shape(j,spec.name,concat_ws(' ',spec.fields,nullif(spec.optional,'')));
        FOR item IN SELECT value FROM jsonb_array_elements(j->spec.name) LOOP
            PERFORM adm.ensure(jsonb_strip_nulls(item) ?& required,'incomplete_catalog_row');
            FOR field IN SELECT jsonb_object_keys(jsonb_strip_nulls(item)) LOOP
                -- Consumers compare IDs against uuid::text in the original
                -- JSON. Aliases would evade uniqueness or disappear on read.
                IF field IN ('id','fund','holder','scope_id','implementation','direction',
                             'offering','pool','a','b','route','exam','basis','quota','sender','epoch') THEN
                    PERFORM adm.ensure((item->>field)::uuid::text=item->>field,'invalid_catalog_reference');
                ELSIF field IN ('cap','priority','minimum','capacity','quantity','slot','lo','hi','year','admitted') THEN
                    PERFORM adm.ensure((item->>field)::integer>=0,'invalid_catalog_integer');
                ELSIF jsonb_typeof(item->field)='string' THEN
                    PERFORM adm.ensure(gov._review_text(item->>field),'empty_catalog_text');
                END IF;
            END LOOP;
        END LOOP;
        IF 'id'=ANY(required) THEN
            PERFORM adm.ensure(NOT EXISTS(
                SELECT FROM jsonb_array_elements(j->spec.name) x
                GROUP BY x->>'id' HAVING count(*)>1),'duplicate_catalog_id');
        END IF;
    END LOOP;

    PERFORM adm.ensure(EXISTS(SELECT FROM jsonb_array_elements(j->'stages') s
            WHERE s->>'action'='apply' AND s->>'cutoff' IS NOT NULL)
        AND NOT EXISTS(SELECT FROM jsonb_array_elements(j->'stages') s
            GROUP BY s->>'action' HAVING count(*)>1),'invalid_application_deadline');

    PERFORM adm.ensure((
        WITH funds AS (
            SELECT * FROM jsonb_to_recordset(j->'resources')
                AS r(id uuid,kind text,holder uuid,reusable boolean,capacity int)
        ), allocations AS (
            SELECT * FROM jsonb_to_recordset(j->'allocations')
                AS a(id uuid,fund uuid,quantity int,state text,semantics text)
        ), relations AS (
            SELECT * FROM jsonb_to_recordset(j->'relations') AS r(a uuid,b uuid,kind text)
        )
        SELECT NOT EXISTS(SELECT FROM funds WHERE NOT (
                (kind='seat' AND holder IS NULL AND reusable)
                OR (kind='right' AND holder IS NOT NULL AND capacity=1)))
            AND NOT EXISTS(SELECT FROM allocations a LEFT JOIN funds f ON f.id=a.fund
                WHERE f.id IS NULL OR f.kind<>'seat' OR a.state<>'known'
                    OR a.semantics<>'pool_capacity' OR a.quantity<>f.capacity)
            AND NOT EXISTS(SELECT FROM funds f LEFT JOIN allocations a ON a.fund=f.id
                WHERE f.kind='seat' GROUP BY f.id HAVING count(a.id)<>1)
            AND NOT EXISTS(SELECT FROM jsonb_array_elements(j->'pools') p
                WHERE NOT EXISTS(SELECT FROM funds f WHERE f.id=(p->>'fund')::uuid AND f.kind='seat'))
            AND NOT EXISTS(SELECT FROM relations r
                WHERE r.a=r.b OR r.kind<>'disjoint'
                    OR NOT EXISTS(SELECT FROM allocations WHERE id=r.a)
                    OR NOT EXISTS(SELECT FROM allocations WHERE id=r.b))
            AND NOT EXISTS(SELECT FROM relations GROUP BY a,b HAVING count(*)>1)
            -- With distinct valid endpoints, coverage needs exactly n choose 2
            -- unordered pairs. Do not materialise a quadratic cross product.
            AND (SELECT count(DISTINCT (least(a,b),greatest(a,b))) FROM relations)
                =(SELECT count(*)*(count(*)-1)/2 FROM allocations)
    ),'unproved_capacity');

    PERFORM adm.ensure(NOT EXISTS(
        SELECT FROM jsonb_to_recordset(j->'offerings')
            AS a(implementation uuid,direction uuid,study_form text)
        WHERE NOT EXISTS(
            SELECT FROM prg.implementation_version i
            JOIN prg.direction_version v ON v.version_id=a.direction
            JOIN prg.program pr ON pr.id=i.program_id AND pr.direction_id=v.entity_id
            JOIN prg.program_version p ON p.entity_id=pr.id
            WHERE i.version_id=a.implementation AND i.organization_id=owner_id
                AND v.organization_id=owner_id AND p.organization_id=owner_id
                AND i.joint_agreement_id IS NULL AND i.study_form=a.study_form
                AND i.study_form_status='known' AND i.status='active'
                AND v.status='active' AND p.status='active'
                AND i.admission_year=(j->>'year')::int AND v.level_code=j->>'level'
                AND (SELECT count(DISTINCT row_version_ref) FROM pub.release_manifest_entry
                    WHERE release_id=academic AND row_version_ref IN (i.version_id,v.version_id,p.version_id))=3
        )
    ),'academic_scope_mismatch');

    PERFORM adm.ensure((
        WITH pools AS (
            SELECT * FROM jsonb_to_recordset(j->'pools') AS p(id uuid,scope_id uuid)
        ), links AS (
            SELECT * FROM jsonb_to_recordset(j->'links') AS l(offering uuid,pool uuid)
        ), offerings AS (
            SELECT * FROM jsonb_to_recordset(j->'offerings') AS o(id uuid,scope_id uuid)
        )
        SELECT EXISTS(SELECT FROM pools)
            AND NOT EXISTS(SELECT FROM links l LEFT JOIN pools p ON p.id=l.pool
                LEFT JOIN offerings o ON o.id=l.offering
                WHERE p.id IS NULL OR o.id IS NULL OR p.scope_id<>o.scope_id)
            AND NOT EXISTS(SELECT FROM links GROUP BY pool,offering HAVING count(*)>1)
    ),'invalid_pool_participation');

    PERFORM adm.ensure((
        WITH pools AS (
            SELECT (x->>'id')::uuid AS id FROM jsonb_array_elements(j->'pools') x
        ), exams AS (
            SELECT * FROM jsonb_to_recordset(j->'exams') AS e(id uuid,subject text,channel text)
        ), routes AS (
            SELECT * FROM jsonb_to_recordset(j->'routes') AS r(pool uuid,cap int)
        ), slots AS (
            SELECT * FROM jsonb_to_recordset(j->'slots')
                AS s(pool uuid,slot int,exam uuid,minimum int,priority int)
        ), bases AS (
            SELECT * FROM jsonb_to_recordset(j->'bases') AS b(pool uuid,basis uuid,effect text)
        ), members AS (
            SELECT * FROM jsonb_to_recordset(j->'members') AS m(quota uuid,pool uuid,basis uuid)
        ), quotas AS (
            SELECT * FROM jsonb_to_recordset(j->'quotas') AS q(id uuid,lo int,hi int)
        )
        SELECT NOT EXISTS(SELECT FROM pools p
                WHERE NOT EXISTS(SELECT FROM bases b WHERE b.pool=p.id)
                   OR NOT EXISTS(SELECT FROM slots s WHERE s.pool=p.id))
            AND NOT EXISTS(SELECT FROM exams GROUP BY subject,channel HAVING count(*)>1)
            AND NOT EXISTS(SELECT FROM routes GROUP BY pool HAVING count(*)>1)
            AND NOT EXISTS(SELECT FROM routes r LEFT JOIN pools p ON p.id=r.pool
                WHERE p.id IS NULL OR r.cap>100)
            AND NOT EXISTS(SELECT FROM slots s LEFT JOIN routes r ON r.pool=s.pool
                LEFT JOIN exams e ON e.id=s.exam WHERE r.pool IS NULL OR e.id IS NULL
                    OR s.slot<1 OR s.priority<1 OR s.minimum>100)
            AND NOT EXISTS(SELECT FROM slots GROUP BY pool,exam HAVING count(*)>1)
            AND NOT EXISTS(SELECT FROM slots GROUP BY pool,slot HAVING count(DISTINCT priority)>1)
            AND NOT EXISTS(SELECT FROM slots GROUP BY pool,priority HAVING count(DISTINCT slot)>1)
            AND NOT EXISTS(SELECT FROM bases GROUP BY pool,basis HAVING count(*)>1)
            AND NOT EXISTS(SELECT FROM bases b LEFT JOIN pools p ON p.id=b.pool
                WHERE p.id IS NULL OR b.effect NOT IN ('standard','quota'))
            AND NOT EXISTS(SELECT FROM quotas WHERE lo>hi)
            AND NOT EXISTS(SELECT FROM members GROUP BY quota,pool,basis HAVING count(*)>1)
            AND NOT EXISTS(SELECT FROM members m LEFT JOIN bases b USING(pool,basis)
                LEFT JOIN quotas q ON q.id=m.quota WHERE b.pool IS NULL OR q.id IS NULL)
    ),'incomplete_rules');

    PERFORM adm.ensure((
        WITH stats AS (
            SELECT * FROM jsonb_to_recordset(j->'statistics') AS s(pool uuid,year int,kind text,as_of text)
        )
        SELECT NOT EXISTS(SELECT FROM stats s
                WHERE s.as_of::date::text<>s.as_of OR NOT isfinite(s.as_of::date)
                    OR NOT EXISTS(SELECT FROM jsonb_array_elements(j->'pools') p WHERE p->>'id'=s.pool::text))
            AND NOT EXISTS(SELECT FROM stats GROUP BY pool,year,kind,as_of HAVING count(*)>1)
    ),'invalid_statistics');

    PERFORM adm.ensure(jsonb_array_length(j->'channels')>0 AND NOT EXISTS(
        SELECT FROM jsonb_array_elements(j->'channels') x
        WHERE NOT EXISTS(SELECT FROM gov.actor a WHERE a.id=(x->>'sender')::uuid)
    ),'invalid_catalog_channels');
    RETURN;
EXCEPTION
    WHEN invalid_text_representation OR numeric_value_out_of_range
        OR invalid_datetime_format OR datetime_field_overflow THEN
        RAISE EXCEPTION 'invalid_catalog_value' USING ERRCODE='22023';
END $$;
REVOKE ALL ON FUNCTION adm._validate_catalog_revision(jsonb) FROM PUBLIC;

-- An already active document must satisfy the same structural checks.
-- Do not apply today's cutoff or proof expiry to historical snapshots.
-- Older inactive releases keep their original bodies and decisions.
LOCK TABLE adm.catalog_version IN SHARE ROW EXCLUSIVE MODE;
DO $$
BEGIN
    PERFORM adm._validate_catalog_revision(v.document)
    FROM adm.catalog_version v JOIN pub.release_activation r ON r.id=v.activation
    WHERE v.version>0 AND r.status='active';
END $$;

CREATE FUNCTION adm._check_catalog_revision() RETURNS trigger
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    PERFORM adm._validate_catalog_revision(NEW.document);
    RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION adm._check_catalog_revision() FROM PUBLIC;

CREATE TRIGGER check_catalog_revision BEFORE INSERT ON adm.catalog_version
FOR EACH ROW WHEN (NEW.version>0) EXECUTE FUNCTION adm._check_catalog_revision();

-- Keep both the dated and the campaign-basis views consistent.
CREATE OR REPLACE FUNCTION adm.read(t text,o uuid,k uuid,task text,ref uuid DEFAULT NULL) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path=pg_catalog,pg_temp SET timezone='UTC' SET datestyle='ISO, YMD' AS $$
DECLARE body jsonb; expires timestamptz;
BEGIN
  IF task IS NULL OR task NOT IN ('balance','public','statistics','prices') THEN
    RETURN adm.read21(t,o,k,task,ref);
  END IF;
  PERFORM adm.authorize(t,'read',o,k,task,k::text);
  IF task='prices' THEN
   SELECT CASE WHEN p.result->>'status'='ready' THEN p.result->'value' ELSE '[]'::jsonb END
     INTO body FROM adm.current_answer(o,k,task,NULL,NULL,NULL,NULL) p;
 ELSE
   SELECT p.result,p.expires INTO body,expires FROM adm.read_projection(o,k,task) p;
 END IF;
  PERFORM adm.authorize(t,'read',o,k,task,k::text);
  IF expires<=clock_timestamp() THEN
    RETURN CASE WHEN task='public' THEN '{"status":"withheld"}' ELSE '[]' END;
  END IF;
  RETURN body;
END $$;

CREATE OR REPLACE FUNCTION adm.current_answer(o uuid,k uuid,task text,ref uuid,release_ref uuid,
    valid_on date,known_at timestamptz,OUT result jsonb,OUT expires timestamptz)
LANGUAGE plpgsql STABLE
SET search_path=pg_catalog,pg_temp SET timezone='UTC' SET datestyle='ISO, YMD' AS $$
DECLARE
  a adm.campaign;
  day date; since timestamptz; at_time timestamptz;
  previous bigint;
  body jsonb;
  status text := 'ready';
BEGIN
  SELECT * INTO STRICT a FROM adm.campaign WHERE id=k AND org=o;
  at_time := coalesce(known_at,statement_timestamp());
  PERFORM adm.ensure(isfinite(at_time) AND at_time<=clock_timestamp(),'invalid_known_at');
  SELECT (v.coverage_report->>'valid_on')::date,r.activated_at INTO day,since
    FROM pub.release_activation r JOIN pub.release_validation v ON v.id=r.validation_id
    WHERE r.release_id=a.basis_release AND r.scope_org_id=o AND r.activated_at<=at_time
       AND (r.deactivated_at IS NULL OR r.deactivated_at>at_time);
  SELECT max((r.result->>'revision')::bigint) INTO previous FROM adm.receipt r
    WHERE r.c=k AND r.recorded_at<=at_time;
  IF since IS NULL OR previous IS DISTINCT FROM a.rev OR
     (release_ref IS NOT NULL AND release_ref<>a.basis_release)
     OR (valid_on IS NOT NULL AND day IS DISTINCT FROM valid_on)
     OR EXISTS(SELECT FROM adm.completeness_proof p WHERE p.c=k AND p.expires<=at_time)
     OR (a.academic_release IS NOT NULL AND NOT EXISTS(SELECT FROM pub.release_activation
          WHERE release_id=a.academic_release AND activated_at<=at_time
            AND (deactivated_at IS NULL OR deactivated_at>at_time)))
  THEN status := 'stale';
  ELSIF task IN ('balance','statistics') THEN
    SELECT p.result,p.expires INTO body,expires FROM adm.read_projection(o,k,task) p;
  ELSIF task IN ('tuition','prices') THEN
    -- The signed initial document is authoritative for a review. The
    -- operational table predates review_status. A missing status in an old
    -- document stays absent. Never join to another date or revision.
    SELECT jsonb_agg(
      (CASE WHEN task='prices' THEN to_jsonb(p)
        ELSE jsonb_build_object('pool',p.pool,'amount',p.amount::text,'period',p.period,
          'currency',p.currency,'state',p.state,'admission_year',a.admission_year) END)
      || CASE WHEN source.item ? 'review_status'
         THEN jsonb_build_object('review_status',source.item->'review_status')
         ELSE '{}'::jsonb END ORDER BY p.pool,p.period)
      INTO body
      FROM adm.tuition_statement p
      LEFT JOIN adm.catalog_version v ON v.c=p.c AND v.version=0 AND v.release_id=a.basis_release
      LEFT JOIN LATERAL jsonb_array_elements(v.document->'prices') AS source(item)
        ON (source.item->>'pool')::uuid=p.pool AND source.item->>'period'=p.period
           AND source.item->>'currency'=p.currency
      WHERE p.c=k AND (task='prices' OR p.pool=ref);
  ELSE
    SELECT to_jsonb(s) INTO body FROM adm.campaign_stage s WHERE c=k AND id=ref;
  END IF;
  IF status='ready' AND (body IS NULL OR body='[]') THEN status := 'unknown'; END IF;
  result := jsonb_build_object('task',task,'status',status,'value',body,'release_ref',a.basis_release,
    'revision',previous,'V',day,'K',at_time,'algorithm_version','adm-19','computed_at',clock_timestamp(),
    'evidence_refs',jsonb_build_array(a.observation,a.decision),
    'missing',CASE WHEN status='unknown' THEN jsonb_build_array(task) ELSE '[]' END,
    'reasons',CASE WHEN status='ready' THEN '[]'::jsonb ELSE jsonb_build_array(status) END);
END $$;
