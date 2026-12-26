-- The public card is a projection, never a second curriculum or an admissions engine.
-- The input envelope is retained separately from the normalized, publishable records.
CREATE SCHEMA portal;
REVOKE ALL ON SCHEMA portal FROM PUBLIC;

CREATE TABLE portal.delivery (
    id uuid PRIMARY KEY,
    organization_id uuid NOT NULL REFERENCES core.organization(id),
    actor_id uuid NOT NULL REFERENCES gov.actor(id),
    fingerprint text NOT NULL CHECK (fingerprint ~ '^[0-9a-f]{64}$'),
    payload jsonb NOT NULL,
    issue text,
    received_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    UNIQUE (organization_id,id)
);
CREATE TABLE portal.review (
    delivery_id uuid PRIMARY KEY REFERENCES portal.delivery(id),
    decision_id uuid NOT NULL UNIQUE REFERENCES gov.editorial_decision(id)
);
CREATE TABLE portal.source (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id uuid NOT NULL REFERENCES core.organization(id),
    source_key text NOT NULL CHECK (length(btrim(source_key)) BETWEEN 1 AND 200),
    origin text NOT NULL CHECK (origin ~ '^https?://[^/@[:space:]]+(/[^[:space:]]*)?$'),
    sha256 text NOT NULL CHECK (sha256 ~ '^[0-9a-f]{64}$'),
    observed_at timestamptz NOT NULL CHECK (isfinite(observed_at)),
    UNIQUE (organization_id,id),
    UNIQUE (organization_id,source_key,sha256,observed_at)
);
CREATE TABLE portal.institution (
    organization_id uuid PRIMARY KEY REFERENCES core.organization(id),
    slug text NOT NULL UNIQUE CHECK (slug ~ '^[a-z0-9_-]{1,60}$')
);
CREATE TABLE portal.card (
    delivery_id uuid NOT NULL,
    organization_id uuid NOT NULL REFERENCES portal.institution(organization_id),
    card_key text NOT NULL CHECK (card_key ~ '^[a-zA-Z0-9_-]{1,160}$'),
    program_key text NOT NULL CHECK (program_key ~ '^[a-zA-Z0-9_-]{1,160}$'),
    university text NOT NULL CHECK (length(btrim(university)) BETWEEN 1 AND 320),
    code text NOT NULL CHECK (length(btrim(code)) BETWEEN 1 AND 80),
    title text NOT NULL CHECK (length(btrim(title)) BETWEEN 1 AND 520),
    campus text CHECK (length(btrim(campus)) BETWEEN 1 AND 320),
    level_code text NOT NULL CHECK (length(btrim(level_code)) BETWEEN 1 AND 60),
    direction text NOT NULL CHECK (length(btrim(direction)) BETWEEN 1 AND 520),
    cohort integer CHECK (cohort BETWEEN 1900 AND 2300),
    coverage text NOT NULL CHECK (coverage IN ('parsed','catalog','outline','excerpt')),
    source_id uuid NOT NULL,
    locator text NOT NULL CHECK (length(btrim(locator)) BETWEEN 1 AND 500),
    program_version_id uuid NOT NULL REFERENCES prg.program_version(version_id),
    direction_version_id uuid NOT NULL REFERENCES prg.direction_version(version_id),
    implementation_version_id uuid REFERENCES prg.implementation_version(version_id),
    edition_id uuid,
    curriculum_release uuid,
    PRIMARY KEY (delivery_id,card_key),
    FOREIGN KEY (organization_id,delivery_id) REFERENCES portal.delivery(organization_id,id),
    FOREIGN KEY (organization_id,source_id) REFERENCES portal.source(organization_id,id),
    FOREIGN KEY (organization_id,edition_id) REFERENCES cur.edition(organization_id,id),
    FOREIGN KEY (organization_id,curriculum_release) REFERENCES cur.release(organization_id,id),
    CHECK ((coverage IN ('parsed','excerpt')) = (edition_id IS NOT NULL)),
    CHECK ((edition_id IS NULL) = (curriculum_release IS NULL)),
    CHECK ((implementation_version_id IS NULL) = (cohort IS NULL)),
    CHECK (cohort IS NOT NULL OR coverage='outline')
);
CREATE INDEX portal_by_org ON portal.card(organization_id,cohort);
CREATE TABLE portal.admission (
    delivery_id uuid NOT NULL,
    card_key text NOT NULL,
    ordinal integer NOT NULL CHECK (ordinal > 0),
    organization_id uuid NOT NULL,
    campaign_year integer NOT NULL CHECK (campaign_year BETWEEN 1900 AND 2300),
    statement text NOT NULL CHECK (length(btrim(statement)) BETWEEN 1 AND 2000),
    source_id uuid NOT NULL,
    locator text NOT NULL CHECK (length(btrim(locator)) BETWEEN 1 AND 500),
    PRIMARY KEY (delivery_id,card_key,ordinal),
    FOREIGN KEY (organization_id,delivery_id) REFERENCES portal.delivery(organization_id,id),
    FOREIGN KEY (delivery_id,card_key) REFERENCES portal.card(delivery_id,card_key),
    FOREIGN KEY (organization_id,source_id) REFERENCES portal.source(organization_id,id)
);

-- A release is an immutable ordered delta over its predecessor. The head and the
-- current index are the only mutable rows. Old releases never use that index.
CREATE TABLE portal.release (
    revision bigint PRIMARY KEY CHECK (revision>0),
    id uuid NOT NULL UNIQUE DEFAULT gen_random_uuid(),
    previous_id uuid UNIQUE REFERENCES portal.release(id),
    organization_id uuid NOT NULL REFERENCES portal.institution(organization_id),
    command_id uuid NOT NULL UNIQUE,
    actor_id uuid NOT NULL REFERENCES gov.actor(id),
    action text NOT NULL CHECK (action IN ('install','publish','revoke','rollback')),
    delivery_id uuid UNIQUE REFERENCES portal.review(delivery_id),
    decision_id uuid NOT NULL REFERENCES gov.editorial_decision(id),
    fingerprint text NOT NULL CHECK (fingerprint ~ '^[0-9a-f]{64}$'),
    manifest_sha256 text NOT NULL CHECK (manifest_sha256 ~ '^[0-9a-f]{64}$'),
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    CHECK ((action='install')=(delivery_id IS NOT NULL)),
    CHECK ((revision=1)=(previous_id IS NULL))
);
CREATE TABLE portal.head (
    singleton boolean PRIMARY KEY CHECK (singleton),
    revision bigint REFERENCES portal.release(revision)
);
INSERT INTO portal.head VALUES (true,NULL);
CREATE TABLE portal.delta (
    revision bigint NOT NULL REFERENCES portal.release(revision),
    card_key text NOT NULL,
    delivery_id uuid NOT NULL,
    withdrawn boolean NOT NULL,
    note text CHECK (length(btrim(note)) BETWEEN 1 AND 500),
    locator text CHECK (length(btrim(locator)) BETWEEN 1 AND 240),
    decision_id uuid NOT NULL REFERENCES gov.editorial_decision(id),
    PRIMARY KEY (card_key,revision),
    FOREIGN KEY (delivery_id,card_key) REFERENCES portal.card(delivery_id,card_key),
    CHECK ((note IS NULL)=(locator IS NULL))
);
CREATE TABLE portal.current_card (
    card_key text PRIMARY KEY,
    revision bigint NOT NULL,
    FOREIGN KEY (card_key,revision) REFERENCES portal.delta(card_key,revision)
);
CREATE TABLE portal.outbox (
    release_id uuid PRIMARY KEY REFERENCES portal.release(id),
    event_type text NOT NULL CHECK (event_type IN ('install','publish','revoke','rollback')),
    created_at timestamptz NOT NULL DEFAULT clock_timestamp()
);

CREATE FUNCTION portal.authorize(t text, op text, o uuid, object_key text, rel text, status text)
RETURNS uuid LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
DECLARE lease bigint;
BEGIN
    lease := gov.capture_lease(t,o);
    PERFORM gov.emit_gate(t,lease,op,o,'portal','catalog',object_key,rel,status);
    RETURN gov.require_permission(t,op,o,'portal','catalog',object_key,rel,status);
END $$;

CREATE FUNCTION portal.source_ref(o uuid, src jsonb) RETURNS uuid
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
DECLARE ref uuid;
BEGIN
    PERFORM cur.check(jsonb_typeof(src)='object' AND
        src - ARRAY['id','sha256','observed_at','url','locator'] = '{}'::jsonb AND
        (src->>'observed_at') ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.]+(Z|[+-][0-9]{2}:[0-9]{2})$'
        AND NOT EXISTS (SELECT FROM jsonb_each(src) WHERE jsonb_typeof(value)<>'string'),
        'source_fields');
    INSERT INTO portal.source(organization_id,source_key,origin,sha256,observed_at)
        VALUES(o,src->>'id',src->>'url',src->>'sha256',(src->>'observed_at')::timestamptz)
    ON CONFLICT DO NOTHING;
    SELECT id INTO ref FROM portal.source WHERE organization_id=o AND source_key=src->>'id'

        AND origin=src->>'url' AND sha256=src->>'sha256' AND observed_at=(src->>'observed_at')::timestamptz;
    PERFORM cur.check(ref IS NOT NULL,'source_origin_conflict');
    RETURN ref;
END $$;

CREATE FUNCTION portal.card_guard() RETURNS trigger
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    PERFORM cur.check(EXISTS(
        SELECT FROM prg.program_version p JOIN prg.program pr ON pr.id=p.entity_id
        JOIN prg.direction_version d ON d.entity_id=pr.direction_id
        WHERE p.organization_id=NEW.organization_id AND d.organization_id=NEW.organization_id
          AND p.version_id=NEW.program_version_id AND d.version_id=NEW.direction_version_id
          AND d.official_code=NEW.code AND d.level_code=NEW.level_code AND d.name=NEW.direction
          AND p.name=NEW.title AND p.status='active' AND d.status='active'
          AND NOT EXISTS (SELECT FROM prg.program_version newer WHERE newer.supersedes_version_id=p.version_id)
          AND NOT EXISTS (SELECT FROM prg.direction_version newer WHERE newer.supersedes_version_id=d.version_id)
    ), 'academic_scope');
    IF NEW.cohort IS NOT NULL THEN
        PERFORM cur.check(EXISTS(
            SELECT FROM prg.implementation_version v
            JOIN prg.program_version p ON p.entity_id=v.program_id AND p.organization_id=v.organization_id
            WHERE v.version_id=NEW.implementation_version_id AND v.organization_id=NEW.organization_id
              AND v.admission_year=NEW.cohort AND p.version_id=NEW.program_version_id
              AND NOT EXISTS (SELECT FROM prg.implementation_version newer WHERE newer.supersedes_version_id=v.version_id)
        ), 'academic_scope');
    END IF;
    IF NEW.edition_id IS NOT NULL THEN
        PERFORM cur.check(EXISTS(
            SELECT FROM cur.edition e JOIN cur.document d ON (d.organization_id,d.id)=(e.organization_id,e.document_id)
            JOIN cur.release r ON (r.organization_id,r.id)=(NEW.organization_id,NEW.curriculum_release)
            JOIN portal.source s ON (s.organization_id,s.id)=(NEW.organization_id,NEW.source_id)
            WHERE e.id=NEW.edition_id AND e.organization_id=NEW.organization_id
              AND e.cohort=NEW.cohort AND e.plan_key=NEW.program_key||':plan'
              AND e.implementation_version_id=NEW.implementation_version_id
              AND d.source_key=s.source_key AND d.origin=s.origin AND d.observed_at=s.observed_at
              AND ((NEW.coverage='parsed' AND d.sha256=s.sha256 AND e.coverage='parsed')
                OR (NEW.coverage='excerpt' AND d.media_type='application/json' AND e.coverage='outline'
                    AND convert_from(d.payload,'UTF8')::jsonb->>'upstream_sha256'=s.sha256))
              AND e.at_revision<=r.revision AND cur.has_current_document(e.organization_id,e.document_id,r.revision)
              AND NOT EXISTS(SELECT FROM cur.edition n WHERE n.organization_id=e.organization_id
                    AND n.plan_key=e.plan_key AND n.cohort=e.cohort AND n.at_revision BETWEEN e.at_revision+1 AND r.revision)
        ), 'curriculum_scope');
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER card_scope BEFORE INSERT ON portal.card FOR EACH ROW EXECUTE FUNCTION portal.card_guard();


CREATE FUNCTION portal.stage(t text, o uuid, batch uuid, items jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    actor uuid; row_input jsonb; adm jsonb; n integer;
    fingerprint_input text := cur.hash(items); fault text; prior portal.delivery;
BEGIN
    actor := portal.authorize(t,'ingest',o,'batch','staging','draft');
    PERFORM cur.check(items IS NOT NULL AND batch IS NOT NULL,'invalid_delivery');
    PERFORM pg_advisory_xact_lock(hashtextextended('portal:delivery:'||batch::text,0));
    SELECT * INTO prior FROM portal.delivery WHERE id=batch;
    IF FOUND THEN
        IF (prior.organization_id,prior.actor_id,prior.fingerprint) IS DISTINCT FROM (o,actor,fingerprint_input)
        THEN RAISE EXCEPTION 'delivery_conflict' USING ERRCODE='23505'; END IF;
        RETURN jsonb_build_object('id',batch,'replayed',true,'issue',prior.issue,'sha256',prior.fingerprint);
    END IF;
    BEGIN
        INSERT INTO portal.delivery (id,organization_id,actor_id,fingerprint,payload)
            VALUES(batch,o,actor,fingerprint_input,items);
        PERFORM cur.check(jsonb_typeof(items)='array' AND jsonb_array_length(items)>0,'empty_batch');
        FOR row_input IN SELECT value FROM jsonb_array_elements(items) LOOP
            PERFORM cur.check(jsonb_typeof(row_input)='object' AND
                row_input - ARRAY['id','organization','university','program','name','code','campus','level',
                    'direction','cohort','coverage','source','admission','implementation_version_id',
                    'edition_id','curriculum_release','program_version_id','direction_version_id'] = '{}'::jsonb AND
                NOT EXISTS (SELECT FROM jsonb_each(row_input) WHERE
                    key NOT IN ('cohort','source','admission') AND jsonb_typeof(value)<>'string'
                    AND NOT (value='null'::jsonb AND key IN ('campus','implementation_version_id','edition_id','curriculum_release'))) AND
                ((row_input->'cohort'='null'::jsonb) OR
                 (jsonb_typeof(row_input->'cohort')='number' AND row_input->>'cohort' ~ '^[0-9]{4}$')) AND
                jsonb_typeof(row_input->'admission')='array','invalid_card');
            INSERT INTO portal.institution VALUES(o,row_input->>'organization') ON CONFLICT DO NOTHING;
            PERFORM cur.check(EXISTS(SELECT FROM portal.institution WHERE organization_id=o AND slug=row_input->>'organization'),
                              'owner_conflict');
            INSERT INTO portal.card VALUES(
                batch,o,row_input->>'id',row_input->>'program',row_input->>'university',row_input->>'code',
                row_input->>'name',row_input->>'campus',row_input->>'level',row_input->>'direction',
                (row_input->>'cohort')::integer,row_input->>'coverage',portal.source_ref(o,row_input->'source'),
                row_input#>>'{source,locator}',(row_input->>'program_version_id')::uuid,
                (row_input->>'direction_version_id')::uuid,(row_input->>'implementation_version_id')::uuid,
                (row_input->>'edition_id')::uuid,(row_input->>'curriculum_release')::uuid);
            n := 0;
            FOR adm IN SELECT value FROM jsonb_array_elements(row_input->'admission') LOOP
                PERFORM cur.check(jsonb_typeof(adm)='object' AND adm-ARRAY['year','statement','source']='{}'::jsonb
                    AND jsonb_typeof(adm->'year')='number' AND adm->>'year'=row_input->>'cohort'
                    AND jsonb_typeof(adm->'statement')='string','campaign_scope');
                n:=n+1;
                INSERT INTO portal.admission VALUES(batch,row_input->>'id',n,o,(adm->>'year')::integer,
                    adm->>'statement',portal.source_ref(o,adm->'source'),adm#>>'{source,locator}');
            END LOOP;
        END LOOP;
    EXCEPTION WHEN data_exception OR integrity_constraint_violation THEN
        fault := CASE WHEN SQLSTATE='22023' AND SQLERRM IN
           ('invalid_card','owner_conflict','campaign_scope','curriculum_scope','source_fields',
            'source_origin_conflict','academic_scope','empty_batch') THEN SQLERRM ELSE 'invalid_input_'||SQLSTATE END;
        INSERT INTO portal.delivery(id,organization_id,actor_id,fingerprint,payload,issue)
            VALUES(batch,o,actor,fingerprint_input,items,fault);
    END;
    RETURN jsonb_build_object('id',batch,'replayed',false,'issue',fault,'sha256',fingerprint_input);
END $$;

CREATE FUNCTION portal.review_delivery(t text, o uuid, batch uuid, fingerprint_input text, rationale text)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE actor uuid; decision uuid; prior gov.editorial_decision;
BEGIN
    actor := portal.authorize(t,'decide',o,'batch','staging','draft');
    PERFORM pg_advisory_xact_lock(hashtextextended('portal:delivery:'||batch::text,0));
    PERFORM cur.check(EXISTS(SELECT FROM portal.delivery WHERE organization_id=o AND id=batch AND issue IS NULL
        AND fingerprint=fingerprint_input AND actor_id<>actor), 'invalid_delivery_review');
    SELECT d.* INTO prior FROM portal.review r JOIN gov.editorial_decision d ON d.id=r.decision_id
        WHERE r.delivery_id=batch;
    IF FOUND THEN
        IF (prior.actor_id,prior.rationale) IS DISTINCT FROM (actor,rationale)
        THEN RAISE EXCEPTION 'review_conflict' USING ERRCODE='23505'; END IF;

        RETURN prior.id;
    END IF;
    INSERT INTO gov.editorial_decision(organization_id,decision_kind,actor_id,rationale,target_refs,evidence_refs)
        VALUES(o,'accept',actor,rationale,ARRAY[batch::text],ARRAY[fingerprint_input]) RETURNING id INTO decision;
    INSERT INTO portal.review VALUES(batch,decision);
    RETURN decision;
END $$;

-- Freshness is checked under a lock shared with every supported curriculum mutation.
CREATE FUNCTION portal.lock_curriculum(o uuid, expected uuid) RETURNS void
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    IF expected IS NULL THEN RETURN; END IF;
    PERFORM FROM cur.head h JOIN cur.release r ON (r.organization_id,r.id)=(h.organization_id,h.active_release)
        WHERE h.organization_id=o AND r.id=expected AND h.revision=r.revision FOR SHARE OF h;
    IF NOT FOUND THEN RAISE EXCEPTION 'stale_curriculum' USING ERRCODE='P0001'; END IF;
END $$;

CREATE FUNCTION portal.receipt(r portal.release, card_id text, replayed boolean) RETURNS jsonb
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
    SELECT jsonb_build_object('release_id',r.id,'id',card_id,'action',r.action,
                              'replayed',replayed,'manifest_sha256',r.manifest_sha256,
                              'source',(SELECT jsonb_build_object('sha256',s.sha256) FROM portal.delta d
                               JOIN portal.card c USING(card_key,delivery_id)
                               JOIN portal.source s ON s.id=c.source_id
                               WHERE d.revision=r.revision AND d.card_key=card_id))
$$;

-- An editorial request changes only the locator and public clarification. A new
-- document, term or condition must pass through ingestion and separate review.
CREATE FUNCTION portal.activate(t text, o uuid, expected uuid, command_key uuid, op text,
                                batch uuid, card_id text, correction jsonb, restore_from uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    actor uuid; top_release portal.release; existing portal.release; next_release portal.release;
    base bigint; n bigint; fingerprint_input text; doc_hash text; decision uuid; old portal.delta;
    c portal.card; chosen portal.delta; item record; proof text;
BEGIN
    PERFORM cur.check(op IN ('install','publish','revoke','rollback') AND command_key IS NOT NULL
       AND ((op='install')=(batch IS NOT NULL)) AND ((op='install')=(card_id IS NULL))
       AND ((op='publish')=(correction IS NOT NULL)) AND ((op='rollback')=(restore_from IS NOT NULL)),
       'invalid_operation');
    SELECT revision INTO base FROM portal.head WHERE singleton FOR UPDATE;
    SELECT * INTO top_release FROM portal.release WHERE revision=base;
    IF op<>'install' THEN
        SELECT d.* INTO old FROM portal.current_card a JOIN portal.delta d USING(card_key,revision)
            WHERE a.card_key=card_id;
        IF NOT FOUND THEN RAISE EXCEPTION 'unknown_program' USING ERRCODE='P0002'; END IF;
        SELECT * INTO STRICT c FROM portal.card WHERE (delivery_id,card_key)=(old.delivery_id,card_id);
        o := c.organization_id;
    END IF;
    actor := portal.authorize(t,'publish',o,coalesce(card_id,'batch'),coalesce(expected::text,'initial'),'canonical');
    fingerprint_input := cur.hash(jsonb_build_array(o,actor,expected,op,batch,card_id,correction,restore_from));
    SELECT * INTO existing FROM portal.release WHERE command_id=command_key;
    IF FOUND THEN
        IF existing.fingerprint IS DISTINCT FROM fingerprint_input
        THEN RAISE EXCEPTION 'command_conflict' USING ERRCODE='23505'; END IF;
        RETURN portal.receipt(existing,card_id,true);
    END IF;
    IF top_release.id IS DISTINCT FROM expected THEN RAISE EXCEPTION 'stale_release' USING ERRCODE='P0001'; END IF;
    n:=coalesce(base,0)+1;
    IF op='install' THEN
        IF EXISTS(SELECT FROM portal.release WHERE delivery_id=batch) THEN
            RAISE EXCEPTION 'already_installed' USING ERRCODE='23505';
        END IF;
        SELECT r.decision_id,d.fingerprint INTO decision,proof
          FROM portal.review r JOIN portal.delivery d ON d.id=r.delivery_id
          JOIN gov.editorial_decision g ON g.id=r.decision_id
          WHERE d.id=batch AND d.organization_id=o AND d.issue IS NULL AND g.status='effective'
            AND g.actor_id<>actor AND g.organization_id=o AND d.actor_id<>actor;
        PERFORM cur.check(decision IS NOT NULL AND EXISTS(SELECT FROM portal.card WHERE delivery_id=batch),
                          'review_required');
        -- A slug can never be reassigned to a different owner / program / intake.
        PERFORM cur.check(NOT EXISTS(
            SELECT FROM portal.card incoming JOIN portal.current_card a USING(card_key)
            JOIN portal.delta d ON (d.card_key,d.revision)=(a.card_key,a.revision)
            JOIN portal.card prev ON (prev.card_key,prev.delivery_id)=(a.card_key,d.delivery_id)
            WHERE incoming.delivery_id=batch AND
                (incoming.organization_id,incoming.program_key,incoming.cohort)
                IS DISTINCT FROM (prev.organization_id,prev.program_key,prev.cohort)
        ),'identity_conflict');
        FOR item IN SELECT DISTINCT curriculum_release FROM portal.card WHERE delivery_id=batch LOOP
            PERFORM portal.lock_curriculum(o,item.curriculum_release);
        END LOOP;
    ELSE
        IF old.withdrawn THEN RAISE EXCEPTION 'withdrawn_program' USING ERRCODE='P0002'; END IF;
        PERFORM portal.authorize(t,'edit',o,card_id,expected::text,'canonical');
        SELECT sha256 INTO STRICT doc_hash FROM portal.source WHERE id=c.source_id;
        proof:=doc_hash;
        IF op='publish' THEN
            PERFORM cur.check(jsonb_typeof(correction)='object' AND
                correction - ARRAY['locator','note','source_sha256']='{}'::jsonb
                AND jsonb_typeof(correction->'locator')='string' AND jsonb_typeof(correction->'note')='string'
                AND length(btrim(correction->>'locator')) BETWEEN 1 AND 240
                AND length(btrim(correction->>'note')) BETWEEN 1 AND 500
                AND correction->>'source_sha256'=doc_hash,'invalid_source_correction');
        ELSIF op='rollback' THEN
            SELECT d.* INTO chosen FROM portal.delta d JOIN portal.release r ON r.id=restore_from
                WHERE d.card_key=card_id AND d.revision<=r.revision ORDER BY d.revision DESC LIMIT 1;
            PERFORM cur.check(FOUND AND NOT chosen.withdrawn AND chosen.delivery_id=old.delivery_id
                              AND chosen.revision<old.revision,'invalid_rollback');
            PERFORM portal.authorize(t,'read',o,card_id,restore_from::text,'history');
        END IF;
        IF op<>'revoke' THEN PERFORM portal.lock_curriculum(o,c.curriculum_release); END IF;
        INSERT INTO gov.editorial_decision(organization_id,decision_kind,actor_id,rationale,target_refs,evidence_refs,
                                          before_value,after_value)
           VALUES(o,CASE WHEN op='revoke' THEN 'retract' ELSE 'correct' END,actor,
               coalesce(correction->>'note','Portal '||op),ARRAY[card_id,expected::text],
               ARRAY[doc_hash,coalesce(correction->>'locator',chosen.locator,old.locator,c.locator)],
               old.revision::text,coalesce(restore_from::text,correction::text,op))
           RETURNING id INTO decision;
    END IF;
    INSERT INTO portal.release(revision,previous_id,organization_id,command_id,actor_id,action,delivery_id,
                               decision_id,fingerprint,manifest_sha256)
        VALUES(n,expected,o,command_key,actor,op,batch,decision,fingerprint_input,
            cur.hash(jsonb_build_array(top_release.manifest_sha256,fingerprint_input,proof,decision,n)))
        RETURNING * INTO next_release;
    IF op='install' THEN
        INSERT INTO portal.delta SELECT n,d.card_key,batch,false,NULL,NULL,decision
            FROM portal.card d WHERE d.delivery_id=batch;

    ELSE
        INSERT INTO portal.delta VALUES(n,card_id,old.delivery_id,op='revoke',
           CASE WHEN op='rollback' THEN chosen.note ELSE correction->>'note' END,
           CASE WHEN op='rollback' THEN chosen.locator ELSE correction->>'locator' END,decision);
    END IF;
    INSERT INTO portal.current_card SELECT d.card_key,n FROM portal.delta d WHERE d.revision=n
        ON CONFLICT (card_key) DO UPDATE SET revision=EXCLUDED.revision;
    UPDATE portal.head SET revision=n WHERE singleton;
    INSERT INTO portal.outbox(release_id,event_type) VALUES(next_release.id,op);
    PERFORM portal.authorize(t,'publish',o,coalesce(card_id,'batch'),coalesce(expected::text,'initial'),'canonical');
    RETURN portal.receipt(next_release,card_id,false);
END $$;

CREATE FUNCTION portal.source_info(s portal.source, loc text) RETURNS jsonb
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
    SELECT jsonb_build_object('id',s.source_key,'url',s.origin,'sha256',s.sha256,
           'observed_at',s.observed_at,'locator',loc)
$$;
CREATE FUNCTION portal.summary(c portal.card, d portal.delta, rel uuid) RETURNS jsonb
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
    SELECT jsonb_build_object(
        'id',c.card_key,'organization',i.slug,'program',c.program_key,'university',c.university,
        'code',c.code,'name',c.title,'campus',c.campus,'level',c.level_code,'direction',c.direction,
        'cohort',c.cohort,'release_id',rel,'coverage',c.coverage,
        'source',portal.source_info(s,coalesce(d.locator,c.locator)),
        'editorial',CASE WHEN d.note IS NOT NULL THEN
            jsonb_build_object('note',d.note,'locator',d.locator,'decision_id',d.decision_id) END,
        'admission',coalesce((SELECT jsonb_agg(jsonb_build_object('year',a.campaign_year,
            'statement',a.statement,'source',portal.source_info(proof,a.locator)) ORDER BY a.ordinal)
            FROM portal.admission a JOIN portal.source proof ON proof.id=a.source_id
            WHERE (a.delivery_id,a.card_key)=(c.delivery_id,c.card_key)),'[]'::jsonb))
    FROM portal.source s, portal.institution i WHERE s.id=c.source_id AND i.organization_id=c.organization_id
$$;

CREATE FUNCTION portal.terms(o uuid, edition uuid) RETURNS jsonb
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
    SELECT coalesce(jsonb_object_agg(locator,terms),'{}'::jsonb) FROM (
      SELECT t.locator,jsonb_agg(jsonb_build_object(
        'semester',t.semester,'control_state',t.control_state,
        'controls',coalesce((SELECT jsonb_agg(k.kind ORDER BY k.position) FROM cur.control k
            WHERE (k.organization_id,k.edition_id,k.locator,k.ordinal)=(o,edition,t.locator,t.ordinal)),'[]'::jsonb),
        'quantities',coalesce((SELECT jsonb_agg(jsonb_build_object('measure',q.measure,'unit',q.unit,
            'state',q.state,'value',q.value) ORDER BY q.measure,q.unit) FROM cur.quantity q
            WHERE (q.organization_id,q.edition_id,q.locator,q.ordinal)=(o,edition,t.locator,t.ordinal)),'[]'::jsonb)
        ) ORDER BY t.ordinal) AS terms
        FROM cur.occurrence t WHERE t.organization_id=o AND t.edition_id=edition GROUP BY t.locator
    ) AS by_item
$$;

CREATE FUNCTION portal.card_at(t text, card_id text, historical uuid, expected uuid, with_terms boolean)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp SET timezone='UTC' AS $$
DECLARE
    base bigint; rel portal.release; d portal.delta; c portal.card; scope_status text;
    snap jsonb; edition_data jsonb; plan_data jsonb;
BEGIN
    IF historical IS NULL THEN
        SELECT revision INTO base FROM portal.head WHERE singleton FOR SHARE;
        SELECT * INTO rel FROM portal.release WHERE revision=base;
        scope_status:='public';
    ELSE
        IF NOT pg_has_role(session_user,'andromeda_db2_editor','member') THEN
            RAISE EXCEPTION 'history_requires_editor_role' USING ERRCODE='42501';
        END IF;
        SELECT * INTO rel FROM portal.release WHERE id=historical;
        scope_status:='history';
    END IF;
    IF expected IS NOT NULL AND rel.id IS DISTINCT FROM expected THEN
        RAISE EXCEPTION 'stale_release' USING ERRCODE='P0001';
    END IF;
    SELECT * INTO d FROM portal.delta WHERE card_key=card_id AND revision<=rel.revision
        ORDER BY revision DESC LIMIT 1;
    IF NOT FOUND OR d.withdrawn THEN RAISE EXCEPTION 'unknown_program' USING ERRCODE='P0002'; END IF;
    SELECT * INTO STRICT c FROM portal.card WHERE (delivery_id,card_key)=(d.delivery_id,d.card_key);
    PERFORM portal.authorize(t,'read',c.organization_id,card_id,rel.id::text,scope_status);
    IF c.edition_id IS NOT NULL THEN
        IF historical IS NULL THEN PERFORM portal.lock_curriculum(c.organization_id,c.curriculum_release); END IF;
        snap:=cur.snapshot(c.organization_id,c.curriculum_release,c.program_key||':plan',NULL);
        SELECT value INTO edition_data FROM jsonb_array_elements(snap->'editions')
            WHERE value->>'id'=c.edition_id::text;
        PERFORM cur.check(edition_data IS NOT NULL AND snap->>'status'='ready','missing_edition');
        plan_data:=jsonb_build_object('edition',edition_data,'requirements',snap->'requirements',
            'terms',CASE WHEN with_terms THEN portal.terms(c.organization_id,c.edition_id) END);
    END IF;
    PERFORM portal.authorize(t,'read',c.organization_id,card_id,rel.id::text,scope_status);
    RETURN portal.summary(c,d,rel.id)||jsonb_build_object('plan',plan_data);
END $$;

CREATE FUNCTION portal.catalog(t text, query_string text, slug_filter text, year_filter integer, max_rows integer)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp SET timezone='UTC' AS $$
DECLARE
    base bigint; rel portal.release; visible uuid[]:='{}'; organization uuid; item record; result jsonb;
BEGIN
    PERFORM cur.check((max_rows IS NULL OR max_rows BETWEEN 1 AND 500)
        AND (year_filter IS NULL OR year_filter BETWEEN 1900 AND 2300)
        AND coalesce(length(query_string),0)<=320,'invalid_search');
    SELECT revision INTO base FROM portal.head WHERE singleton FOR SHARE;
    SELECT * INTO rel FROM portal.release WHERE revision=base;
    IF NOT FOUND THEN RAISE EXCEPTION 'catalog_unavailable' USING ERRCODE='P0001'; END IF;
    -- A list requires an unrestricted object grant. An explicit grant can
    -- retrieve its one card but can never infer other cards from a facet.
    -- Only current, applicable grants participate in the discovery query.
    FOR organization IN SELECT organization_id FROM portal.institution ORDER BY organization_id LOOP
        IF NOT EXISTS (
            SELECT FROM gov._resolve_session(t) s JOIN gov.permission_grant g
            ON (g.actor_id=s.actor_id OR g.role_code=ANY(s.roles))
            WHERE g.permission_code='read' AND g.object_scope_kind='unrestricted'
            AND gov._scope_matches(g.organization_scope_kind,g.organization_scope_value,organization::text)
            AND gov._scope_matches(g.module_scope_kind,g.module_scope_value,'portal')
            AND gov._scope_matches(g.release_scope_kind,g.release_scope_value,rel.id::text)
            AND gov._scope_matches(g.operation_scope_kind,g.operation_scope_value,'read')
            AND gov._scope_matches(g.data_status_scope_kind,g.data_status_scope_value,'public')
            AND g.status='active' AND g.revoked_at IS NULL
            AND (g.valid_from<=current_date OR (g.valid_from_open AND g.valid_from IS NULL))
            AND (g.valid_to>current_date OR (g.valid_to_open AND g.valid_to IS NULL))
        ) THEN CONTINUE; END IF;
        BEGIN
            PERFORM portal.authorize(t,'read',organization,'catalog',rel.id::text,'public');
            visible:=array_append(visible,organization);
        EXCEPTION WHEN insufficient_privilege THEN
            CONTINUE;
        END;
    END LOOP;
    IF cardinality(visible)=0 THEN RAISE EXCEPTION 'access_denied' USING ERRCODE='42501'; END IF;
    FOR item IN SELECT DISTINCT c.organization_id,c.curriculum_release
        FROM portal.current_card a JOIN portal.delta d USING(card_key,revision)
        JOIN portal.card c USING(card_key,delivery_id)
        WHERE NOT d.withdrawn AND c.curriculum_release IS NOT NULL AND c.organization_id=ANY(visible)
        ORDER BY 1,2 LOOP
        PERFORM portal.lock_curriculum(item.organization_id,item.curriculum_release);
    END LOOP;
    WITH allowed AS MATERIALIZED (
        SELECT c,d,i.slug FROM portal.current_card a JOIN portal.delta d USING(card_key,revision)
        JOIN portal.card c USING(card_key,delivery_id) JOIN portal.institution i USING(organization_id)
        WHERE NOT d.withdrawn AND c.organization_id=ANY(visible)

    ), matches AS (
        SELECT * FROM allowed WHERE (slug_filter IS NULL OR slug=slug_filter)
         AND (year_filter IS NULL OR (c).cohort=year_filter)
         AND (nullif(btrim(query_string),'') IS NULL OR strpos(
             lower(concat_ws(' ',(c).title,(c).code,(c).university,(c).direction,(c).campus,slug) COLLATE "und-x-icu"),
             lower(btrim(query_string) COLLATE "und-x-icu"))>0)
        ORDER BY (c).card_key LIMIT max_rows
    )
    SELECT jsonb_build_object('release_id',rel.id,'manifest_sha256',rel.manifest_sha256,
        'items',coalesce((SELECT jsonb_agg(portal.summary(m.c,m.d,rel.id) ORDER BY (m.c).card_key)
            FROM matches m),'[]'::jsonb),
        'facets',jsonb_build_object(
            'organizations',coalesce((SELECT jsonb_agg(jsonb_build_object('organization',slug,'university',title)
                ORDER BY slug) FROM (SELECT slug,min((c).university) AS title FROM allowed GROUP BY slug) u),'[]'::jsonb),
            'years',coalesce((SELECT jsonb_agg(DISTINCT (c).cohort ORDER BY (c).cohort)
                FROM allowed WHERE (c).cohort IS NOT NULL),'[]'::jsonb))) INTO result;
    FOREACH organization IN ARRAY visible LOOP
        PERFORM portal.authorize(t,'read',organization,'catalog',rel.id::text,'public');
    END LOOP;
    RETURN result;
END $$;

DO $$
DECLARE tab text;
BEGIN
    FOR tab IN SELECT tablename FROM pg_tables WHERE schemaname='portal' LOOP
        EXECUTE format('ALTER TABLE portal.%I ENABLE ROW LEVEL SECURITY',tab);
        IF tab NOT IN ('head','current_card') THEN
            EXECUTE format('CREATE TRIGGER immutable BEFORE UPDATE OR DELETE ON portal.%I
                           FOR EACH ROW EXECUTE FUNCTION prv.immutable_row()',tab);
        END IF;
    END LOOP;
END $$;
REVOKE ALL ON ALL TABLES IN SCHEMA portal FROM PUBLIC;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA portal FROM PUBLIC;
GRANT USAGE ON SCHEMA portal TO andromeda_db2_reader,andromeda_db2_editor,andromeda_db2_importer,andromeda_db2_reviewer;
GRANT EXECUTE ON FUNCTION portal.stage(text,uuid,uuid,jsonb) TO andromeda_db2_importer;
GRANT EXECUTE ON FUNCTION portal.review_delivery(text,uuid,uuid,text,text) TO andromeda_db2_reviewer;
GRANT EXECUTE ON FUNCTION portal.activate(text,uuid,uuid,uuid,text,uuid,text,jsonb,uuid) TO andromeda_db2_editor;
GRANT EXECUTE ON FUNCTION portal.card_at(text,text,uuid,uuid,boolean) TO andromeda_db2_reader,andromeda_db2_editor;
GRANT EXECUTE ON FUNCTION portal.catalog(text,text,text,integer,integer) TO andromeda_db2_reader,andromeda_db2_editor;
