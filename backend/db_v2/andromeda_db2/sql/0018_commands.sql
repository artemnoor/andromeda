CREATE FUNCTION adm.authorize(t text,perm text,o uuid,k uuid,kind text,scope text) RETURNS uuid
LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE who uuid; lease bigint;
BEGIN
 lease:=gov.capture_lease(t,o);
 PERFORM gov.emit_gate(t,lease,perm,o,'admission',kind,k::text,scope,'canonical');
 who:=gov.require_permission(t,perm,o,'admission',kind,k::text,scope,'canonical');
 RETURN who;
END $$;

CREATE FUNCTION adm.fields(n adm.notice,o uuid) RETURNS jsonb
LANGUAGE sql IMMUTABLE SET search_path=pg_catalog AS $$
 WITH payload AS (SELECT jsonb_build_object('release_code',n.code,'predecessor',coalesce(n.parent,'root'),
   'operation',n.operation,'seats',n.seats,'university',o) j)
 SELECT j||jsonb_build_object('checksum',encode(sha256(convert_to(
   (SELECT '{'||string_agg(to_jsonb(key)::text||':'||value::text,',' ORDER BY key COLLATE "C")||'}'
    FROM jsonb_each(j)),'UTF8')),'hex')) FROM payload
$$;

CREATE FUNCTION adm.command(t text,o uuid,k uuid,op text,key text,expected bigint,b jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,adm,pg_temp SET timezone='UTC' SET datestyle='ISO, YMD' AS $$
DECLARE who uuid; perm text; prior receipt%ROWTYPE; camp campaign%ROWTYPE; response jsonb;
 fingerprint text; d uuid; sid uuid; n int; subject uuid; r notice%ROWTYPE; scope text; intake_result text;
 fields_required text[];
BEGIN
 PERFORM adm.ensure(o IS NOT NULL AND k IS NOT NULL AND length(btrim(key)) BETWEEN 1 AND 160
  AND jsonb_typeof(b)='object' AND expected IS NOT NULL,'invalid_command');
 perm:=CASE WHEN op IN ('catalog','seal','merge','prepare','dispose','dispute','resolve','transfer','withdraw','correct')
    THEN 'decide' WHEN op='receive' THEN 'ingest' WHEN op='commit' THEN 'publish'
    WHEN op='ack' THEN 'edit' END;
 PERFORM adm.ensure(perm IS NOT NULL,'unsupported_command');
 scope:=k::text;
 who:=adm.authorize(t,perm,o,k,op,scope);
 fields_required:=string_to_array(CASE op
    WHEN 'catalog' THEN 'observation decision release'
    WHEN 'receive' THEN 'observation channel epoch seq'
    WHEN 'merge' THEN 'observation channel epoch seq decision'
    WHEN 'correct' THEN 'observation channel epoch seq decision'
    WHEN 'seal' THEN 'channel epoch last decision'
    WHEN 'transfer' THEN 'from to units decision'
    WHEN 'prepare' THEN 'case decision'
    WHEN 'dispose' THEN 'case decision state'
    WHEN 'withdraw' THEN 'person certificate decision'
    WHEN 'commit' THEN 'stamp projection plan'
    WHEN 'ack' THEN 'recipient code checksum release'
    ELSE 'decision' END,' ');
 PERFORM adm.ensure(b ?& fields_required AND b-fields_required='{}' AND NOT EXISTS(
    SELECT FROM jsonb_each(b) f WHERE CASE WHEN f.key IN ('seq','last','units')
     THEN jsonb_typeof(f.value)<>'number' OR f.value::text !~ '^[0-9]+$'
     WHEN f.key='projection' THEN jsonb_typeof(f.value)<>'array'
     WHEN f.key='plan' THEN jsonb_typeof(f.value) NOT IN ('array','null')
     ELSE jsonb_typeof(f.value)<>'string' END),'invalid_command_body');
 fingerprint:=adm.hash(jsonb_build_array(k,expected,b));
 PERFORM pg_advisory_xact_lock(hashtextextended(jsonb_build_array(o,who,op,key)::text,0));
 SELECT * INTO prior FROM receipt WHERE org=o AND actor=who AND receipt.op=command.op AND command_key=key;
 IF FOUND THEN
   IF prior.digest<>fingerprint THEN RETURN '{"status":"key_conflict"}'; END IF;
   RETURN prior.result;
 END IF;
 SELECT * INTO camp FROM campaign WHERE id=k AND org=o FOR UPDATE;
 IF op='catalog' THEN
   PERFORM adm.ensure(NOT FOUND AND expected=-1,'catalog_exists');
   PERFORM adm.load_catalog(k,o,who,b);
   SELECT * INTO STRICT camp FROM campaign WHERE id=k;
 ELSIF NOT FOUND THEN RAISE EXCEPTION 'missing_scope';
 ELSIF expected<>camp.rev AND op NOT IN ('ack','withdraw') THEN RETURN '{"status":"stale"}';
 END IF;
 PERFORM FROM resource WHERE c=k ORDER BY id FOR UPDATE;
 response:=jsonb_build_object('status','accepted');
 d:=(b->>'decision')::uuid;
 IF perm='decide' AND op<>'catalog' THEN
   -- The external basis alone is never the authorization for an unrelated operation.
   PERFORM adm.ensure(EXISTS(SELECT FROM gov.editorial_decision WHERE id=d AND actor_id=who
      AND organization_id=o AND status='effective' AND
      CASE WHEN op='dispose' THEN decision_kind IN ('reject','resolve','correct')
           ELSE decision_kind IN ('accept','resolve','correct','merge') END),'invalid_basis');
   d:=gov.create_decision(t,o,CASE WHEN op='dispose' THEN 'reject' WHEN op='merge' THEN 'merge'
        WHEN op='correct' THEN 'correct' ELSE 'resolve' END,
      ARRAY[k::text,op,fingerprint], 'ADM '||op||' / '||key, ARRAY[d::text],
      camp.rev::text,fingerprint,'adm:'||adm.hash(jsonb_build_array(who,op,key)));
 END IF;
 IF op IN ('receive','merge','correct') THEN
   IF op='correct' THEN
     PERFORM adm.ensure(camp.blocked AND camp.last_commit IS NOT NULL,'review_required');
     sid:=(b->>'channel')::uuid;
     INSERT INTO channel VALUES(k,sid,who,(b->>'epoch')::uuid);
     PERFORM adm.ensure((b->>'seq')::int=1,'invalid_sequence');
   ELSE
     PERFORM adm.ensure(camp.last_commit IS NULL,'review_required');
   END IF;
   intake_result:=adm.receive(k,o,who,b,op='merge' OR (op='correct' AND
      jsonb_array_length(adm.evidence(o,(b->>'observation')::uuid)->'parents')>1));
   IF intake_result='mirror_conflict' THEN
     PERFORM adm.ensure(op<>'correct','mirror_conflict');
     UPDATE campaign SET blocked=true WHERE id=k;
     response:=jsonb_build_object('status',intake_result,'observation',b->'observation',
       'channel',b->'channel','seq',b->'seq');
   ELSIF op='correct' THEN INSERT INTO seal VALUES(k,sid,1,d); END IF;
 ELSIF op='seal' THEN
   PERFORM adm.ensure(EXISTS(SELECT FROM campaign_stage WHERE c=k AND action='apply'
      AND cutoff<clock_timestamp()),'before_cutoff');
   sid:=(b->>'channel')::uuid; n:=(b->>'last')::int;
   PERFORM adm.ensure(EXISTS(SELECT FROM channel WHERE c=k AND id=sid AND epoch=(b->>'epoch')::uuid)
    AND (SELECT count(*)=n AND coalesce(max(seq),0)=n FROM packet WHERE c=k AND channel=sid),'input_gap');
   INSERT INTO seal VALUES(k,sid,n,d);
 ELSIF op='transfer' THEN
   n:=(b->>'units')::int;
   PERFORM adm.ensure(n>0 AND camp.last_commit IS NULL AND (b->>'from')::uuid<>(b->>'to')::uuid
    AND (SELECT count(DISTINCT scope_id)=1 AND count(DISTINCT funding)=1
        FROM competition_pool WHERE c=k AND (fund=(b->>'from')::uuid OR fund=(b->>'to')::uuid)
        AND (SELECT count(DISTINCT fund) FROM competition_pool WHERE c=k AND
          fund IN ((b->>'from')::uuid,(b->>'to')::uuid))=2),'invalid_transfer');
   PERFORM adm.move(k,(b->>'from')::uuid,0,-n,key,NULL);
   PERFORM adm.move(k,(b->>'to')::uuid,0,n,key,NULL);
 ELSIF op='dispute' THEN
   UPDATE campaign SET blocked=true WHERE id=k;
   UPDATE review SET state='blocked' WHERE c=k AND state='prepared';
 ELSIF op='resolve' THEN
   PERFORM adm.ensure(camp.blocked,'no_dispute');
   UPDATE campaign SET blocked=false WHERE id=k;
 ELSIF op='prepare' THEN
   PERFORM adm.ensure(camp.last_commit IS NOT NULL AND NOT camp.blocked AND
      NOT EXISTS(SELECT FROM review WHERE c=k AND state IN ('prepared','blocked')),'review_pending');
   INSERT INTO review VALUES(k,(b->>'case')::uuid,camp.rev,'prepared',d);
 ELSIF op='dispose' THEN
   PERFORM adm.ensure(b->>'state' IN ('rejected','superseded') AND EXISTS(
     SELECT FROM gov.editorial_decision WHERE id=d AND actor_id=who AND organization_id=o AND status='effective'
     AND decision_kind IN ('reject','resolve','correct')),'invalid_disposition');
   UPDATE review SET state=b->>'state' WHERE c=k AND id=(b->>'case')::uuid AND state IN ('prepared','blocked');
   PERFORM adm.ensure(FOUND,'closed_review');
 ELSIF op='withdraw' THEN
   subject:=(b->>'person')::uuid;
   PERFORM adm.ensure(camp.last_commit=(b->>'certificate')::uuid AND EXISTS(
     SELECT FROM active WHERE c=k AND person=subject AND cert=camp.last_commit),'stale_assignment');
   PERFORM adm.refund_one(k,camp.last_commit,subject,key,'withdrawal',d);
   INSERT INTO withdrawal VALUES(k,subject,camp.last_commit);
   UPDATE review SET state='blocked' WHERE c=k AND state='prepared';
   PERFORM adm.emit(k,'withdrawal');
   response:='{"status":"released"}';
 ELSIF op='commit' THEN
   PERFORM adm.ensure(who<>camp.created_by,'separation_required');
   PERFORM FROM pub.release_activation WHERE release_id IN (camp.basis_release,camp.academic_release)
      AND status='active' ORDER BY release_id FOR SHARE;
   response:=adm.commit_group(k,who,key,b);
   IF response->>'status'<>'published' THEN
     IF response->>'status' IN ('ambiguous','infeasible','unproven','source_changed','right_review')
       AND EXISTS(SELECT FROM review WHERE c=k AND state='prepared') THEN
       UPDATE review SET state='blocked' WHERE c=k AND state='prepared';
     ELSE RETURN response; END IF;
   END IF;
 ELSIF op='ack' THEN
   SELECT * INTO STRICT r FROM notice WHERE c=k AND code=b->>'code';
   PERFORM adm.ensure((b->>'recipient') IS NOT NULL AND b->>'checksum'=adm.fields(r,o)->>'checksum' AND EXISTS(
     SELECT FROM pub.release_manifest_entry e JOIN pub.release a ON a.id=e.release_id
     WHERE a.scope_org_id=o AND a.channel='admission' AND a.status='validated'
       AND a.id=(b->>'release')::uuid AND e.component_kind='ext_adm_outcome'
       AND pub._entry_content(e)->'fields'=adm.fields(r,o)
       AND EXISTS(SELECT FROM pub.release_activation WHERE release_id=a.id)
       AND NOT EXISTS(SELECT FROM notice ev WHERE ev.c=k AND ev.rev<=r.rev AND NOT EXISTS(
         SELECT FROM pub.release_manifest_entry me WHERE me.release_id=a.id AND me.component_kind='ext_adm_outcome'
         AND pub._entry_content(me)->'fields'=adm.fields(ev,o)))),'ack_mismatch');
   INSERT INTO ack VALUES(r.code,(b->>'recipient')::uuid,b->>'checksum',(b->>'release')::uuid) ON CONFLICT DO NOTHING;
 END IF;
 IF op NOT IN ('catalog','ack') THEN UPDATE campaign SET rev=rev+1 WHERE id=k RETURNING rev INTO camp.rev; END IF;
 response:=response||jsonb_build_object('revision',camp.rev,'decision',d,'input_digest',fingerprint,
   'operation',op,'command_key',key,'recorded_at',clock_timestamp(),'campaign',k,
   'events',CASE WHEN op='withdraw' OR response->>'status'='published' THEN
      (SELECT jsonb_agg(code ORDER BY pool) FROM notice WHERE c=k AND rev=camp.rev)
      ELSE '[]'::jsonb END);
 INSERT INTO receipt(org,actor,op,command_key,c,digest,result) VALUES(o,who,op,key,k,fingerprint,response);
 RETURN response;
END $$;

CREATE FUNCTION adm.read(t text,o uuid,k uuid,task text,ref uuid DEFAULT NULL) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,adm,pg_temp SET timezone='UTC' SET datestyle='ISO, YMD' AS $$
DECLARE s jsonb; perm text; v bigint; result jsonb;
BEGIN
 perm:=CASE WHEN task IN ('snapshot','outbox','certificate','pending') THEN 'publish'
    WHEN task='catalog' THEN 'edit' ELSE 'read' END;
 PERFORM adm.authorize(t,perm,o,k,task,k::text);
 SELECT rev INTO STRICT v FROM campaign WHERE id=k AND org=o FOR SHARE;
 IF task='snapshot' THEN s:=adm.snapshot(k); result:=jsonb_build_object('stamp',adm.hash(s),'input',s);
 ELSIF task='certificate' THEN SELECT to_jsonb(x) INTO STRICT result FROM certificate x WHERE c=k AND id=ref;
 ELSIF task='catalog' THEN SELECT adm.evidence(org,observation) INTO result FROM campaign WHERE id=k;
 ELSIF task='pending' THEN
   PERFORM adm.ensure(ref IS NOT NULL,'missing_recipient');
   SELECT coalesce(jsonb_agg(code ORDER BY rev,pool),'[]') INTO result FROM notice n WHERE c=k
     AND NOT EXISTS(SELECT FROM ack a WHERE a.code=n.code AND a.recipient=ref);
 ELSIF task='outbox' THEN
   SELECT coalesce(jsonb_agg(adm.fields(n,o) ORDER BY rev,pool),'[]') INTO result FROM notice n WHERE c=k;
 ELSIF task='balance' THEN
   SELECT jsonb_build_object('revision',v,'last_commit',last_commit,'disputed',blocked,
    'funds',(SELECT jsonb_agg(to_jsonb(f) ORDER BY id) FROM seat_aggregate f WHERE f.c=k),
    'deficits',coalesce((SELECT jsonb_agg(to_jsonb(g) ORDER BY id) FROM gap g WHERE g.c=k AND deficit>0),'[]'),
    'heads',coalesce((SELECT jsonb_object_agg(pool,code) FROM (SELECT DISTINCT ON (pool) pool,code
      FROM notice WHERE c=k ORDER BY pool,rev DESC) z),'{}')) INTO result FROM campaign WHERE id=k;
 ELSIF task='prices' THEN SELECT coalesce(jsonb_agg(to_jsonb(p) ORDER BY pool,period),'[]') INTO result
     FROM tuition_statement p WHERE c=k;
 ELSIF task='statistics' THEN SELECT coalesce(jsonb_agg(to_jsonb(p) ORDER BY pool,year,kind,as_of),'[]') INTO result
     FROM admission_statistic p WHERE c=k;
 ELSE RAISE EXCEPTION 'unsupported_query';
 END IF;
 PERFORM adm.authorize(t,perm,o,k,task,k::text);
 RETURN result;
END $$;

DO $$
DECLARE x record;
BEGIN
 FOR x IN SELECT tablename FROM pg_tables WHERE schemaname='adm' LOOP
   EXECUTE format('ALTER TABLE adm.%I ENABLE ROW LEVEL SECURITY',x.tablename);
   IF x.tablename NOT IN ('campaign','resource','review') THEN
     EXECUTE format('CREATE TRIGGER immutable BEFORE UPDATE OR DELETE ON adm.%I
        FOR EACH ROW EXECUTE FUNCTION prv.immutable_row()',x.tablename);
   END IF;
 END LOOP;
END $$;
REVOKE ALL ON ALL TABLES IN SCHEMA adm FROM PUBLIC;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA adm FROM PUBLIC;
GRANT USAGE ON SCHEMA adm TO andromeda_db2_reader,andromeda_db2_editor,andromeda_db2_reviewer,andromeda_db2_importer;
GRANT EXECUTE ON FUNCTION adm.command TO andromeda_db2_editor,andromeda_db2_reviewer,andromeda_db2_importer;
GRANT EXECUTE ON FUNCTION adm.read TO andromeda_db2_reader,andromeda_db2_editor;
