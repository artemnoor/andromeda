CREATE TABLE cur.editorial_event (
    organization_id uuid NOT NULL REFERENCES core.organization(id),
    sequence bigint NOT NULL CHECK (sequence > 0),
    at_revision bigint NOT NULL CHECK (at_revision > 0),
    kind text NOT NULL CHECK (kind IN ('requirement','claim','compatibility','classification')),
    subject_key text NOT NULL CHECK (btrim(subject_key)<>''),
    action text NOT NULL CHECK (action IN ('accept','revoke')),
    actor_id uuid NOT NULL REFERENCES gov.actor(id),
    review text NOT NULL CHECK (btrim(review)<>''),
    body jsonb NOT NULL,
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (organization_id, sequence)
);
CREATE INDEX curriculum_subject_history ON cur.editorial_event(organization_id,kind,subject_key,sequence DESC);

CREATE TABLE cur.requirement (
    organization_id uuid NOT NULL,
    sequence bigint NOT NULL,
    role_key text NOT NULL CHECK (btrim(role_key)<>''),
    function_code text NOT NULL CHECK (btrim(function_code)<>''),
    statement text NOT NULL CHECK (btrim(statement)<>''),
    document_id uuid NOT NULL,
    locator text NOT NULL CHECK (btrim(locator)<>''),
    PRIMARY KEY (organization_id, sequence),
    FOREIGN KEY (organization_id, sequence) REFERENCES cur.editorial_event(organization_id, sequence),
    FOREIGN KEY (organization_id, document_id) REFERENCES cur.document(organization_id,id)
);

CREATE TABLE cur.claim (
    organization_id uuid NOT NULL,
    sequence bigint NOT NULL,
    requirement_sequence bigint NOT NULL,
    edition_id uuid NOT NULL,
    plan_locator text NOT NULL,
    evidence_document_id uuid NOT NULL,
    evidence_locator text NOT NULL CHECK (btrim(evidence_locator)<>''),
    corroboration_document_id uuid,
    corroboration_locator text CHECK (btrim(corroboration_locator)<>''),
    extent text NOT NULL CHECK (extent IN ('partial','contradiction')),
    outcome text NOT NULL CHECK (btrim(outcome)<>''),
    PRIMARY KEY (organization_id, sequence),
    FOREIGN KEY (organization_id, sequence) REFERENCES cur.editorial_event(organization_id, sequence),
    FOREIGN KEY (organization_id, requirement_sequence) REFERENCES cur.requirement(organization_id, sequence),
    FOREIGN KEY (organization_id, edition_id, plan_locator)
      REFERENCES cur.content_version(organization_id, edition_id, locator),
    FOREIGN KEY (organization_id, evidence_document_id) REFERENCES cur.document(organization_id, id),
    FOREIGN KEY (organization_id, corroboration_document_id) REFERENCES cur.document(organization_id, id),
    CHECK ((corroboration_document_id IS NULL) = (corroboration_locator IS NULL))
);

CREATE FUNCTION cur.check_claim_scope() RETURNS trigger
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    IF EXISTS (
        SELECT FROM cur.edition e JOIN cur.document d ON d.organization_id=e.organization_id
        WHERE (e.organization_id,e.id)=(NEW.organization_id,NEW.edition_id)
          AND d.id IN (NEW.evidence_document_id,NEW.corroboration_document_id)
          AND (d.scope_plan,d.scope_cohort) IS DISTINCT FROM (e.plan_key,e.cohort)
    ) THEN
        RAISE EXCEPTION 'claim_evidence_outside_plan_scope' USING ERRCODE='23514';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER claim_scope BEFORE INSERT ON cur.claim FOR EACH ROW EXECUTE FUNCTION cur.check_claim_scope();

CREATE TABLE cur.compatibility (
    organization_id uuid NOT NULL,
    sequence bigint NOT NULL,
    edition_id uuid NOT NULL,
    left_group text NOT NULL,
    left_option text NOT NULL,
    right_group text NOT NULL,
    right_option text NOT NULL,
    verdict text NOT NULL CHECK (verdict IN ('allow','exclude')),
    document_id uuid NOT NULL,
    locator text NOT NULL CHECK (btrim(locator)<>''),
    synthetic boolean NOT NULL,
    PRIMARY KEY (organization_id, sequence),
    FOREIGN KEY (organization_id, sequence) REFERENCES cur.editorial_event(organization_id,sequence),
    FOREIGN KEY (organization_id, document_id) REFERENCES cur.document(organization_id,id),
    FOREIGN KEY (organization_id,edition_id,left_group,left_option)
      REFERENCES cur.element(organization_id,edition_id,group_key,locator),
    FOREIGN KEY (organization_id,edition_id,right_group,right_option)
      REFERENCES cur.element(organization_id,edition_id,group_key,locator),
    CHECK (left_group < right_group)
);

CREATE TABLE cur.classification (
    organization_id uuid NOT NULL,
    sequence bigint NOT NULL,
    edition_id uuid NOT NULL,
    plan_locator text NOT NULL,
    taxonomy_version_id uuid NOT NULL,
    category_id uuid NOT NULL,
    algorithm text NOT NULL CHECK (btrim(algorithm)<>''),
    input_sha256 text NOT NULL CHECK (input_sha256 ~ '^[0-9a-f]{64}$'),
    review_status text NOT NULL CHECK (review_status IN ('needs_review','approved','rejected')),
    document_id uuid NOT NULL,
    locator text NOT NULL CHECK (btrim(locator)<>''),
    PRIMARY KEY (organization_id,sequence),
    FOREIGN KEY (organization_id,sequence) REFERENCES cur.editorial_event(organization_id,sequence),
    FOREIGN KEY (organization_id,edition_id,plan_locator) REFERENCES cur.content_version(organization_id,edition_id,locator),
    FOREIGN KEY (taxonomy_version_id,category_id) REFERENCES cls.taxonomy_category(taxonomy_version_id,id),
    FOREIGN KEY (organization_id,document_id) REFERENCES cur.document(organization_id,id)
);

CREATE TABLE cur.release (
    organization_id uuid NOT NULL REFERENCES core.organization(id),
    id uuid NOT NULL DEFAULT gen_random_uuid(),
    revision bigint NOT NULL CHECK (revision > 0),
    algorithm text NOT NULL CHECK (algorithm='curriculum-career-v1'),
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (organization_id,id),
    UNIQUE (organization_id,revision,algorithm)
);
ALTER TABLE cur.head ADD FOREIGN KEY (organization_id,active_release) REFERENCES cur.release(organization_id,id);

CREATE FUNCTION cur.json_revision(value json, initial boolean DEFAULT false) RETURNS bigint
LANGUAGE plpgsql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    PERFORM cur.check(json_typeof(value)='number' AND value::text ~ '^(0|[1-9][0-9]*)$'
      AND (initial OR value::text<>'0'), 'invalid_revision');
    RETURN value::text::bigint;
END $$;

CREATE FUNCTION cur.catalog(t text, o uuid, expected json, events json)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    expected_number bigint := cur.json_revision(expected, true);
    revision_now bigint;
    last_sequence bigint := 0;
    previous_action text;
    who uuid;
    event json;
    payload jsonb;
    event_number bigint;
    event_kind text;
    subject text;
    verb text;
    prior cur.editorial_event%ROWTYPE;
    amended boolean := false;
BEGIN
    who := cur.authorize(t, 'decide', o, 'catalog', o::text);
    PERFORM cur.check(json_typeof(events)='array','invalid_catalog_events');
    PERFORM cur.json_revision(value->'sequence') FROM json_array_elements(events);
    PERFORM cur.json_revision(value->'requirement_sequence') FROM json_array_elements(events)
        WHERE value->>'kind'='claim' AND value->>'action'='accept';
    IF expected_number=0 AND json_array_length(events)>0 THEN
        INSERT INTO cur.head(organization_id,revision) VALUES (o,0) ON CONFLICT DO NOTHING;
    END IF;
    SELECT revision INTO revision_now FROM cur.head WHERE organization_id=o FOR UPDATE;
    revision_now := coalesce(revision_now,0);
    IF expected_number<>revision_now THEN
        RETURN jsonb_build_object('status','stale','revision',revision_now);
    END IF;
    FOR event IN SELECT value FROM json_array_elements(events) LOOP
        PERFORM cur.check(json_typeof(event)='object', 'invalid_catalog_event');
        event_number := cur.json_revision(event->'sequence');
        PERFORM cur.check(event_number>last_sequence, 'event_order');
        last_sequence := event_number;
        event_kind := event->>'kind';
        subject := event->>'key';
        verb := event->>'action';
        payload := event::jsonb;
        SELECT * INTO prior FROM cur.editorial_event WHERE (organization_id,sequence)=(o,event_number);
        IF FOUND THEN
            PERFORM cur.check(prior.body::text = payload::text AND NOT amended, 'immutable_catalog_prefix');
            CONTINUE;
        END IF;
        PERFORM cur.check(NOT EXISTS(SELECT FROM cur.editorial_event WHERE organization_id=o
                                    AND sequence>=event_number), 'immutable_catalog_prefix');
        SELECT action INTO previous_action FROM cur.editorial_event
          WHERE organization_id=o AND kind=event_kind AND subject_key=subject ORDER BY sequence DESC LIMIT 1;
        IF verb='revoke' THEN
            PERFORM cur.check(previous_action='accept' AND payload-ARRAY['sequence','kind','key','action','review']='{}',
                              'revocation_without_active_basis');
        END IF;
        INSERT INTO cur.editorial_event(organization_id,sequence,at_revision,kind,subject_key,action,actor_id,review,body)
          VALUES(o,event_number,revision_now+1,event_kind,subject,verb,who,event->>'review',payload);
        amended := true;
        IF verb = 'revoke' THEN CONTINUE; END IF;
        IF event_kind='requirement' THEN
            INSERT INTO cur.requirement VALUES(o,event_number,event->>'role',event->>'function',event->>'statement',
                                               (event->>'document')::uuid,event->>'locator');
        ELSIF event_kind='claim' THEN
            INSERT INTO cur.claim VALUES (o,event_number,cur.json_revision(event->'requirement_sequence'),
                (event->>'edition')::uuid,event->>'plan_locator',(event->>'document')::uuid,
                event->>'locator',(event->>'corroboration_document')::uuid,event->>'corroboration_locator',
                event->>'extent',event->>'outcome');
        ELSIF event_kind='classification' THEN
            PERFORM cur.check(EXISTS(
                SELECT FROM cls.taxonomy_version v WHERE v.id=(event->>'taxonomy_version')::uuid
                    AND v.organization_id=o AND v.status='published'
            ), 'unpublished_or_foreign_taxonomy');
            PERFORM cur.check(subject=concat_ws(':',event->>'edition',event->>'plan_locator',event->>'taxonomy_version',event->>'category'), 'classification_subject_scope');
            INSERT INTO cur.classification VALUES (o,event_number,(event->>'edition')::uuid,event->>'plan_locator',
                (event->>'taxonomy_version')::uuid,(event->>'category')::uuid,event->>'algorithm',
                event->>'input_sha256',event->>'review_status',(event->>'document')::uuid,event->>'locator');
        ELSE
            PERFORM cur.check(json_typeof(event->'synthetic')='boolean', 'compatibility_origin_required');
            INSERT INTO cur.compatibility VALUES(o,event_number,(event->>'edition')::uuid,event->>'left_group',
                event->>'left_option',event->>'right_group',event->>'right_option',event->>'verdict',
                (event->>'document')::uuid,event->>'locator',(event->>'synthetic')::boolean);
            PERFORM cur.check(2 = (SELECT count(*) FROM cur.element e
              WHERE e.organization_id=o AND e.edition_id=(event->>'edition')::uuid AND e.selectable
                AND (e.group_key,e.locator) IN ((event->>'left_group',event->>'left_option'),
                                               (event->>'right_group',event->>'right_option'))),
              'compatibility_requires_direct_options');
        END IF;
    END LOOP;
    PERFORM cur.check(NOT EXISTS(SELECT FROM cur.editorial_event WHERE organization_id=o AND sequence>last_sequence)
      AND (SELECT count(*) FROM cur.editorial_event WHERE organization_id=o) = json_array_length(events),
      'immutable_catalog_prefix');
    IF amended THEN
        revision_now := revision_now+1;
        UPDATE cur.head SET revision=revision_now WHERE organization_id=o;
    END IF;
    PERFORM cur.authorize(t, 'decide', o, 'catalog', o::text);
    RETURN jsonb_build_object('status','accepted','revision',revision_now,'replayed',NOT amended);
END $$;

CREATE TABLE cur.projection_pair (
    organization_id uuid NOT NULL,
    release_id uuid NOT NULL,
    edition_id uuid NOT NULL,
    requirement_sequence bigint NOT NULL,
    claim_sequences bigint[] NOT NULL,
    recomputed boolean NOT NULL,
    PRIMARY KEY (organization_id,release_id,edition_id,requirement_sequence),
    FOREIGN KEY (organization_id,release_id) REFERENCES cur.release(organization_id,id),
    FOREIGN KEY (organization_id,edition_id) REFERENCES cur.edition(organization_id,id),
    FOREIGN KEY (organization_id,requirement_sequence) REFERENCES cur.requirement(organization_id,sequence)
);
CREATE INDEX curriculum_projection_requirement
    ON cur.projection_pair(organization_id,release_id,requirement_sequence);

CREATE FUNCTION cur.has_current_document(o uuid, document_ref uuid, rev bigint) RETURNS boolean
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
    SELECT NOT EXISTS(SELECT FROM cur.document
                     WHERE organization_id=o AND supersedes_id=document_ref AND at_revision<=rev)
$$;

CREATE FUNCTION cur.store_projection(o uuid, old_release uuid, new_release uuid, old_rev bigint, new_rev bigint)
RETURNS void LANGUAGE sql SET search_path=pg_catalog,pg_temp AS $$
WITH latest_editions AS (
    SELECT DISTINCT ON (plan_key,cohort) id,document_id FROM cur.edition
    WHERE organization_id=o AND at_revision<=new_rev ORDER BY plan_key,cohort,at_revision DESC
), editions AS (
    SELECT id FROM latest_editions WHERE cur.has_current_document(o,document_id,new_rev)
), events AS (
    SELECT DISTINCT ON (kind,subject_key) sequence,kind,action FROM cur.editorial_event
    WHERE organization_id=o AND at_revision<=new_rev ORDER BY kind,subject_key,sequence DESC
), changed_subjects AS (
    SELECT DISTINCT kind,subject_key FROM cur.editorial_event
    WHERE organization_id=o AND at_revision>old_rev AND at_revision<=new_rev
      AND kind IN ('claim','compatibility')
), reqs AS (
    SELECT r.sequence FROM events JOIN cur.requirement r USING(sequence)
      WHERE r.organization_id=o AND events.kind='requirement' AND events.action='accept'
        AND cur.has_current_document(o,r.document_id,new_rev)
), changed_claims AS (
    SELECT DISTINCT c.edition_id,c.requirement_sequence FROM cur.claim c
    JOIN cur.editorial_event ev USING(organization_id,sequence)
    JOIN changed_subjects cs USING(kind,subject_key) WHERE c.organization_id=o
), changed_rules AS (
    SELECT DISTINCT c.edition_id FROM cur.compatibility c JOIN cur.editorial_event ev USING(organization_id,sequence)
    JOIN changed_subjects cs USING(kind,subject_key) WHERE c.organization_id=o
), targets AS (
    SELECT c.edition_id AS id,c.requirement_sequence AS sequence,
        p.claim_sequences,
        p.edition_id IS NULL OR cr.edition_id IS NOT NULL OR cc.edition_id IS NOT NULL OR EXISTS(
            SELECT FROM cur.claim previous WHERE previous.organization_id=o
              AND previous.sequence=ANY(p.claim_sequences)
              AND (NOT cur.has_current_document(o,previous.evidence_document_id,new_rev)
                OR NOT cur.has_current_document(o,previous.corroboration_document_id,new_rev))
        ) AS needs_recompute
    FROM (
        SELECT DISTINCT c.edition_id,c.requirement_sequence FROM cur.claim c
        JOIN events ev USING(sequence) JOIN editions e ON e.id=c.edition_id
        JOIN reqs r ON r.sequence=c.requirement_sequence
        WHERE c.organization_id=o AND ev.action='accept'
          AND cur.has_current_document(o,c.evidence_document_id,new_rev)
          AND cur.has_current_document(o,c.corroboration_document_id,new_rev)
    ) c
    LEFT JOIN cur.projection_pair p ON (p.organization_id,p.release_id,p.edition_id,p.requirement_sequence)
                                   =(o,old_release,c.edition_id,c.requirement_sequence)
    LEFT JOIN changed_rules cr ON cr.edition_id=c.edition_id
    LEFT JOIN changed_claims cc ON (cc.edition_id,cc.requirement_sequence)=(c.edition_id,c.requirement_sequence)
)
INSERT INTO cur.projection_pair
SELECT o,new_release,target.id,target.sequence,
  CASE WHEN target.needs_recompute THEN ARRAY(
    SELECT c.sequence FROM cur.claim c JOIN events ev USING(sequence)
    WHERE c.organization_id=o AND c.edition_id=target.id AND c.requirement_sequence=target.sequence
      AND ev.action='accept' AND cur.has_current_document(o,c.evidence_document_id,new_rev)
          AND cur.has_current_document(o,c.corroboration_document_id,new_rev) ORDER BY c.sequence
  ) ELSE target.claim_sequences END, target.needs_recompute
FROM targets target
$$;

CREATE FUNCTION cur.publish(t text, o uuid, expected json)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    expected_number bigint := cur.json_revision(expected);
    current_revision bigint;
    release_ref uuid;
    old_release uuid;
    old_revision bigint;
    projection_started timestamptz;
    projection_ms numeric;
BEGIN
    PERFORM cur.authorize(t, 'publish', o, 'release', o::text);
    SELECT revision,active_release INTO STRICT current_revision,old_release
      FROM cur.head WHERE organization_id=o FOR UPDATE;
    IF current_revision<>expected_number THEN
        RETURN jsonb_build_object('status','stale','revision',current_revision);
    END IF;
    INSERT INTO cur.release(organization_id,revision,algorithm)
      VALUES(o,current_revision,'curriculum-career-v1') ON CONFLICT DO NOTHING RETURNING id INTO release_ref;
    IF release_ref IS NULL THEN
        SELECT id INTO STRICT release_ref FROM cur.release WHERE organization_id=o AND revision=current_revision
            AND algorithm='curriculum-career-v1';
    ELSE
        SELECT revision INTO old_revision FROM cur.release WHERE organization_id=o AND id=old_release;
        projection_started := clock_timestamp();
        PERFORM cur.store_projection(o,old_release,release_ref,coalesce(old_revision,0),current_revision);
        projection_ms := round(extract(epoch FROM clock_timestamp()-projection_started)*1000,4);
    END IF;
    UPDATE cur.head SET active_release=release_ref WHERE organization_id=o;
    PERFORM cur.authorize(t, 'publish', o, 'release', o::text);
    RETURN jsonb_build_object('status','published','release',release_ref,'revision',current_revision,
      'projection',(SELECT jsonb_build_object(
            'pairs',count(next.release_id),'recomputed',count(*) FILTER(WHERE next.recomputed),
            'checked',count(*),'changed_bases',count(*) FILTER(WHERE next.claim_sequences IS DISTINCT FROM prior.claim_sequences),
            'removed',count(*) FILTER(WHERE next.release_id IS NULL),'milliseconds',projection_ms)
          FROM (SELECT * FROM cur.projection_pair WHERE organization_id=o AND release_id=old_release) prior
          FULL JOIN (SELECT * FROM cur.projection_pair WHERE organization_id=o AND release_id=release_ref) next
             USING(edition_id,requirement_sequence)));
END $$;

CREATE FUNCTION cur.snapshot(o uuid, historical uuid, plan text, role_name text) RETURNS jsonb
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
WITH anchor AS (
    SELECT h.revision AS current_revision,r.id,r.revision,r.algorithm
    FROM cur.head h LEFT JOIN cur.release r ON (r.organization_id,r.id)=(h.organization_id,coalesce(historical,h.active_release))
    WHERE h.organization_id=o
), latest_editions AS (
    SELECT DISTINCT ON (e.plan_key,e.cohort) e.* FROM cur.edition e,anchor a
    WHERE e.organization_id=o AND e.at_revision<=a.revision AND (plan IS NULL OR e.plan_key=plan)
    ORDER BY e.plan_key,e.cohort,e.at_revision DESC
), editions AS (
    SELECT e.* FROM latest_editions e,anchor a WHERE cur.has_current_document(o,e.document_id,a.revision)
), events AS (
    SELECT DISTINCT ON (v.kind,v.subject_key) v.* FROM cur.editorial_event v, anchor a
    WHERE v.organization_id=o AND v.at_revision<=a.revision ORDER BY v.kind,v.subject_key,v.sequence DESC
), requirements AS (
    SELECT req.*,v.subject_key,v.review,d.source_key,d.edition AS document_edition,d.sha256,d.origin
    FROM events v JOIN cur.requirement req USING (organization_id,sequence)
      JOIN cur.document d ON (d.organization_id,d.id)=(req.organization_id,req.document_id)
    WHERE v.action='accept' AND (role_name IS NULL OR req.role_key=role_name)
      AND cur.has_current_document(o,req.document_id,(SELECT revision FROM anchor))
), claims AS (
    SELECT c.*,v.subject_key,v.review,d.source_key,d.edition AS document_edition,d.sha256,d.origin,
           proof.sha256 AS corroboration_sha256,proof.origin AS corroboration_origin
    FROM anchor a JOIN cur.projection_pair p ON p.organization_id=o AND p.release_id=a.id
      JOIN requirements r ON r.sequence=p.requirement_sequence
      CROSS JOIN LATERAL unnest(p.claim_sequences) AS ref(sequence)
      JOIN cur.claim c ON (c.organization_id,c.sequence)=(o,ref.sequence)
      JOIN events v ON (v.organization_id,v.sequence)=(o,c.sequence)
      JOIN cur.document d ON (d.organization_id,d.id)=(c.organization_id,c.evidence_document_id)
      LEFT JOIN cur.document proof ON (proof.organization_id,proof.id)=(c.organization_id,c.corroboration_document_id)
    WHERE v.action='accept'
)
SELECT coalesce((SELECT CASE
    WHEN a.id IS NULL THEN jsonb_build_object('status','unavailable','revision',a.current_revision)
    WHEN historical IS NULL AND a.revision<>a.current_revision
      THEN jsonb_build_object('status','stale','revision',a.current_revision)
    ELSE jsonb_build_object('status','ready','revision',a.revision,'release',a.id,'algorithm',a.algorithm,
      'requirements',coalesce((SELECT jsonb_agg(to_jsonb(r) ORDER BY r.subject_key) FROM requirements r),'[]'::jsonb),
      'editions',coalesce((
        SELECT jsonb_agg(to_jsonb(e)||jsonb_build_object('source_key',d.source_key,'sha256',d.sha256,
           'document_edition',d.edition,'origin',d.origin,'program_id',p.program_id,
           'choices',coalesce((SELECT jsonb_agg(to_jsonb(g) ORDER BY g.group_key) FROM cur.choice_group g
              WHERE (g.organization_id,g.edition_id)=(o,e.id)),'[]'::jsonb),
           'elements',coalesce((SELECT jsonb_agg(to_jsonb(b)-'observation' ORDER BY b.locator) FROM cur.element b
              WHERE (b.organization_id,b.edition_id)=(o,e.id)),'[]'::jsonb),
           'claims',coalesce((SELECT jsonb_agg(to_jsonb(c) ORDER BY c.subject_key) FROM claims c
              WHERE c.edition_id=e.id),'[]'::jsonb),
           'compatibility',coalesce((SELECT jsonb_agg(to_jsonb(c)||jsonb_build_object('review',v.review,
                'source_key',proof.source_key,'document_edition',proof.edition,'sha256',proof.sha256,'origin',proof.origin)
                ORDER BY v.subject_key)
              FROM cur.compatibility c JOIN events v USING(organization_id,sequence)
                JOIN cur.document proof ON (proof.organization_id,proof.id)=(c.organization_id,c.document_id)
              WHERE (c.organization_id,c.edition_id)=(o,e.id) AND v.action='accept'
                AND cur.has_current_document(o,c.document_id,(SELECT revision FROM anchor))),'[]'::jsonb),
           'classifications',coalesce((SELECT jsonb_agg(to_jsonb(c)||jsonb_build_object('review',v.review,
                'taxonomy',t.taxonomy_key,'taxonomy_version',tv.version_label,'category',tc.code) ORDER BY v.subject_key)
              FROM cur.classification c JOIN events v USING(organization_id,sequence)
                JOIN cls.taxonomy_version tv ON tv.id=c.taxonomy_version_id
                JOIN cls.taxonomy t ON t.id=tv.taxonomy_id
                JOIN cls.taxonomy_category tc ON tc.id=c.category_id
              WHERE (c.organization_id,c.edition_id)=(o,e.id) AND v.action='accept'
                AND cur.has_current_document(o,c.document_id,(SELECT revision FROM anchor))),'[]'::jsonb))
              ORDER BY e.plan_key,e.cohort)
        FROM editions e JOIN cur.document d ON (d.organization_id,d.id)=(e.organization_id,e.document_id)
          JOIN cur.plan p ON (p.organization_id,p.plan_key)=(e.organization_id,e.plan_key)),'[]'::jsonb))
    END FROM anchor a),'{"status":"unavailable"}'::jsonb)
$$;

CREATE FUNCTION cur.answer(t text, o uuid, historical uuid, plan text, role_name text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE result jsonb;
BEGIN
    PERFORM cur.authorize(t,'read',o,'release',o::text);
    result := cur.snapshot(o,historical,plan,role_name);
    PERFORM cur.authorize(t,'read',o,'release',o::text);
    RETURN result;
END $$;

DO $$
DECLARE tab text;
BEGIN
    FOR tab IN SELECT tablename FROM pg_tables WHERE schemaname='cur' LOOP
        EXECUTE format('ALTER TABLE cur.%I ENABLE ROW LEVEL SECURITY',tab);
        IF tab<>'head' THEN
            EXECUTE format('CREATE TRIGGER immutable BEFORE UPDATE OR DELETE ON cur.%I
                           FOR EACH ROW EXECUTE FUNCTION prv.immutable_row()',tab);
        END IF;
    END LOOP;
END $$;
REVOKE ALL ON ALL TABLES IN SCHEMA cur FROM PUBLIC;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA cur FROM PUBLIC;
GRANT EXECUTE ON FUNCTION cur.receive(text,uuid,text,jsonb,bytea,jsonb) TO andromeda_db2_importer;
GRANT EXECUTE ON FUNCTION cur.catalog(text,uuid,json,json) TO andromeda_db2_reviewer;
GRANT EXECUTE ON FUNCTION cur.publish(text,uuid,json) TO andromeda_db2_editor;
GRANT EXECUTE ON FUNCTION cur.answer(text,uuid,uuid,text,text) TO andromeda_db2_reader,andromeda_db2_editor;
