CREATE TABLE adm.person (
 id uuid PRIMARY KEY, org uuid NOT NULL REFERENCES core.organization(id),
 kind text NOT NULL DEFAULT 'adm_person' CHECK(kind='adm_person'),
 decision uuid NOT NULL REFERENCES gov.editorial_decision(id),
 FOREIGN KEY(kind,id) REFERENCES idn.identity(entity_kind,entity_id)
);
CREATE TABLE adm.application_link (
 c uuid REFERENCES adm.campaign, event uuid, version bigint,
 application_id uuid NOT NULL, person_id uuid NOT NULL REFERENCES adm.person,
 valid_from timestamptz NOT NULL, valid_to timestamptz NOT NULL,
 recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 observation uuid NOT NULL REFERENCES prv.observation(id),
 decision uuid NOT NULL REFERENCES gov.editorial_decision(id),
 PRIMARY KEY(c,event,version), FOREIGN KEY(c,event) REFERENCES adm.application(c,event),
 CHECK(version>0 AND isfinite(valid_from) AND isfinite(valid_to) AND valid_from<valid_to)
);
SELECT ext._protect('adm.person');
SELECT ext._protect('adm.application_link');

-- IDN keeps the generic registry and lineage. ADM supplies the owning scope
-- of its private pseudonyms and never exposes them through the public SDK.
CREATE OR REPLACE FUNCTION ext._module(kind text) RETURNS text
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
 SELECT CASE WHEN $1='adm_person' THEN 'admission'
   WHEN left($1,4)='ext_' THEN (SELECT t.channel FROM ext.domain_type t WHERE t.kind=$1)
   ELSE 'academic' END
$$;
CREATE OR REPLACE FUNCTION ext.owner_orgs(p_kind text,p_entity_id uuid) RETURNS uuid[]
LANGUAGE plpgsql STABLE SET search_path=pg_catalog,pg_temp AS $$
BEGIN
 IF p_kind='adm_person' THEN RETURN ARRAY(SELECT org FROM adm.person WHERE id=p_entity_id); END IF;
 IF left(p_kind,4)<>'ext_' THEN RETURN prv.canonical_owner_orgs(p_kind,p_entity_id); END IF;
 RETURN ARRAY(SELECT DISTINCT owner_id FROM ext.revision r,
      LATERAL unnest(r.owners) owner_id WHERE r.kind=p_kind AND r.entity_id=p_entity_id ORDER BY owner_id);
END $$;

CREATE FUNCTION adm.own_split_person() RETURNS trigger LANGUAGE plpgsql
SET search_path=pg_catalog,pg_temp AS $$
BEGIN
 INSERT INTO adm.person(id,org,decision)
 SELECT NEW.entity_id,c.organization_id,c.decision_id
 FROM idn.identity_change c WHERE c.id=NEW.change_id AND c.change_kind='split';
 RETURN NEW;
END $$;
CREATE TRIGGER adm_split_target AFTER INSERT ON idn.identity_change_target
 FOR EACH ROW WHEN(NEW.entity_kind='adm_person') EXECUTE FUNCTION adm.own_split_person();

-- The reverse operation's recorded time closes the original edge in the
-- knowledge dimension. Current IDN status alone would erase old answers.
CREATE FUNCTION adm.person_edges(o uuid,anchor uuid,v timestamptz,k timestamptz)
RETURNS TABLE(source uuid,target uuid,kind text,change_id uuid)
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
 WITH RECURSIVE graph AS (
   SELECT r.from_id,r.to_id,r.relation_kind,r.change_id
   FROM idn.identity_redirect r JOIN idn.identity_change c ON c.id=r.change_id
   JOIN adm.person p ON p.id=r.from_id AND p.org=o
   JOIN adm.person q ON q.id=r.to_id AND q.org=o
   LEFT JOIN idn.identity_change u ON u.id=c.reverted_by_change_id
   WHERE r.from_kind='adm_person' AND r.to_kind=r.from_kind AND c.organization_id=o
     AND c.recorded_at<=k AND r.valid_from<=v
     AND (r.valid_to IS NULL OR v<r.valid_to OR u.recorded_at>k)
 ), path(id) AS (
   SELECT anchor
   UNION
   SELECT e.to_id FROM path p JOIN graph e ON e.from_id=p.id
 )
 SELECT g.from_id,g.to_id,g.relation_kind,g.change_id FROM graph g JOIN path p ON p.id=g.from_id
$$;

CREATE FUNCTION adm.person_targets(o uuid,anchor uuid,v timestamptz,k timestamptz)
RETURNS uuid[] LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
 WITH edges AS MATERIALIZED (SELECT * FROM adm.person_edges(o,anchor,v,k)), nodes AS (
   SELECT p.id FROM adm.person p JOIN idn.identity i ON i.entity_id=p.id AND i.entity_kind=p.kind
   JOIN gov.editorial_decision d ON d.id=p.decision
   WHERE p.id=anchor AND p.org=o AND greatest(i.created_at,d.recorded_at)<=k
   UNION SELECT target FROM edges
 )
 SELECT ARRAY(SELECT n.id FROM nodes n WHERE NOT EXISTS(SELECT FROM edges e WHERE e.source=n.id) ORDER BY 1)
$$;

CREATE FUNCTION adm.application_at(k uuid,e uuid,v timestamptz,known_at timestamptz)
RETURNS adm.application_link LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
 SELECT x FROM adm.application_link x
 WHERE x.c=k AND x.event=e AND x.valid_from<=v AND v<x.valid_to AND x.recorded_at<=known_at
 ORDER BY x.version DESC LIMIT 1
$$;

CREATE FUNCTION adm.identity_at(t text,o uuid,k uuid,e uuid,v timestamptz,known_at timestamptz)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path=pg_catalog,pg_temp SET timezone='UTC' AS $$
DECLARE x adm.application_link; targets uuid[]; branched boolean;
BEGIN
 PERFORM adm.authorize(t,'publish',o,k,'identity_history',k::text);
 PERFORM adm.ensure(EXISTS(SELECT FROM adm.campaign WHERE id=k AND org=o),'missing_scope');
 PERFORM adm.ensure(isfinite(v) AND isfinite(known_at) AND known_at<=clock_timestamp(),'invalid_identity_slice');
 x:=adm.application_at(k,e,v,known_at);
 targets:=adm.person_targets(o,x.person_id,v,known_at);
 branched:=EXISTS(SELECT FROM adm.person_edges(o,x.person_id,v,known_at) g
    GROUP BY g.source HAVING count(DISTINCT g.target)>1);
 PERFORM adm.authorize(t,'publish',o,k,'identity_history',k::text);
 RETURN jsonb_build_object('status',CASE WHEN branched THEN 'identity_review'
     WHEN cardinality(targets)=0 THEN 'unknown' WHEN cardinality(targets)=1 THEN 'ready'
     ELSE 'identity_review' END,'application',x.application_id,
     'person',CASE WHEN cardinality(targets)=1 AND NOT branched THEN targets[1] END,'targets',targets,
     'version',x.version,'decision',x.decision,'V',v,'K',known_at);
END $$;

-- Existing campaigns keep the 0019 model until the first approved link.
CREATE VIEW adm.application_identity WITH (security_invoker=true) AS
 SELECT a.c,a.event,x.application_id,x.person_id anchor,x.version,p.ids targets,
        CASE WHEN cardinality(p.ids)=1 AND NOT EXISTS(
          SELECT FROM adm.person_edges(c.org,x.person_id,s.cutoff,clock_timestamp()) g
          GROUP BY g.source HAVING count(DISTINCT g.target)>1
        ) THEN p.ids[1] END person
 FROM adm.application a JOIN adm.campaign c ON c.id=a.c
 JOIN adm.campaign_stage s ON s.c=c.id AND s.action='apply'
 LEFT JOIN LATERAL adm.application_at(a.c,a.event,s.cutoff,clock_timestamp()) x ON true
 CROSS JOIN LATERAL (SELECT adm.person_targets(c.org,x.person_id,s.cutoff,clock_timestamp()) ids) p
 WHERE EXISTS(SELECT FROM adm.application_link z WHERE z.c=a.c);

CREATE OR REPLACE VIEW adm.effective_packet WITH (security_invoker=true) AS
 SELECT p.c,p.channel,p.seq,p.event,p.parents,p.person original_person,
    CASE WHEN i.c IS NOT NULL THEN i.person WHEN d.seq IS NULL THEN p.person
      ELSE adm.resolve_external(p.c,p.channel,'application',d.external_application,p.occurred_at,z.rev) END person
 FROM adm.packet p JOIN adm.campaign z ON z.id=p.c LEFT JOIN adm.delivery d USING(c,channel,seq)
 LEFT JOIN adm.application_identity i ON (i.c,i.event)=(p.c,p.event);

CREATE FUNCTION adm.register_person(a adm.campaign,j jsonb,d uuid) RETURNS uuid
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
DECLARE person_id uuid:=(j->>'person')::uuid;
BEGIN
 PERFORM adm.ensure(j-ARRAY['campaign','operation','person']='{}' AND person_id IS NOT NULL,'invalid_person');
 INSERT INTO idn.identity(entity_kind,entity_id) VALUES('adm_person',person_id);
 INSERT INTO adm.person(id,org,decision) VALUES(person_id,a.org,d);
 RETURN person_id;
END $$;

CREATE FUNCTION adm.register_link(a adm.campaign,j jsonb,obs uuid,d uuid,next_rev bigint) RETURNS uuid
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
DECLARE e uuid:=(j->>'event')::uuid; app uuid:=(j->>'application')::uuid;
 p uuid:=(j->>'person')::uuid; valid_start timestamptz; valid_end timestamptz;
 previous adm.application_link;
BEGIN
 PERFORM adm.ensure(j-ARRAY['campaign','operation','event','application','person',
  'valid_from','valid_to','predecessor']='{}' AND j ? 'predecessor'
  AND j->>'valid_from' ~ '(Z|[+-][0-9]{2}:[0-9]{2})$'
  AND j->>'valid_to' ~ '(Z|[+-][0-9]{2}:[0-9]{2})$'
  AND (a.last_commit IS NULL OR a.blocked)
  AND EXISTS(SELECT FROM adm.mandate m WHERE m.c=a.id AND cardinality(m.members)=1)
  AND EXISTS(SELECT FROM adm.person x WHERE x.id=p AND x.org=a.org),'identity_scope_mismatch');
 valid_start:=(j->>'valid_from')::timestamptz; valid_end:=(j->>'valid_to')::timestamptz;
 SELECT * INTO previous FROM adm.application_link WHERE c=a.id AND event=e ORDER BY version DESC LIMIT 1;
 PERFORM adm.ensure(previous.version IS NOT DISTINCT FROM (j->>'predecessor')::bigint
   AND (previous.application_id IS NULL OR previous.application_id=app),'identity_version_conflict');
 INSERT INTO adm.application_link(c,event,version,application_id,person_id,valid_from,valid_to,observation,decision)
 VALUES(a.id,e,next_rev,app,p,valid_start,valid_end,obs,d);
 RETURN app;
END $$;
