CREATE OR REPLACE VIEW adm.requirement_evaluation WITH (security_invoker=true) AS
 WITH slots AS (
 SELECT p.c,p.event,a.person,p.pool,p.basis,p.right_id,p.priority,p.bonus,n.slot,
   CASE WHEN e.effect='direct' THEN 0
        WHEN eff.slot_effect='hundred' THEN 100 WHEN eff.slot_effect='exempt' THEN 0
        ELSE max(f.score) FILTER(WHERE f.score>=n.minimum) END points,
   CASE WHEN e.effect='direct' OR eff.slot_effect IS NOT NULL
       THEN false ELSE bool_or(f.score IS NULL) END missing,
   coalesce(eff.bonus,0) extra
 FROM adm.leaf a JOIN adm.preference p USING(c,event) JOIN adm.requirement_node n USING(c,pool)
 LEFT JOIN adm.requirement_fact f ON (f.c,f.event,f.exam)=(n.c,p.event,n.exam)
 LEFT JOIN adm.entitlement e ON (e.c,e.pool,e.basis,e.right_id)=(p.c,p.pool,p.basis,p.right_id)
 LEFT JOIN LATERAL (
     SELECT max(x->>'effect') FILTER(WHERE (x->>'slot')::int=n.slot) slot_effect,
       sum((x->>'points')::int) FILTER(WHERE x->>'effect'='bonus')::int bonus
     FROM adm.effects_for(p.c,p.pool,p.basis,adm.rights_for(p.c,p.pool,p.basis,p.right_id)) x
 ) eff ON true
 WHERE a.consent AND NOT EXISTS(SELECT FROM adm.withdrawal w WHERE w.c=a.c AND w.person=a.person)
 GROUP BY p.c,p.event,a.person,p.pool,p.basis,p.right_id,p.priority,p.bonus,n.slot,e.effect,
   eff.slot_effect,eff.bonus
 )
 SELECT s.c,s.event,s.person,s.pool,s.basis,s.right_id,s.priority,
   bool_or(s.missing AND coalesce(s.points,0)<100) missing,
   bool_or(s.points IS NULL AND NOT s.missing) failed,
   sum(s.points)+least(s.bonus::bigint+s.extra,a.cap) score
 FROM slots s JOIN adm.achievement_rule a USING(c,pool)
 GROUP BY s.c,s.event,s.person,s.pool,s.basis,s.right_id,s.priority,s.bonus,s.extra,a.cap;

CREATE FUNCTION adm.record21(t text,o uuid,k uuid,op text,cmd_key text,expected bigint,b jsonb)
RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog,adm,pg_temp AS $$
DECLARE who uuid; prior receipt; a campaign; j jsonb; h text; d uuid; ref uuid; obs uuid;
 ans jsonb; v bigint; original_decision uuid;
BEGIN
 PERFORM adm.ensure(expected>=0 AND length(btrim(cmd_key)) BETWEEN 1 AND 160
     AND jsonb_typeof(b)='object' AND b ?& ARRAY['observation','decision']
     AND b-ARRAY['observation','decision']='{}','invalid_command_body');
 who:=adm.authorize(t,'decide',o,k,op,k::text);
 h:=adm.hash(jsonb_build_array(k,expected,b));
 PERFORM pg_advisory_xact_lock(hashtextextended(jsonb_build_array(o,who,op,cmd_key)::text,0));
 SELECT * INTO prior FROM receipt r WHERE r.org=o AND r.actor=who AND r.op=$4 AND r.command_key=cmd_key;
 IF FOUND THEN RETURN CASE WHEN prior.digest=h THEN prior.result ELSE '{"status":"key_conflict"}'::jsonb END; END IF;
 SELECT * INTO STRICT a FROM campaign WHERE id=k AND org=o FOR UPDATE;
 IF a.rev<>expected THEN RETURN '{"status":"stale"}'; END IF;
 obs:=(b->>'observation')::uuid; original_decision:=(b->>'decision')::uuid;
 j:=adm.evidence(o,obs);
 PERFORM adm.approval(o,original_decision,who);
 PERFORM adm.ensure(j->>'operation'=op AND j->>'campaign'=k::text,'invalid_evidence');
 v:=a.rev+1;
 d:=gov.create_decision(t,o,'resolve',ARRAY[k::text,op,h],'ADM '||op||' / '||cmd_key,
    ARRAY[original_decision::text,obs::text],expected::text,adm.hash(j),
    'adm:'||adm.hash(jsonb_build_array(who,op,cmd_key)));
 IF op='right_set' THEN ref:=adm.register_right_set(a,j,obs,d);
 ELSIF op='selection_policy' THEN ref:=adm.register_selection(a,j,obs,d);
 ELSE RAISE EXCEPTION 'unsupported_command';
 END IF;
 PERFORM adm.authorize(t,'decide',o,k,op,k::text);
 UPDATE campaign SET rev=v WHERE id=k;
 UPDATE review SET state='blocked' WHERE c=k AND state='prepared';
 ans:=jsonb_build_object('status','accepted','revision',v,'command_key',cmd_key,'input_digest',h,
   'observation',obs,'decision',d,'recorded_at',clock_timestamp(),'operation',op,'campaign',k,'ref',ref);
 INSERT INTO receipt(org,actor,op,command_key,c,digest,result) VALUES(o,who,op,cmd_key,k,h,ans);
 RETURN ans;
END $$;

CREATE OR REPLACE FUNCTION adm.certify(t text,o uuid,k uuid,b jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,adm,pg_temp SET timezone='UTC' SET datestyle='ISO, YMD' AS $$
DECLARE s jsonb; ans jsonb; h text; signature text;
BEGIN
 PERFORM adm.authorize(t,'publish',o,k,'commit',k::text);
 PERFORM adm.ensure(EXISTS(SELECT FROM campaign WHERE id=k AND org=o),'missing_scope');
 IF EXISTS(SELECT FROM mandate WHERE c=k AND cardinality(members)>1)
 THEN RETURN '{"status":"joint_required"}'; END IF;
 s:=adm.snapshot(k); h:=adm.hash(s);
 IF b->>'stamp' IS DISTINCT FROM h THEN RETURN '{"status":"stale"}'; END IF;
 IF s->>'readiness'<>'ready' THEN RETURN jsonb_build_object('status',s->>'readiness'); END IF;
 signature:=adm.hash(jsonb_build_array(b->'projection',b->'plan'));
 ans:=adm.prove21(k,b->'projection',b->'plan');
 IF ans->>'status' IN ('certified','ambiguous','infeasible','unproven') THEN
   INSERT INTO checked_plan(c,stamp,proposal_digest,verifier,conclusion)
   VALUES(k,h,signature,'sql-21',ans) ON CONFLICT DO NOTHING;
 END IF;
 PERFORM adm.authorize(t,'publish',o,k,'commit',k::text);
 RETURN ans;
END $$;

CREATE OR REPLACE FUNCTION adm.prove(k uuid,projection jsonb,offered jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path=pg_catalog,adm,pg_temp AS $$
DECLARE ans jsonb; joint boolean:=EXISTS(SELECT FROM mandate WHERE c=k AND cardinality(members)>1);
BEGIN
 SELECT conclusion INTO ans FROM checked_plan WHERE c=k AND stamp=adm.hash(adm.snapshot(k))
   AND proposal_digest=adm.hash(CASE WHEN joint THEN jsonb_build_array('joint',projection,offered)
       ELSE jsonb_build_array(projection,offered) END)
   AND verifier='sql-21' AND (NOT joint OR conclusion ? 'batch');
 IF FOUND THEN RETURN ans; END IF;
 -- Legacy callers retain the bounded small proof. New governed campaigns
 -- always require pre-verification, even for one assignment.
 IF EXISTS(SELECT FROM mandate WHERE c=k) OR jsonb_array_length(projection)>16 THEN
   RETURN '{"status":"not_certified"}';
 END IF;
 RETURN adm.prove21(k,projection,offered);
END $$;

CREATE OR REPLACE FUNCTION adm.commit_group(k uuid,who uuid,key text,b jsonb) RETURNS jsonb
LANGUAGE plpgsql SET search_path=pg_catalog,adm,pg_temp AS $$
DECLARE s jsonb; proof jsonb; a record; cert_id uuid:=gen_random_uuid();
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
     OR EXISTS(SELECT FROM requirement_evaluation q WHERE q.c=k AND r.id=ANY(adm.rights_for(k,q.pool,q.basis,q.right_id)))))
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
    'projection_digest',adm.hash(b->'projection'),'policy_digest',adm.hash(
        CASE WHEN s ? 'selection' THEN jsonb_build_array(s->'source',s->'selection') ELSE s->'source' END),
    'plan_digest',adm.hash(b->'plan'),'tolerance',0),b->'plan',
  ARRAY(SELECT value::bigint FROM jsonb_array_elements_text(proof->'objective')),
  coalesce(proof->>'method',CASE WHEN proof ? 'states_checked' THEN 'counted-states-v1' WHEN jsonb_array_length(b->'projection')>16 THEN 'ordered-list-v1' ELSE 'exhaustive-v1' END),case_id);
 INSERT INTO assignment(c,cert,person,pool,basis,fund,right_id)
 SELECT k,cert_id,l.person,p.pool,p.basis,t.fund,p.right_id
 FROM jsonb_array_elements(b->'plan') g
 JOIN leaf l ON l.c=k AND l.person=(g->>0)::uuid
 JOIN preference p ON (p.c,p.event,p.pool,p.basis)=(l.c,l.event,(g->>1)::uuid,(g->>2)::uuid)
 JOIN competition_pool t ON t.c=p.c AND t.id=p.pool
 ORDER BY l.person;
 INSERT INTO assignment_extra_right(c,cert,person,right_id)
 SELECT awarded.c,awarded.cert,awarded.person,extra FROM assignment awarded
 JOIN right_set s ON (s.c,s.pool,s.basis,s.primary_right)=(awarded.c,awarded.pool,awarded.basis,awarded.right_id)
 CROSS JOIN LATERAL unnest(s.additional) extra WHERE awarded.c=k AND awarded.cert=cert_id;
 PERFORM adm.spend_certificate(k,cert_id,key);
 PERFORM adm.ensure((SELECT count(*) FROM active WHERE c=k)=jsonb_array_length(b->'plan')
   AND NOT EXISTS(SELECT FROM gap WHERE c=k AND deficit>0),'assignment_mismatch');
 UPDATE campaign SET last_commit=cert_id WHERE id=k;
 PERFORM adm.emit(k,CASE WHEN old IS NULL THEN 'initial' ELSE 'application' END);
 RETURN jsonb_build_object('status','published','certificate',cert_id,'objective',proof->'objective');
END $$;
-- Allocate bulk resource deltas without losing individual epochs and subjects.
CREATE FUNCTION adm.spend_certificate(k uuid,certificate_id uuid,cmd text) RETURNS void
LANGUAGE sql SET search_path=pg_catalog,pg_temp AS $$
 WITH needs AS (
   SELECT a.fund resource,a.person FROM adm.assignment a WHERE a.c=k AND a.cert=certificate_id
   UNION ALL SELECT a.right_id,a.person FROM adm.assignment a WHERE a.c=k AND a.cert=certificate_id AND a.right_id IS NOT NULL
   UNION ALL SELECT e.right_id,e.person FROM adm.assignment_extra_right e WHERE e.c=k AND e.cert=certificate_id
 ), ordered AS MATERIALIZED (
   SELECT resource,person,row_number() OVER(PARTITION BY resource ORDER BY person) position,
       count(*) OVER(PARTITION BY resource) total
   FROM needs
 ), counters AS (
   SELECT resource,max(total) total FROM ordered GROUP BY resource
 ), changed AS (
   UPDATE adm.resource r SET used=r.used+c.total::int,epoch=r.epoch+c.total FROM counters c
   WHERE r.c=k AND r.id=c.resource RETURNING r.id,r.epoch
 )
 INSERT INTO adm.movement(c,resource,epoch,delta,capacity_delta,command_key,person)
 SELECT k,o.resource,c.epoch-o.total+o.position,1,0,cmd,o.person FROM ordered o JOIN changed c ON c.id=o.resource
$$;

CREATE OR REPLACE FUNCTION adm.refund_one(k uuid,cert_id uuid,subject uuid,key text,why text,d uuid)
RETURNS void LANGUAGE plpgsql SET search_path=pg_catalog,adm,pg_temp AS $$
DECLARE a assignment%ROWTYPE; extra uuid;
BEGIN
 SELECT * INTO STRICT a FROM active WHERE c=k AND cert=cert_id AND person=subject;
 INSERT INTO refund VALUES(k,cert_id,subject,why,d);
 PERFORM adm.move(k,a.fund,-1,0,key,subject);
 IF a.right_id IS NOT NULL AND (SELECT reusable FROM resource WHERE c=k AND id=a.right_id) THEN
   PERFORM adm.move(k,a.right_id,-1,0,key,subject);
 END IF;
 FOR extra IN SELECT x.right_id FROM assignment_extra_right x JOIN resource r ON (r.c,r.id)=(x.c,x.right_id)
   WHERE (x.c,x.cert,x.person)=(k,cert_id,subject) AND r.reusable ORDER BY x.right_id LOOP
   PERFORM adm.move(k,extra,-1,0,key,subject);
 END LOOP;
END $$;

DO $$
DECLARE ddl text:=pg_get_functiondef('adm.record(text,uuid,uuid,text,text,bigint,jsonb)'::regprocedure);
 needle text:='JOIN assignment a ON a.c=r.c AND a.right_id=r.id';
BEGIN
 PERFORM adm.ensure(strpos(ddl,needle)>0,'unexpected_previous_retain_spend');
 EXECUTE replace(ddl,needle,'JOIN assignment a ON a.c=r.c AND (a.right_id=r.id OR EXISTS(
   SELECT FROM assignment_extra_right extra_spend WHERE (extra_spend.c,extra_spend.cert,extra_spend.person,extra_spend.right_id)=(a.c,a.cert,a.person,r.id)))');
END $$;

ALTER FUNCTION adm.readiness(uuid) RENAME TO readiness20;
CREATE FUNCTION adm.readiness(k uuid) RETURNS text LANGUAGE plpgsql STABLE
SET search_path=pg_catalog,pg_temp AS $$
DECLARE status text;
BEGIN
 status:=adm.readiness20(k);
 IF status<>'ready' THEN RETURN status; END IF;
 IF EXISTS(SELECT FROM adm.leaf l JOIN adm.preference p USING(c,event) JOIN adm.packet e USING(c,event)
   JOIN adm.right_set s ON (s.c,s.pool,s.basis,s.primary_right)=(p.c,p.pool,p.basis,p.right_id)
   CROSS JOIN LATERAL unnest(s.additional) required(id)
   JOIN adm.entitlement h ON (h.c,h.pool,h.basis,h.right_id)=(p.c,p.pool,p.basis,required.id)
   JOIN adm.resource r ON (r.c,r.id)=(p.c,required.id)
   WHERE l.c=k AND (r.holder IS DISTINCT FROM l.person
        OR e.occurred_at<h.valid_from OR e.occurred_at>=h.valid_to))
 THEN RETURN 'right_review'; END IF;
 RETURN status;
END $$;

ALTER FUNCTION adm.snapshot(uuid) RENAME TO snapshot20;
CREATE FUNCTION adm.choice_needs(k uuid) RETURNS jsonb
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
 SELECT coalesce(jsonb_agg(jsonb_build_array(q.person,q.pool,q.basis,
      ARRAY[p.fund]||adm.rights_for(k,q.pool,q.basis,q.right_id)) ORDER BY q.person,q.pool,q.basis),'[]')
 FROM adm.requirement_evaluation q JOIN adm.competition_pool p ON (p.c,p.id)=(q.c,q.pool)
 WHERE q.c=k AND NOT q.failed AND NOT q.missing
$$;

CREATE FUNCTION adm.snapshot(k uuid) RETURNS jsonb
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
 SELECT adm.snapshot20(k)
   || jsonb_build_object('format','adm-snapshot-21','solver','linear-21','verifier','sql-21')
   || coalesce((SELECT jsonb_build_object('policy',s.method,'selection',to_jsonb(s),'policy_version',s.method,
          'solver','deferred-21','verifier','sql-21') FROM adm.selection_policy s WHERE s.c=k),'{}')
   || coalesce((SELECT jsonb_build_object('right_sets',jsonb_agg(to_jsonb(r) ORDER BY pool,basis,primary_right),
            'needs',adm.choice_needs(k))
         FROM adm.right_set r WHERE r.c=k HAVING count(*)>0),'{}')
$$;

ALTER FUNCTION adm.command(text,uuid,uuid,text,text,bigint,jsonb) RENAME TO command20;
REVOKE EXECUTE ON FUNCTION adm.command20 FROM andromeda_db2_editor,andromeda_db2_reviewer,andromeda_db2_importer;
CREATE FUNCTION adm.command(t text,o uuid,k uuid,op text,key text,expected bigint,b jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp SET timezone='UTC' SET datestyle='ISO, YMD' AS $$
BEGIN
 IF op IN ('right_set','selection_policy') THEN RETURN adm.record21(t,o,k,op,key,expected,b); END IF;
 RETURN adm.command20(t,o,k,op,key,expected,b);
END $$;

ALTER FUNCTION adm.read(text,uuid,uuid,text,uuid) RENAME TO read20;
REVOKE EXECUTE ON FUNCTION adm.read20 FROM andromeda_db2_editor,andromeda_db2_reader;
CREATE FUNCTION adm.read(t text,o uuid,k uuid,task text,ref uuid DEFAULT NULL) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp SET timezone='UTC' SET datestyle='ISO, YMD' AS $$
DECLARE answer jsonb; method text;
BEGIN
 answer:=adm.read20(t,o,k,task,ref);
 IF task='allocation' AND answer ? 'policy' THEN
   SELECT coalesce(c.snapshot->>'policy',p.method) INTO method
   FROM adm.selection_policy p LEFT JOIN adm.certificate c ON c.c=p.c AND c.id=(answer->>'certificate')::uuid WHERE p.c=k;
   IF method IS NOT NULL THEN answer:=answer||jsonb_build_object('policy',method); END IF;
 END IF;
 RETURN answer;
END $$;

REVOKE ALL ON ALL TABLES IN SCHEMA adm FROM PUBLIC;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA adm FROM PUBLIC;
GRANT EXECUTE ON FUNCTION adm.command TO andromeda_db2_editor,andromeda_db2_reviewer,andromeda_db2_importer;
GRANT EXECUTE ON FUNCTION adm.read TO andromeda_db2_reader,andromeda_db2_editor;
-- Separate joint verification from an independently checked local projection.
DO $$
DECLARE ddl text:=pg_get_functiondef('adm.joint_commit(text[],uuid,jsonb)'::regprocedure);
 needle text:='adm.hash(jsonb_build_array(proposal->''projection'',proposal->''plan''))';
BEGIN
 PERFORM adm.ensure(strpos(ddl,needle)>0 AND strpos(ddl,'''sql-19'',proof')>0,'unexpected_joint_proof');
 ddl:=replace(ddl,needle,'adm.hash(jsonb_build_array(''joint'',proposal->''projection'',proposal->''plan''))');
 EXECUTE replace(ddl,'''sql-19'',proof','''sql-21'',proof');
END $$;
