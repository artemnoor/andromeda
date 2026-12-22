CREATE TABLE adm.benefit_bundle (
 c uuid, right_id uuid, pool uuid, basis uuid,
 effects jsonb NOT NULL CHECK(jsonb_typeof(effects)='array' AND jsonb_array_length(effects)>0),
 PRIMARY KEY(c,right_id,pool,basis),
 FOREIGN KEY(c,right_id,pool,basis) REFERENCES adm.entitlement(c,right_id,pool,basis)
);
SELECT ext._protect('adm.benefit_bundle');

CREATE FUNCTION adm.bundle_effects(a adm.campaign,j jsonb,obs uuid,d uuid)
RETURNS uuid LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
DECLARE r uuid:=(j->>'right_id')::uuid; p uuid:=(j->>'pool')::uuid; b uuid:=(j->>'basis')::uuid;
 direct boolean; ns int; x jsonb; effect_name text; slot_number int;
BEGIN
 PERFORM adm.ensure(j ?& ARRAY['right_id','pool','basis','valid_from','valid_to','effects']
    AND j-ARRAY['campaign','operation','right_id','pool','basis','valid_from','valid_to','effects']='{}'
    AND jsonb_typeof(j->'effects')='array'
    AND j->>'valid_from' ~ '(Z|[+-][0-9]{2}:[0-9]{2})$'
    AND j->>'valid_to' ~ '(Z|[+-][0-9]{2}:[0-9]{2})$'
    AND EXISTS(SELECT FROM adm.rule_exception WHERE (c,pool,basis)=(a.id,p,b) AND effect='quota')
    AND EXISTS(SELECT FROM adm.resource WHERE c=a.id AND id=r AND kind='right')
    AND EXISTS(SELECT FROM adm.mandate WHERE c=a.id)
    AND NOT EXISTS(SELECT FROM adm.packet WHERE c=a.id)
    AND NOT EXISTS(SELECT FROM adm.seal WHERE c=a.id),'invalid_bundle');
 ns:=jsonb_array_length(j->'effects');
 PERFORM adm.ensure(ns BETWEEN 1 AND 100,'invalid_bundle');
 direct:=false;
 FOR x IN SELECT value FROM jsonb_array_elements(j->'effects') LOOP
   effect_name:=x->>'effect';
   PERFORM adm.ensure(jsonb_typeof(x)='object' AND effect_name IN ('direct','hundred','exempt','bonus'),
     'invalid_bundle_effect');
   IF effect_name='direct' THEN
     PERFORM adm.ensure(ns=1 AND x-'effect'='{}','incomparable_effects');
     direct:=true;
   ELSIF effect_name='bonus' THEN
     PERFORM adm.ensure(x-ARRAY['effect','points']='{}' AND jsonb_typeof(x->'points')='number'
       AND x->>'points' ~ '^(0|[1-9][0-9]?|100)$','invalid_bonus');
   ELSE
     PERFORM adm.ensure(x-ARRAY['effect','slot']='{}' AND jsonb_typeof(x->'slot')='number'
       AND x->>'slot' ~ '^[1-9][0-9]*$','invalid_slot');
     slot_number:=(x->>'slot')::int;
     PERFORM adm.ensure(EXISTS(SELECT FROM adm.requirement_node WHERE c=a.id AND pool=p AND slot=slot_number),
       'invalid_slot');
   END IF;
 END LOOP;
 PERFORM adm.ensure(NOT EXISTS(SELECT FROM jsonb_array_elements(j->'effects') AS row_effect(body)
    WHERE body ? 'slot' GROUP BY body->>'slot' HAVING count(*)>1),'incompatible_slot_effects');
 INSERT INTO adm.entitlement VALUES(a.id,r,p,b,CASE WHEN direct THEN 'direct' ELSE 'quota' END,NULL,NULL,
      (j->>'valid_from')::timestamptz,(j->>'valid_to')::timestamptz,obs,d);
 INSERT INTO adm.benefit_bundle VALUES(a.id,r,p,b,j->'effects');
 RETURN r;
END $$;

CREATE OR REPLACE VIEW adm.requirement_evaluation WITH (security_invoker=true) AS
 WITH slots AS (
 SELECT p.c,p.event,a.person,p.pool,p.basis,p.right_id,p.priority,p.bonus,n.slot,
   CASE WHEN e.effect='direct' THEN 0
        WHEN eff.slot_effect='hundred' THEN 100 WHEN eff.slot_effect='exempt' THEN 0
        WHEN n.slot=e.slot THEN CASE WHEN e.effect='hundred' THEN 100 ELSE 0 END
        ELSE max(f.score) FILTER(WHERE f.score>=n.minimum) END points,
   CASE WHEN e.effect='direct' OR n.slot=e.slot OR eff.slot_effect IS NOT NULL
       THEN false ELSE bool_or(f.score IS NULL) END missing,
   coalesce(e.points,0)+coalesce(eff.bonus,0) extra
 FROM adm.leaf a JOIN adm.preference p USING(c,event) JOIN adm.requirement_node n USING(c,pool)
 LEFT JOIN adm.requirement_fact f ON (f.c,f.event,f.exam)=(n.c,p.event,n.exam)
 LEFT JOIN adm.entitlement e ON (e.c,e.pool,e.basis,e.right_id)=(p.c,p.pool,p.basis,p.right_id)
 LEFT JOIN adm.benefit_bundle b ON (b.c,b.pool,b.basis,b.right_id)=(p.c,p.pool,p.basis,p.right_id)
 LEFT JOIN LATERAL (
     SELECT max(x->>'effect') FILTER(WHERE (x->>'slot')::int=n.slot) slot_effect,
       sum((x->>'points')::int) FILTER(WHERE x->>'effect'='bonus')::int bonus
     FROM jsonb_array_elements(b.effects) x
 ) eff ON true
 WHERE a.consent AND NOT EXISTS(SELECT FROM adm.withdrawal w WHERE w.c=a.c AND w.person=a.person)
 GROUP BY p.c,p.event,a.person,p.pool,p.basis,p.right_id,p.priority,p.bonus,n.slot,e.slot,e.effect,e.points,
   eff.slot_effect,eff.bonus
 )
 SELECT s.c,s.event,s.person,s.pool,s.basis,s.right_id,s.priority,
   bool_or(s.missing AND coalesce(s.points,0)<100) missing,
   bool_or(s.points IS NULL AND NOT s.missing) failed,
   sum(s.points)+least(s.bonus::bigint+s.extra,a.cap) score
 FROM slots s JOIN adm.achievement_rule a USING(c,pool)
 GROUP BY s.c,s.event,s.person,s.pool,s.basis,s.right_id,s.priority,s.bonus,s.extra,a.cap;
