CREATE FUNCTION adm.command(t text,o uuid,k uuid,op text,key text,expected bigint,b jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,adm,pg_temp SET timezone='UTC' SET datestyle='ISO, YMD' AS $$
BEGIN
 IF op IN ('mandate','bind','benefit','incident','attest','order','transfer_batch','retain_spend') THEN
   RETURN adm.record(t,o,k,op,key,expected,b);
 END IF;
 IF op='commit' THEN
   PERFORM adm.authorize(t,'publish',o,k,op,k::text);
   PERFORM adm.ensure(NOT EXISTS(SELECT FROM mandate WHERE c=k AND cardinality(members)>1),'joint_required');
 END IF;
 RETURN adm.command18(t,o,k,op,key,expected,b);
END $$;

-- Rebuild the union before locking. Pool and quota IDs are local to the
-- campaign, whereas the approved exclusion subject is shared.
CREATE FUNCTION adm.check_joint(ids uuid[],items jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path=pg_catalog,adm,pg_temp AS $$
DECLARE x jsonb; k uuid; s jsonb; options jsonb:='[]'; offered jsonb; local_options jsonb;
BEGIN
 FOR x IN SELECT value FROM jsonb_array_elements(items) LOOP
   k:=(x->>'campaign')::uuid;
   s:=adm.snapshot(k);
   PERFORM adm.ensure(s->>'readiness'='ready' AND adm.hash(s)=x#>>'{proposal,stamp}'
      AND jsonb_typeof(x#>'{proposal,plan}')='array','joint_rejected');
   SELECT coalesce(jsonb_agg(jsonb_build_array(q.person,q.pool,q.basis,p.fund,q.right_id,q.score,q.priority)
           ORDER BY q.person,q.pool,q.basis),'[]') INTO local_options
   FROM requirement_evaluation q JOIN competition_pool p ON p.c=q.c AND p.id=q.pool
   WHERE q.c=k AND NOT q.failed AND NOT q.missing;
   PERFORM adm.ensure(local_options=x#>'{proposal,projection}','projection_mismatch');
   options:=options||(SELECT coalesce(jsonb_agg(v||jsonb_build_array(k)),'[]')
       FROM jsonb_array_elements(local_options) v);
 END LOOP;
 SELECT coalesce(jsonb_agg(v||jsonb_build_array(z->'campaign') ORDER BY (v->>0) COLLATE "C"),'[]')
   INTO offered FROM jsonb_array_elements(items) z CROSS JOIN LATERAL jsonb_array_elements(z#>'{proposal,plan}') v;
 RETURN adm.prove_network(ids,options,offered);
END $$;

CREATE FUNCTION adm.joint_commit(sessions text[],batch_id uuid,items jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,adm,pg_temp SET timezone='UTC' SET datestyle='ISO, YMD' AS $$
DECLARE ids uuid[]; x record; gid uuid; answers jsonb:='[]'; reply jsonb; total int; prior int;
 proof jsonb; proposal jsonb; local_goal jsonb;
BEGIN
 total:=jsonb_array_length(items);
 PERFORM adm.ensure(batch_id IS NOT NULL AND total>=2 AND total=cardinality(sessions),'invalid_group');
 ids:=ARRAY(SELECT (value->>'campaign')::uuid FROM jsonb_array_elements(items) ORDER BY 1);
 FOR x IN SELECT value j,ordinality n FROM jsonb_array_elements(items) WITH ORDINALITY LOOP
   PERFORM adm.authorize(sessions[x.n], 'publish',(x.j->>'owner')::uuid,ids[x.n],'commit',ids[x.n]::text);
   PERFORM adm.ensure(ids[x.n]::text=x.j->>'campaign' AND EXISTS(
     SELECT FROM campaign WHERE id=ids[x.n] AND org=(x.j->>'owner')::uuid),'wrong_scope');
 END LOOP;
 PERFORM pg_advisory_xact_lock(hashtextextended(batch_id::text,1));
 SELECT group_id INTO gid FROM mandate WHERE c=ids[1];
 PERFORM adm.ensure((SELECT count(*)=total AND count(DISTINCT agreement)=1 FROM mandate
     WHERE c=ANY(ids) AND members=ids AND group_id=gid),'incomplete_group');
 SELECT count(*) INTO prior FROM joint_part WHERE batch=batch_id;
 PERFORM adm.ensure(prior=0 OR (prior=total AND NOT EXISTS(SELECT FROM joint_part
    WHERE batch=batch_id AND NOT c=ANY(ids))),'batch_conflict');
 IF prior=0 THEN
   PERFORM adm.ensure(NOT EXISTS(SELECT FROM jsonb_array_elements(items) z
      CROSS JOIN LATERAL jsonb_array_elements(z->'proposal'->'plan') choice
      GROUP BY (choice->>0)::uuid HAVING count(*)>1),'joint_choice_conflict');
   proof:=adm.check_joint(ids,items);
   PERFORM adm.ensure(proof->>'status'='certified','joint_'||(proof->>'status'));
 END IF;
 PERFORM FROM campaign WHERE id=ANY(ids) ORDER BY id FOR UPDATE;
 FOR x IN SELECT value j,ordinality n FROM jsonb_array_elements(items) WITH ORDINALITY LOOP
   IF prior=0 THEN
     proposal:=x.j->'proposal';
     SELECT jsonb_build_array(count(*),coalesce(sum((r->>5)::bigint),0),-coalesce(sum((r->>6)::bigint),0))
     INTO local_goal FROM jsonb_array_elements(proposal->'projection') r
       JOIN jsonb_array_elements(proposal->'plan') choice ON jsonb_build_array(r->0,r->1,r->2)=choice;
     INSERT INTO checked_plan(c,stamp,proposal_digest,verifier,conclusion)
     VALUES(ids[x.n],proposal->>'stamp',adm.hash(jsonb_build_array(proposal->'projection',proposal->'plan')),
        'sql-19',proof||jsonb_build_object('group_objective',proof->'objective','objective',local_goal,
            'batch',batch_id,'parts_digest',adm.hash(items))) ON CONFLICT DO NOTHING;
   END IF;
   reply:=adm.command18(sessions[x.n],(x.j->>'owner')::uuid,ids[x.n],'commit',
    'joint-'||batch_id||'-'||ids[x.n],(x.j->>'revision')::bigint,x.j->'proposal');
   PERFORM adm.ensure(reply->>'status'='published','joint_rejected');
   IF prior=0 THEN
     INSERT INTO joint_part VALUES(ids[x.n],(reply->>'certificate')::uuid,batch_id,gid,total);
   ELSE
     PERFORM adm.ensure(EXISTS(SELECT FROM joint_part WHERE batch=batch_id AND c=ids[x.n]
       AND cert=(reply->>'certificate')::uuid),'batch_conflict');
   END IF;
   answers:=answers||jsonb_build_array(reply);
 END LOOP;
 RETURN jsonb_build_object('batch',batch_id,'parts',answers,'group',gid);
END $$;

CREATE FUNCTION adm.read(t text,o uuid,k uuid,task text,ref uuid DEFAULT NULL) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,adm,pg_temp SET timezone='UTC' SET datestyle='ISO, YMD' AS $$
DECLARE result jsonb; floor_count integer; perm text; v bigint;
BEGIN
 IF task NOT IN ('history','enrollment','allocation','public','envelopes','attestations','statistics') THEN
    RETURN adm.read18(t,o,k,task,ref);
 END IF;
 perm:=CASE WHEN task IN ('public','statistics') THEN 'read' ELSE 'publish' END;
 PERFORM adm.authorize(t,perm,o,k,task,k::text);
 SELECT rev INTO STRICT v FROM campaign WHERE id=k AND org=o FOR SHARE;
 SELECT threshold INTO floor_count FROM mandate WHERE c=k;
 IF task='history' THEN
   SELECT coalesce(jsonb_agg(to_jsonb(z) ORDER BY version),'[]') INTO result FROM binding z WHERE c=k AND channel=ref;
 ELSIF task='attestations' THEN
   SELECT jsonb_build_object('reports',coalesce((SELECT jsonb_agg(to_jsonb(i) ORDER BY version) FROM incident i WHERE c=k),'[]'),
     'streams',coalesce((SELECT jsonb_agg(to_jsonb(a) ORDER BY channel) FROM attestation a WHERE c=k),'[]')) INTO result;
 ELSIF task='allocation' THEN
   SELECT jsonb_build_object('assignment',to_jsonb(a),'policy',x.policy,'revision',x.rev,'certificate',x.last_commit,
     'mode','consented','status',CASE WHEN a.person IS NULL THEN 'unassigned' ELSE 'assigned' END)
   INTO result FROM campaign x LEFT JOIN active a ON a.c=x.id AND a.person=ref WHERE x.id=k;
 ELSIF task='enrollment' THEN
   SELECT jsonb_build_object('status',outcome,'observation',document,'certificate',cert,'revision',version)
   INTO result FROM order_entry WHERE c=k AND person=ref ORDER BY version DESC LIMIT 1;
   result:=coalesce(result,'{"status":"unknown"}');
 ELSIF task='statistics' THEN
   IF floor_count IS NULL THEN RETURN adm.read18(t,o,k,task,ref); END IF;
   SELECT coalesce(jsonb_agg(to_jsonb(x) ORDER BY pool,year,kind,as_of),'[]') INTO result
     FROM admission_statistic x WHERE c=k AND admitted>=floor_count;
 ELSIF task='public' THEN
   -- All-or-nothing suppression, including complements and linked parts.
   IF floor_count IS NULL OR EXISTS(SELECT FROM mandate WHERE c=k AND
      (cardinality(members)>1 OR valid_until<=clock_timestamp()))
     OR adm.readiness(k)<>'ready' OR NOT EXISTS(SELECT FROM notice WHERE c=k)
     OR EXISTS(SELECT FROM notice n JOIN competition_pool p ON p.c=n.c AND p.id=n.pool
        LEFT JOIN notice old ON old.c=n.c AND old.code=n.parent
        WHERE n.c=k AND (n.seats<floor_count OR p.cap-n.seats BETWEEN 1 AND floor_count-1
           OR abs(n.seats-old.seats) BETWEEN 1 AND floor_count-1)) THEN
     result:='{"status":"withheld"}';
   ELSE
     SELECT jsonb_build_object('status','ready','events',jsonb_agg(adm.fields(n,o) ORDER BY rev,pool))
     INTO result FROM notice n WHERE c=k;
   END IF;
 ELSIF task='envelopes' THEN
   SELECT coalesce(jsonb_agg(jsonb_build_object('event',adm.fields(n,o),'stream',n.pool,'revision',n.rev,
    'sequence',(SELECT count(*) FROM notice y WHERE y.c=k AND y.pool=n.pool AND y.rev<=n.rev),
    'campaign',k,'batch',coalesce(j.batch::text,a.id::text,adm.hash(jsonb_build_array(k,n.rev))),
    'parts',coalesce(j.parts,1),
    'manifest',(SELECT jsonb_object_agg(z.code,adm.fields(z,o)->>'checksum') FROM notice z WHERE z.c=k AND z.rev=n.rev))
    ORDER BY n.rev,n.pool),'[]') INTO result FROM notice n
   LEFT JOIN certificate a ON a.c=n.c AND a.input_rev+1=n.rev LEFT JOIN joint_part j ON j.c=a.c AND j.cert=a.id
   WHERE n.c=k;
 END IF;
 PERFORM adm.authorize(t,perm,o,k,task,k::text);
 RETURN result;
END $$;
CREATE FUNCTION adm.answer(t text,o uuid,k uuid,task text,ref uuid,release_ref uuid,valid_on date,known_at timestamptz)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,adm,pg_temp
 SET timezone='UTC' SET datestyle='ISO, YMD' AS $$
DECLARE a campaign%ROWTYPE; auth text; day date; since timestamptz; at_time timestamptz;
  result jsonb; status text:='ready'; answer jsonb; previous bigint;
BEGIN
 auth:=CASE WHEN task IN ('enrollment','allocation') THEN 'publish' ELSE 'read' END;
 PERFORM adm.authorize(t,auth,o,k,task,k::text);
 SELECT * INTO STRICT a FROM campaign WHERE id=k AND org=o FOR SHARE;
 at_time:=coalesce(known_at,clock_timestamp());
 PERFORM adm.ensure(isfinite(at_time) AND at_time<=clock_timestamp(),'invalid_known_at');
 SELECT (v.coverage_report->>'valid_on')::date,r.activated_at INTO day,since
   FROM pub.release_activation r JOIN pub.release_validation v ON v.id=r.validation_id
   WHERE r.release_id=a.basis_release AND r.scope_org_id=o AND r.activated_at<=at_time
     AND (r.deactivated_at IS NULL OR r.deactivated_at>at_time);
 SELECT max((result_row.result->>'revision')::bigint) INTO previous FROM receipt result_row
   WHERE c=k AND recorded_at<=at_time;
 IF since IS NULL OR previous IS NULL OR previous<>a.rev OR (release_ref IS NOT NULL AND release_ref<>a.basis_release)
    OR (valid_on IS NOT NULL AND day IS DISTINCT FROM valid_on)
    OR EXISTS(SELECT FROM completeness_proof WHERE c=k AND expires<=at_time)
    OR (a.academic_release IS NOT NULL AND NOT EXISTS(SELECT FROM pub.release_activation r
      WHERE release_id=a.academic_release AND activated_at<=at_time AND (deactivated_at IS NULL OR deactivated_at>at_time)))
 THEN status:='stale';
 ELSIF task='tuition' THEN
   SELECT jsonb_agg(jsonb_build_object('pool',pool,'amount',amount::text,'period',period,
     'currency',currency,'state',state,'admission_year',a.admission_year) ORDER BY period)
   INTO result FROM tuition_statement WHERE c=k AND pool=ref;
 ELSIF task='deadline' THEN
   SELECT to_jsonb(s) INTO result FROM campaign_stage s WHERE c=k AND id=ref;
 ELSIF task IN ('balance','enrollment','allocation','statistics') THEN
   result:=adm.read(t,o,k,task,ref);
 ELSE RAISE EXCEPTION 'unsupported_query';
 END IF;
 IF status='ready' AND (result IS NULL OR result='[]') THEN status:='unknown'; END IF;
 answer:=jsonb_build_object('task',task,'status',status,'value',result,'release_ref',a.basis_release,
   'revision',previous,'V',day,'K',at_time,'algorithm_version','adm-19','computed_at',clock_timestamp(),
   'evidence_refs',jsonb_build_array(a.observation,a.decision),'missing',CASE WHEN status='unknown'
     THEN jsonb_build_array(task) ELSE '[]' END,'reasons',CASE WHEN status='ready' THEN '[]'::jsonb
     ELSE jsonb_build_array(status) END);
 PERFORM adm.authorize(t,auth,o,k,task,k::text);
 RETURN answer;
END $$;
REVOKE ALL ON ALL TABLES IN SCHEMA adm FROM PUBLIC;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA adm FROM PUBLIC;
GRANT EXECUTE ON FUNCTION adm.command TO andromeda_db2_editor,andromeda_db2_reviewer,andromeda_db2_importer;
GRANT EXECUTE ON FUNCTION adm.read TO andromeda_db2_reader,andromeda_db2_editor;
GRANT EXECUTE ON FUNCTION adm.answer TO andromeda_db2_reader,andromeda_db2_editor;
GRANT EXECUTE ON FUNCTION adm.certify,adm.joint_commit TO andromeda_db2_editor;
