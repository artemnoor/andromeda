CREATE TABLE adm.catalog_version (
 c uuid REFERENCES adm.campaign, version bigint,
 release_id uuid NOT NULL REFERENCES pub.release(id),
 activation uuid NOT NULL REFERENCES pub.release_activation(id),
 valid_from date NOT NULL, valid_to date NOT NULL,
 recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 document jsonb NOT NULL,
 observation uuid NOT NULL REFERENCES prv.observation(id),
 decision uuid NOT NULL REFERENCES gov.editorial_decision(id),
 digest text NOT NULL,
 PRIMARY KEY(c,version), UNIQUE(c,activation),
 CHECK(version>=0 AND isfinite(valid_from) AND isfinite(valid_to) AND valid_from<valid_to),
 CHECK(jsonb_typeof(document)='object' AND digest ~ '^[0-9a-f]{64}$')
);
SELECT ext._protect('adm.catalog_version');

-- Freeze the original catalog on its confirmed date only. Its release picture
-- remains available after deactivation at a K that falls in the old interval.
CREATE FUNCTION adm.capture_catalog(k uuid) RETURNS void
LANGUAGE sql SET search_path=pg_catalog,pg_temp AS $$
 INSERT INTO adm.catalog_version
    (c,version,release_id,activation,valid_from,valid_to,recorded_at,document,observation,decision,digest)
 SELECT a.id,0,a.basis_release,r.id,x.day,x.day+1,a.created_at,p.raw_value::jsonb,
        a.observation,a.decision,a.basis_digest
 FROM adm.campaign a JOIN prv.observation p ON p.id=a.observation
 JOIN LATERAL (
     SELECT s.id,s.validation_id FROM pub.release_activation s
     WHERE s.release_id=a.basis_release AND s.scope_org_id=a.org AND s.channel='adm_catalog'
       AND s.activated_at<=a.created_at AND (s.deactivated_at IS NULL OR a.created_at<s.deactivated_at)
     ORDER BY s.activated_at DESC LIMIT 1
 ) r ON true
 JOIN pub.release_validation v ON v.id=r.validation_id
 CROSS JOIN LATERAL (SELECT (v.coverage_report->>'valid_on')::date AS day) x
 WHERE a.id=k AND x.day IS NOT NULL AND isfinite(x.day)
 ON CONFLICT(c,version) DO NOTHING
$$;
SELECT adm.capture_catalog(id) FROM adm.campaign;

CREATE FUNCTION adm.register_catalog(a adm.campaign, j jsonb, obs uuid, d uuid, next_rev bigint)
RETURNS uuid LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
DECLARE
 v_from date; v_to date; rel uuid; act uuid; h text;
 component text;
BEGIN
 PERFORM adm.ensure(j ?& ARRAY['id','owner','format','year','level','intake','policy','title',
  'unresolved','closed_group','proofs','stages','resources','pools','offerings','links','allocations',
  'relations','exams','routes','slots','bases','prices','statistics','quotas','members','channels',
  'valid_from','valid_to'] AND
  j->>'id'=a.id::text AND j->>'owner'=a.org::text AND j->>'format'='adm-1'
  AND j->>'year'=a.admission_year::text AND j->>'level'=a.level_code
  AND j->>'intake'=a.intake AND j->>'policy'=a.policy
  AND j->'unresolved'='[]' AND j->'closed_group'='true'
  AND (j->>'valid_from') ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$'
  AND (j->>'valid_to') ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$'
  AND j-ARRAY['id','owner','format','year','level','intake','policy','title','academic_release',
  'unresolved','closed_group','proofs','stages','resources','pools','offerings','links','allocations',
  'relations','exams','routes','slots','bases','prices','statistics','quotas','members','channels',
  'valid_from','valid_to']='{}','incomplete_catalog');
 v_from:=(j->>'valid_from')::date; v_to:=(j->>'valid_to')::date;
 PERFORM adm.ensure(v_from<v_to,'invalid_date_range');
 FOREACH component IN ARRAY ARRAY['proofs','stages','resources','pools','offerings','links','allocations',
   'relations','exams','routes','slots','bases','prices','statistics','quotas','members','channels'] LOOP
   PERFORM adm.ensure(jsonb_typeof(j->component)='array'
      AND NOT EXISTS(SELECT FROM jsonb_array_elements(j->component) x WHERE jsonb_typeof(x)<>'object'),
      'invalid_catalog_component');
 END LOOP;
 PERFORM adm.shape(j,'prices','pool period amount currency state');
 PERFORM adm.ensure(NOT EXISTS(SELECT FROM jsonb_array_elements(j->'prices') p
   WHERE (p ?& ARRAY['pool','period','amount','currency','state']
      AND EXISTS(SELECT FROM jsonb_array_elements(j->'pools') pool WHERE pool->>'id'=p->>'pool')
      AND length(btrim(p->>'period'))>0 AND p->>'currency' ~ '^[A-Z]{3}$'
      AND CASE WHEN p->>'state'='known' THEN jsonb_typeof(p->'amount')='number'
             AND (p->>'amount')::numeric>=0
           ELSE p->>'state' IN ('unknown','not_stated','withheld','not_applicable') AND p->'amount'='null'
           END) IS NOT TRUE)
   AND NOT EXISTS(SELECT FROM jsonb_array_elements(j->'prices') p
     GROUP BY p->>'pool',p->>'period',p->>'currency' HAVING count(*)>1),'invalid_prices');
 PERFORM adm.shape(j,'stages','id action zone local_day local_time inclusive cutoff');
 PERFORM adm.ensure(NOT EXISTS(SELECT FROM jsonb_array_elements(j->'stages') s
     WHERE (s ?& ARRAY['id','action','zone','local_day','local_time','inclusive','cutoff']
       AND (s->>'id')::uuid IS NOT NULL AND length(btrim(s->>'action'))>0
       AND isfinite((s->>'local_day')::date)
       AND EXISTS(SELECT FROM pg_timezone_names z WHERE z.name=s->>'zone')
       AND CASE WHEN s->'cutoff'='null' THEN s->'local_time'='null' AND s->'inclusive'='null'
        ELSE s->>'cutoff' ~ '(Z|[+-][0-9]{2}:[0-9]{2})$'
         AND isfinite((s->>'cutoff')::timestamptz)
         AND (s->>'cutoff')::timestamptz AT TIME ZONE (s->>'zone')=
              (s->>'local_day')::date + (s->>'local_time')::time
         AND jsonb_typeof(s->'inclusive')='boolean' END) IS NOT TRUE)
   AND NOT EXISTS(SELECT FROM jsonb_array_elements(j->'stages') s
     GROUP BY s->>'id' HAVING count(*)>1),'invalid_stages');
 PERFORM adm.ensure((SELECT count(*)=5 AND count(DISTINCT p->>'task')=5
    AND bool_and(p->>'task' IN ('scope','eligibility','rank','seats','deadline')
       AND coalesce(p->>'corpus' ~ '^[a-f0-9]{64}$',false)
       AND coalesce(p->>'reviewed_at' ~ '(Z|[+-][0-9]{2}:[0-9]{2})$',false)
       AND coalesce(p->>'expires' ~ '(Z|[+-][0-9]{2}:[0-9]{2})$',false)
       AND (p->>'reviewed_at')::timestamptz<=clock_timestamp()
       AND (p->>'expires')::timestamptz>clock_timestamp())
   FROM jsonb_array_elements(j->'proofs') p),'incomplete_proof');
 PERFORM adm.ensure(j->>'academic_release' IS NULL OR EXISTS(
   SELECT FROM pub.release_activation s WHERE s.release_id=(j->>'academic_release')::uuid
   AND s.scope_org_id=a.org AND s.channel='academic' AND s.status='active'),'academic_release_mismatch');
 SELECT raw_value_digest INTO h FROM prv.observation WHERE id=obs;
 SELECT s.release_id,s.id INTO rel,act FROM pub.release_activation s
 JOIN pub.release_manifest_entry e USING(release_id)
 JOIN ext.revision r ON r.version_id=e.row_version_ref AND r.kind=e.component_kind
 JOIN pub.release_validation v ON v.id=s.validation_id
 WHERE s.scope_org_id=a.org AND s.channel='adm_catalog' AND s.status='active'
   AND r.organization_id=a.org AND r.kind='ext_adm_catalog' AND r.observation_id=obs AND r.decision_id=d
   AND r.valid_from=v_from AND r.valid_to=v_to
   AND pub._entry_content(e)#>>'{fields,digest}'=h
   AND pub._entry_content(e)#>>'{fields,campaign}'=a.id::text
   AND (v.coverage_report->>'valid_on')::date>=v_from
   AND (v.coverage_report->>'valid_on')::date<v_to
   AND EXISTS(SELECT FROM prv.accepted_fact f WHERE f.canonical_version_id=r.version_id
     AND f.id=ANY(v.receipt_ids) AND f.predicate='ext_adm_catalog.digest' AND f.status='accepted');
 PERFORM adm.ensure(act IS NOT NULL,'catalog_receipt_missing');
 INSERT INTO adm.catalog_version
   (c,version,release_id,activation,valid_from,valid_to,document,observation,decision,digest)
 VALUES(a.id,next_rev,rel,act,v_from,v_to,j,obs,d,h);
 RETURN rel;
END $$;

CREATE FUNCTION adm.catalog_at(t text,o uuid,k uuid,task text,ref uuid,release_ref uuid,v date,known_at timestamptz)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path=pg_catalog,pg_temp SET timezone='UTC' SET datestyle='ISO, YMD' AS $$
DECLARE edition adm.catalog_version%ROWTYPE; status text:='ready'; doc jsonb; at_time timestamptz;
 perm text:=CASE WHEN task='catalog' THEN 'publish' ELSE 'read' END;
BEGIN
 -- Full catalog bodies include private operational data and are for editors.
 PERFORM adm.authorize(t,perm,o,k,task,k::text);
 PERFORM adm.ensure(EXISTS(SELECT FROM adm.campaign WHERE id=k AND org=o),'missing_scope');
 at_time:=coalesce(known_at,statement_timestamp());
 PERFORM adm.ensure(v IS NOT NULL AND isfinite(v) AND isfinite(at_time) AND at_time<=clock_timestamp(),
   'invalid_catalog_slice');
 SELECT x.* INTO edition
 FROM adm.catalog_version x
 WHERE x.c=k AND x.valid_from<=v AND v<x.valid_to AND x.recorded_at<=at_time
   AND (release_ref IS NULL OR x.release_id=release_ref)
 ORDER BY x.version DESC LIMIT 1;
 IF NOT FOUND THEN
   status:='unknown';
 ELSIF NOT EXISTS(SELECT FROM pub.release_activation s WHERE s.id=edition.activation
             AND s.activated_at<=at_time AND (s.deactivated_at IS NULL OR at_time<s.deactivated_at))
   OR EXISTS(SELECT FROM jsonb_array_elements(edition.document->'proofs') p
                 WHERE (p->>'expires')::timestamptz<=at_time)
   OR (edition.document->>'academic_release' IS NOT NULL AND NOT EXISTS(
       SELECT FROM pub.release_activation s WHERE s.release_id=(edition.document->>'academic_release')::uuid
       AND s.scope_org_id=o AND s.channel='academic' AND s.activated_at<=at_time
       AND (s.deactivated_at IS NULL OR at_time<s.deactivated_at)))
 THEN status:='stale';
 ELSIF task='catalog' THEN doc:=edition.document;
 ELSIF task='tuition' THEN
   SELECT jsonb_agg(x||jsonb_build_object('amount',x->>'amount','admission_year',edition.document->'year')
          ORDER BY x->>'period',x->>'currency') INTO doc
   FROM jsonb_array_elements(edition.document->'prices') x WHERE x->>'pool'=ref::text;
 ELSIF task='deadline' THEN
   SELECT CASE WHEN count(*)=1 THEN jsonb_agg(x)->0 END INTO doc
   FROM jsonb_array_elements(edition.document->'stages') x WHERE x->>'id'=ref::text;
 END IF;
 IF status='ready' AND doc IS NULL THEN status:='unknown'; END IF;
 PERFORM adm.authorize(t,perm,o,k,task,k::text);
 RETURN jsonb_build_object('task',task,'status',status,'value',doc,'V',v,'K',at_time,
     'algorithm_version','adm-20','computed_at',clock_timestamp(),'revision',edition.version,
     'missing',CASE WHEN status='unknown' THEN jsonb_build_array(task) ELSE '[]'::jsonb END,
     'reasons',CASE WHEN status<>'ready' THEN jsonb_build_array(status) ELSE '[]'::jsonb END,
     'release_ref',edition.release_id,'activation',edition.activation,'version',edition.version,
     'digest',edition.digest,'evidence_refs',CASE WHEN edition.c IS NULL THEN '[]'::jsonb
       ELSE jsonb_build_array(edition.observation,edition.decision) END);
END $$;
