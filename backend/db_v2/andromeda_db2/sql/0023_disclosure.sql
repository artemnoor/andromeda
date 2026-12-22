-- One committed snapshot for the projection. The surrounding volatile entry
-- points retain the DB 2.0 authorization gates before and after reading it.
CREATE FUNCTION adm.read_projection(o uuid,k uuid,task text,OUT result jsonb,OUT expires timestamptz)
LANGUAGE plpgsql STABLE
SET search_path=pg_catalog,pg_temp SET timezone='UTC' SET datestyle='ISO, YMD' AS $$
DECLARE
  campaign_row adm.campaign;
  policy adm.mandate;
  identity_state jsonb;
BEGIN
  SELECT * INTO STRICT campaign_row FROM adm.campaign WHERE id=k AND org=o;
  IF task='balance' THEN
    SELECT jsonb_build_object('revision',campaign_row.rev,'last_commit',campaign_row.last_commit,
      'disputed',campaign_row.blocked,
      'funds',(SELECT jsonb_agg(to_jsonb(f) ORDER BY id) FROM adm.seat_aggregate f WHERE f.c=k),
      'deficits',coalesce((SELECT jsonb_agg(to_jsonb(g) ORDER BY id) FROM adm.gap g WHERE g.c=k AND deficit>0),'[]'),
      'heads',coalesce((SELECT jsonb_object_agg(pool,code) FROM (SELECT DISTINCT ON (pool) pool,code
        FROM adm.notice WHERE c=k ORDER BY pool,rev DESC) z),'{}')) INTO result;
    RETURN;
  END IF;

  SELECT * INTO policy FROM adm.mandate WHERE c=k;
  expires := policy.valid_until;
  IF task='public' THEN
    result := '{"status":"withheld"}';
    IF expires IS NULL OR expires<=clock_timestamp() OR cardinality(policy.members)<>1
      OR adm.readiness(k)<>'ready' OR NOT EXISTS(SELECT FROM adm.notice WHERE c=k)
      OR EXISTS(SELECT FROM adm.notice n JOIN adm.competition_pool p ON (p.c,p.id)=(n.c,n.pool)
         LEFT JOIN adm.notice old ON (old.c,old.code)=(n.c,n.parent)
         WHERE n.c=k AND (n.seats<policy.threshold OR p.cap-n.seats BETWEEN 1 AND policy.threshold-1
             OR abs(n.seats-old.seats) BETWEEN 1 AND policy.threshold-1))
    THEN RETURN; END IF;
    identity_state := adm.identity_input(k);
    IF identity_state IS NOT NULL AND NOT EXISTS(SELECT FROM adm.certificate z
        WHERE (z.c,z.id)=(k,campaign_row.last_commit) AND z.snapshot->'identity'=identity_state)
    THEN RETURN; END IF;
    SELECT jsonb_build_object('status','ready','events',jsonb_agg(adm.fields(n,o) ORDER BY rev,pool))
      INTO result FROM adm.notice n WHERE c=k;
    RETURN;
  END IF;

  result := '[]';
  IF expires IS NULL THEN
    -- Preserve the legacy, unscored empty-count marker.
    SELECT coalesce(jsonb_agg(to_jsonb(s) ORDER BY pool,year,kind,as_of),'[]')
      INTO result FROM adm.admission_statistic s
      WHERE c=k AND admitted=0 AND score IS NULL;
  ELSIF cardinality(policy.members)=1 AND expires>clock_timestamp() THEN
    WITH eligible AS (
      SELECT s, lag(s.admitted) OVER (
        PARTITION BY s.pool,s.year,s.kind ORDER BY s.admitted,s.as_of
      ) AS lower_count
      FROM adm.admission_statistic s WHERE s.c=k AND s.admitted>=policy.threshold
    ), screened AS (
      SELECT e.s, bool_or((e.s).admitted-e.lower_count BETWEEN 1 AND policy.threshold-1)
        OVER (PARTITION BY (e.s).pool,(e.s).year,(e.s).kind) AS small_delta
      FROM eligible e
    )
    SELECT coalesce(jsonb_agg(to_jsonb(s) ORDER BY (s).pool,(s).year,(s).kind,(s).as_of),'[]')
      INTO result FROM screened WHERE small_delta IS NOT TRUE;
  END IF;
END $$;

ALTER FUNCTION adm.read(text,uuid,uuid,text,uuid) RENAME TO read21;
REVOKE EXECUTE ON FUNCTION adm.read21 FROM andromeda_db2_reader,andromeda_db2_editor;
CREATE FUNCTION adm.read(t text,o uuid,k uuid,task text,ref uuid DEFAULT NULL) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path=pg_catalog,pg_temp SET timezone='UTC' SET datestyle='ISO, YMD' AS $$
DECLARE body jsonb; expires timestamptz;
BEGIN
  IF task IS NULL OR task NOT IN ('balance','public','statistics') THEN
    RETURN adm.read21(t,o,k,task,ref);
  END IF;
  PERFORM adm.authorize(t,'read',o,k,task,k::text);
  SELECT p.result,p.expires INTO body,expires FROM adm.read_projection(o,k,task) p;
  PERFORM adm.authorize(t,'read',o,k,task,k::text);
  IF expires<=clock_timestamp() THEN
    RETURN CASE WHEN task='public' THEN '{"status":"withheld"}' ELSE '[]' END;
  END IF;
  RETURN body;
END $$;

CREATE FUNCTION adm.current_answer(o uuid,k uuid,task text,ref uuid,release_ref uuid,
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
  ELSIF task='tuition' THEN
    SELECT jsonb_agg(jsonb_build_object('pool',pool,'amount',amount::text,'period',period,
      'currency',currency,'state',state,'admission_year',a.admission_year) ORDER BY period)
      INTO body FROM adm.tuition_statement WHERE c=k AND pool=ref;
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

ALTER FUNCTION adm.answer(text,uuid,uuid,text,uuid,uuid,date,timestamptz) RENAME TO answer20;
REVOKE EXECUTE ON FUNCTION adm.answer20 FROM andromeda_db2_reader,andromeda_db2_editor;
CREATE FUNCTION adm.answer(t text,o uuid,k uuid,task text,ref uuid,release_ref uuid,valid_on date,known_at timestamptz)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path=pg_catalog,pg_temp SET timezone='UTC' SET datestyle='ISO, YMD' AS $$
DECLARE body jsonb; expires timestamptz;
BEGIN
  IF task IS NULL OR (task NOT IN ('balance','statistics') AND
      (task NOT IN ('deadline','tuition') OR valid_on IS NOT NULL)) THEN
    RETURN adm.answer20(t,o,k,task,ref,release_ref,valid_on,known_at);
  END IF;
  PERFORM adm.authorize(t,'read',o,k,task,k::text);
  SELECT a.result,a.expires INTO body,expires FROM adm.current_answer(o,k,task,ref,release_ref,valid_on,known_at) a;
  PERFORM adm.authorize(t,'read',o,k,task,k::text);
  IF expires<=clock_timestamp() THEN
    RETURN body || '{"status":"unknown","value":[],"missing":["statistics"],"reasons":["unknown"]}'::jsonb;
  END IF;
  RETURN body;
END $$;

REVOKE ALL ON FUNCTION adm.read_projection(uuid,uuid,text) FROM PUBLIC;
REVOKE ALL ON FUNCTION adm.current_answer(uuid,uuid,text,uuid,uuid,date,timestamptz) FROM PUBLIC;
REVOKE ALL ON FUNCTION adm.read(text,uuid,uuid,text,uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION adm.answer(text,uuid,uuid,text,uuid,uuid,date,timestamptz) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION adm.read(text,uuid,uuid,text,uuid) TO andromeda_db2_reader,andromeda_db2_editor;
GRANT EXECUTE ON FUNCTION adm.answer(text,uuid,uuid,text,uuid,uuid,date,timestamptz) TO andromeda_db2_reader,andromeda_db2_editor;
