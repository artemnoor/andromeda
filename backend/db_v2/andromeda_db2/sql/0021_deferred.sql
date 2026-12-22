CREATE FUNCTION adm.deferred_rounds(all_choices jsonb,refinement int[]) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path=pg_catalog,pg_temp AS $$
DECLARE pending jsonb; held jsonb:='[]'; arrivals jsonb; result jsonb;
 trace jsonb:='[]'; tie boolean; rejected int; round int:=0; remaining int:=jsonb_array_length(all_choices);
BEGIN
 SELECT coalesce(jsonb_agg(x),'[]') INTO pending FROM jsonb_array_elements(all_choices) x WHERE (x->>'step')::int=1;
 WHILE pending<>'[]' LOOP
   round:=round+1;
   remaining:=remaining-jsonb_array_length(pending);
   arrivals:=held||pending;
   WITH entries AS (
     SELECT x, row_number() OVER(PARTITION BY x#>>'{v,1}'
          ORDER BY ARRAY(SELECT value::bigint FROM jsonb_array_elements_text(x->'mark')),
                   array_position(refinement,(x->>'choice')::int),(x#>>'{v,0}') COLLATE "C") pos
     FROM jsonb_array_elements(arrivals) x
   ), cutoff AS (
     SELECT x,pos,(x->>'cap')::int cap,
       lag(x->'mark') OVER(PARTITION BY x#>>'{v,1}' ORDER BY pos) previous
     FROM entries
   ), decisions AS (
     SELECT x,pos<=cap kept,(pos=cap+1 AND cap>0 AND previous=x->'mark') tied FROM cutoff
   )
   SELECT coalesce(jsonb_agg(x) FILTER(WHERE kept),'[]'),
     coalesce(jsonb_agg(x) FILTER(WHERE NOT kept),'[]'),coalesce(bool_or(tied),false),count(*) FILTER(WHERE NOT kept)
   INTO held,result,tie,rejected FROM decisions;
   IF tie AND refinement IS NULL THEN RETURN '{"status":"unproven","reason":"cutoff_tie"}'; END IF;
   trace:=trace||jsonb_build_array(jsonb_build_array(round,remaining,rejected,
     adm.choice_keys((SELECT coalesce(jsonb_agg(x->'v'),'[]') FROM jsonb_array_elements(pending) x)),
     adm.choice_keys((SELECT coalesce(jsonb_agg(x->'v'),'[]') FROM jsonb_array_elements(result) x))));
   SELECT coalesce(jsonb_agg(x),'[]') INTO pending
     FROM jsonb_array_elements(all_choices) x JOIN jsonb_array_elements(result) r
       ON x#>>'{v,0}'=r#>>'{v,0}' AND (x->>'step')::int=(r->>'step')::int+1;
 END LOOP;
 SELECT coalesce(jsonb_agg(x->'v'),'[]') INTO result FROM jsonb_array_elements(held) x;
 RETURN jsonb_build_object('status','certified','plan',adm.choice_keys(result),'objective',adm.map_objective(result),
    'method','deferred-acceptance-v1','rounds',round,'trace',trace);
END $$;

CREATE FUNCTION adm.prove_deferred(k uuid,options jsonb,offered jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path=pg_catalog,pg_temp AS $$
DECLARE all_choices jsonb; answer jsonb; winner jsonb; refinement int[]; tied_choices int[];
 remaining int:=jsonb_array_length(options); explored int:=0;
BEGIN
 IF EXISTS(SELECT FROM jsonb_array_elements(options) v
           GROUP BY v->>0,v->>6 HAVING count(*)>1)
 THEN RETURN '{"status":"unproven","reason":"ambiguous_preference"}'; END IF;
 WITH rank_input AS (
   SELECT v, cap.cap, ARRAY(
     SELECT CASE WHEN term->>'direction'='asc' THEN z.mark ELSE -z.mark END
     FROM jsonb_array_elements(c.rule->'criteria') WITH ORDINALITY AS r(term,n)
     LEFT JOIN LATERAL (
       SELECT CASE WHEN term->>'key'='score' THEN (v->>5)::bigint ELSE f.score END AS mark
       FROM adm.leaf l JOIN adm.preference p USING(c,event)
       LEFT JOIN adm.requirement_fact f ON (f.c,f.event)=(l.c,l.event) AND f.exam=(term->>'exam')::uuid
       WHERE l.c=k AND l.person=(v->>0)::uuid AND (p.pool,p.basis)=((v->>1)::uuid,(v->>2)::uuid)
     ) z ON true ORDER BY n
   ) mark
   FROM jsonb_array_elements(options) v JOIN adm.deferred_caps(k) cap ON cap.pool=(v->>1)::uuid
   JOIN adm.selection_policy s ON s.c=k
   CROSS JOIN LATERAL jsonb_array_elements(s.contests) c(rule)
   WHERE c.rule->>'pool'=v->>1
 ), ranked AS (
   SELECT v,cap,mark,row_number() OVER(ORDER BY (v->>0) COLLATE "C",(v->>1) COLLATE "C") choice,
     row_number() OVER(PARTITION BY v->>0 ORDER BY (v->>6)::bigint) step
   FROM rank_input
 )
 SELECT coalesce(jsonb_agg(to_jsonb(ranked)),'[]') INTO all_choices FROM ranked;
 IF jsonb_array_length(all_choices)<>remaining OR EXISTS(
   SELECT FROM jsonb_to_recordset(all_choices) a(mark bigint[]) WHERE array_position(mark,NULL) IS NOT NULL)
 THEN RETURN '{"status":"unproven","reason":"missing_criterion"}'; END IF;
 answer:=adm.deferred_rounds(all_choices,NULL);
 IF answer->>'reason'='cutoff_tie' THEN
   SELECT array_agg(choice ORDER BY choice) INTO tied_choices FROM (
     SELECT (x->>'choice')::int choice,count(*) OVER(PARTITION BY x#>>'{v,1}',x->'mark') peers
     FROM jsonb_array_elements(all_choices) x
   ) ranking WHERE peers>1;
 END IF;
 IF cardinality(tied_choices)<=5 THEN
   FOR refinement IN WITH RECURSIVE orders(path,rest) AS (
       SELECT ARRAY[]::int[],tied_choices
       UNION ALL SELECT path||position,array_remove(rest,position) FROM orders
             CROSS JOIN LATERAL unnest(rest) position
     ) SELECT path FROM orders WHERE cardinality(rest)=0 ORDER BY path
   LOOP
     explored:=explored+1;
     answer:=adm.deferred_rounds(all_choices,refinement);
     IF winner IS NULL THEN winner:=answer;
     ELSIF winner->'plan' IS DISTINCT FROM answer->'plan' THEN
       RETURN '{"status":"ambiguous","reason":"distinct_stable_maps"}';
     END IF;
   END LOOP;
   answer:=winner||jsonb_build_object('tie_refinements',explored);
 END IF;
 IF answer->>'status'<>'certified' THEN RETURN answer; END IF;
 IF answer->'plan' IS DISTINCT FROM offered THEN RETURN '{"status":"not_certified"}'; END IF;
 RETURN answer-'plan';
END $$;

CREATE FUNCTION adm.prove21(k uuid,projection jsonb,offered jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path=pg_catalog,pg_temp AS $$
DECLARE expected jsonb;
BEGIN
 IF NOT EXISTS(SELECT FROM adm.selection_policy WHERE c=k) THEN
   RETURN adm.prove18(k,projection,offered);
 END IF;
 SELECT coalesce(jsonb_agg(jsonb_build_array(x.person,x.pool,x.basis,p.fund,x.right_id,x.score,x.priority)
  ORDER BY x.person,x.pool,x.basis),'[]') INTO expected
 FROM adm.requirement_evaluation x JOIN adm.competition_pool p ON (p.c,p.id)=(x.c,x.pool)
 WHERE x.c=k AND NOT x.failed AND NOT x.missing;
 IF expected IS DISTINCT FROM projection THEN RETURN '{"status":"projection_mismatch"}'; END IF;
 RETURN adm.prove_deferred(k,expected,offered);
END $$;
