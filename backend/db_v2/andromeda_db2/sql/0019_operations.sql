-- Register a reviewed fact. The decision records the digest of the actual
-- observation, operation, campaign and predecessor, not just a generic approval.
CREATE FUNCTION adm.record(t text,o uuid,k uuid,op text,key text,expected bigint,b jsonb) RETURNS jsonb
LANGUAGE plpgsql SET search_path=pg_catalog,adm,pg_temp AS $$
DECLARE who uuid; prior receipt%ROWTYPE; camp campaign%ROWTYPE; j jsonb; fingerprint text; ans jsonb;
 obs uuid:=(b->>'observation')::uuid; d uuid; ch uuid; v bigint; old bigint; x record;
 parts uuid[]; lo timestamptz; hi timestamptz; names text[]; idx int; h text;
BEGIN
 PERFORM adm.ensure(expected>=0 AND length(btrim(key)) BETWEEN 1 AND 160 AND jsonb_typeof(b)='object'
    AND b-ARRAY['decision','observation']='{}','invalid_command_body');
 who:=adm.authorize(t,CASE WHEN op='incident' THEN 'ingest' ELSE 'decide' END,o,k,op,k::text);
 fingerprint:=adm.hash(jsonb_build_array(k,expected,b));
 PERFORM pg_advisory_xact_lock(hashtextextended(jsonb_build_array(o,who,op,key)::text,0));
 SELECT * INTO prior FROM receipt r WHERE r.org=o AND r.actor=who AND r.op=$4 AND r.command_key=key;
 IF FOUND THEN
   IF prior.digest<>fingerprint THEN RETURN '{"status":"key_conflict"}'; END IF;
   RETURN prior.result;
 END IF;
 SELECT * INTO STRICT camp FROM campaign WHERE id=k AND org=o FOR UPDATE;
 IF expected<>camp.rev THEN RETURN '{"status":"stale"}'; END IF;
 v:=expected+1;
 j:=adm.evidence(o,obs);
 names:=string_to_array(CASE op
   WHEN 'mandate' THEN 'group members agreement threshold valid_until corpus'
   WHEN 'bind' THEN 'channel epoch kind raw target valid_from valid_to predecessor'
   WHEN 'attest' THEN 'channel epoch cutoff deliveries'
   WHEN 'benefit' THEN 'right_id pool basis effect slot points valid_from valid_to'
   WHEN 'order' THEN 'certificate person outcome'
   WHEN 'retain_spend' THEN 'right_id epoch certificate'
   WHEN 'incident' THEN 'channel epoch event'
   WHEN 'transfer_batch' THEN 'steps'
 END,' ');
 PERFORM adm.ensure(j->>'campaign'=k::text AND j->>'operation'=op AND j ?& names AND
    j-ARRAY['operation','campaign']-names='{}','invalid_evidence');
 IF op<>'incident' THEN
   PERFORM adm.approval(o,(b->>'decision')::uuid,who);
   d:=gov.create_decision(t,o,'resolve',ARRAY[k::text,op,fingerprint],'ADM '||op||' / '||key,
      ARRAY[b->>'decision',obs::text],expected::text,adm.hash(j),'adm:'||adm.hash(jsonb_build_array(who,op,key)));
 END IF;
 IF op IN ('mandate','benefit') THEN
   PERFORM adm.ensure(NOT EXISTS(SELECT FROM packet WHERE c=k) AND NOT EXISTS(SELECT FROM seal WHERE c=k),
      'frozen_rules');
 END IF;
 IF op IN ('bind','incident','attest') THEN
   ch:=(j->>'channel')::uuid;
   PERFORM adm.ensure(EXISTS(SELECT FROM channel WHERE c=k AND id=ch AND epoch=(j->>'epoch')::uuid
     AND (op<>'incident' OR sender=who)),'unknown_channel');
 END IF;
 IF op IN ('bind','benefit') THEN
   PERFORM adm.ensure(j->>'valid_from' ~ '(Z|[+-][0-9]{2}:[0-9]{2})$'
     AND j->>'valid_to' ~ '(Z|[+-][0-9]{2}:[0-9]{2})$','ambiguous_time');
   lo:=(j->>'valid_from')::timestamptz; hi:=(j->>'valid_to')::timestamptz;
 END IF;
 IF op NOT IN ('mandate','order','incident','transfer_batch','retain_spend') THEN
   PERFORM adm.ensure(EXISTS(SELECT FROM mandate WHERE c=k),'mandate_required');
 END IF;
 IF op='mandate' THEN
   parts:=ARRAY(SELECT value::uuid FROM jsonb_array_elements_text(j->'members') ORDER BY 1);
   PERFORM adm.ensure(k=ANY(parts) AND cardinality(parts)=(SELECT count(DISTINCT member) FROM unnest(parts) member)
     AND length(btrim(j->>'agreement'))>0 AND jsonb_typeof(j->'threshold')='number'
     AND j->>'valid_until' ~ '(Z|[+-][0-9]{2}:[0-9]{2})$' AND (j->>'valid_until')::timestamptz>clock_timestamp()
     AND (SELECT count(*)=5 AND bool_and(corpus=j->>'corpus' AND expires>=(j->>'valid_until')::timestamptz)
          FROM completeness_proof WHERE c=k),'incomplete_mandate');
   INSERT INTO mandate VALUES(k,(j->>'group')::uuid,parts,j->>'agreement',(j->>'threshold')::int,
     (j->>'valid_until')::timestamptz,j->>'corpus',obs,d);
 ELSIF op='benefit' THEN
   PERFORM adm.ensure(EXISTS(SELECT FROM resource r JOIN rule_exception e ON r.c=e.c
     WHERE r.c=k AND r.id=(j->>'right_id')::uuid AND r.kind='right' AND e.pool=(j->>'pool')::uuid
       AND e.basis=(j->>'basis')::uuid AND e.effect='quota') AND
      (j->'slot'='null' OR EXISTS(SELECT FROM requirement_node WHERE c=k AND pool=(j->>'pool')::uuid
          AND slot=(j->>'slot')::int)),'invalid_right');
   INSERT INTO entitlement VALUES(k,(j->>'right_id')::uuid,(j->>'pool')::uuid,(j->>'basis')::uuid,
      j->>'effect',(j->>'slot')::int,(j->>'points')::int,lo,hi,obs,d);
 ELSIF op='bind' THEN
   old:=(j->>'predecessor')::bigint;
   PERFORM adm.ensure(jsonb_typeof(j->'raw')='string' AND (camp.last_commit IS NULL OR camp.blocked)
      AND (old IS NULL OR EXISTS(SELECT FROM binding z WHERE z.c=k AND z.channel=ch AND z.kind=j->>'kind'
      AND z.external_id=j->>'raw' AND z.version=old AND NOT EXISTS(SELECT FROM binding r WHERE r.c=k AND r.predecessor=old)))
      AND NOT EXISTS(SELECT FROM binding z WHERE z.c=k AND z.channel=ch AND z.kind=j->>'kind'
       AND z.external_id=j->>'raw' AND z.version IS DISTINCT FROM old AND z.valid_from<hi AND lo<z.valid_to
       AND NOT EXISTS(SELECT FROM binding r WHERE r.c=k AND r.predecessor=z.version)),'binding_conflict');
   INSERT INTO binding(c,channel,kind,external_id,version,target,valid_from,valid_to,predecessor,observation,decision)
   VALUES(k,ch,j->>'kind',j->>'raw',v,(j->>'target')::uuid,lo,hi,old,obs,d);
 ELSIF op='attest' THEN
   PERFORM adm.shape(j,'deliveries','seq application event version delivered_at digest');
   idx:=jsonb_array_length(j->'deliveries');
   PERFORM adm.ensure(EXISTS(SELECT FROM seal WHERE c=k AND channel=ch AND last_seq=idx)
     AND EXISTS(SELECT FROM campaign_stage WHERE c=k AND action='apply' AND cutoff=(j->>'cutoff')::timestamptz)
     AND j->>'cutoff' ~ '(Z|[+-][0-9]{2}:[0-9]{2})$','incomplete_manifest');
   h:=adm.hash(j);
   INSERT INTO attestation VALUES(k,ch,idx,h,obs,d);
   FOR x IN SELECT value a,ordinality n FROM jsonb_array_elements(j->'deliveries') WITH ORDINALITY LOOP
     PERFORM adm.ensure((x.a->>'seq')::int=x.n AND x.a->>'delivered_at' ~ '(Z|[+-][0-9]{2}:[0-9]{2})$'
       AND EXISTS(SELECT FROM packet p JOIN prv.observation z ON z.id=p.observation
           JOIN campaign_stage s ON s.c=p.c AND s.action='apply'
         WHERE p.c=k AND p.channel=ch AND p.seq=x.n AND z.raw_value_digest=x.a->>'digest'
          AND (x.a->>'delivered_at')::timestamptz BETWEEN p.occurred_at AND p.received_at
          AND ((x.a->>'delivered_at')::timestamptz<s.cutoff OR s.inclusive AND (x.a->>'delivered_at')::timestamptz=s.cutoff)
          AND adm.resolve_external(k,ch,'application',x.a->>'application',p.occurred_at,v)=p.person
          AND adm.resolve_external(k,ch,'event',x.a->>'event',p.occurred_at,v)=p.event),'untrusted_delivery');
     INSERT INTO delivery VALUES(k,ch,x.n,x.a->>'application',x.a->>'event',x.a->>'version',(x.a->>'delivered_at')::timestamptz);
   END LOOP;
 ELSIF op='incident' THEN
   PERFORM adm.ensure(EXISTS(SELECT FROM seal WHERE c=k AND channel=ch) AND (j->>'event')::uuid IS NOT NULL,
     'not_sealed');
   INSERT INTO incident(c,channel,version,observation,sender) VALUES(k,ch,v,obs,who);
   UPDATE campaign SET blocked=true WHERE id=k;
   UPDATE review SET state='blocked' WHERE c=k AND state='prepared';
 ELSIF op='retain_spend' THEN
   PERFORM adm.ensure(EXISTS(
     SELECT FROM resource r JOIN assignment a ON a.c=r.c AND a.right_id=r.id
       JOIN withdrawal w ON (w.c,w.cert,w.person)=(a.c,a.cert,a.person)
       JOIN movement m ON (m.c,m.resource,m.epoch)=(r.c,r.id,r.epoch)
     WHERE r.c=k AND r.id=(j->>'right_id')::uuid AND r.epoch=(j->>'epoch')::bigint
       AND a.cert=(j->>'certificate')::uuid AND NOT r.reusable AND r.used=1 AND m.delta=1
       AND r.holder=m.person AND m.person=a.person),'invalid_spend');
 ELSIF op='order' THEN
   INSERT INTO order_entry VALUES(k,(j->>'certificate')::uuid,(j->>'person')::uuid,v,j->>'outcome',obs,d);
 ELSIF op='transfer_batch' THEN
   PERFORM adm.ensure(jsonb_array_length(j->'steps')>0 AND NOT camp.blocked
     AND NOT EXISTS(SELECT FROM review WHERE c=k AND state IN ('prepared','blocked')),'invalid_transfer');
   PERFORM FROM resource WHERE c=k ORDER BY id FOR UPDATE;
   FOR x IN SELECT value a,ordinality n FROM jsonb_array_elements(j->'steps') WITH ORDINALITY LOOP
     idx:=(x.a->>'units')::int;
     PERFORM adm.ensure(idx>0 AND x.a-ARRAY['from','to','units','phase']='{}'
       AND jsonb_typeof(x.a->'units')='number' AND (x.a->>'phase')::int=x.n AND
       (SELECT count(DISTINCT fund)=2 AND count(DISTINCT funding)=1 AND count(DISTINCT scope_id)=1
        FROM competition_pool WHERE c=k AND fund IN ((x.a->>'from')::uuid,(x.a->>'to')::uuid)),'invalid_transfer');
     PERFORM adm.move(k,(x.a->>'from')::uuid,0,-idx,key,NULL);
     PERFORM adm.move(k,(x.a->>'to')::uuid,0,idx,key,NULL);
   END LOOP;
 END IF;
 UPDATE review SET state='blocked' WHERE c=k AND state='prepared';
 UPDATE campaign SET rev=v WHERE id=k;
 ans:=jsonb_build_object('status','accepted','revision',v,'command_key',key,'input_digest',fingerprint,
   'observation',obs,'decision',d,'recorded_at',clock_timestamp(),'operation',op,'campaign',k,'manifest',h);
 INSERT INTO receipt(org,actor,op,command_key,c,digest,result) VALUES(o,who,op,key,k,fingerprint,ans);
 RETURN ans;
END $$;
