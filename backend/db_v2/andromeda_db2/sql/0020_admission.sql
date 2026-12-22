CREATE FUNCTION adm.same_person_owner() RETURNS trigger LANGUAGE plpgsql
SET search_path=pg_catalog,pg_temp AS $$
BEGIN
 PERFORM adm.ensure(EXISTS(SELECT FROM adm.person p JOIN adm.person q ON q.org=p.org
   WHERE p.id=NEW.from_id AND q.id=NEW.to_id),'adm_cross_owner_identity');
 RETURN NEW;
END $$;
CREATE TRIGGER adm_redirect_scope BEFORE INSERT ON idn.identity_redirect
 FOR EACH ROW WHEN(NEW.from_kind='adm_person') EXECUTE FUNCTION adm.same_person_owner();

-- Preserve 0018 behavior and allow multiple independent applications only
-- after a campaign starts using the reviewed identity model.
DO $$
DECLARE ddl text:=pg_get_functiondef('adm.readiness18(uuid)'::regprocedure);
 needle text:='IF EXISTS(SELECT FROM leaf WHERE c=k GROUP BY person HAVING count(*)>1)';
BEGIN
 PERFORM adm.ensure(strpos(ddl,needle)>0,'unexpected_legacy_readiness');
 EXECUTE replace(ddl,needle,'IF NOT EXISTS(SELECT FROM application_link WHERE c=k) AND '
   ||substr(needle,4));
END $$;

ALTER FUNCTION adm.readiness(uuid) RENAME TO readiness19;
CREATE FUNCTION adm.readiness(k uuid) RETURNS text LANGUAGE plpgsql STABLE
SET search_path=pg_catalog,adm,pg_temp AS $$
DECLARE state text;
BEGIN
 IF EXISTS(SELECT FROM application_link WHERE c=k) THEN
   IF EXISTS(SELECT FROM campaign WHERE id=k AND blocked) THEN RETURN 'dispute'; END IF;
   IF EXISTS(SELECT FROM application_identity WHERE c=k AND person IS NULL)
     OR EXISTS(SELECT FROM application_identity a JOIN packet p USING(c,event)
        JOIN application_identity parent ON parent.c=a.c AND parent.event=ANY(p.parents)
        WHERE a.c=k AND a.application_id<>parent.application_id)
     OR EXISTS(SELECT FROM application_identity i JOIN leaf l USING(c,event)
        WHERE i.c=k GROUP BY i.application_id HAVING count(*)>1)
     OR EXISTS(SELECT FROM leaf l JOIN preference p USING(c,event) WHERE l.c=k
        GROUP BY l.person,p.pool,p.basis HAVING count(*)>1)
   THEN RETURN 'identity_review'; END IF;
 END IF;
 state:=adm.readiness19(k);
 RETURN state;
END $$;

CREATE FUNCTION adm.identity_input(k uuid) RETURNS jsonb
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
 SELECT jsonb_agg(jsonb_build_object('event',x.event,'application',x.application_id,
   'anchor',x.anchor,'targets',x.targets,'version',x.version,'edges',
   coalesce((SELECT jsonb_agg(to_jsonb(e) ORDER BY e.source,e.target,e.change_id)
     FROM adm.person_edges(a.org,x.anchor,s.cutoff,clock_timestamp()) e),'[]')) ORDER BY x.event)
 FROM adm.application_identity x JOIN adm.campaign a ON a.id=x.c
 JOIN adm.campaign_stage s ON s.c=x.c AND s.action='apply' WHERE x.c=k
$$;

ALTER FUNCTION adm.snapshot(uuid) RENAME TO snapshot19;
CREATE FUNCTION adm.snapshot(k uuid) RETURNS jsonb LANGUAGE sql STABLE
SET search_path=pg_catalog,pg_temp AS $$
 SELECT s.j
   || CASE WHEN ids.j IS NULL THEN '{}'::jsonb ELSE jsonb_build_object('identity',ids.j) END
   || CASE WHEN effects.j IS NULL THEN '{}'::jsonb ELSE jsonb_build_object('bundles',effects.j) END
 FROM (SELECT adm.snapshot19(k) j) s
 CROSS JOIN (SELECT adm.identity_input(k) j) ids
 CROSS JOIN (SELECT jsonb_agg(to_jsonb(b) ORDER BY pool,basis,right_id) j
     FROM adm.benefit_bundle b WHERE b.c=k) effects
$$;

CREATE FUNCTION adm.record20(t text,o uuid,k uuid,op text,cmd_key text,expected bigint,b jsonb)
RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog,adm,pg_temp AS $$
DECLARE who uuid; prior receipt; a campaign; j jsonb; h text; d uuid; ref uuid; obs uuid;
 ans jsonb; v bigint; original_decision uuid;
BEGIN
 PERFORM adm.ensure(expected>=0 AND length(btrim(cmd_key)) BETWEEN 1 AND 160
     AND jsonb_typeof(b)='object' AND b ?& ARRAY['observation','decision']
     AND b-ARRAY['observation','decision']='{}','invalid_command_body');
 who:=adm.authorize(t,'decide',o,k,op,k::text);
 h:=adm.hash(jsonb_build_array(k,expected,b));
 PERFORM pg_advisory_xact_lock(hashtextextended(jsonb_build_array(o,who,op,cmd_key)::text,0));
 SELECT * INTO prior FROM receipt r WHERE r.org=o AND r.actor=who AND r.op=$4 AND r.command_key=cmd_key;
 IF FOUND THEN RETURN CASE WHEN prior.digest=h THEN prior.result ELSE '{"status":"key_conflict"}'::jsonb END; END IF;
 SELECT * INTO STRICT a FROM campaign WHERE id=k AND org=o FOR UPDATE;
 IF a.rev<>expected THEN RETURN '{"status":"stale"}'; END IF;
 obs:=(b->>'observation')::uuid; original_decision:=(b->>'decision')::uuid;
 j:=adm.evidence(o,obs);
 PERFORM adm.approval(o,original_decision,who);
 PERFORM adm.ensure(op='catalog_version' OR (j->>'operation'=op AND j->>'campaign'=k::text),'invalid_evidence');
 v:=a.rev+1;
 d:=gov.create_decision(t,o,'resolve',ARRAY[k::text,op,h],'ADM '||op||' / '||cmd_key,
    ARRAY[original_decision::text,obs::text],expected::text,adm.hash(j),
    'adm:'||adm.hash(jsonb_build_array(who,op,cmd_key)));
 IF op='catalog_version' THEN ref:=adm.register_catalog(a,j,obs,original_decision,v);
 ELSIF op='person' THEN ref:=adm.register_person(a,j,d);
 ELSIF op='application_link' THEN ref:=adm.register_link(a,j,obs,d,v);
 ELSIF op='benefit_bundle' THEN ref:=adm.bundle_effects(a,j,obs,d);
 END IF;
 PERFORM adm.authorize(t,'decide',o,k,op,k::text);
 UPDATE campaign SET rev=v WHERE id=k;
 UPDATE review SET state='blocked' WHERE c=k AND state='prepared';
 ans:=jsonb_build_object('status','accepted','revision',v,'command_key',cmd_key,'input_digest',h,
   'observation',obs,'decision',d,'recorded_at',clock_timestamp(),'operation',op,'campaign',k,'ref',ref);
 INSERT INTO receipt(org,actor,op,command_key,c,digest,result) VALUES(o,who,op,cmd_key,k,h,ans);
 RETURN ans;
END $$;

ALTER FUNCTION adm.command(text,uuid,uuid,text,text,bigint,jsonb) RENAME TO command19;
REVOKE EXECUTE ON FUNCTION adm.command19 FROM andromeda_db2_editor,andromeda_db2_reviewer,andromeda_db2_importer;
CREATE FUNCTION adm.command(t text,o uuid,k uuid,op text,key text,expected bigint,b jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp SET timezone='UTC' SET datestyle='ISO, YMD' AS $$
DECLARE ans jsonb;
BEGIN
 IF op IN ('catalog_version','person','application_link','benefit_bundle') THEN
   RETURN adm.record20(t,o,k,op,key,expected,b);
 END IF;
 IF op='commit' AND EXISTS(SELECT FROM adm.application_link WHERE c=k) THEN
   -- The new snapshot must include a lineage mutation that committed while
   -- this statement waited, even when its recorded_at is after statement start.
   PERFORM adm.authorize(t,'publish',o,k,op,k::text);
   PERFORM pg_advisory_xact_lock_shared(hashtextextended('idn:identity:mutation',0));
   PERFORM idn._check_lineage_snapshot();
 END IF;
 ans:=adm.command19(t,o,k,op,key,expected,b);
 IF op='catalog' AND ans->>'status'='accepted' THEN PERFORM adm.capture_catalog(k); END IF;
 RETURN ans;
END $$;

-- Existing answer shapes are retained. The complete historical catalog is a
-- separate task requiring publish access.
ALTER FUNCTION adm.answer(text,uuid,uuid,text,uuid,uuid,date,timestamptz) RENAME TO answer19;
REVOKE EXECUTE ON FUNCTION adm.answer19 FROM andromeda_db2_editor,andromeda_db2_reader;
CREATE FUNCTION adm.answer(t text,o uuid,k uuid,task text,ref uuid,release_ref uuid,valid_on date,known_at timestamptz)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path=pg_catalog,pg_temp SET timezone='UTC' SET datestyle='ISO, YMD' AS $$
BEGIN
 IF task='catalog' THEN
   PERFORM adm.ensure(ref IS NULL,'invalid_catalog_slice');
   RETURN adm.catalog_at(t,o,k,task,ref,release_ref,valid_on,known_at);
 ELSIF task IN ('deadline','tuition') AND valid_on IS NOT NULL THEN
   RETURN adm.catalog_at(t,o,k,task,ref,release_ref,valid_on,known_at);
 END IF;
 RETURN adm.answer19(t,o,k,task,ref,release_ref,valid_on,known_at);
END $$;

ALTER FUNCTION adm.read(text,uuid,uuid,text,uuid) RENAME TO read19;
REVOKE EXECUTE ON FUNCTION adm.read19 FROM andromeda_db2_editor,andromeda_db2_reader;
CREATE FUNCTION adm.read(t text,o uuid,k uuid,task text,ref uuid DEFAULT NULL) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp SET timezone='UTC' SET datestyle='ISO, YMD' AS $$
DECLARE current_identity jsonb;
BEGIN
 IF task IN ('public','allocation') THEN
   PERFORM adm.authorize(t,CASE WHEN task='public' THEN 'read' ELSE 'publish' END,o,k,task,k::text);
   current_identity:=adm.identity_input(k);
   IF current_identity IS NOT NULL AND NOT EXISTS(SELECT FROM adm.campaign a JOIN adm.certificate z
       ON (z.c,z.id)=(a.id,a.last_commit) WHERE a.id=k AND a.org=o AND z.snapshot->'identity'=current_identity)
   THEN RETURN CASE WHEN task='public' THEN '{"status":"withheld"}'::jsonb
       ELSE '{"status":"stale","reason":"identity_review"}'::jsonb END; END IF;
 END IF;
 RETURN adm.read19(t,o,k,task,ref);
END $$;

REVOKE ALL ON ALL TABLES IN SCHEMA adm FROM PUBLIC;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA adm FROM PUBLIC;
GRANT EXECUTE ON FUNCTION adm.command TO andromeda_db2_editor,andromeda_db2_reviewer,andromeda_db2_importer;
GRANT EXECUTE ON FUNCTION adm.read,adm.answer TO andromeda_db2_editor,andromeda_db2_reader;
GRANT EXECUTE ON FUNCTION adm.identity_at TO andromeda_db2_editor;
