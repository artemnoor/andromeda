CREATE VIEW adm.leaf WITH (security_invoker=true) AS
 SELECT a.* FROM adm.application a WHERE NOT EXISTS(
 SELECT FROM adm.packet p WHERE p.c=a.c AND a.event=ANY(p.parents));

-- A packet contains a complete version. Partial sources must first prove their ancestry.
CREATE FUNCTION adm.receive(k uuid,o uuid,who uuid,b jsonb,arbitrate boolean)
RETURNS text LANGUAGE plpgsql SET search_path=pg_catalog,adm,pg_temp AS $$
DECLARE obs uuid:=(b->>'observation')::uuid; j jsonb; ch uuid; ev uuid; person_id uuid;
 n int; at_time timestamptz; ancestors uuid[]; h text; existing text;
BEGIN
 j:=adm.evidence(o,obs);
 PERFORM adm.ensure(j->>'campaign'=k::text AND j->>'format'='application-1' AND
  jsonb_typeof(j->'consent')='boolean' AND jsonb_typeof(j->'parents')='array'
  AND jsonb_typeof(j->'scores')='array' AND jsonb_typeof(j->'preferences')='array'
  AND (j-ARRAY['campaign','format','person','event','occurred_at','parents','consent','scores','preferences'])='{}',
  'incomplete_application');
 PERFORM adm.shape(j,'scores','exam score');
 PERFORM adm.shape(j,'preferences','pool basis priority bonus right_id');
 ch:=(b->>'channel')::uuid; n:=(b->>'seq')::int;
 ev:=(j->>'event')::uuid; person_id:=(j->>'person')::uuid;
 at_time:=(j->>'occurred_at')::timestamptz;
 PERFORM adm.ensure(EXISTS(SELECT FROM channel WHERE c=k AND id=ch AND epoch=(b->>'epoch')::uuid
   AND sender=who) AND NOT EXISTS(SELECT FROM seal WHERE c=k AND channel=ch),'unauthorized_or_sealed');
 PERFORM adm.ensure(EXISTS(SELECT FROM campaign_stage WHERE c=k AND action='apply' AND
    (at_time<cutoff OR at_time=cutoff AND inclusive)) AND isfinite(at_time) AND at_time<=clock_timestamp()
    AND (j->>'occurred_at') ~ '(Z|[+-][0-9]{2}:[0-9]{2})$','deadline_violation');
 ancestors:=ARRAY(SELECT value::uuid FROM jsonb_array_elements_text(j->'parents') ORDER BY 1);
 PERFORM adm.ensure(cardinality(ancestors)=(SELECT count(DISTINCT a) FROM unnest(ancestors) a)
   AND NOT ev=ANY(ancestors),'invalid_parents');
 h:=adm.hash(jsonb_set(j,'{parents}',to_jsonb(ancestors)));
 SELECT digest INTO existing FROM packet WHERE c=k AND event=ev LIMIT 1;
 IF existing IS NOT NULL AND existing<>h THEN RETURN 'mirror_conflict'; END IF;
 IF cardinality(ancestors)>1 THEN
   IF existing IS NULL THEN
     PERFORM adm.ensure(arbitrate,'merge_denied');
     PERFORM adm.approval(o,(b->>'decision')::uuid,who);
     PERFORM adm.ensure(ancestors=ARRAY(SELECT event FROM leaf WHERE c=k AND person=person_id ORDER BY event),
       'incomplete_merge');
   END IF;
 ELSE
   PERFORM adm.ensure(NOT arbitrate,'not_a_merge');
 END IF;
 INSERT INTO packet(c,channel,seq,event,person,occurred_at,parents,digest,observation)
 VALUES(k,ch,n,ev,person_id,at_time,ancestors,h,obs);
 IF existing IS NOT NULL THEN RETURN 'accepted'; END IF;
 INSERT INTO application VALUES(k,ev,person_id,(j->>'consent')::boolean,arbitrate);
 INSERT INTO preference SELECT k,ev,* FROM jsonb_to_recordset(j->'preferences')
   AS x(pool uuid,basis uuid,priority integer,bonus int,right_id uuid);
 INSERT INTO requirement_fact SELECT k,ev,* FROM jsonb_to_recordset(j->'scores') AS x(exam uuid,score int);
 PERFORM adm.ensure(NOT EXISTS(
   SELECT FROM preference p JOIN rule_exception e USING(c,pool,basis)
   LEFT JOIN resource r ON (r.c,r.id)=(p.c,p.right_id)
   WHERE p.c=k AND p.event=ev AND ((e.effect='quota')<>(p.right_id IS NOT NULL)
   OR (p.right_id IS NOT NULL AND (r.holder IS DISTINCT FROM person_id OR r.kind<>'right')))),
   'invalid_right');
 RETURN 'accepted';
END $$;

CREATE FUNCTION adm.readiness(k uuid) RETURNS text LANGUAGE plpgsql STABLE
SET search_path=pg_catalog,adm,pg_temp AS $$
BEGIN
 IF EXISTS(SELECT FROM campaign WHERE id=k AND blocked) THEN RETURN 'dispute'; END IF;
 IF EXISTS(SELECT FROM completeness_proof WHERE c=k AND expires<=clock_timestamp())
  OR EXISTS(SELECT FROM campaign a WHERE id=k AND academic_release IS NOT NULL AND NOT EXISTS(
    SELECT FROM pub.release_activation WHERE release_id=a.academic_release AND status='active'))
  OR NOT EXISTS(SELECT FROM campaign a JOIN pub.release_activation r ON a.basis_release=r.release_id
    WHERE a.id=k AND r.status='active') THEN RETURN 'source_changed'; END IF;
 IF EXISTS(SELECT FROM channel t LEFT JOIN seal s ON (s.c,s.channel)=(t.c,t.id)
   WHERE t.c=k AND (s.last_seq IS NULL OR s.last_seq<>(SELECT count(*) FROM packet WHERE c=k AND channel=t.id)
     OR EXISTS(SELECT FROM packet WHERE c=k AND channel=t.id AND seq>s.last_seq))) THEN RETURN 'input_gap'; END IF;
 IF EXISTS(SELECT FROM packet p CROSS JOIN LATERAL unnest(p.parents) a
    WHERE p.c=k AND NOT EXISTS(SELECT FROM packet b WHERE b.c=k AND b.event=a
       AND b.person=p.person AND b.occurred_at<=p.occurred_at)) THEN RETURN 'parent_gap'; END IF;
 IF EXISTS(WITH RECURSIVE path(root,node) AS (
    SELECT event,unnest(parents) FROM packet WHERE c=k
    UNION SELECT a.root,unnest(b.parents) FROM path a JOIN packet b ON b.c=k AND b.event=a.node
  ) SELECT FROM path WHERE root=node) THEN RETURN 'cycle'; END IF;
 IF EXISTS(SELECT FROM leaf WHERE c=k GROUP BY person HAVING count(*)>1) THEN RETURN 'dispute'; END IF;
 IF EXISTS(SELECT FROM requirement_evaluation WHERE c=k AND missing AND NOT failed) THEN RETURN 'missing_result'; END IF;
 RETURN 'ready';
END $$;

CREATE VIEW adm.requirement_evaluation WITH (security_invoker=true) AS
 WITH slots AS (
  SELECT p.c,p.event,a.person,p.pool,p.basis,p.right_id,p.priority,p.bonus,n.slot,
    max(f.score) FILTER (WHERE f.score>=n.minimum) points,
    bool_or(f.score IS NULL) missing
  FROM adm.leaf a JOIN adm.preference p USING(c,event) JOIN adm.requirement_node n USING(c,pool)
  LEFT JOIN adm.requirement_fact f ON (f.c,f.event,f.exam)=(n.c,p.event,n.exam)
  WHERE a.consent AND NOT EXISTS(SELECT FROM adm.withdrawal w WHERE w.c=a.c AND w.person=a.person)
  GROUP BY p.c,p.event,a.person,p.pool,p.basis,p.right_id,p.priority,p.bonus,n.slot
 )
 SELECT s.c,s.event,s.person,s.pool,s.basis,s.right_id,s.priority,
   bool_or(s.missing AND coalesce(s.points,0)<100) missing,
   bool_or(s.points IS NULL AND NOT s.missing) failed,
   sum(s.points)+least(s.bonus,a.cap) score
 FROM slots s JOIN adm.achievement_rule a USING(c,pool)
 GROUP BY s.c,s.event,s.person,s.pool,s.basis,s.right_id,s.priority,s.bonus,a.cap;
