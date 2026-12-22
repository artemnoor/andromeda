CREATE FUNCTION adm.snapshot(k uuid) RETURNS jsonb LANGUAGE sql STABLE
SET search_path=pg_catalog,adm,pg_temp AS $$
 SELECT jsonb_build_object(
  'campaign',k,'revision',a.rev,'policy',a.policy,'catalog',a.basis_digest,
  'academic',a.academic_release,'release',a.basis_release,'previous',a.last_commit,
  'readiness',adm.readiness(k),
  'source',adm.evidence(a.org,a.observation),
  'statements',coalesce((SELECT jsonb_agg(adm.evidence(a.org,p.observation) ORDER BY channel,seq)
     FROM packet p WHERE p.c=k),'[]'),
  'withdrawn',coalesce((SELECT jsonb_agg(person ORDER BY person) FROM withdrawal WHERE c=k),'[]'),
  'evaluations',coalesce((SELECT jsonb_agg(to_jsonb(x) ORDER BY person,pool,basis)
     FROM requirement_evaluation x WHERE c=k),'[]'),
  'channels',(SELECT jsonb_agg(to_jsonb(s) ORDER BY channel) FROM seal s WHERE c=k),
  'packets',(SELECT jsonb_agg(jsonb_build_array(channel,seq,digest) ORDER BY channel,seq) FROM packet WHERE c=k),
  'resources',(SELECT jsonb_agg(to_jsonb(r) ORDER BY id) FROM resource r WHERE c=k),
  'pools',(SELECT jsonb_agg(to_jsonb(p) ORDER BY id) FROM competition_pool p WHERE c=k),
  'limits',(SELECT jsonb_agg(to_jsonb(b) ORDER BY pool,basis) FROM rule_exception b WHERE c=k),
  'slots',(SELECT jsonb_agg(to_jsonb(n) ORDER BY pool,slot,exam) FROM requirement_node n WHERE c=k),
  'bonus',(SELECT jsonb_object_agg(pool,cap) FROM achievement_rule WHERE c=k),
  'quotas',coalesce((SELECT jsonb_agg(to_jsonb(q) ORDER BY id) FROM quota q WHERE c=k),'[]'),
  'members',coalesce((SELECT jsonb_agg(to_jsonb(m) ORDER BY quota,pool,basis) FROM quota_member m WHERE c=k),'[]'),
  'preferences',coalesce((SELECT jsonb_agg(to_jsonb(p)||jsonb_build_object('person',l.person)
      ORDER BY l.person,p.pool,p.basis) FROM preference p JOIN leaf l USING(c,event)
     WHERE p.c=k AND l.consent AND NOT EXISTS(SELECT FROM withdrawal w WHERE w.c=k AND w.person=l.person)),'[]'),
  'facts',coalesce((SELECT jsonb_agg(to_jsonb(f) ORDER BY event,exam) FROM requirement_fact f WHERE c=k),'[]'),
  'review',(SELECT id FROM review WHERE c=k AND state='prepared'),
  'heads',coalesce((SELECT jsonb_object_agg(pool,code) FROM (SELECT DISTINCT ON (pool) pool,code
     FROM notice WHERE c=k ORDER BY pool,rev DESC) z),'{}')
 ) FROM campaign a WHERE id=k
$$;

CREATE FUNCTION adm.prove_list(k uuid,options jsonb,offered jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path=pg_catalog,adm,pg_temp AS $$
DECLARE p uuid:=(options->0->>1)::uuid; b uuid:=(options->0->>2)::uuid;
 seats int; minimum int; chosen jsonb; goal bigint[]; boundary boolean;
BEGIN
 IF (SELECT count(DISTINCT x->>0)<>count(*) OR count(DISTINCT (x->>1,x->>2))<>1
      FROM jsonb_array_elements(options) x) THEN RETURN '{"status":"unproven"}'; END IF;
 SELECT least(jsonb_array_length(options),t.cap,r.capacity,e.cap) INTO STRICT seats
 FROM competition_pool t JOIN resource r ON (t.c,t.fund)=(r.c,r.id)
 JOIN rule_exception e ON (e.c,e.pool)=(t.c,t.id) WHERE t.c=k AND t.id=p AND e.basis=b;
 IF EXISTS(SELECT FROM quota q WHERE q.c=k AND q.lo>0 AND NOT EXISTS(
   SELECT FROM quota_member m WHERE m.c=k AND m.quota=q.id AND m.pool=p AND m.basis=b))
 THEN RETURN '{"status":"infeasible"}'; END IF;
 SELECT least(seats,min(q.hi)),coalesce(max(q.lo),0) INTO seats,minimum
 FROM quota q JOIN quota_member m ON q.c=m.c AND q.id=m.quota
 WHERE q.c=k AND m.pool=p AND m.basis=b;
 IF seats<minimum THEN RETURN '{"status":"infeasible"}'; END IF;
 WITH ordered AS (
   SELECT x->>0 person,(x->>5)::bigint score,(x->>6)::bigint priority,
     row_number() OVER w pos,lag(ARRAY[x->>5,x->>6]) OVER w=ARRAY[x->>5,x->>6] tie
   FROM jsonb_array_elements(options) x
   WINDOW w AS (ORDER BY (x->>5)::bigint DESC,(x->>6)::bigint)
 )
 SELECT coalesce(jsonb_agg(jsonb_build_array(person,p,b) ORDER BY person COLLATE "C")
   FILTER (WHERE pos<=seats),'[]'), bool_or(tie AND pos=seats+1),
   ARRAY[seats::bigint,coalesce(sum(score) FILTER (WHERE pos<=seats),0)::bigint,
                       -coalesce(sum(priority) FILTER (WHERE pos<=seats),0)::bigint]
 INTO chosen,boundary,goal FROM ordered;
 IF boundary THEN RETURN '{"status":"ambiguous"}'; END IF;
 IF chosen IS DISTINCT FROM offered THEN RETURN '{"status":"not_certified"}'; END IF;
 RETURN jsonb_build_object('status','certified','objective',goal);
END $$;

-- Independent exhaustive proof. Bit positions only enumerate choices, never break ties.
CREATE FUNCTION adm.prove(k uuid,projection jsonb,offered jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path=pg_catalog,adm,pg_temp AS $$
DECLARE n int; expected jsonb; solutions int; best jsonb; goal bigint[];
BEGIN
 SELECT count(*),coalesce(jsonb_agg(jsonb_build_array(x.person,x.pool,x.basis,p.fund,x.right_id,x.score,x.priority)
  ORDER BY x.person,x.pool,x.basis),'[]') INTO n,expected
 FROM requirement_evaluation x JOIN competition_pool p ON (p.c,p.id)=(x.c,x.pool)
 WHERE x.c=k AND NOT x.failed AND NOT x.missing;
 IF expected IS DISTINCT FROM projection THEN RETURN '{"status":"projection_mismatch"}'; END IF;
 -- Larger single-list cases: one option per person, one pool, one basis.
 -- Every quota either contains the entire list or none of it. Equal score and
 -- preference at the boundary prove two optima without ordering people by id.
 IF n>16 THEN RETURN adm.prove_list(k,expected,offered); END IF;
 WITH options AS MATERIALIZED (
  SELECT ordinality::int-1 bit_no,(v->>0)::uuid person,(v->>1)::uuid pool,(v->>2)::uuid basis,
   (v->>3)::uuid fund,(v->>4)::uuid right_id,(v->>5)::bigint score,(v->>6)::bigint priority
   FROM jsonb_array_elements(expected) WITH ORDINALITY AS t(v,ordinality)
 ), rules AS MATERIALIZED (
  SELECT bit_or(1<<bit_no) mask,0 lo,1 hi FROM options GROUP BY person
  UNION ALL SELECT bit_or(1<<bit_no),0,1 FROM options WHERE right_id IS NOT NULL GROUP BY right_id
  UNION ALL SELECT bit_or(1<<bit_no),0,r.capacity FROM options x JOIN resource r ON r.c=k AND r.id=x.fund
    GROUP BY r.id,r.capacity
  UNION ALL SELECT bit_or(1<<bit_no),0,p.cap FROM options x JOIN competition_pool p ON p.c=k AND p.id=x.pool
    GROUP BY p.id,p.cap
  UNION ALL SELECT bit_or(1<<bit_no),0,b.cap FROM options x JOIN rule_exception b USING(pool,basis)
    WHERE b.c=k GROUP BY pool,basis,b.cap
  UNION ALL SELECT coalesce(bit_or(1<<bit_no),0),q.lo,q.hi FROM quota q LEFT JOIN quota_member m
    ON m.c=q.c AND m.quota=q.id LEFT JOIN options x ON (x.pool,x.basis)=(m.pool,m.basis)
    WHERE q.c=k GROUP BY q.id,q.lo,q.hi
 ), feasible AS (
  SELECT i FROM generate_series(0,(1<<n)-1) i WHERE NOT EXISTS(
   SELECT FROM rules r WHERE bit_count((i & r.mask)::bit(32)) NOT BETWEEN r.lo AND r.hi)
 ), top_two AS (
  SELECT i,ARRAY[count(x.person),coalesce(sum(x.score),0)::bigint,-coalesce(sum(x.priority),0)::bigint] obj
  FROM feasible LEFT JOIN options x ON (i & (1<<x.bit_no))<>0 GROUP BY i ORDER BY obj DESC LIMIT 2
 ), winners AS (
  SELECT i,obj FROM top_two WHERE obj=(SELECT max(obj) FROM top_two)
 )
 SELECT (SELECT count(*) FROM winners),obj,coalesce((SELECT jsonb_agg(
    jsonb_build_array(person,pool,basis) ORDER BY person,pool,basis) FROM options WHERE (i & (1<<bit_no))<>0),'[]')
 INTO solutions,goal,best FROM winners LIMIT 1;
 IF NOT FOUND THEN RETURN '{"status":"infeasible"}'; END IF;
 IF solutions<>1 THEN RETURN '{"status":"ambiguous"}'; END IF;
 IF best IS DISTINCT FROM offered THEN RETURN '{"status":"not_certified"}'; END IF;
 RETURN jsonb_build_object('status','certified','objective',goal);
END $$;

CREATE FUNCTION adm.move(k uuid,r uuid,change int,transfer int,key text,subject uuid)
RETURNS void LANGUAGE plpgsql SET search_path=pg_catalog,adm,pg_temp AS $$
DECLARE e bigint;
BEGIN
 UPDATE resource SET used=used+change,capacity=capacity+transfer,epoch=epoch+1
  WHERE c=k AND id=r RETURNING epoch INTO STRICT e;
 INSERT INTO movement VALUES(k,r,e,change,transfer,key,subject);
END $$;

CREATE FUNCTION adm.refund_one(k uuid,cert_id uuid,subject uuid,key text,why text,d uuid)
RETURNS void LANGUAGE plpgsql SET search_path=pg_catalog,adm,pg_temp AS $$
DECLARE a assignment%ROWTYPE;
BEGIN
 SELECT * INTO STRICT a FROM active WHERE c=k AND cert=cert_id AND person=subject;
 INSERT INTO refund VALUES(k,cert_id,subject,why,d);
 PERFORM adm.move(k,a.fund,-1,0,key,subject);
 IF a.right_id IS NOT NULL AND (SELECT reusable FROM resource WHERE c=k AND id=a.right_id) THEN
   PERFORM adm.move(k,a.right_id,-1,0,key,subject);
 END IF;
END $$;

CREATE FUNCTION adm.emit(k uuid,operation_name text) RETURNS void LANGUAGE sql
SET search_path=pg_catalog,adm,pg_temp AS $$
 INSERT INTO notice(c,pool,rev,code,parent,operation,seats)
 SELECT k,p.id,a.rev+1,gen_random_uuid()::text,
    (SELECT code FROM notice n WHERE n.c=k AND n.pool=p.id ORDER BY rev DESC LIMIT 1),
    operation_name,(SELECT count(*) FROM active x WHERE x.c=k AND x.pool=p.id)
 FROM competition_pool p JOIN campaign a ON p.c=a.id WHERE a.id=k
$$;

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
  IF EXISTS(SELECT FROM resource WHERE c=k AND kind='right' AND used>0 AND NOT reusable)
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
 VALUES(k,cert_id,(s->>'revision')::bigint,who,s,b->'plan',
  ARRAY(SELECT value::bigint FROM jsonb_array_elements_text(proof->'objective')),
  CASE WHEN jsonb_array_length(b->'projection')>16 THEN 'ordered-list-v1' ELSE 'exhaustive-v1' END,case_id);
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
