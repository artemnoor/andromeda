-- Counted state search. Each right is exclusive to its holder by the
-- foreign key and receive guard, and a person can select at most one row.
CREATE FUNCTION adm.prove_network(campaigns uuid[],options jsonb,offered jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path=pg_catalog,adm,pg_temp AS $$
DECLARE limits integer[]; floors integer[]; frontier jsonb; group_rows jsonb;
 winner jsonb; goal bigint[]; ways integer; work bigint:=0;
BEGIN
 -- Convert all local and shared limits to incidence vectors in one fixed order.
 WITH dimensions AS (
   SELECT 'b'||c||pool||basis label,0 low,cap high FROM rule_exception WHERE c=ANY(campaigns)
   UNION ALL SELECT 'p'||c||id,0,cap FROM competition_pool WHERE c=ANY(campaigns)
   UNION ALL SELECT 'f'||id,0,capacity FROM resource WHERE c=ANY(campaigns) AND kind='seat'
   UNION ALL SELECT 'q'||c||id,lo,hi FROM quota WHERE c=ANY(campaigns)
 )
 SELECT array_agg(low ORDER BY label),array_agg(high ORDER BY label)
 INTO floors,limits FROM dimensions;
 frontier:=jsonb_build_array(jsonb_build_object('counts',array_fill(0,ARRAY[cardinality(limits)]),
   'obj',ARRAY[0,0,0],'path','[]'::jsonb,'n',1));
 FOR group_rows IN
   WITH dims AS (
     SELECT 'b'||c||pool||basis label FROM rule_exception WHERE c=ANY(campaigns)
     UNION ALL SELECT 'p'||c||id FROM competition_pool WHERE c=ANY(campaigns)
     UNION ALL SELECT 'f'||id FROM resource WHERE c=ANY(campaigns) AND kind='seat'
     UNION ALL SELECT 'q'||c||id FROM quota WHERE c=ANY(campaigns)
   ), choices AS (
     SELECT v,ARRAY(SELECT (label IN ('b'||(v->>7)||(v->>1)||(v->>2),'p'||(v->>7)||(v->>1),'f'||(v->>3))
        OR label IN (SELECT 'q'||c||quota FROM quota_member WHERE c=(v->>7)::uuid AND
           pool=(v->>1)::uuid AND basis=(v->>2)::uuid))::int FROM dims ORDER BY label) needs
     FROM jsonb_array_elements(options) v
   )
   SELECT jsonb_agg(jsonb_build_object('v',v,'needs',needs)) FROM choices GROUP BY v->>0 ORDER BY (v->>0) COLLATE "C"
 LOOP
   work:=work+jsonb_array_length(frontier)::bigint*(1+jsonb_array_length(group_rows));
   IF work>2000000 OR jsonb_array_length(frontier)>25000 THEN RETURN '{"status":"unproven"}'; END IF;
   WITH prev AS (
     SELECT * FROM jsonb_to_recordset(frontier) AS x(counts int[],obj bigint[],path jsonb,n int)
   ), step AS (
     SELECT p.counts,p.obj,p.path,p.n FROM prev p
     UNION ALL
     SELECT ARRAY(SELECT a+b FROM unnest(p.counts,z.needs) u(a,b)),
       ARRAY[p.obj[1]+1,p.obj[2]+(v->>5)::bigint,p.obj[3]-(v->>6)::bigint],
       p.path||jsonb_build_array(jsonb_build_array(v->0,v->1,v->2,v->7)),p.n
     FROM prev p CROSS JOIN jsonb_to_recordset(group_rows) z(v jsonb,needs int[])
     WHERE NOT EXISTS(SELECT FROM unnest(p.counts,z.needs,limits) u(a,b,h) WHERE a+b>h)
   ), ranked AS (
     SELECT *,dense_rank() OVER(PARTITION BY counts ORDER BY obj DESC) r FROM step
   ), kept AS (
     SELECT counts,obj,min(path::text)::jsonb path,least(2,sum(n)) n FROM ranked WHERE r=1 GROUP BY counts,obj
   ) SELECT jsonb_agg(to_jsonb(kept)) INTO frontier FROM kept;
 END LOOP;
 SELECT x.obj,min(path::text)::jsonb,least(2,sum(n)) INTO goal,winner,ways
 FROM jsonb_to_recordset(frontier) x(counts int[],obj bigint[],path jsonb,n int)
 WHERE NOT EXISTS(SELECT FROM unnest(counts,floors) u(a,b) WHERE a<b)
 GROUP BY x.obj ORDER BY x.obj DESC LIMIT 1;
 IF NOT FOUND THEN RETURN '{"status":"infeasible"}'; END IF;
 IF ways<>1 THEN RETURN '{"status":"ambiguous"}'; END IF;
 IF winner IS DISTINCT FROM offered THEN RETURN '{"status":"not_certified"}'; END IF;
 RETURN jsonb_build_object('status','certified','objective',goal,'states_checked',work);
END $$;

CREATE FUNCTION adm.prove_list(k uuid,options jsonb,offered jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path=pg_catalog,adm,pg_temp AS $$
DECLARE result jsonb;
BEGIN
 result:=adm.single_list(k,options,offered);
 IF result->>'status'<>'unproven' THEN RETURN result; END IF;
 RETURN adm.prove_network(ARRAY[k],
    (SELECT jsonb_agg(x||jsonb_build_array(k) ORDER BY n) FROM jsonb_array_elements(options) WITH ORDINALITY t(x,n)),
    (SELECT coalesce(jsonb_agg(x||jsonb_build_array(k) ORDER BY n),'[]')
        FROM jsonb_array_elements(nullif(offered,'null')) WITH ORDINALITY t(x,n)));
END $$;

-- Standalone verification before taking any campaign write lock. The cached
-- answer is valid only for this exact version of the verifier and snapshot.
CREATE FUNCTION adm.certify(t text,o uuid,k uuid,b jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,adm,pg_temp SET timezone='UTC' SET datestyle='ISO, YMD' AS $$
DECLARE s jsonb; ans jsonb; h text; signature text;
BEGIN
 PERFORM adm.authorize(t,'publish',o,k,'commit',k::text);
 PERFORM adm.ensure(EXISTS(SELECT FROM campaign WHERE id=k AND org=o),'missing_scope');
 s:=adm.snapshot(k); h:=adm.hash(s);
 IF b->>'stamp' IS DISTINCT FROM h THEN RETURN '{"status":"stale"}'; END IF;
 IF s->>'readiness'<>'ready' THEN RETURN jsonb_build_object('status',s->>'readiness'); END IF;
 signature:=adm.hash(jsonb_build_array(b->'projection',b->'plan'));
 ans:=adm.prove18(k,b->'projection',b->'plan');
 IF ans->>'status' IN ('certified','ambiguous','infeasible','unproven') THEN
   INSERT INTO checked_plan(c,stamp,proposal_digest,verifier,conclusion)
   VALUES(k,h,signature,'sql-19',ans) ON CONFLICT DO NOTHING;
 END IF;
 PERFORM adm.authorize(t,'publish',o,k,'commit',k::text);
 RETURN ans;
END $$;

CREATE FUNCTION adm.prove(k uuid,projection jsonb,offered jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path=pg_catalog,adm,pg_temp AS $$
DECLARE ans jsonb;
BEGIN
 SELECT conclusion INTO ans FROM checked_plan WHERE c=k AND stamp=adm.hash(adm.snapshot(k))
   AND proposal_digest=adm.hash(jsonb_build_array(projection,offered)) AND verifier='sql-19';
 IF FOUND THEN RETURN ans; END IF;
 -- Legacy callers retain the bounded small proof. New governed campaigns
 -- always require pre-verification, even for one assignment.
 IF EXISTS(SELECT FROM mandate WHERE c=k) OR jsonb_array_length(projection)>16 THEN
   RETURN '{"status":"not_certified"}';
 END IF;
 RETURN adm.prove18(k,projection,offered);
END $$;

CREATE FUNCTION adm.commit_group(k uuid,who uuid,key text,b jsonb) RETURNS jsonb
LANGUAGE plpgsql SET search_path=pg_catalog,adm,pg_temp AS $$
DECLARE s jsonb; proof jsonb; a record; x record; cert_id uuid:=gen_random_uuid();
 old uuid; case_id uuid; d uuid; verdict text;
BEGIN
 s:=adm.snapshot(k);
 IF s->>'readiness'<>'ready' THEN RETURN jsonb_build_object('status',s->>'readiness'); END IF;
 IF b->>'stamp' IS DISTINCT FROM adm.hash(s) THEN RETURN '{"status":"stale"}'; END IF;
 old:=(s->>'previous')::uuid; case_id:=(s->>'review')::uuid;
 IF old IS NOT NULL THEN
  SELECT decision INTO d FROM review WHERE c=k AND id=case_id AND state='prepared'
    AND base_rev+1=(s->>'revision')::bigint;
  IF NOT FOUND THEN RETURN '{"status":"review_required"}'; END IF;
  IF EXISTS(SELECT FROM resource r WHERE r.c=k AND r.kind='right' AND r.used>0 AND NOT r.reusable
    AND (NOT EXISTS(SELECT FROM receipt z JOIN campaign y ON y.id=z.c WHERE z.c=k AND z.op='retain_spend'
       AND (adm.evidence(y.org,(z.result->>'observation')::uuid)->>'right_id')::uuid=r.id
       AND (adm.evidence(y.org,(z.result->>'observation')::uuid)->>'epoch')::bigint=r.epoch)
     OR EXISTS(SELECT FROM requirement_evaluation q WHERE q.c=k AND q.right_id=r.id)))
   THEN RETURN '{"status":"right_review"}'; END IF;
 END IF;
 proof:=adm.prove(k,b->'projection',b->'plan');
 verdict:=proof->>'status';
 IF verdict IS DISTINCT FROM 'certified' THEN RETURN proof; END IF;
 PERFORM adm.ensure(adm.readiness(k)='ready','source_changed');
 IF old IS NOT NULL THEN
  FOR a IN SELECT person FROM active WHERE c=k ORDER BY person LOOP
   PERFORM adm.refund_one(k,old,a.person,key,'superseded',d);
  END LOOP;
  UPDATE review SET state='applied' WHERE c=k AND id=case_id;
 END IF;
 INSERT INTO certificate(c,id,input_rev,actor,snapshot,plan,objective,algorithm,review)
 VALUES(k,cert_id,(s->>'revision')::bigint,who,s||jsonb_build_object('proof',proof,'input_digest',b->>'stamp',
    'projection_digest',adm.hash(b->'projection'),'policy_digest',adm.hash(s->'source'),
    'plan_digest',adm.hash(b->'plan'),'tolerance',0),b->'plan',
  ARRAY(SELECT value::bigint FROM jsonb_array_elements_text(proof->'objective')),
  CASE WHEN proof ? 'states_checked' THEN 'counted-states-v1' WHEN jsonb_array_length(b->'projection')>16 THEN 'ordered-list-v1' ELSE 'exhaustive-v1' END,case_id);
 FOR x IN SELECT l.person,p.pool,p.basis,t.fund,p.right_id
    FROM jsonb_array_elements(b->'plan') g
    JOIN leaf l ON l.c=k AND l.person=(g->>0)::uuid
    JOIN preference p ON (p.c,p.event,p.pool,p.basis)=(l.c,l.event,(g->>1)::uuid,(g->>2)::uuid)
    JOIN competition_pool t ON t.c=p.c AND t.id=p.pool ORDER BY l.person LOOP
   INSERT INTO assignment VALUES(k,cert_id,x.person,x.pool,x.basis,x.fund,x.right_id);
   PERFORM adm.move(k,x.fund,1,0,key,x.person);
   IF x.right_id IS NOT NULL THEN PERFORM adm.move(k,x.right_id,1,0,key,x.person); END IF;
 END LOOP;
 PERFORM adm.ensure((SELECT count(*) FROM active WHERE c=k)=jsonb_array_length(b->'plan')
   AND NOT EXISTS(SELECT FROM gap WHERE c=k AND deficit>0),'assignment_mismatch');
 UPDATE campaign SET last_commit=cert_id WHERE id=k;
 PERFORM adm.emit(k,CASE WHEN old IS NULL THEN 'initial' ELSE 'application' END);
 RETURN jsonb_build_object('status','published','certificate',cert_id,'objective',proof->'objective');
END $$;
