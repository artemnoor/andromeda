CREATE TABLE adm.selection_policy (
 c uuid PRIMARY KEY REFERENCES adm.campaign,
 method text NOT NULL CHECK(method='deferred-acceptance-v1'),
 contests jsonb NOT NULL CHECK(jsonb_typeof(contests)='array' AND jsonb_array_length(contests)>0),
 observation uuid NOT NULL REFERENCES prv.observation(id),
 decision uuid NOT NULL REFERENCES gov.editorial_decision(id)
);
CREATE TABLE adm.right_set (
 c uuid, pool uuid, basis uuid, primary_right uuid,
 additional uuid[] NOT NULL CHECK(cardinality(additional) BETWEEN 1 AND 32),
 observation uuid NOT NULL REFERENCES prv.observation(id),
 decision uuid NOT NULL REFERENCES gov.editorial_decision(id),
 PRIMARY KEY(c,pool,basis,primary_right),
 FOREIGN KEY(c,primary_right,pool,basis) REFERENCES adm.entitlement(c,right_id,pool,basis)
);
CREATE TABLE adm.assignment_extra_right (
 c uuid, cert uuid, person uuid, right_id uuid,
 PRIMARY KEY(c,cert,person,right_id),
 FOREIGN KEY(c,cert,person) REFERENCES adm.assignment(c,cert,person),
 FOREIGN KEY(c,right_id) REFERENCES adm.resource(c,id)
);
SELECT ext._protect('adm.selection_policy');
SELECT ext._protect('adm.right_set');
SELECT ext._protect('adm.assignment_extra_right');

CREATE FUNCTION adm.rights_for(k uuid,p uuid,b uuid,r uuid) RETURNS uuid[]
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
 SELECT CASE WHEN r IS NULL THEN ARRAY[]::uuid[] ELSE ARRAY[r]||coalesce(
   (SELECT x.additional FROM adm.right_set x WHERE (x.c,x.pool,x.basis,x.primary_right)=(k,p,b,r)),
   ARRAY[]::uuid[]) END
$$;

CREATE FUNCTION adm.effects_for(k uuid,p uuid,b uuid,rights uuid[]) RETURNS SETOF jsonb
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
 SELECT row_effect FROM adm.entitlement e LEFT JOIN adm.benefit_bundle x
   ON (x.c,x.right_id,x.pool,x.basis)=(e.c,e.right_id,e.pool,e.basis)
 CROSS JOIN LATERAL jsonb_array_elements(coalesce(x.effects,
   jsonb_build_array(jsonb_strip_nulls(jsonb_build_object('effect',e.effect,'slot',e.slot,'points',e.points))))) row_effect
 WHERE e.c=k AND e.pool=p AND e.basis=b AND e.right_id=ANY(rights)
$$;

CREATE FUNCTION adm.register_right_set(a adm.campaign,j jsonb,obs uuid,d uuid)
RETURNS uuid LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
DECLARE p uuid:=(j->>'pool')::uuid; b uuid:=(j->>'basis')::uuid; r uuid:=(j->>'primary')::uuid;
 subjects uuid[]; extras uuid[];
BEGIN
 PERFORM adm.ensure(j ?& ARRAY['pool','basis','primary','additional']
  AND j-ARRAY['campaign','operation','pool','basis','primary','additional']='{}'
  AND jsonb_typeof(j->'additional')='array'
  AND EXISTS(SELECT FROM adm.mandate WHERE c=a.id AND cardinality(members)=1)
  AND NOT EXISTS(SELECT FROM adm.packet WHERE c=a.id)
  AND NOT EXISTS(SELECT FROM adm.seal WHERE c=a.id),'invalid_right_set');
 extras:=ARRAY(SELECT item::uuid FROM jsonb_array_elements_text(j->'additional') item ORDER BY 1);
 subjects:=ARRAY[r]||extras;
 PERFORM adm.ensure(cardinality(extras) BETWEEN 1 AND 32
   AND (SELECT count(DISTINCT id) FROM unnest(subjects) id)=cardinality(subjects)
   AND (SELECT count(*)=cardinality(subjects) AND count(DISTINCT x.holder)=1
        AND max(e.valid_from)<min(e.valid_to)
      FROM adm.entitlement e JOIN adm.resource x ON x.c=e.c AND x.id=e.right_id
      WHERE e.c=a.id AND e.pool=p AND e.basis=b AND e.right_id=ANY(subjects))
   AND NOT EXISTS(SELECT FROM adm.effects_for(a.id,p,b,subjects) x WHERE x->>'effect'='direct')
   AND NOT EXISTS(SELECT FROM adm.effects_for(a.id,p,b,subjects) x WHERE x ? 'slot'
           GROUP BY x->>'slot' HAVING count(*)>1),'incompatible_rights');
 INSERT INTO adm.right_set VALUES(a.id,p,b,r,extras,obs,d);
 RETURN r;
END $$;

CREATE FUNCTION adm.deferred_caps(k uuid) RETURNS TABLE(pool uuid,cap int)
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
 SELECT p.id,least(p.cap,r.capacity,b.cap,(
   SELECT min(q.hi) FROM adm.quota_member m JOIN adm.quota q ON (q.c,q.id)=(m.c,m.quota)
   WHERE m.c=k AND m.pool=p.id AND m.basis=b.basis))
 FROM adm.competition_pool p JOIN adm.resource r ON (r.c,r.id)=(p.c,p.fund)
 JOIN adm.rule_exception b ON (b.c,b.pool)=(p.c,p.id) WHERE p.c=k
$$;

CREATE FUNCTION adm.register_selection(a adm.campaign,j jsonb,obs uuid,d uuid)
RETURNS uuid LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
DECLARE c_rule jsonb; field jsonb; p uuid;
BEGIN
 PERFORM adm.ensure(j ?& ARRAY['method','contests']
  AND j-ARRAY['operation','campaign','method','contests']='{}'
  AND j->>'method'='deferred-acceptance-v1' AND jsonb_typeof(j->'contests')='array'
  AND EXISTS(SELECT FROM adm.mandate WHERE c=a.id AND cardinality(members)=1)
  AND NOT EXISTS(SELECT FROM adm.packet WHERE c=a.id)
  AND NOT EXISTS(SELECT FROM adm.seal WHERE c=a.id),'invalid_selection_policy');
 PERFORM adm.ensure((SELECT count(*)=count(DISTINCT contest.body->>'pool')
   AND count(*)=(SELECT count(*) FROM adm.competition_pool WHERE c=a.id)
   FROM jsonb_array_elements(j->'contests') AS contest(body))
   AND NOT EXISTS(SELECT FROM adm.competition_pool WHERE c=a.id GROUP BY fund HAVING count(*)>1)
   AND NOT EXISTS(SELECT FROM adm.competition_pool p LEFT JOIN adm.rule_exception e
      ON (e.c,e.pool)=(p.c,p.id) WHERE p.c=a.id GROUP BY p.id HAVING count(e.basis)<>1)
   AND NOT EXISTS(SELECT FROM adm.quota WHERE c=a.id AND lo>0)
   AND NOT EXISTS(SELECT FROM adm.quota_member WHERE c=a.id GROUP BY quota HAVING count(*)>1),
   'deferred_non_substitutable');
 FOR c_rule IN SELECT value FROM jsonb_array_elements(j->'contests') LOOP
   p:=(c_rule->>'pool')::uuid;
   PERFORM adm.ensure(c_rule-ARRAY['pool','criteria']='{}' AND jsonb_typeof(c_rule->'criteria')='array'
       AND jsonb_array_length(c_rule->'criteria') BETWEEN 1 AND 8
       AND EXISTS(SELECT FROM adm.competition_pool WHERE c=a.id AND id=p),'invalid_contest_order');
   FOR field IN SELECT value FROM jsonb_array_elements(c_rule->'criteria') LOOP
     PERFORM adm.ensure(jsonb_typeof(field)='object' AND field->>'direction' IN ('asc','desc')
       AND ((field->>'key'='score' AND field-ARRAY['key','direction']='{}')
         OR (field->>'key'='exam' AND field-ARRAY['key','direction','exam']='{}'
           AND EXISTS(SELECT FROM adm.requirement_node n
             WHERE n.c=a.id AND n.pool=p AND n.exam=(field->>'exam')::uuid))),'invalid_rank_field');
   END LOOP;
   PERFORM adm.ensure((SELECT count(*)=count(DISTINCT jsonb_build_array(x->'key',x->'exam'))
      FROM jsonb_array_elements(c_rule->'criteria') x),'duplicate_rank_field');
 END LOOP;
 INSERT INTO adm.selection_policy VALUES(a.id,j->>'method',j->'contests',obs,d);
 RETURN a.id;
END $$;
