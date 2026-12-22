CREATE FUNCTION adm.hash(j jsonb) RETURNS text LANGUAGE sql IMMUTABLE STRICT
SET search_path=pg_catalog AS $$ SELECT encode(sha256(convert_to(j::text,'UTF8')),'hex') $$;

CREATE FUNCTION adm.ensure(ok boolean, why text) RETURNS void LANGUAGE plpgsql
SET search_path=pg_catalog AS $$
BEGIN
 IF ok IS NOT TRUE THEN RAISE EXCEPTION USING MESSAGE=why, ERRCODE='22023'; END IF;
END $$;

-- jsonb_to_recordset alone silently discards unknown columns and coerces strings.
CREATE FUNCTION adm.shape(j jsonb,field_name text,allowed text) RETURNS void
LANGUAGE plpgsql IMMUTABLE SET search_path=pg_catalog AS $$
DECLARE x jsonb; names text[]:=string_to_array(allowed,' ');
BEGIN
 IF NOT j ? field_name THEN RETURN; END IF;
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
 END LOOP;
END $$;

CREATE FUNCTION adm.evidence(org_id uuid, obs uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path=pg_catalog AS $$
DECLARE j jsonb;
BEGIN
 SELECT o.raw_value::jsonb INTO j FROM prv.traceable_observation t
 JOIN prv.observation o ON o.id=t.id JOIN prv.source s ON s.id=t.source_id
 WHERE t.id=obs AND t.organization_id=org_id AND o.epistemic_status='known' AND s.status='active'
   AND o.raw_value IS JSON OBJECT WITH UNIQUE KEYS;
 PERFORM adm.ensure(jsonb_typeof(j)='object','untraceable_input');
 RETURN j;
END $$;

CREATE FUNCTION adm.approval(o uuid,d uuid,who uuid) RETURNS void LANGUAGE plpgsql STABLE
SET search_path=pg_catalog AS $$
BEGIN
 PERFORM adm.ensure(EXISTS(SELECT FROM gov.editorial_decision WHERE id=d AND organization_id=o
  AND actor_id=who AND status='effective' AND decision_kind IN ('accept','resolve','correct','publish','merge')),
  'invalid_decision');
END $$;

-- Catalog is compiled only from an observed document whose digest was published via SDK.
CREATE FUNCTION adm.load_catalog(k uuid,o uuid,who uuid,b jsonb) RETURNS void LANGUAGE plpgsql
SET search_path=pg_catalog,adm,pg_temp AS $$
DECLARE obs uuid:=(b->>'observation')::uuid; d uuid:=(b->>'decision')::uuid;
 rel uuid:=(b->>'release')::uuid; acad uuid; j jsonb; h text;
BEGIN
 j:=adm.evidence(o,obs);
 PERFORM adm.approval(o,d,who);
 SELECT raw_value_digest INTO h FROM prv.observation WHERE id=obs;
 PERFORM adm.ensure(EXISTS(
  SELECT FROM pub.release_activation a JOIN pub.release_manifest_entry e USING(release_id)
  JOIN ext.revision r ON r.version_id=e.row_version_ref AND r.kind=e.component_kind
  JOIN pub.release_validation v ON v.id=a.validation_id
  JOIN prv.accepted_fact f ON f.canonical_version_id=r.version_id AND f.id=ANY(v.receipt_ids)
  WHERE a.release_id=rel AND a.scope_org_id=o AND a.channel='adm_catalog' AND a.status='active'
   AND r.organization_id=o AND r.kind='ext_adm_catalog' AND r.observation_id=obs AND r.decision_id=d
   AND f.predicate='ext_adm_catalog.digest' AND f.status='accepted'
   AND pub._entry_content(e)#>>'{fields,digest}'=h AND pub._entry_content(e)#>>'{fields,campaign}'=k::text
 ),'catalog_receipt_missing');
 PERFORM adm.ensure(j->>'id'=k::text AND j->>'owner'=o::text AND j->>'format'='adm-1'
   AND j->'unresolved'='[]' AND j->'closed_group'='true' AND j->>'policy'='fill-score-preference-v1'
   AND j->>'level' NOT IN ('unknown','not_stated'),'unresolved_catalog');
 PERFORM adm.ensure((j-ARRAY['id','owner','format','year','level','title','policy','intake','unresolved',
 'closed_group','academic_release','proofs','stages','resources','pools','offerings','links','allocations',
 'relations','exams','routes','slots','bases','prices','statistics','quotas','members','channels'])='{}',
 'unsupported_catalog');
 PERFORM adm.shape(j,'proofs','task corpus reviewed_at expires');
 PERFORM adm.shape(j,'stages','id action zone local_day local_time inclusive cutoff');
 PERFORM adm.shape(j,'resources','id kind holder reusable capacity');
 PERFORM adm.shape(j,'pools','id fund label funding scope_id cap');
 PERFORM adm.shape(j,'offerings','id scope_id implementation direction study_form');
 PERFORM adm.shape(j,'links','offering pool');
 PERFORM adm.shape(j,'allocations','id fund quantity state semantics locator');
 PERFORM adm.shape(j,'relations','a b kind');
 PERFORM adm.shape(j,'exams','id subject channel');
 PERFORM adm.shape(j,'routes','pool route cap');
 PERFORM adm.shape(j,'slots','pool slot exam minimum priority');
 PERFORM adm.shape(j,'bases','pool basis effect cap');
 PERFORM adm.shape(j,'prices','pool period amount currency state');
 PERFORM adm.shape(j,'statistics','pool year kind as_of score admitted');
 PERFORM adm.shape(j,'quotas','id lo hi');
 PERFORM adm.shape(j,'members','quota pool basis');
 PERFORM adm.shape(j,'channels','id sender epoch');
 PERFORM adm.ensure(jsonb_typeof(j->'year')='number' AND NOT EXISTS(
   SELECT FROM jsonb_array_elements(j->'proofs') x WHERE
   (x->>'reviewed_at') !~ '(Z|[+-][0-9]{2}:[0-9]{2})$' OR (x->>'expires') !~ '(Z|[+-][0-9]{2}:[0-9]{2})$')
   AND NOT EXISTS(SELECT FROM jsonb_array_elements(j->'stages') x WHERE
     x->>'action'='apply' AND (x->>'cutoff') !~ '(Z|[+-][0-9]{2}:[0-9]{2})$'),'ambiguous_time');
 acad:=(j->>'academic_release')::uuid;
 IF acad IS NOT NULL THEN
  PERFORM adm.ensure(EXISTS(SELECT FROM pub.release_activation WHERE release_id=acad AND
    scope_org_id=o AND status='active' AND channel='academic'),'academic_release_mismatch');
 END IF;
 INSERT INTO campaign(id,org,admission_year,level_code,title,intake,policy,observation,decision,
                      basis_release,basis_digest,academic_release,created_by)
 VALUES(k,o,(j->>'year')::int,j->>'level',j->>'title',j->>'intake',j->>'policy',obs,d,rel,h,acad,who);
 INSERT INTO completeness_proof SELECT k,* FROM jsonb_to_recordset(j->'proofs')
   AS x(task text,corpus text,reviewed_at timestamptz,expires timestamptz);
 PERFORM adm.ensure((SELECT count(*)=5 AND bool_and(reviewed_at<=clock_timestamp() AND expires>clock_timestamp())
                     FROM completeness_proof WHERE c=k),'incomplete_proof');
 INSERT INTO campaign_stage SELECT k,* FROM jsonb_to_recordset(j->'stages')
   AS x(id uuid,action text,zone text,local_day date,local_time time,inclusive boolean,cutoff timestamptz);
 PERFORM adm.ensure(EXISTS(SELECT FROM campaign_stage s JOIN pg_timezone_names z ON z.name=s.zone
   WHERE s.c=k AND s.action='apply' AND isfinite(s.cutoff) AND s.cutoff AT TIME ZONE s.zone=s.local_day+s.local_time),
   'deadline_unknown');
 INSERT INTO resource(c,id,kind,holder,reusable,capacity) SELECT k,* FROM jsonb_to_recordset(j->'resources')
   AS x(id uuid,kind text,holder uuid,reusable boolean,capacity int);
 INSERT INTO competition_pool SELECT k,* FROM jsonb_to_recordset(j->'pools')
   AS x(id uuid,fund uuid,label text,funding text,scope_id uuid,cap int);
 INSERT INTO offering SELECT k,* FROM jsonb_to_recordset(j->'offerings')
   AS x(id uuid,scope_id uuid,implementation uuid,direction uuid,study_form text);
 PERFORM adm.ensure(NOT EXISTS(SELECT FROM offering a WHERE a.c=k AND NOT EXISTS(
   SELECT FROM prg.implementation_version i JOIN prg.direction_version v ON v.version_id=a.direction
   JOIN prg.program pr ON pr.id=i.program_id
   JOIN prg.program_version p ON p.entity_id=pr.id
   WHERE i.version_id=a.implementation AND i.organization_id=o AND v.organization_id=o
    AND i.joint_agreement_id IS NULL AND i.study_form=a.study_form AND i.study_form_status='known'
    AND i.status='active' AND v.status='active' AND i.admission_year=(j->>'year')::int
    AND v.level_code=j->>'level' AND pr.direction_id=v.entity_id AND p.status='active' AND p.organization_id=o
    AND (SELECT count(DISTINCT row_version_ref) FROM pub.release_manifest_entry WHERE release_id=acad
          AND row_version_ref IN (i.version_id,v.version_id,p.version_id))=3)),'academic_scope_mismatch');
 INSERT INTO offering_pool_participation SELECT k,* FROM jsonb_to_recordset(j->'links') AS x(offering uuid,pool uuid);
 PERFORM adm.ensure(NOT EXISTS(SELECT FROM offering_pool_participation l JOIN offering a
  ON (l.c,l.offering)=(a.c,a.id) JOIN competition_pool p ON (l.c,l.pool)=(p.c,p.id)
  WHERE l.c=k AND a.scope_id<>p.scope_id),'cross_scope');
 INSERT INTO seat_allocation SELECT k,* FROM jsonb_to_recordset(j->'allocations')
   AS x(id uuid,fund uuid,quantity int,state text,semantics text,locator text);
 INSERT INTO allocation_relation SELECT k,* FROM jsonb_to_recordset(j->'relations') AS x(a uuid,b uuid,kind text);
 -- Only explicit single-capacity disjoint funds enter this automatic policy.
 PERFORM adm.ensure(NOT EXISTS(SELECT FROM resource r WHERE r.c=k AND r.kind='seat' AND
  (SELECT count(*)<>1 OR bool_and(s.quantity=r.capacity AND s.state='known' AND s.semantics='pool_capacity') IS NOT TRUE
    FROM seat_allocation s WHERE s.c=k AND s.fund=r.id)) AND NOT EXISTS(
    SELECT FROM seat_allocation a JOIN seat_allocation b1 ON a.c=b1.c AND a.id<b1.id
    WHERE a.c=k AND NOT EXISTS(SELECT FROM allocation_relation l WHERE l.c=k AND
       (l.a,l.b) IN ((a.id,b1.id),(b1.id,a.id)) AND l.kind='disjoint'))
    AND NOT EXISTS(SELECT FROM allocation_relation WHERE c=k AND kind<>'disjoint')
    AND NOT EXISTS(SELECT FROM seat_allocation x JOIN resource y ON (x.c,x.fund)=(y.c,y.id)
                   WHERE x.c=k AND y.kind<>'seat'),'unproved_capacity');
 INSERT INTO entrance_exam SELECT k,* FROM jsonb_to_recordset(j->'exams') AS x(id uuid,subject text,channel text);
 INSERT INTO requirement_rule_set SELECT k,pool,route FROM jsonb_to_recordset(j->'routes') AS x(pool uuid,route uuid);
 INSERT INTO achievement_rule SELECT k,pool,cap FROM jsonb_to_recordset(j->'routes') AS x(pool uuid,cap int);
 INSERT INTO requirement_node SELECT k,* FROM jsonb_to_recordset(j->'slots')
   AS x(pool uuid,slot int,exam uuid,minimum int,priority int);
 INSERT INTO rule_exception SELECT k,* FROM jsonb_to_recordset(j->'bases')
   AS x(pool uuid,basis uuid,effect text,cap int);
 PERFORM adm.ensure(EXISTS(SELECT FROM competition_pool WHERE c=k) AND NOT EXISTS(
  SELECT FROM competition_pool p JOIN resource r ON (r.c,r.id)=(p.c,p.fund) WHERE p.c=k AND
  (r.kind<>'seat' OR NOT EXISTS(SELECT FROM requirement_node WHERE c=k AND pool=p.id)
    OR NOT EXISTS(SELECT FROM rule_exception WHERE c=k AND pool=p.id)))
  AND NOT EXISTS(SELECT FROM requirement_node WHERE c=k GROUP BY pool,slot HAVING count(DISTINCT priority)>1)
  AND NOT EXISTS(SELECT FROM requirement_node WHERE c=k GROUP BY pool,priority HAVING count(DISTINCT slot)>1),
  'incomplete_rules');
 INSERT INTO tuition_statement SELECT k,* FROM jsonb_to_recordset(j->'prices')
   AS x(pool uuid,period text,amount numeric,currency text,state text);
 INSERT INTO admission_statistic SELECT k,* FROM jsonb_to_recordset(j->'statistics')
   AS x(pool uuid,year int,kind text,as_of date,score numeric,admitted int);
 INSERT INTO quota SELECT k,* FROM jsonb_to_recordset(j->'quotas') AS x(id uuid,lo int,hi int);
 INSERT INTO quota_member SELECT k,* FROM jsonb_to_recordset(j->'members') AS x(quota uuid,pool uuid,basis uuid);
 INSERT INTO channel SELECT k,* FROM jsonb_to_recordset(j->'channels') AS x(id uuid,sender uuid,epoch uuid);
 PERFORM adm.ensure(EXISTS(SELECT FROM channel WHERE c=k),'missing_channels');
END $$;
