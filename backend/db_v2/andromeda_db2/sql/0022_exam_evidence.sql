-- An explicit assertion of no available result is not a mark and is not
-- a gap in the input. Preserve the prior recorded scores as scored facts.
ALTER TABLE adm.requirement_fact
 ADD COLUMN state text NOT NULL DEFAULT 'scored',
 ALTER COLUMN score DROP NOT NULL,
 ADD CONSTRAINT requirement_fact_state_score CHECK(
    (state='scored' AND score IS NOT NULL) OR (state='not_taken' AND score IS NULL)
 );

CREATE OR REPLACE FUNCTION adm.receive(k uuid,o uuid,who uuid,b jsonb,arbitrate boolean)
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
 PERFORM adm.shape(j,'scores','exam score state');
 PERFORM adm.ensure(NOT EXISTS(SELECT FROM jsonb_array_elements(j->'scores') AS score_row(mark)
   WHERE (mark ?& ARRAY['exam','score']
     AND jsonb_typeof(mark->'exam')='string'
     AND CASE WHEN mark ? 'state' THEN
          mark->>'state'='not_taken' AND mark->'score'='null'
          OR mark->>'state'='scored' AND jsonb_typeof(mark->'score')='number'
        ELSE jsonb_typeof(mark->'score')='number' END) IS NOT TRUE),
   'invalid_attempt');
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
 INSERT INTO requirement_fact(c,event,exam,score,state)
 SELECT k,ev,exam,score,coalesce(state,'scored') FROM jsonb_to_recordset(j->'scores') AS x(exam uuid,score int,state text);
 PERFORM adm.ensure(NOT EXISTS(
   SELECT FROM preference p JOIN rule_exception e USING(c,pool,basis)
   LEFT JOIN resource r ON (r.c,r.id)=(p.c,p.right_id)
   WHERE p.c=k AND p.event=ev AND ((e.effect='quota')<>(p.right_id IS NOT NULL)
   OR (p.right_id IS NOT NULL AND (r.holder IS DISTINCT FROM person_id OR r.kind<>'right')))),
   'invalid_right');
 RETURN 'accepted';
END $$;

CREATE OR REPLACE VIEW adm.requirement_evaluation WITH (security_invoker=true) AS
 WITH slots AS (
 SELECT p.c,p.event,a.person,p.pool,p.basis,p.right_id,p.priority,p.bonus,n.slot,
   CASE WHEN e.effect='direct' THEN 0
        WHEN eff.slot_effect='hundred' THEN 100 WHEN eff.slot_effect='exempt' THEN 0
        ELSE max(f.score) FILTER(WHERE f.score>=n.minimum) END points,
   CASE WHEN e.effect='direct' OR eff.slot_effect IS NOT NULL
       THEN false ELSE bool_or(f.exam IS NULL) END missing,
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
