-- Incidence for the supplied set of alternatives. Empty positive floors
-- are checked once against the complete projection, before partitioning.
CREATE FUNCTION adm.dimensions(campaigns uuid[], options jsonb)
RETURNS TABLE(label text,lo integer,hi integer,pairs jsonb)
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
 WITH choices AS (
   SELECT DISTINCT (x->>7)::uuid campaign,(x->>1)::uuid pool,(x->>2)::uuid basis,(x->>3)::uuid fund
   FROM jsonb_array_elements(options) x
 ), incidence AS (
   SELECT 'p'||p.c||p.id label,0 lo,p.cap hi,x.pool,x.basis,x.campaign
     FROM choices x JOIN adm.competition_pool p ON p.c=x.campaign AND p.id=x.pool AND p.c=ANY(campaigns)
   UNION ALL SELECT 'b'||b.c||b.pool||b.basis,0,b.cap,x.pool,x.basis,x.campaign
     FROM choices x JOIN adm.rule_exception b ON b.c=x.campaign AND (b.pool,b.basis)=(x.pool,x.basis)
   UNION ALL SELECT 'f'||r.id,0,r.capacity,x.pool,x.basis,x.campaign
     FROM choices x JOIN adm.resource r ON r.c=x.campaign AND r.id=x.fund AND r.kind='seat'
   UNION ALL SELECT 'q'||q.c||q.id,q.lo,q.hi,x.pool,x.basis,x.campaign
     FROM choices x JOIN adm.quota_member m ON m.c=x.campaign AND (m.pool,m.basis)=(x.pool,x.basis)
     JOIN adm.quota q ON (q.c,q.id)=(m.c,m.quota)
 ) SELECT d.label,d.lo,d.hi,jsonb_agg(jsonb_build_array(d.pool,d.basis,d.campaign)) pairs
   FROM incidence d GROUP BY d.label,d.lo,d.hi
$$;

CREATE FUNCTION adm.map_objective(rows jsonb) RETURNS bigint[]
LANGUAGE sql IMMUTABLE SET search_path=pg_catalog,pg_temp AS $$
 SELECT ARRAY[count(*),coalesce(sum((x->>5)::bigint),0)::bigint,-coalesce(sum((x->>6)::bigint),0)::bigint]
 FROM jsonb_array_elements(rows) x
$$;

CREATE FUNCTION adm.choice_keys(rows jsonb) RETURNS jsonb
LANGUAGE sql IMMUTABLE SET search_path=pg_catalog,pg_temp AS $$
 SELECT coalesce(jsonb_agg(CASE jsonb_array_length(x)
   WHEN 4 THEN x WHEN 8 THEN jsonb_build_array(x->0,x->1,x->2,x->7)
   ELSE jsonb_build_array(x->0,x->1,x->2) END
   ORDER BY (x->>0) COLLATE "C",(x->>1) COLLATE "C",(x->>2) COLLATE "C"),'[]')
 FROM jsonb_array_elements(rows) x
$$;

CREATE FUNCTION adm.prove_component(options jsonb, dims jsonb, offered jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE SET search_path=pg_catalog,pg_temp AS $$
DECLARE bounds_hi int[]; bounds_lo int[]; frontier jsonb; alternatives jsonb; selected jsonb;
 winner jsonb; goal bigint[]; ways integer; work bigint:=0; n integer;
BEGIN
 SELECT array_agg(lo ORDER BY label),array_agg(hi ORDER BY label) INTO bounds_lo,bounds_hi
   FROM jsonb_to_recordset(dims) d(label text,lo int,hi int);
 IF (SELECT count(DISTINCT (x->>1,x->>2,x->>7))=1 AND count(DISTINCT x->>0)=count(*)
     FROM jsonb_array_elements(options) x) THEN
   SELECT least(jsonb_array_length(options),min(v)) INTO n FROM unnest(bounds_hi) v;
   IF n<(SELECT max(v) FROM unnest(bounds_lo) v) THEN RETURN '{"status":"infeasible"}'; END IF;
   IF n>0 AND EXISTS(
     WITH ordered AS (
       SELECT (x->>5)::bigint score,(x->>6)::bigint priority,
         row_number() OVER(ORDER BY (x->>5)::bigint DESC,(x->>6)::bigint,(x->>0) COLLATE "C") pos
       FROM jsonb_array_elements(options) x
     ) SELECT FROM ordered a JOIN ordered b USING(score,priority) WHERE a.pos=n AND b.pos=n+1
   ) THEN RETURN '{"status":"ambiguous"}'; END IF;
   SELECT coalesce(jsonb_agg(x),'[]') INTO selected FROM (
      SELECT x FROM jsonb_array_elements(options) x
      ORDER BY (x->>5)::bigint DESC,(x->>6)::bigint LIMIT n
   ) best;
   IF adm.choice_keys(selected) IS DISTINCT FROM offered THEN RETURN '{"status":"not_certified"}'; END IF;
   RETURN jsonb_build_object('status','certified','objective',adm.map_objective(selected),'method','ordered');
 END IF;

 -- Independent upper bound. A strict best row for every subject attains
 -- maximum cardinality and both additive objectives if it is feasible.
 WITH ranked AS (
   SELECT x,dense_rank() OVER(PARTITION BY x->>0 ORDER BY (x->>5)::bigint DESC,(x->>6)::bigint) pos
   FROM jsonb_array_elements(options) x
 ), best AS (
   SELECT x,count(*) OVER(PARTITION BY x->>0) ties FROM ranked WHERE pos=1
 )
 SELECT jsonb_agg(x) FILTER(WHERE ties=1), bool_and(ties=1)::int INTO selected,n FROM best;
 IF n=1 AND NOT EXISTS(
   SELECT FROM jsonb_to_recordset(dims) d(label text,lo int,hi int,pairs jsonb)
   CROSS JOIN LATERAL (
     SELECT count(*) amount FROM jsonb_array_elements(selected) x WHERE d.pairs @> jsonb_build_array(jsonb_build_array(x->1,x->2,x->7))
   ) v WHERE v.amount NOT BETWEEN d.lo AND d.hi
 ) THEN
   IF adm.choice_keys(selected) IS DISTINCT FROM offered THEN RETURN '{"status":"not_certified"}'; END IF;
   RETURN jsonb_build_object('status','certified','objective',adm.map_objective(selected),'method','upper_bound');
 END IF;

 frontier:=jsonb_build_array(jsonb_build_object('counts',array_fill(0,ARRAY[cardinality(bounds_hi)]),
   'obj',ARRAY[0,0,0],'path','[]'::jsonb,'n',1));
 FOR alternatives IN
   WITH choices AS (
     SELECT x,ARRAY(SELECT (d.pairs @> jsonb_build_array(jsonb_build_array(x->1,x->2,x->7)))::int
       FROM jsonb_to_recordset(dims) d(label text,pairs jsonb) ORDER BY d.label) needs
     FROM jsonb_array_elements(options) x
   )
   SELECT jsonb_agg(jsonb_build_object('x',x,'needs',needs)) FROM choices GROUP BY x->>0 ORDER BY (x->>0) COLLATE "C"
 LOOP
   work:=work+jsonb_array_length(frontier)::bigint*(1+jsonb_array_length(alternatives));
   IF work>2000000 OR jsonb_array_length(frontier)>25000 THEN RETURN '{"status":"unproven"}'; END IF;
   WITH prev AS (
     SELECT * FROM jsonb_to_recordset(frontier) AS x(counts int[],obj bigint[],path jsonb,n int)
   ), step AS (
     SELECT p.counts,p.obj,p.path,p.n FROM prev p
     UNION ALL SELECT ARRAY(SELECT a+b FROM unnest(p.counts,z.needs) u(a,b)),
       ARRAY[p.obj[1]+1,p.obj[2]+(x->>5)::bigint,p.obj[3]-(x->>6)::bigint],p.path||jsonb_build_array(x),p.n
     FROM prev p CROSS JOIN jsonb_to_recordset(alternatives) z(x jsonb,needs int[])
     WHERE NOT EXISTS(SELECT FROM unnest(p.counts,z.needs,bounds_hi) u(a,b,h) WHERE a+b>h)
   ), ranked AS (
     SELECT *,dense_rank() OVER(PARTITION BY counts ORDER BY obj DESC) r FROM step
   ), kept AS (
     SELECT r.counts,r.obj,min(r.path::text)::jsonb path,least(2,sum(r.n)) n
       FROM ranked r WHERE r.r=1 GROUP BY r.counts,r.obj
   ) SELECT jsonb_agg(to_jsonb(kept)) INTO frontier FROM kept;
 END LOOP;
 SELECT x.obj,min(path::text)::jsonb,least(2,sum(x.n)) INTO goal,winner,ways
 FROM jsonb_to_recordset(frontier) x(counts int[],obj bigint[],path jsonb,n int)
 WHERE NOT EXISTS(SELECT FROM unnest(counts,bounds_lo) u(a,b) WHERE a<b)
 GROUP BY x.obj ORDER BY x.obj DESC LIMIT 1;
 IF NOT FOUND THEN RETURN '{"status":"infeasible"}'; END IF;
 IF ways<>1 THEN RETURN '{"status":"ambiguous"}'; END IF;
 IF adm.choice_keys(winner) IS DISTINCT FROM offered THEN RETURN '{"status":"not_certified"}'; END IF;
 RETURN jsonb_build_object('status','certified','objective',goal,'method','counted','states_checked',work);
END $$;

CREATE FUNCTION adm.component_labels(options jsonb) RETURNS TABLE(pair text,component int)
LANGUAGE plpgsql STABLE SET search_path=pg_catalog,pg_temp AS $$
DECLARE vertices text[]; links jsonb; parents int[]; sizes int[];
 edge jsonb; a int; b int; tmp int; i int;
BEGIN
 WITH choices AS MATERIALIZED (
   SELECT x,(x->>7)||(x->>1)||(x->>2) tag FROM jsonb_array_elements(options) x
 ), pairs AS (
   SELECT tag,row_number() OVER(ORDER BY tag)::int vertex FROM (SELECT DISTINCT tag FROM choices) q
 ), ranked AS MATERIALIZED (
   SELECT x,vertex FROM choices JOIN pairs USING(tag)
 ), edges AS (
   SELECT DISTINCT vertex,min(vertex) OVER(PARTITION BY x->>0) anchor FROM ranked
   UNION SELECT DISTINCT vertex,min(vertex) OVER(PARTITION BY x->>7,x->>1) FROM ranked
   UNION SELECT DISTINCT vertex,min(vertex) OVER(PARTITION BY x->>3) FROM ranked
   UNION SELECT DISTINCT vertex,min(vertex) OVER(PARTITION BY m.c,m.quota) FROM ranked
     JOIN adm.quota_member m ON m.c=(x->>7)::uuid AND (m.pool,m.basis)=((x->>1)::uuid,(x->>2)::uuid)
 )
 SELECT ARRAY(SELECT tag FROM pairs ORDER BY vertex),
        (SELECT coalesce(jsonb_agg(jsonb_build_array(vertex,anchor) ORDER BY vertex,anchor),'[]')
                 FROM edges WHERE vertex<>anchor)
 INTO vertices,links;
 IF cardinality(vertices)=0 THEN RETURN; END IF;
 parents:=ARRAY(SELECT generate_series(1,cardinality(vertices)));
 sizes:=array_fill(1,ARRAY[cardinality(vertices)]);
 FOR edge IN SELECT value FROM jsonb_array_elements(links) LOOP
   a:=(edge->>0)::int; b:=(edge->>1)::int;
   WHILE parents[a]<>a LOOP
     parents[a]:=parents[parents[a]];
     a:=parents[a];
   END LOOP;
   WHILE parents[b]<>b LOOP
     parents[b]:=parents[parents[b]];
     b:=parents[b];
   END LOOP;
   IF a=b THEN CONTINUE; END IF;
   IF sizes[a]<sizes[b] THEN tmp:=a; a:=b; b:=tmp; END IF;
   parents[b]:=a;
   sizes[a]:=sizes[a]+sizes[b];
 END LOOP;
 FOR i IN 1..cardinality(vertices) LOOP
   a:=i;
   WHILE parents[a]<>a LOOP
     parents[a]:=parents[parents[a]];
     a:=parents[a];
   END LOOP;
   pair:=vertices[i]; component:=a;
   RETURN NEXT;
 END LOOP;
END $$;

CREATE FUNCTION adm.prove_linear_group(campaigns uuid[],options jsonb,offered jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path=pg_catalog,pg_temp AS $$
DECLARE part record; result jsonb; states bigint:=0; methods jsonb:='{}';
 total bigint[]:=ARRAY[0,0,0]; n int:=0; pending text;
BEGIN
 IF EXISTS(SELECT FROM adm.quota q WHERE q.c=ANY(campaigns) AND q.lo>0 AND NOT EXISTS(
     SELECT FROM adm.quota_member m JOIN jsonb_array_elements(options) v
       ON (m.pool,m.basis)=((v->>1)::uuid,(v->>2)::uuid) WHERE (m.c,m.quota)=(q.c,q.id) AND m.c=(v->>7)::uuid))
 THEN RETURN '{"status":"infeasible"}'; END IF;

 FOR part IN
 WITH choices AS (
   SELECT x,(x->>7)||(x->>1)||(x->>2) pair FROM jsonb_array_elements(options) x
 ), labels AS MATERIALIZED (
   SELECT * FROM adm.component_labels(options)
 ), grouped AS (
   SELECT component,jsonb_agg(x) rows FROM choices JOIN labels USING(pair) GROUP BY component
 ), plans AS (
   SELECT l.component,jsonb_agg(v ORDER BY (v->>0) COLLATE "C",(v->>1) COLLATE "C",(v->>2) COLLATE "C") plan
   FROM jsonb_array_elements(nullif(offered,'null')) v JOIN labels l ON l.pair=(v->>3)||(v->>1)||(v->>2)
   GROUP BY l.component
 )
 SELECT g.rows,coalesce(p.plan,'[]') plan
 FROM grouped g LEFT JOIN plans p USING(component)
 LOOP
   n:=n+1;
   result:=adm.prove_component(part.rows,(SELECT jsonb_agg(to_jsonb(d)) FROM adm.dimensions(campaigns,part.rows) d),part.plan);
   IF result->>'status'='infeasible' THEN RETURN result;
   ELSIF result->>'status'='unproven' THEN pending:='unproven';
   ELSIF result->>'status'='ambiguous' AND pending IS DISTINCT FROM 'unproven' THEN pending:='ambiguous';
   ELSIF result->>'status'='not_certified' AND pending IS NULL THEN pending:='not_certified';
   ELSIF result->>'status'='certified' THEN
     total:=ARRAY(SELECT a+b FROM unnest(total,ARRAY(SELECT value::bigint FROM jsonb_array_elements_text(result->'objective'))) t(a,b));
     states:=states+coalesce((result->>'states_checked')::bigint,0);
     methods:=jsonb_set(methods,ARRAY[result->>'method'],to_jsonb(1+coalesce((methods->>(result->>'method'))::int,0)));
   END IF;
 END LOOP;
 IF pending IS NOT NULL THEN RETURN jsonb_build_object('status',pending); END IF;
 IF jsonb_typeof(offered) IS DISTINCT FROM 'array' OR jsonb_array_length(offered)<>total[1]
    OR adm.choice_keys(offered) IS DISTINCT FROM offered THEN RETURN '{"status":"not_certified"}'; END IF;
 RETURN jsonb_build_object('status','certified','objective',total,'method',
   CASE WHEN n=1 AND methods ? 'counted' THEN 'counted-states-v1'
        WHEN n=1 AND methods ? 'ordered' THEN 'ordered-list-v1'
        ELSE 'linear-components-v1' END,
   'components',n,'component_methods',methods,'states_checked',states);
END $$;

CREATE FUNCTION adm.prove_linear(k uuid,options jsonb,offered jsonb) RETURNS jsonb
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
 SELECT adm.prove_linear_group(ARRAY[k],
   (SELECT coalesce(jsonb_agg(x||jsonb_build_array(k)),'[]') FROM jsonb_array_elements(options) x),
   CASE WHEN jsonb_typeof(offered)='array' THEN
     (SELECT coalesce(jsonb_agg(x||jsonb_build_array(k) ORDER BY n),'[]')
        FROM jsonb_array_elements(offered) WITH ORDINALITY t(x,n)) END)
$$;

CREATE OR REPLACE FUNCTION adm.prove_network(campaigns uuid[],options jsonb,offered jsonb) RETURNS jsonb
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
 SELECT adm.prove_linear_group(campaigns,options,offered)
$$;

CREATE OR REPLACE FUNCTION adm.prove_list(k uuid,options jsonb,offered jsonb) RETURNS jsonb
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
 SELECT adm.prove_linear(k,options,offered)
$$;
