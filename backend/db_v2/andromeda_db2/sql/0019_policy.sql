-- Quota effects outside the original profile require a reviewed instance.
-- The same right can serve alternatives but is tied to exactly one holder.
CREATE OR REPLACE VIEW adm.requirement_evaluation WITH (security_invoker=true) AS
 WITH slots AS (
 SELECT p.c,p.event,a.person,p.pool,p.basis,p.right_id,p.priority,p.bonus,n.slot,
   CASE WHEN e.effect='direct' THEN 0
        WHEN n.slot=e.slot THEN CASE WHEN e.effect='hundred' THEN 100 ELSE 0 END
        ELSE max(f.score) FILTER(WHERE f.score>=n.minimum) END points,
   CASE WHEN e.effect='direct' OR n.slot=e.slot THEN false ELSE bool_or(f.score IS NULL) END missing,
   coalesce(e.points,0) extra
 FROM adm.leaf a JOIN adm.preference p USING(c,event) JOIN adm.requirement_node n USING(c,pool)
 LEFT JOIN adm.requirement_fact f ON (f.c,f.event,f.exam)=(n.c,p.event,n.exam)
 LEFT JOIN adm.entitlement e ON (e.c,e.pool,e.basis,e.right_id)=(p.c,p.pool,p.basis,p.right_id)
 WHERE a.consent AND NOT EXISTS(SELECT FROM adm.withdrawal w WHERE w.c=a.c AND w.person=a.person)
 GROUP BY p.c,p.event,a.person,p.pool,p.basis,p.right_id,p.priority,p.bonus,n.slot,e.slot,e.effect,e.points
 )
 SELECT s.c,s.event,s.person,s.pool,s.basis,s.right_id,s.priority,
   bool_or(s.missing AND coalesce(s.points,0)<100) missing,
   bool_or(s.points IS NULL AND NOT s.missing) failed,
   sum(s.points)+least(s.bonus::bigint+s.extra,a.cap) score
 FROM slots s JOIN adm.achievement_rule a USING(c,pool)
 GROUP BY s.c,s.event,s.person,s.pool,s.basis,s.right_id,s.priority,s.bonus,s.extra,a.cap;

CREATE FUNCTION adm.resolve_external(k uuid,ch uuid,category text,raw text,at_time timestamptz,known_rev bigint)
RETURNS uuid LANGUAGE sql STABLE SET search_path=pg_catalog,adm,pg_temp AS $$
 SELECT CASE WHEN count(*)=1 THEN (array_agg(b.target))[1] END
 FROM binding b WHERE b.c=k AND b.channel=ch AND b.kind=category AND b.external_id=raw
   AND b.version<=known_rev AND at_time>=b.valid_from AND at_time<b.valid_to AND NOT EXISTS(
    SELECT FROM binding r WHERE (r.c,r.channel,r.kind,r.external_id,r.predecessor)=
       (b.c,b.channel,b.kind,b.external_id,b.version) AND r.version<=known_rev)
$$;

-- Raw packets are immutable. Rebuild the effective owner of an application
-- from the latest reviewed half-open intervals at the original event time.
CREATE VIEW adm.effective_packet WITH (security_invoker=true) AS
 SELECT p.c,p.channel,p.seq,p.event,p.parents,p.person original_person,
    CASE WHEN d.seq IS NULL THEN p.person ELSE adm.resolve_external(p.c,p.channel,'application',
         d.external_application,p.occurred_at,z.rev) END person
 FROM adm.packet p JOIN adm.campaign z ON z.id=p.c LEFT JOIN adm.delivery d USING(c,channel,seq);

CREATE OR REPLACE VIEW adm.leaf WITH (security_invoker=true) AS
 SELECT a.c,a.event,p.person,a.consent,a.merged FROM adm.application a
 JOIN (SELECT DISTINCT c,event,person FROM adm.effective_packet) p USING(c,event)
 WHERE NOT EXISTS(SELECT FROM adm.packet q WHERE q.c=a.c AND a.event=ANY(q.parents));

CREATE FUNCTION adm.readiness(k uuid) RETURNS text LANGUAGE plpgsql STABLE
SET search_path=pg_catalog,adm,pg_temp AS $$
DECLARE pre text:=adm.readiness18(k); policy_row mandate%ROWTYPE;
BEGIN
 IF pre<>'ready' THEN RETURN pre; END IF;
 SELECT * INTO policy_row FROM mandate WHERE c=k;
 IF NOT FOUND THEN RETURN pre; END IF;
 IF policy_row.valid_until<=clock_timestamp() THEN RETURN 'source_changed'; END IF;
 IF EXISTS(SELECT FROM channel s WHERE s.c=k AND NOT EXISTS(
    SELECT FROM attestation a WHERE a.c=k AND a.channel=s.id)) THEN RETURN 'input_gap'; END IF;
 IF EXISTS(SELECT FROM packet p JOIN campaign z ON z.id=p.c LEFT JOIN delivery d USING(c,channel,seq)
   WHERE p.c=k AND (
    adm.resolve_external(k,p.channel,'application',d.external_application,p.occurred_at,z.rev) IS NULL
    OR adm.resolve_external(k,p.channel,'event',d.external_event,p.occurred_at,z.rev) IS DISTINCT FROM p.event))
 THEN RETURN 'binding_review'; END IF;
 IF EXISTS(SELECT FROM effective_packet WHERE c=k GROUP BY event HAVING count(DISTINCT person)<>1)
   OR EXISTS(SELECT FROM effective_packet a JOIN effective_packet b ON a.c=b.c AND b.event=ANY(a.parents)
     WHERE a.c=k AND a.person<>b.person)
   OR EXISTS(SELECT FROM effective_packet p JOIN withdrawal w ON p.c=w.c AND p.original_person=w.person
     WHERE p.c=k AND p.person<>p.original_person)
 THEN RETURN 'binding_review'; END IF;
 IF EXISTS(SELECT FROM preference x JOIN leaf l USING(c,event)
   JOIN packet p USING(c,event) LEFT JOIN entitlement e USING(c,pool,basis,right_id)
   WHERE x.c=k AND x.right_id IS NOT NULL AND (e.right_id IS NULL OR NOT EXISTS(
      SELECT FROM resource r WHERE r.c=k AND r.id=x.right_id AND r.holder=l.person)
      OR p.occurred_at<e.valid_from OR p.occurred_at>=e.valid_to))
 THEN RETURN 'right_review'; END IF;
 -- Direct routes have a separate contest. Do not mix point scales.
 IF EXISTS(SELECT FROM requirement_evaluation q LEFT JOIN entitlement e USING(c,pool,basis,right_id)
     WHERE q.c=k GROUP BY q.pool HAVING count(DISTINCT coalesce(e.effect='direct',false))>1)
 THEN RETURN 'incomparable'; END IF;
 RETURN pre;
END $$;

CREATE FUNCTION adm.snapshot(k uuid) RETURNS jsonb LANGUAGE sql STABLE
SET search_path=pg_catalog,adm,pg_temp AS $$
 SELECT adm.snapshot18(k)||jsonb_build_object(
   'format','adm-snapshot-19','mode','consented','verifier','sql-19','builder','raw-19',
   'policy_version','fill-score-preference-v1','solver','exact-19',
   'environment',jsonb_build_object('postgres',current_setting('server_version_num'),'zone',current_setting('TimeZone')),
   'all_preferences',coalesce((SELECT jsonb_agg(to_jsonb(p)||jsonb_build_object('person',l.person)
     ORDER BY l.person,p.pool,p.basis) FROM preference p JOIN leaf l USING(c,event)
     WHERE p.c=k AND NOT EXISTS(SELECT FROM withdrawal w WHERE w.c=k AND w.person=l.person)),'[]'),
   'mandate',(SELECT to_jsonb(m) FROM mandate m WHERE c=k),
   'rights',coalesce((SELECT jsonb_agg(to_jsonb(e) ORDER BY pool,basis,right_id) FROM entitlement e WHERE c=k),'[]'),
   'bindings',coalesce((SELECT jsonb_agg(to_jsonb(b) ORDER BY version) FROM binding b WHERE c=k),'[]'),
   'deliveries',coalesce((SELECT jsonb_agg(to_jsonb(d) ORDER BY channel,seq) FROM delivery d WHERE c=k),'[]'),
   'attestations',coalesce((SELECT jsonb_agg(to_jsonb(a) ORDER BY channel) FROM attestation a WHERE c=k),'[]'),
   'activations',(SELECT jsonb_agg(jsonb_build_array(r.id,r.validation_id,r.manifest_digest) ORDER BY r.id)
     FROM pub.release_activation r JOIN campaign a ON a.id=k AND r.release_id IN (a.academic_release,a.basis_release)
     WHERE r.status='active'),
   'admissions',coalesce((SELECT jsonb_agg(jsonb_build_array(l.event,l.person,l.consent,p.pool,p.basis,
     CASE WHEN w.person IS NOT NULL THEN 'withdrawn' WHEN NOT l.consent THEN 'no_consent'
       WHEN q.failed THEN 'below_minimum' WHEN q.missing THEN 'missing_result' ELSE 'eligible' END)
     ORDER BY l.event,p.pool,p.basis)
     FROM leaf l JOIN preference p USING(c,event) LEFT JOIN withdrawal w USING(c,person)
     LEFT JOIN requirement_evaluation q USING(c,event,person,pool,basis) WHERE l.c=k),'[]')
 )
$$;
