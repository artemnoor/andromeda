-- The public card is a projection, never a second curriculum or an admissions engine.
-- The input envelope is retained separately from the normalized, publishable records.
CREATE SCHEMA portal;
REVOKE ALL ON SCHEMA portal FROM PUBLIC;

CREATE TABLE portal.delivery (
    id uuid PRIMARY KEY,
    -- A grant can predate the first accepted academic observation. Retain the
    -- claimant of a rejected batch without fabricating a core organization.
    organization_id uuid NOT NULL,
    registered_organization_id uuid REFERENCES core.organization(id),
    actor_id uuid NOT NULL REFERENCES gov.actor(id),
    fingerprint text NOT NULL CHECK (fingerprint ~ '^[0-9a-f]{64}$'),
    payload jsonb NOT NULL,
    issue text,
    received_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    CHECK (registered_organization_id IS NOT DISTINCT FROM
        CASE WHEN issue IS NULL THEN organization_id END),
    UNIQUE (registered_organization_id,id)
);
CREATE TABLE portal.review (
    delivery_id uuid PRIMARY KEY REFERENCES portal.delivery(id),
    reviewed_revision bigint NOT NULL CHECK (reviewed_revision>=0),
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
    origin_fingerprint text NOT NULL CHECK (origin_fingerprint=prv.text_digest(origin)),
    UNIQUE (organization_id,source_key,sha256,observed_at,origin_fingerprint)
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
    observation_id uuid NOT NULL REFERENCES prv.observation(id),
    academic_decision_id uuid NOT NULL REFERENCES gov.editorial_decision(id),
    route_scope text CHECK (route_scope IN ('direction','program')),
    academic_key text,
    academic_name text,
    publisher_code text,
    study_form text REFERENCES prg.study_form(code),
    duration_months integer CHECK (duration_months>0),
    delivery_mode text,
    CHECK (CASE WHEN route_scope IS NULL THEN
        num_nonnulls(academic_key,academic_name,publisher_code,study_form,duration_months,delivery_mode)=0
      ELSE (coverage='catalog' OR (coverage IN ('parsed','excerpt') AND route_scope='program'))
           AND num_nonnulls(academic_key,academic_name,publisher_code,study_form)=4 END),
    PRIMARY KEY (delivery_id,card_key),
    FOREIGN KEY (organization_id,delivery_id) REFERENCES portal.delivery(registered_organization_id,id),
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
    FOREIGN KEY (organization_id,delivery_id) REFERENCES portal.delivery(registered_organization_id,id),
    FOREIGN KEY (delivery_id,card_key) REFERENCES portal.card(delivery_id,card_key),
    FOREIGN KEY (organization_id,source_id) REFERENCES portal.source(organization_id,id)
);

-- Equal priorities are not enough to assert that two exams are alternatives.
-- A slot is present only for a documented member of a local choice group.
CREATE TABLE portal.exam (
    delivery_id uuid NOT NULL,
    card_key text NOT NULL,
    admission_ordinal integer NOT NULL,
    ordinal integer NOT NULL CHECK (ordinal > 0),
    basis text NOT NULL CHECK (length(btrim(basis)) BETWEEN 1 AND 160),
    funding text CHECK (length(btrim(funding)) BETWEEN 1 AND 100),
    subject text NOT NULL CHECK (length(btrim(subject)) BETWEEN 1 AND 320),
    slot integer CHECK (slot BETWEEN 1 AND 100),
    minimum_state text NOT NULL CHECK (minimum_state IN ('known','unknown','not_applicable')),
    minimum integer CHECK (minimum BETWEEN 0 AND 100),
    applicability text NOT NULL CHECK (applicability IN ('documented','limited','conflicting')),
    CHECK ((minimum_state='known')=(minimum IS NOT NULL)),
    PRIMARY KEY (delivery_id,card_key,admission_ordinal,ordinal),
    UNIQUE NULLS NOT DISTINCT (delivery_id,card_key,admission_ordinal,basis,funding,subject),
    FOREIGN KEY (delivery_id,card_key,admission_ordinal) REFERENCES portal.admission(delivery_id,card_key,ordinal)
);
-- Immutable derivation. It can only be read through the current or historical gates.
CREATE TABLE portal.plan_projection (
    organization_id uuid NOT NULL,
    curriculum_release uuid NOT NULL,
    edition_id uuid NOT NULL,
    route jsonb NOT NULL,
    terms jsonb NOT NULL,
    PRIMARY KEY (organization_id,curriculum_release,edition_id),
    FOREIGN KEY (organization_id,edition_id) REFERENCES cur.edition(organization_id,id),
    FOREIGN KEY (organization_id,curriculum_release) REFERENCES cur.release(organization_id,id)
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
-- Only current, non-withdrawn cards are materialized. Source, decision and
-- historical versions remain in the immutable log. No permissions are cached.
CREATE INDEX portal_delta_revision ON portal.delta(revision);
CREATE TABLE portal.list_item (
    card_key text PRIMARY KEY,
    revision bigint NOT NULL,
    organization_id uuid NOT NULL REFERENCES portal.institution(organization_id),
    slug text NOT NULL,
    university text NOT NULL,
    cohort integer,
    curriculum_release uuid,
    search_text text NOT NULL,
    body jsonb NOT NULL,
    FOREIGN KEY (card_key,revision) REFERENCES portal.delta(card_key,revision),
    FOREIGN KEY (organization_id,curriculum_release) REFERENCES cur.release(organization_id,id),
    CHECK (body->>'id'=card_key AND NOT body ? 'release_id')
);
CREATE INDEX portal_list_org ON portal.list_item(organization_id,card_key);
CREATE INDEX portal_list_slug ON portal.list_item(slug,card_key);
CREATE TABLE portal.list_facet (
    representative text PRIMARY KEY REFERENCES portal.list_item(card_key),
    organization_id uuid NOT NULL REFERENCES portal.institution(organization_id),
    slug text NOT NULL,
    university text NOT NULL,
    cohort integer,
    curriculum_release uuid,
    FOREIGN KEY (organization_id,curriculum_release) REFERENCES cur.release(organization_id,id)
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

-- A new document can change an admission requirement without changing the
-- programme. Resolve an existing, scoped creation receipt, not its old anchor.
-- An undated bound remains unknown. Reject only a proven disjointness
-- between the half-open applicability period and the enrollment year.
CREATE FUNCTION portal.applies(lo date, hi date, cohort integer) RETURNS boolean
LANGUAGE sql IMMUTABLE SET search_path=pg_catalog,pg_temp AS $$
    SELECT (lo IS NULL OR hi IS NULL OR lo<hi) AND
       (cohort IS NULL OR ((lo IS NULL OR lo<make_date(cohort+1,1,1))
                       AND (hi IS NULL OR hi>make_date(cohort,1,1))))
$$;
-- For a card with year granularity, inspect every interval where the
-- canonical choice could change. Never pick an arbitrary leaf. A single
-- candidate needs no recursive temporal query (the common import path).
CREATE FUNCTION portal.academic_choice(k text,subject uuid,owner_id uuid,yr integer)
RETURNS uuid LANGUAGE plpgsql STABLE SET search_path=pg_catalog,pg_temp AS $$
DECLARE hits uuid[]; lo date; hi date;
BEGIN
    SELECT array_agg(v.version_id) INTO hits FROM prv.academic_version_catalog v
      WHERE v.kind=k AND v.entity_id=subject AND v.organization_id=owner_id
        AND portal.applies(v.valid_from,v.valid_to,yr);
    IF coalesce(cardinality(hits),0)<=1 THEN RETURN hits[1]; END IF;
    -- For an undated outline the replacement must be unambiguous over
    -- the whole timeline, including the interval before the first date.
    lo:=coalesce(make_date(yr,1,1),'-infinity'::date);
    hi:=coalesce(make_date(yr+1,1,1),'infinity'::date);
    WITH boundaries(day) AS (
        SELECT lo UNION
        SELECT edge FROM prv.academic_version_catalog v,
          LATERAL unnest(ARRAY[v.valid_from,v.valid_to]) edge
          WHERE v.kind=k AND v.entity_id=subject AND edge>lo AND edge<hi
    )
    SELECT array_agg(DISTINCT candidate.version_id) INTO hits
      FROM boundaries b CROSS JOIN LATERAL
        pub._visible_versions(b.day,'infinity'::timestamptz,false,k,subject) candidate;
    IF cardinality(hits)=1 THEN RETURN hits[1]; END IF;
    RETURN NULL;
END $$;

-- Only directions created through this intake can be reused by an exact
-- label. Distinct entities sharing a description require an explicit choice.
-- A stale label cannot silently reserve a duplicate after a correction.
CREATE FUNCTION portal.intake_direction(o uuid, lvl text, code text, label text, yr integer)
RETURNS uuid LANGUAGE plpgsql STABLE SET search_path=pg_catalog,pg_temp AS $$
DECLARE candidates uuid[]; chosen uuid;
BEGIN
    SELECT array_agg(DISTINCT d.entity_id) INTO candidates FROM prg.direction_version d
        WHERE d.organization_id=o AND d.level_code=lvl AND d.official_code=code AND d.name=label
          AND EXISTS (SELECT FROM ing.idempotency_record i
              WHERE i.scope='prg.create_direction:'||o::text AND i.idempotency_key LIKE 'rc:direction:%'
                AND i.state='completed' AND i.result_json->>'entity_id'=d.entity_id::text);
    IF candidates IS NULL THEN RETURN NULL; END IF;
    PERFORM cur.check(cardinality(candidates)=1,'academic_scope');
    chosen:=portal.academic_choice('direction',candidates[1],o,yr);
    PERFORM cur.check(EXISTS (SELECT FROM prg.direction_version d
        WHERE d.version_id=chosen AND d.name=label AND d.level_code=lvl
          AND d.official_code=code AND d.status='active'),'academic_scope');
    RETURN candidates[1];
END $$;

CREATE FUNCTION portal.academic_binding(t text, o uuid, kind text, k text,
                                       yr integer DEFAULT NULL, descriptor jsonb DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE command_scope text; entity uuid; version uuid; direction uuid; result jsonb;
BEGIN
    PERFORM gov.require_permission(t,'edit',o,'academic',kind,k,'not_applicable','canonical');
    command_scope:=CASE kind WHEN 'organization' THEN 'core.create_organization:'
        WHEN 'direction' THEN 'prg.create_direction:' WHEN 'program' THEN 'prg.create_program:'
        WHEN 'implementation' THEN 'prg.create_implementation:' END;
    PERFORM cur.check(command_scope IS NOT NULL AND left(k,3)='rc:', 'invalid_binding');
    SELECT (i.result_json->>'entity_id')::uuid INTO entity FROM ing.idempotency_record i
        WHERE i.scope=command_scope||o::text AND i.idempotency_key=k AND i.state='completed';
    IF entity IS NULL AND kind='direction' AND descriptor IS NOT NULL THEN
        entity:=portal.intake_direction(o,descriptor->>0,descriptor->>1,descriptor->>2,yr);
    END IF;
    IF entity IS NULL THEN RETURN NULL; END IF;
    version:=portal.academic_choice(kind,entity,o,yr);
    PERFORM cur.check(version IS NOT NULL OR (kind='organization' AND yr IS NULL),'academic_scope');
    result:=jsonb_build_object('entity_id',entity,'version_id',version);
    IF kind='program' THEN
        SELECT pr.direction_id INTO STRICT direction FROM prg.program pr WHERE pr.id=entity;
        result:=result||jsonb_build_object('direction',jsonb_build_object('entity_id',direction,
            'version_id',portal.academic_choice('direction',direction,o,yr)));
    END IF;
    RETURN result;
END $$;

-- Reject malformed inputs before any Academic command. Stage calls the same
-- validator for direct callers, including clients which bypass the binder.
-- Compare semantic labels without changing the original spelling or the signed evidence.
CREATE FUNCTION portal.label_key(v text) RETURNS text
LANGUAGE sql IMMUTABLE STRICT SET search_path=pg_catalog,pg_temp AS $$
    SELECT btrim(regexp_replace(lower(normalize(translate(v,
        U&'\00AD\034F\061C\180E\200B\200C\200D\200E\200F\202A\202B\202C\202D\202E\2060\2061\2062\2063\2064\2066\2067\2068\2069\FEFF',
        ''),NFKC) COLLATE "und-x-icu"),'[[:space:]]+',' ','g'))
$$;

-- An observation belongs to an owner, a publisher key and a point in time.
-- Revisions at different instants may serve different intakes and purposes.
-- Drafts cannot reserve an observation before its publication.
CREATE FUNCTION portal.with_text(v text, maximum integer) RETURNS boolean
LANGUAGE sql IMMUTABLE STRICT SET search_path=pg_catalog,pg_temp AS $$
    SELECT length(v)<=maximum AND length(translate(portal.label_key(v),U&'\200B\200C\200D\2060\FEFF ',''))>0
$$;

CREATE FUNCTION portal.require_sources(o uuid, items jsonb) RETURNS void
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    PERFORM cur.check(NOT EXISTS (
        WITH incoming AS (
            SELECT DISTINCT src->>'id' AS key, (src->>'observed_at')::timestamptz AS at_time,
                src->>'url' AS origin, src->>'sha256' AS sha
            FROM jsonb_array_elements(items) item,
                LATERAL (SELECT item->'source' AS src UNION ALL
                         SELECT ad->'source' FROM jsonb_array_elements(item->'admission') ad) doc
        )
        SELECT FROM incoming GROUP BY key,at_time HAVING count(*)>1
        UNION ALL
        SELECT FROM incoming t JOIN portal.source prior ON prior.organization_id=o
            AND prior.source_key=t.key AND prior.observed_at=t.at_time
        WHERE (prior.origin,prior.sha256) IS DISTINCT FROM (t.origin,t.sha)
          AND (EXISTS (SELECT FROM portal.card c JOIN portal.delta d USING(card_key,delivery_id)
                       WHERE c.source_id=prior.id)
               OR EXISTS (SELECT FROM portal.admission a JOIN portal.delta d USING(card_key,delivery_id)
                          WHERE a.source_id=prior.id))
    ),'ambiguous_source');
END $$;

CREATE FUNCTION portal.require_document(src jsonb) RETURNS void
LANGUAGE plpgsql IMMUTABLE SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    PERFORM cur.check(jsonb_typeof(src)='object' AND
        src - ARRAY['id','sha256','observed_at','url','locator']='{}'::jsonb AND
        portal.with_text(src->>'id',200) AND
        src->>'id'=btrim(src->>'id') AND length(portal.label_key(src->>'id'))>0 AND
        portal.with_text(src->>'locator',500) AND
        src->>'url' ~ '^https?://[^/@[:space:]]+(/[^[:space:]]*)?$' AND
        src->>'sha256' ~ '^[0-9a-f]{64}$' AND
        (src->>'observed_at') ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]{1,6})?(Z|[+-][0-9]{2}:[0-9]{2})$'
        AND NOT EXISTS (SELECT FROM jsonb_each(src) WHERE jsonb_typeof(value)<>'string'),'source_fields');
    PERFORM cur.check(isfinite((src->>'observed_at')::timestamptz),'source_fields');
END $$;

CREATE FUNCTION portal.require_extract(x jsonb) RETURNS void
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
DECLARE a jsonb; e jsonb; r jsonb:=x->'route';
BEGIN
    PERFORM cur.check(jsonb_typeof(x)='object' AND
        x-ARRAY['id','organization','university','program','name','code','campus','level',
                'direction','cohort','coverage','source','admission','route']='{}'::jsonb AND
        NOT EXISTS (SELECT FROM jsonb_each(x) WHERE
            key NOT IN ('cohort','source','admission','route') AND jsonb_typeof(value)<>'string'
            AND NOT (value='null'::jsonb AND key='campus')) AND
        x->>'id' ~ '^[a-zA-Z0-9_-]{1,160}$' AND lower(x->>'id') NOT IN ('unknown','omitted') AND
        x->>'organization' ~ '^[a-z0-9_-]{1,60}$' AND x->>'program' ~ '^[a-zA-Z0-9_-]{1,160}$' AND
        portal.with_text(x->>'university',320) AND portal.with_text(x->>'name',520) AND
        portal.with_text(x->>'code',80) AND portal.with_text(x->>'level',60) AND
        portal.with_text(x->>'direction',520) AND
        (x->>'campus' IS NULL OR portal.with_text(x->>'campus',320)) AND
        x->>'coverage' IN ('catalog','outline','parsed','excerpt') AND
        ((x->'cohort'='null' AND x->>'coverage'='outline') OR
            (jsonb_typeof(x->'cohort')='number' AND x->>'cohort' ~ '^[0-9]{4}$' AND
             (x->>'cohort')::integer BETWEEN 1900 AND 2300)) AND
        jsonb_typeof(x->'admission')='array','invalid_card');
    PERFORM portal.require_document(x->'source');
    IF r IS NOT NULL THEN
        PERFORM cur.check((x->>'coverage'='catalog' OR
            (x->>'coverage' IN ('parsed','excerpt') AND r->>'scope'='program')) AND jsonb_typeof(r)='object' AND
            r-ARRAY['scope','program','name','code','study_form','duration_months','delivery_mode']='{}'::jsonb AND
            NOT EXISTS (SELECT FROM jsonb_each(r) WHERE key NOT IN ('duration_months','delivery_mode')
                        AND jsonb_typeof(value)<>'string') AND
            r->>'scope' IN ('direction','program') AND
            CASE r->>'scope'
                WHEN 'direction' THEN r->>'code'=x->>'code' AND
                     portal.label_key(r->>'name')=portal.label_key(x->>'direction')
                ELSE r->>'code' !~ '^[0-9]{2}[.][0-9]{2}[.][0-9]{2}($|[_-])'
                     OR left(r->>'code',8)=x->>'code'
            END AND r->>'program' ~ '^[a-zA-Z0-9_-]{1,160}$' AND
            portal.with_text(r->>'name',520) AND portal.with_text(r->>'code',80) AND
            r->>'study_form' IN ('очная','очно-заочная','заочная','дистанционная','other') AND
            (r->'duration_months'='null' OR (jsonb_typeof(r->'duration_months')='number' AND
                r->>'duration_months' ~ '^[1-9][0-9]{0,3}$')) AND
            (r->'delivery_mode'='null' OR r->>'delivery_mode' IN ('campus','online','distance_technologies','hybrid','other')),
            'invalid_route');
    END IF;
    FOR a IN SELECT value FROM jsonb_array_elements(x->'admission') LOOP
        PERFORM cur.check(jsonb_typeof(a)='object' AND a-ARRAY['year','statement','source','exams']='{}'::jsonb AND
            jsonb_typeof(a->'year')='number' AND a->>'year'=x->>'cohort' AND
            jsonb_typeof(a->'statement')='string' AND portal.with_text(a->>'statement',2000) AND
            jsonb_typeof(a->'exams')='array','campaign_scope');
        PERFORM portal.require_document(a->'source');
        FOR e IN SELECT value FROM jsonb_array_elements(a->'exams') LOOP
            PERFORM cur.check(jsonb_typeof(e)='object' AND
                e-ARRAY['basis','funding','subject','slot','minimum_state','minimum','applicability']='{}'::jsonb AND
                jsonb_typeof(e->'basis')='string' AND portal.with_text(e->>'basis',160) AND
                length(portal.label_key(e->>'basis'))>0 AND length(portal.label_key(e->>'subject'))>0 AND
                (e->>'funding' IS NULL OR length(portal.label_key(e->>'funding'))>0) AND
                jsonb_typeof(e->'subject')='string' AND portal.with_text(e->>'subject',320) AND
                (e->'funding'='null' OR (jsonb_typeof(e->'funding')='string' AND
                    portal.with_text(e->>'funding',100))) AND
                (e->'slot'='null' OR (jsonb_typeof(e->'slot')='number' AND e->>'slot' ~ '^[0-9]+$'
                    AND (e->>'slot')::int BETWEEN 1 AND 100)) AND
                e->>'applicability' IN ('documented','limited','conflicting') AND
                ((e->>'minimum_state' IN ('unknown','not_applicable') AND e->'minimum'='null') OR
                   (e->>'minimum_state'='known' AND jsonb_typeof(e->'minimum')='number'
                    AND e->>'minimum' ~ '^[0-9]+$' AND (e->>'minimum')::int BETWEEN 0 AND 100)), 'invalid_exam');
        END LOOP;
        PERFORM cur.check(NOT EXISTS(SELECT FROM jsonb_array_elements(a->'exams') j
            GROUP BY portal.label_key(j->>'basis'),portal.label_key(j->>'funding'),portal.label_key(j->>'subject') HAVING count(*)>1),'invalid_exam');
    END LOOP;
    PERFORM cur.check(NOT EXISTS(
        SELECT FROM jsonb_array_elements(x->'admission') j GROUP BY j#>>'{source,id}'
        HAVING count(DISTINCT (j#>>'{source,sha256}',(j#>>'{source,observed_at}')::timestamptz,j#>>'{source,url}'))>1
    ),'mixed_editions');
    PERFORM cur.check(NOT EXISTS(
        SELECT FROM jsonb_array_elements(x->'admission') j, jsonb_array_elements(j->'exams') m
        WHERE m->>'applicability'='documented'
        GROUP BY portal.label_key(m->>'basis'),portal.label_key(m->>'funding'),portal.label_key(m->>'subject') HAVING
            count(DISTINCT (m->>'minimum_state',m->>'minimum',m->>'slot'))>1
    ),'conflicting_exams');
END $$;

CREATE FUNCTION portal.require_batch(o uuid, items jsonb) RETURNS void
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    PERFORM cur.check(jsonb_typeof(items)='array' AND jsonb_array_length(items)>0,'empty_batch');
    PERFORM portal.require_extract(value) FROM jsonb_array_elements(items);
    PERFORM cur.check(NOT EXISTS(SELECT FROM jsonb_array_elements(items) j
        WHERE NOT EXISTS (SELECT FROM prg.education_level l WHERE l.code=j->>'level')),
        'unknown_education_level');
    PERFORM portal.require_sources(o,items);
    PERFORM cur.check(NOT EXISTS(SELECT FROM jsonb_array_elements(items) j GROUP BY j->>'id' HAVING count(*)>1)
        AND (SELECT count(DISTINCT j->>'organization')=1 FROM jsonb_array_elements(items) j)
        AND (EXISTS(SELECT FROM core.organization WHERE id=o) OR
             (SELECT count(DISTINCT j->>'university')=1 FROM jsonb_array_elements(items) j))
        AND NOT EXISTS (
            -- Only registered programs can justify multiple descriptions. The
            -- canonical versions for *each* intake are checked by require_known.
            -- A new identity still needs one unambiguous creation command.
            SELECT FROM (
                SELECT coalesce(j#>>'{route,program}',j->>'program') AS name_key
                  FROM jsonb_array_elements(items) j GROUP BY 1
                 HAVING count(DISTINCT (j->>'code',j->>'level',j->>'direction',
                       coalesce(j#>>'{route,name}',j->>'name'),
                       (j#>>'{route,scope}') IS NOT DISTINCT FROM 'direction'))>1
            ) mixed
            WHERE NOT EXISTS(SELECT FROM ing.idempotency_record b
                 WHERE b.scope='prg.create_program:'||o::text
                   AND b.idempotency_key='rc:program:'||mixed.name_key
                   AND b.state='completed')
        ),'inconsistent_batch');
    PERFORM portal.require_known(o,items);
END $$;

CREATE FUNCTION portal.check_input(t text,o uuid,items jsonb) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    PERFORM portal.authorize(t,'ingest',o,'batch','staging','draft');
    BEGIN
        PERFORM portal.require_batch(o,items);
        RETURN true;
    EXCEPTION WHEN data_exception OR integrity_constraint_violation THEN
        RETURN false;
    END;
END $$;

CREATE FUNCTION portal.source_ref(o uuid, src jsonb) RETURNS uuid
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
DECLARE ref uuid;
BEGIN
    PERFORM portal.require_document(src);
    INSERT INTO portal.source(organization_id,source_key,origin,sha256,observed_at,origin_fingerprint)
        VALUES(o,src->>'id',src->>'url',src->>'sha256',(src->>'observed_at')::timestamptz,
            prv.text_digest(src->>'url'))
    ON CONFLICT DO NOTHING;
    SELECT id INTO ref FROM portal.source WHERE organization_id=o AND source_key=src->>'id'

        AND origin=src->>'url' AND sha256=src->>'sha256' AND observed_at=(src->>'observed_at')::timestamptz;
    PERFORM cur.check(ref IS NOT NULL,'source_origin_conflict');
    RETURN ref;
END $$;

CREATE FUNCTION portal.validate_owner(item portal.card) RETURNS void
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    PERFORM cur.check(EXISTS(
        SELECT FROM core.organization_version v WHERE v.entity_id=item.organization_id
          AND v.status NOT IN ('closed')
          AND v.version_id=portal.academic_choice('organization',item.organization_id,item.organization_id,item.cohort)
          AND portal.applies(v.valid_from,v.valid_to,item.cohort)
          AND (v.official_name=item.university OR EXISTS (
              SELECT FROM core.entity_designation alias WHERE alias.subject_kind='organization'
                AND alias.subject_id=v.entity_id AND alias.organization_id=v.entity_id
                AND alias.status='active' AND alias.designation_value=item.university
                AND alias.designation_kind IN ('short','alternative')
                AND portal.applies(alias.valid_from,alias.valid_to,item.cohort)
                AND NOT EXISTS(
                    -- An intermediate successor may not apply in the selected year.
                    -- Follow its edges too, in case a later correction does apply.
                    WITH RECURSIVE replacements(id,lo,hi) AS (
                        SELECT n.id,n.valid_from,n.valid_to FROM core.entity_designation n
                          WHERE n.supersedes_id=alias.id
                        UNION
                        SELECT n.id,n.valid_from,n.valid_to FROM core.entity_designation n
                          JOIN replacements p ON n.supersedes_id=p.id
                    )
                    SELECT FROM replacements r WHERE portal.applies(r.lo,r.hi,item.cohort)
                )))
    ),'owner_conflict');
END $$;

CREATE FUNCTION portal.validate_program(item portal.card) RETURNS void
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    PERFORM cur.check(EXISTS(
        SELECT FROM prg.program_version p JOIN prg.program pr ON pr.id=p.entity_id
        JOIN prg.direction_version d ON d.entity_id=pr.direction_id
        WHERE p.organization_id=item.organization_id AND d.organization_id=item.organization_id
          AND p.version_id=item.program_version_id AND d.version_id=item.direction_version_id
          AND d.official_code=item.code AND d.level_code=item.level_code AND d.name=item.direction
          AND (p.program_kind='other') = (item.route_scope IS NOT DISTINCT FROM 'direction')
          AND p.name=coalesce(item.academic_name,item.title) AND p.status='active' AND d.status='active'
          AND (p.first_admission_year IS NULL OR item.cohort IS NULL OR p.first_admission_year<=item.cohort)
          AND portal.applies(p.valid_from,p.valid_to,item.cohort)
          AND portal.applies(d.valid_from,d.valid_to,item.cohort)
          AND EXISTS (SELECT FROM ing.idempotency_record binding
              WHERE binding.scope='prg.create_program:'||item.organization_id::text
                AND binding.idempotency_key='rc:program:'||coalesce(item.academic_key,item.program_key)
                AND binding.state='completed' AND binding.result_json->>'entity_id'=p.entity_id::text)
          AND p.version_id=portal.academic_choice('program',p.entity_id,item.organization_id,item.cohort)
          AND d.version_id=portal.academic_choice('direction',d.entity_id,item.organization_id,item.cohort)
    ), 'academic_scope');
END $$;

CREATE FUNCTION portal.validate_implementation(item portal.card) RETURNS void
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    PERFORM cur.check(EXISTS(
        SELECT FROM prg.implementation_version v
        JOIN prg.program_version p ON p.entity_id=v.program_id AND p.organization_id=v.organization_id
        WHERE v.version_id=item.implementation_version_id AND v.organization_id=item.organization_id
          AND v.admission_year=item.cohort AND p.version_id=item.program_version_id AND v.status='active'
          AND portal.applies(v.valid_from,v.valid_to,item.cohort)
          AND (item.route_scope IS NULL OR
              (v.study_form_status='known' AND v.study_form=item.study_form AND
               v.duration_months IS NOT DISTINCT FROM item.duration_months AND
               v.delivery_mode IS NOT DISTINCT FROM item.delivery_mode))
          AND EXISTS (SELECT FROM ing.idempotency_record binding
              WHERE binding.scope='prg.create_implementation:'||item.organization_id::text
                AND binding.idempotency_key='rc:cohort:'||item.card_key
                AND binding.state='completed' AND binding.result_json->>'entity_id'=v.entity_id::text)
          AND v.version_id=portal.academic_choice('implementation',v.entity_id,item.organization_id,item.cohort)
    ), 'academic_scope');
END $$;

-- Check an incoming batch against all existing bindings before creating any
-- new canonical identity. A program may be known even when its intake is new.
-- Resolve current versions from immutable creation receipts, ignoring input IDs.
CREATE FUNCTION portal.require_known(o uuid, items jsonb) RETURNS void
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
DECLARE j jsonb; item portal.card; program_id uuid; implementation_id uuid;
BEGIN
    PERFORM cur.check(NOT EXISTS (
        SELECT FROM portal.institution i
        WHERE (i.organization_id=o) IS DISTINCT FROM (i.slug=items#>>'{0,organization}')
    ),'owner_conflict');
    IF NOT EXISTS (SELECT FROM core.organization WHERE id=o) THEN RETURN; END IF;
    FOR j IN SELECT value FROM jsonb_array_elements(items) LOOP
        item.organization_id:=o;
        item.university:=j->>'university';
        item.cohort:=(j->>'cohort')::integer;
        item.card_key:=j->>'id';
        item.program_key:=j->>'program';
        item.title:=j->>'name';
        item.level_code:=j->>'level';
        item.code:=j->>'code';
        item.direction:=j->>'direction';
        item.academic_key:=j#>>'{route,program}';
        item.academic_name:=j#>>'{route,name}';
        item.route_scope:=j#>>'{route,scope}';
        item.study_form:=j#>>'{route,study_form}';
        item.duration_months:=(j#>>'{route,duration_months}')::integer;
        item.delivery_mode:=j#>>'{route,delivery_mode}';
        PERFORM portal.validate_owner(item);
        SELECT (result_json->>'entity_id')::uuid INTO program_id
            FROM ing.idempotency_record WHERE scope='prg.create_program:'||o::text
              AND idempotency_key='rc:program:'||coalesce(item.academic_key,item.program_key)
              AND state='completed';
        SELECT (result_json->>'entity_id')::uuid INTO implementation_id
            FROM ing.idempotency_record WHERE scope='prg.create_implementation:'||o::text
              AND idempotency_key='rc:cohort:'||item.card_key AND state='completed';
        IF program_id IS NULL THEN
            PERFORM cur.check(implementation_id IS NULL,'academic_scope');
            PERFORM portal.intake_direction(o,item.level_code,item.code,item.direction,item.cohort);
            CONTINUE;
        END IF;
        SELECT portal.academic_choice('program',pr.id,o,item.cohort),
               portal.academic_choice('direction',pr.direction_id,o,item.cohort)
            INTO item.program_version_id,item.direction_version_id
            FROM prg.program pr WHERE pr.id=program_id;
        PERFORM portal.validate_program(item);
        IF implementation_id IS NOT NULL THEN
            item.implementation_version_id:=portal.academic_choice('implementation',implementation_id,o,item.cohort);
            PERFORM portal.validate_implementation(item);
        END IF;
    END LOOP;
END $$;
CREATE FUNCTION portal.validate_card(item portal.card) RETURNS void
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    PERFORM portal.validate_owner(item);
    PERFORM portal.validate_program(item);
    IF item.cohort IS NOT NULL THEN
        PERFORM portal.validate_implementation(item);
    END IF;
    IF item.edition_id IS NOT NULL THEN
        PERFORM cur.check(EXISTS(
            SELECT FROM cur.edition e JOIN cur.document d ON (d.organization_id,d.id)=(e.organization_id,e.document_id)
            JOIN cur.release r ON (r.organization_id,r.id)=(item.organization_id,item.curriculum_release)
            JOIN portal.source s ON (s.organization_id,s.id)=(item.organization_id,item.source_id)
            WHERE e.id=item.edition_id AND e.organization_id=item.organization_id
              AND e.cohort=item.cohort AND e.plan_key=item.program_key||':plan'
              AND e.implementation_version_id=item.implementation_version_id
              AND d.source_key=s.source_key AND d.origin=s.origin AND d.observed_at=s.observed_at
              AND ((item.coverage='parsed' AND d.sha256=s.sha256 AND e.coverage='parsed')
                OR (item.coverage='excerpt' AND d.media_type='application/json' AND e.coverage='outline'
                    AND convert_from(d.payload,'UTF8')::jsonb->>'upstream_sha256'=s.sha256))
              AND e.at_revision<=r.revision AND cur.has_current_document(e.organization_id,e.document_id,r.revision)
              AND NOT EXISTS(SELECT FROM cur.edition n WHERE n.organization_id=e.organization_id
                    AND n.plan_key=e.plan_key AND n.cohort=e.cohort AND n.at_revision BETWEEN e.at_revision+1 AND r.revision)
        ), 'curriculum_scope');
    END IF;

END $$;
CREATE FUNCTION portal.card_guard() RETURNS trigger
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    PERFORM portal.validate_card(NEW);
    RETURN NEW;
END $$;

-- Lock entity parents as well as cited versions. Every independent root
-- also needs an FK key-share lock. Validate only after those waits, using
-- a fresh statement snapshot (READ COMMITTED is required by activate).
CREATE FUNCTION portal.revalidate(item portal.card) RETURNS void
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    PERFORM FROM core.organization WHERE id=item.organization_id FOR UPDATE;
    PERFORM FROM prg.direction WHERE id=(
        SELECT entity_id FROM prg.direction_version WHERE version_id=item.direction_version_id) FOR UPDATE;
    PERFORM FROM prg.program WHERE id=(
        SELECT entity_id FROM prg.program_version WHERE version_id=item.program_version_id) FOR UPDATE;
    IF item.implementation_version_id IS NOT NULL THEN
        PERFORM FROM prg.implementation WHERE id=(
            SELECT entity_id FROM prg.implementation_version WHERE version_id=item.implementation_version_id) FOR UPDATE;
    END IF;
    PERFORM FROM core.organization_version WHERE entity_id=item.organization_id ORDER BY version_id FOR UPDATE;
    PERFORM FROM core.entity_designation WHERE subject_kind='organization' AND subject_id=item.organization_id
        AND designation_value=item.university ORDER BY id FOR UPDATE;
    PERFORM FROM prg.direction_version WHERE version_id=item.direction_version_id FOR UPDATE;
    PERFORM FROM prg.program_version WHERE version_id=item.program_version_id FOR UPDATE;
    IF item.implementation_version_id IS NOT NULL THEN
        PERFORM FROM prg.implementation_version WHERE version_id=item.implementation_version_id FOR UPDATE;
    END IF;
    PERFORM portal.validate_card(item);
END $$;

-- Evaluate the union of academic owners, including implementation participants.
-- All reads of earlier releases must also satisfy the present access policy.
CREATE FUNCTION portal.owners(c portal.card) RETURNS uuid[]
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
    SELECT ARRAY(
        SELECT unnest(prv.canonical_owner_orgs('program',p.entity_id))
            FROM prg.program_version p WHERE p.version_id=c.program_version_id
        UNION
        SELECT unnest(prv.canonical_owner_orgs('implementation',v.entity_id))
            FROM prg.implementation_version v WHERE v.version_id=c.implementation_version_id
        ORDER BY 1)
$$;

-- Ownership is part of the authority used for an emission and for a review.
-- Take the writer lock before entering an association or a new linked version.
-- Writers may overlap each other (ROW EXCLUSIVE), but not a SHARE reader or
-- the SHARE ROW EXCLUSIVE activation. These academic ledgers are append-only.
CREATE FUNCTION portal.guard_owner_change() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    LOCK TABLE portal.head IN ROW EXCLUSIVE MODE;
    RETURN NULL;
END $$;
REVOKE ALL ON FUNCTION portal.guard_owner_change() FROM PUBLIC;

DO $$
DECLARE ledger regclass;
BEGIN
    FOREACH ledger IN ARRAY ARRAY[
        'prg.program_owner'::regclass,'prg.program_version'::regclass,
        'prg.implementation_participant'::regclass,'prg.implementation_version'::regclass,
        'prg.implementation_unit'::regclass,'prg.implementation_campus'::regclass,
        'prg.profile_version'::regclass,'prg.education_standard_version'::regclass,
        'core.campus_version'::regclass,'core.campus_organization'::regclass,
        'core.joint_agreement_version'::regclass,'core.joint_agreement_participant'::regclass
    ] LOOP
        EXECUTE format('CREATE TRIGGER portal_guard_owners BEFORE INSERT OR UPDATE OR DELETE ON %s
                        FOR EACH STATEMENT EXECUTE FUNCTION portal.guard_owner_change()',ledger);
    END LOOP;
END $$;

-- Preserve the exact per-card scope as review evidence. Comparing only the
-- union of owners would miss changes between two programs of the same batch.
CREATE FUNCTION portal.review_evidence(batch uuid, fingerprint_input text) RETURNS text[]
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
    SELECT ARRAY[fingerprint_input] || ARRAY(
        SELECT jsonb_build_array(c.card_key,portal.owners(c))::text
          FROM portal.card c WHERE c.delivery_id=batch ORDER BY c.card_key COLLATE "C")
$$;

CREATE FUNCTION portal.partners(t text, op text, o uuid, delivery uuid, target text, obj text,
                                rel text, state text) RETURNS void
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
DECLARE partner uuid;
BEGIN
    FOR partner IN SELECT DISTINCT member FROM portal.card row_data,
        LATERAL unnest(portal.owners(row_data)) member
        WHERE row_data.delivery_id=delivery AND (target IS NULL OR row_data.card_key=target)
          AND member<>o ORDER BY member LOOP
        PERFORM portal.authorize(t,op,partner,obj,rel,state);
    END LOOP;
END $$;

CREATE TRIGGER card_scope BEFORE INSERT ON portal.card FOR EACH ROW EXECUTE FUNCTION portal.card_guard();


CREATE FUNCTION portal.stage(t text, o uuid, batch uuid, items jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    actor uuid; row_input jsonb; adm jsonb; exam jsonb; n integer; pos integer;
    fingerprint_input text := cur.hash(items); fault text; prior portal.delivery;
BEGIN
    actor := portal.authorize(t,'ingest',o,'batch','staging','draft');
    PERFORM cur.check(items IS NOT NULL AND batch IS NOT NULL,'invalid_delivery');
    LOCK TABLE portal.head IN SHARE MODE;
    PERFORM pg_advisory_xact_lock(hashtextextended('portal:delivery:'||batch::text,0));
    SELECT * INTO prior FROM portal.delivery WHERE id=batch;
    IF FOUND THEN
        IF (prior.organization_id,prior.actor_id,prior.fingerprint) IS DISTINCT FROM (o,actor,fingerprint_input)
        THEN RAISE EXCEPTION 'delivery_conflict' USING ERRCODE='23505'; END IF;
        PERFORM portal.partners(t,'ingest',o,batch,NULL,'batch','staging','draft');
        RETURN jsonb_build_object('id',batch,'replayed',true,'issue',prior.issue,'sha256',prior.fingerprint);
    END IF;
    BEGIN
        PERFORM cur.check(jsonb_typeof(items)='array' AND jsonb_array_length(items)>0,'empty_batch');
        -- Validate every row before looking up review evidence for the first row.
        PERFORM portal.require_batch(o,(SELECT jsonb_agg(value-ARRAY['observation_id','academic_decision_id',
                'program_version_id','direction_version_id','implementation_version_id','edition_id','curriculum_release']
                ORDER BY ord) FROM jsonb_array_elements(items) WITH ORDINALITY AS raw(value,ord)));
        INSERT INTO portal.delivery (id,organization_id,registered_organization_id,actor_id,fingerprint,payload)
            VALUES(batch,o,o,actor,fingerprint_input,items);
        FOR row_input IN SELECT value FROM jsonb_array_elements(items) LOOP
            PERFORM cur.check(jsonb_typeof(row_input)='object' AND
                row_input - ARRAY['id','organization','university','program','name','code','campus','level',
                    'direction','cohort','coverage','source','admission','route','implementation_version_id',
                    'edition_id','curriculum_release','program_version_id','direction_version_id','observation_id','academic_decision_id'] = '{}'::jsonb AND
                NOT EXISTS (SELECT FROM jsonb_each(row_input) WHERE
                    key NOT IN ('cohort','source','admission','route') AND jsonb_typeof(value)<>'string'
                    AND NOT (value='null'::jsonb AND key IN ('campus','implementation_version_id','edition_id','curriculum_release'))) AND
                ((row_input->'cohort'='null'::jsonb) OR
                 (jsonb_typeof(row_input->'cohort')='number' AND row_input->>'cohort' ~ '^[0-9]{4}$')) AND
                jsonb_typeof(row_input->'admission')='array','invalid_card');
            -- Check the entire curated observation, including the programme/campus
            -- identity and all published exam options. IDs resolved by the binder
            -- are not part of the upstream extract.
            PERFORM cur.check(EXISTS(
                SELECT FROM prv.observation x JOIN gov.editorial_decision g
                  ON g.organization_id=x.organization_id AND g.id=(row_input->>'academic_decision_id')::uuid
                WHERE x.organization_id=o AND x.id=(row_input->>'observation_id')::uuid
                  AND x.dataset_name='portal-intake' AND x.extraction_status='ok' AND x.epistemic_status='known'
                  AND x.observed_at=(row_input#>>'{source,observed_at}')::timestamptz
                  AND g.decision_kind='accept' AND g.status='effective' AND g.actor_id<>actor
                  AND g.target_refs=ARRAY[row_input->>'id']
                  AND g.evidence_refs=ARRAY[x.id::text,row_input#>>'{source,sha256}',row_input#>>'{source,locator}']
                  AND x.raw_value::jsonb=(row_input-ARRAY['observation_id','academic_decision_id',
                     'program_version_id','direction_version_id','implementation_version_id','edition_id','curriculum_release'])
            ), 'unbound_evidence');
            INSERT INTO portal.institution VALUES(o,row_input->>'organization') ON CONFLICT DO NOTHING;
            PERFORM cur.check(EXISTS(SELECT FROM portal.institution WHERE organization_id=o AND slug=row_input->>'organization'),
                              'owner_conflict');
            INSERT INTO portal.card VALUES(
                batch,o,row_input->>'id',row_input->>'program',row_input->>'university',row_input->>'code',
                row_input->>'name',row_input->>'campus',row_input->>'level',row_input->>'direction',
                (row_input->>'cohort')::integer,row_input->>'coverage',portal.source_ref(o,row_input->'source'),
                row_input#>>'{source,locator}',(row_input->>'program_version_id')::uuid,
                (row_input->>'direction_version_id')::uuid,(row_input->>'implementation_version_id')::uuid,
                (row_input->>'edition_id')::uuid,(row_input->>'curriculum_release')::uuid,
                (row_input->>'observation_id')::uuid,(row_input->>'academic_decision_id')::uuid,
                row_input#>>'{route,scope}',row_input#>>'{route,program}',row_input#>>'{route,name}',
                row_input#>>'{route,code}',row_input#>>'{route,study_form}',(row_input#>>'{route,duration_months}')::integer,
                row_input#>>'{route,delivery_mode}');
            n := 0;
            FOR adm IN SELECT value FROM jsonb_array_elements(row_input->'admission') LOOP
                n:=n+1;
                INSERT INTO portal.admission VALUES(batch,row_input->>'id',n,o,(adm->>'year')::integer,
                    adm->>'statement',portal.source_ref(o,adm->'source'),adm#>>'{source,locator}');
                pos:=0;
                FOR exam IN SELECT value FROM jsonb_array_elements(adm->'exams') LOOP
                    pos:=pos+1;
                    INSERT INTO portal.exam VALUES(batch,row_input->>'id',n,pos,exam->>'basis',exam->>'funding',
                        exam->>'subject',(exam->>'slot')::integer,exam->>'minimum_state',(exam->>'minimum')::integer,
                        exam->>'applicability');
                END LOOP;
            END LOOP;
        END LOOP;
    EXCEPTION WHEN data_exception OR integrity_constraint_violation THEN
        fault := CASE WHEN SQLSTATE='22023' AND SQLERRM IN
           ('invalid_card','invalid_route','inconsistent_batch','ambiguous_source','mixed_editions','conflicting_exams','owner_conflict','campaign_scope','curriculum_scope','source_fields',
            'source_origin_conflict','academic_scope','empty_batch','unbound_evidence','invalid_exam','unknown_education_level') THEN SQLERRM ELSE 'invalid_input_'||SQLSTATE END;
        INSERT INTO portal.delivery(id,organization_id,actor_id,fingerprint,payload,issue)
            VALUES(batch,o,actor,fingerprint_input,items,fault);
    END;
    PERFORM portal.partners(t,'ingest',o,batch,NULL,'batch','staging','draft');
    RETURN jsonb_build_object('id',batch,'replayed',false,'issue',fault,'sha256',fingerprint_input);
END $$;

CREATE FUNCTION portal.review_delivery(t text, o uuid, batch uuid, fingerprint_input text, rationale text)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE actor uuid; decision uuid; prior gov.editorial_decision; reviewed_head bigint;
BEGIN
    actor := portal.authorize(t,'decide',o,'batch','staging','draft');
    PERFORM cur.check(portal.with_text(rationale,2000),'invalid_delivery_review');
    LOCK TABLE portal.head IN SHARE MODE;
    PERFORM pg_advisory_xact_lock(hashtextextended('portal:delivery:'||batch::text,0));
    PERFORM cur.check(EXISTS(SELECT FROM portal.delivery WHERE organization_id=o AND id=batch AND issue IS NULL
        AND fingerprint=fingerprint_input AND actor_id<>actor), 'invalid_delivery_review');
    PERFORM portal.partners(t,'decide',o,batch,NULL,'batch','staging','draft');
    SELECT d.* INTO prior FROM portal.review r JOIN gov.editorial_decision d ON d.id=r.decision_id
        WHERE r.delivery_id=batch;
    IF FOUND THEN
        IF prior.evidence_refs IS DISTINCT FROM portal.review_evidence(batch,fingerprint_input)
        THEN RAISE EXCEPTION 'stale_review' USING ERRCODE='P0001'; END IF;
        IF (prior.actor_id,prior.rationale) IS DISTINCT FROM (actor,rationale)
        THEN RAISE EXCEPTION 'review_conflict' USING ERRCODE='23505'; END IF;

        RETURN prior.id;
    END IF;
    INSERT INTO gov.editorial_decision(organization_id,decision_kind,actor_id,rationale,target_refs,evidence_refs)
        VALUES(o,'accept',actor,rationale,ARRAY[batch::text],portal.review_evidence(batch,fingerprint_input)) RETURNING id INTO decision;
    SELECT coalesce(revision,0) INTO reviewed_head FROM portal.head WHERE singleton FOR SHARE;
    INSERT INTO portal.review VALUES(batch,reviewed_head,decision);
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
    c portal.card; chosen portal.delta; item record; proof text; accepted_head bigint;
BEGIN
    PERFORM cur.check(op IN ('install','publish','revoke','rollback') AND command_key IS NOT NULL
       AND ((op='install')=(batch IS NOT NULL)) AND ((op='install')=(card_id IS NULL))
       AND ((op='publish')=(correction IS NOT NULL)) AND ((op='rollback')=(restore_from IS NOT NULL)),
       'invalid_operation');
    -- The singleton is a publication barrier. Take the conflicting table
    -- lock before reading it, including a replay that returns early.
    LOCK TABLE portal.head IN SHARE ROW EXCLUSIVE MODE;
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
    PERFORM portal.partners(t,'publish',o,coalesce(batch,old.delivery_id),card_id,
        coalesce(card_id,'batch'),coalesce(expected::text,'initial'),'canonical');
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
        SELECT r.decision_id,d.fingerprint,r.reviewed_revision INTO decision,proof,accepted_head
          FROM portal.review r JOIN portal.delivery d ON d.id=r.delivery_id
          JOIN gov.editorial_decision g ON g.id=r.decision_id
          WHERE d.id=batch AND d.organization_id=o AND d.issue IS NULL AND g.status='effective'
            AND g.actor_id<>actor AND g.organization_id=o AND d.actor_id<>actor;
        PERFORM cur.check(decision IS NOT NULL AND EXISTS(SELECT FROM portal.card WHERE delivery_id=batch),
                          'review_required');
        IF (SELECT g.evidence_refs FROM gov.editorial_decision g WHERE g.id=decision)
           IS DISTINCT FROM portal.review_evidence(batch,proof) THEN
            RAISE EXCEPTION 'stale_review' USING ERRCODE='P0001';
        END IF;
        -- A caller who knows today's head UUID cannot carry an older review
        -- past a subsequent edit of one of the reviewed cards.
        IF EXISTS(SELECT FROM portal.card incoming JOIN portal.current_card a USING(card_key)
            WHERE incoming.delivery_id=batch AND a.revision>accepted_head) THEN
            RAISE EXCEPTION 'stale_review' USING ERRCODE='P0001';
        END IF;
        -- A competing publication can win after both observations passed preflight.
        PERFORM portal.require_sources(o,(SELECT payload FROM portal.delivery WHERE id=batch));
        -- A slug can never be reassigned to a different owner / program / intake.
        PERFORM cur.check(NOT EXISTS(
            SELECT FROM portal.card incoming JOIN portal.current_card a USING(card_key)
            JOIN portal.delta d ON (d.card_key,d.revision)=(a.card_key,a.revision)
            JOIN portal.card prev ON (prev.card_key,prev.delivery_id)=(a.card_key,d.delivery_id)
            WHERE incoming.delivery_id=batch AND
                (incoming.organization_id,incoming.program_key,incoming.cohort,incoming.campus,
                 incoming.academic_key,incoming.route_scope,incoming.publisher_code)
                IS DISTINCT FROM (prev.organization_id,prev.program_key,prev.cohort,prev.campus,
                 prev.academic_key,prev.route_scope,prev.publisher_code)
        ),'identity_conflict');
        -- (university, upstream programme or route, campus, intake) owns one
        -- permanent card key. Keep tombstones in this lookup after withdrawal.
        PERFORM cur.check(NOT EXISTS (
            SELECT FROM portal.card incoming JOIN portal.card other
                ON (other.organization_id,other.program_key)=(incoming.organization_id,incoming.program_key)
                AND (other.campus,other.cohort) IS NOT DISTINCT FROM (incoming.campus,incoming.cohort)
                AND other.card_key<>incoming.card_key
            WHERE incoming.delivery_id=batch AND (other.delivery_id=batch OR EXISTS(
                SELECT FROM portal.delta d WHERE (d.card_key,d.delivery_id)=(other.card_key,other.delivery_id)))
        ),'identity_conflict');
        -- A re-sent old source cannot silently resurrect a retracted card,
        -- or hide a later correction under a different delivery identifier.
        PERFORM cur.check(NOT EXISTS(
            SELECT FROM portal.card incoming JOIN portal.current_card a USING(card_key)
            JOIN portal.delta d ON (d.card_key,d.revision)=(a.card_key,a.revision)
            JOIN portal.card prev ON (prev.card_key,prev.delivery_id)=(a.card_key,d.delivery_id)
            JOIN portal.source next_doc ON next_doc.id=incoming.source_id
            JOIN portal.source prior_doc ON prior_doc.id=prev.source_id
            WHERE incoming.delivery_id=batch AND (d.withdrawn OR d.note IS NOT NULL)
              AND (prior_doc.sha256=next_doc.sha256 OR prior_doc.observed_at>=next_doc.observed_at)
        ),'reviewed_replacement_required');
        -- Compare every incoming version with the whole accepted history.
        -- Dropping an admission from one release must not reset its watermark.
        PERFORM cur.check(NOT EXISTS(
            WITH incoming AS (
                SELECT card_key,'academic' AS purpose,source_id FROM portal.card WHERE delivery_id=batch
                UNION ALL SELECT card_key,'admission',source_id FROM portal.admission WHERE delivery_id=batch
            ), previous AS (
                SELECT d.card_key,'academic' AS purpose,earlier.source_id
                FROM portal.delta d JOIN portal.card earlier USING(card_key,delivery_id)
                UNION ALL
                SELECT d.card_key,'admission',a.source_id
                FROM portal.delta d JOIN portal.admission a USING(card_key,delivery_id)
            )
            SELECT FROM incoming x JOIN previous y USING(card_key,purpose)
            JOIN portal.source newer ON newer.id=x.source_id
            JOIN portal.source prior_doc ON prior_doc.id=y.source_id
            WHERE newer.source_key=prior_doc.source_key
              AND (prior_doc.observed_at>newer.observed_at OR
                    (prior_doc.observed_at=newer.observed_at AND prior_doc.sha256<>newer.sha256))
        ),'older_or_ambiguous_evidence');
        PERFORM portal.revalidate(current_row) FROM portal.card current_row
            WHERE current_row.delivery_id=batch ORDER BY current_row.program_version_id,current_row.card_key;
        FOR item IN SELECT DISTINCT curriculum_release FROM portal.card WHERE delivery_id=batch LOOP
            PERFORM portal.lock_curriculum(o,item.curriculum_release);
        END LOOP;
        INSERT INTO portal.plan_projection
            SELECT incoming_card.organization_id,incoming_card.curriculum_release,incoming_card.edition_id,portal.derive_route(incoming_card),
                   portal.terms(incoming_card.organization_id,incoming_card.edition_id)
            FROM portal.card incoming_card WHERE incoming_card.delivery_id=batch AND incoming_card.edition_id IS NOT NULL
            ON CONFLICT DO NOTHING;
    ELSE
        IF old.withdrawn THEN RAISE EXCEPTION 'withdrawn_program' USING ERRCODE='P0002'; END IF;
        PERFORM portal.authorize(t,'edit',o,card_id,expected::text,'canonical');
        PERFORM portal.partners(t,'edit',o,old.delivery_id,card_id,card_id,expected::text,'canonical');
        SELECT sha256 INTO STRICT doc_hash FROM portal.source WHERE id=c.source_id;
        proof:=doc_hash;
        IF op='publish' THEN
            PERFORM cur.check(jsonb_typeof(correction)='object' AND
                correction - ARRAY['locator','note','source_sha256']='{}'::jsonb
                AND jsonb_typeof(correction->'locator')='string' AND jsonb_typeof(correction->'note')='string'
                AND portal.with_text(correction->>'locator',240)
                AND portal.with_text(correction->>'note',500)
                AND jsonb_typeof(correction->'source_sha256')='string'
                AND correction->>'source_sha256'=doc_hash,'invalid_source_correction');
        ELSIF op='rollback' THEN
            SELECT d.* INTO chosen FROM portal.delta d JOIN portal.release r ON r.id=restore_from
                WHERE d.card_key=card_id AND d.revision<=r.revision ORDER BY d.revision DESC LIMIT 1;
            PERFORM cur.check(FOUND AND NOT chosen.withdrawn AND chosen.delivery_id=old.delivery_id
                              AND chosen.revision<old.revision,'invalid_rollback');
            PERFORM portal.authorize(t,'read',o,card_id,restore_from::text,'history');
            PERFORM portal.partners(t,'read',o,old.delivery_id,card_id,card_id,restore_from::text,'history');
        END IF;
        IF op<>'revoke' THEN
            PERFORM portal.revalidate(c);
            PERFORM portal.lock_curriculum(o,c.curriculum_release);
        END IF;
        INSERT INTO gov.editorial_decision(organization_id,decision_kind,actor_id,rationale,target_refs,evidence_refs,
                                          before_value,after_value)
           VALUES(o,CASE WHEN op='revoke' THEN 'retract' ELSE 'correct' END,actor,
               coalesce(correction->>'note','Portal '||op),ARRAY[card_id,expected::text],
               ARRAY[doc_hash,CASE WHEN op='rollback' THEN coalesce(chosen.locator,c.locator)
                        ELSE coalesce(correction->>'locator',old.locator,c.locator) END],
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
    PERFORM portal.refresh_listing(o,n);
    UPDATE portal.head SET revision=n WHERE singleton;
    INSERT INTO portal.outbox(release_id,event_type) VALUES(next_release.id,op);
    PERFORM portal.authorize(t,'publish',o,coalesce(card_id,'batch'),coalesce(expected::text,'initial'),'canonical');
    PERFORM portal.partners(t,'publish',o,coalesce(batch,old.delivery_id),card_id,
        coalesce(card_id,'batch'),coalesce(expected::text,'initial'),'canonical');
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
        'review_decision_id',review.decision_id,'program_version_id',c.program_version_id,
        'direction_version_id',c.direction_version_id,'implementation_version_id',c.implementation_version_id,
        'curriculum_release',c.curriculum_release,
        'route',CASE WHEN c.route_scope IS NOT NULL THEN jsonb_build_object(
            'scope',c.route_scope,'program',c.academic_key,'name',c.academic_name,'code',c.publisher_code,
            'study_form',c.study_form,'duration_months',c.duration_months,'delivery_mode',c.delivery_mode) END,
        'code',c.code,'name',c.title,'campus',c.campus,'level',c.level_code,'direction',c.direction,
        'cohort',c.cohort,'release_id',rel,'coverage',c.coverage,
        'source',portal.source_info(s,coalesce(d.locator,c.locator)),
        'editorial',CASE WHEN d.note IS NOT NULL THEN
            jsonb_build_object('note',d.note,'locator',d.locator,'decision_id',d.decision_id) END,
        'admission',coalesce((SELECT jsonb_agg(jsonb_build_object('year',a.campaign_year,
            'statement',a.statement,'source',portal.source_info(proof,a.locator),
            'exams',coalesce((SELECT jsonb_agg(jsonb_build_object(
                'basis',e.basis,'funding',e.funding,'subject',e.subject,'slot',e.slot,
                'minimum_state',e.minimum_state,'minimum',e.minimum,'applicability',e.applicability)
                ORDER BY e.ordinal) FROM portal.exam e
                WHERE (e.delivery_id,e.card_key,e.admission_ordinal)=(a.delivery_id,a.card_key,a.ordinal)),'[]'::jsonb)
            ) ORDER BY a.ordinal)
            FROM portal.admission a JOIN portal.source proof ON proof.id=a.source_id
            WHERE (a.delivery_id,a.card_key)=(c.delivery_id,c.card_key)),'[]'::jsonb))
    FROM portal.source s, portal.institution i, portal.review review
    WHERE s.id=c.source_id AND i.organization_id=c.organization_id AND review.delivery_id=c.delivery_id
$$;

-- Both the addressable writer and the independent full recomputation use
-- these two deterministic projections. Only refresh the affected university.
CREATE FUNCTION portal.list_row(c portal.card,d portal.delta,slug text)
RETURNS portal.list_item LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp SET timezone='UTC' AS $$
    SELECT c.card_key,d.revision,c.organization_id,slug,c.university,c.cohort,c.curriculum_release,
        lower(concat_ws(' ',c.title,c.code,c.university,c.direction,c.campus,slug) COLLATE "und-x-icu"),
        portal.summary(c,d,NULL) - 'release_id'
$$;
CREATE FUNCTION portal.facets(o uuid) RETURNS SETOF portal.list_facet
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
    SELECT min(l.card_key),l.organization_id,l.slug,min(l.university),l.cohort,l.curriculum_release
    FROM portal.list_item l WHERE o IS NULL OR l.organization_id=o
    GROUP BY l.organization_id,l.slug,l.cohort,l.curriculum_release
$$;
CREATE FUNCTION portal.refresh_listing(o uuid,n bigint) RETURNS void
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    DELETE FROM portal.list_facet WHERE organization_id=o;
    DELETE FROM portal.list_item l USING portal.delta d WHERE d.revision=n AND l.card_key=d.card_key;
    INSERT INTO portal.list_item SELECT item.*
        FROM portal.delta d JOIN portal.card c USING(delivery_id,card_key)
        JOIN portal.institution i USING(organization_id)
        CROSS JOIN LATERAL portal.list_row(c,d,i.slug) item
        WHERE d.revision=n AND NOT d.withdrawn;
    INSERT INTO portal.list_facet SELECT * FROM portal.facets(o);
END $$;

-- Within one stable snapshot all possible owners are covered iff every
-- registered organization is covered. Otherwise the caller must perform the
-- full per-card partner check, including new owners of old versions.
CREATE FUNCTION portal.complete_page(visible uuid[],rel portal.release,query_string text,
    slug_filter text,year_filter integer,max_rows integer,after_key text) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path=pg_catalog,pg_temp SET plan_cache_mode=force_custom_plan AS $$
DECLARE result jsonb;
BEGIN
    IF EXISTS (SELECT FROM core.organization o WHERE NOT o.id=ANY(visible)) THEN
        RETURN NULL;
    END IF;
    WITH active AS MATERIALIZED (
        SELECT h.organization_id,r.id FROM cur.head h JOIN cur.release r
           ON (h.organization_id,h.active_release,h.revision)=(r.organization_id,r.id,r.revision)
    ), groups AS MATERIALIZED (
        SELECT f.slug,f.university,f.cohort FROM portal.list_facet f WHERE f.curriculum_release IS NULL
           OR (f.organization_id,f.curriculum_release) IN (SELECT organization_id,id FROM active)
    ), candidates AS MATERIALIZED (
        SELECT l.card_key,l.body FROM portal.list_item l
        WHERE (slug_filter IS NULL OR l.slug=slug_filter)
          AND (after_key IS NULL OR l.card_key>after_key)
          AND (year_filter IS NULL OR l.cohort=year_filter)
          AND (l.curriculum_release IS NULL OR (l.organization_id,l.curriculum_release) IN (SELECT organization_id,id FROM active))
          AND (nullif(btrim(query_string),'') IS NULL OR
              strpos(l.search_text,lower(btrim(query_string) COLLATE "und-x-icu"))>0)
        ORDER BY l.card_key LIMIT max_rows+1
    ), matches AS MATERIALIZED (
        SELECT * FROM candidates ORDER BY card_key LIMIT max_rows
    )
    SELECT jsonb_build_object('release_id',rel.id,'manifest_sha256',rel.manifest_sha256,
        'next_after',CASE WHEN (SELECT count(*) FROM candidates)>max_rows
            THEN (SELECT max(card_key) FROM matches) END,
        'items',coalesce((SELECT jsonb_agg(m.body||jsonb_build_object('release_id',rel.id) ORDER BY m.card_key)
            FROM matches m),'[]'::jsonb),
        'facets',jsonb_build_object(
            'organizations',coalesce((SELECT jsonb_agg(jsonb_build_object('organization',slug,'university',title)
                ORDER BY slug) FROM (SELECT slug,min(university) AS title FROM groups GROUP BY slug) u),'[]'::jsonb),
            'years',coalesce((SELECT jsonb_agg(DISTINCT cohort ORDER BY cohort)
                FROM groups WHERE cohort IS NOT NULL),'[]'::jsonb))) INTO result;
    RETURN result;
END $$;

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

CREATE FUNCTION portal.derive_route(c portal.card) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path=pg_catalog,pg_temp SET timezone='UTC' AS $$
DECLARE snap jsonb; edition_data jsonb;
BEGIN
    snap:=cur.snapshot(c.organization_id,c.curriculum_release,c.program_key||':plan',NULL);
    SELECT value INTO edition_data FROM jsonb_array_elements(snap->'editions')
        WHERE value->>'id'=c.edition_id::text;
    PERFORM cur.check(edition_data IS NOT NULL AND snap->>'status'='ready','missing_edition');
    RETURN jsonb_build_object('edition',edition_data,'requirements',snap->'requirements');
END $$;

CREATE FUNCTION portal.card_at(t text, card_id text, historical uuid, expected uuid, with_terms boolean)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp SET timezone='UTC' AS $$
DECLARE
    base bigint; rel portal.release; d portal.delta; c portal.card; scope_status text;
    plan_data jsonb; partner uuid; summary_data jsonb;
BEGIN
    IF historical IS NULL THEN
        -- A shared table lock protects this one-row table through response
        -- emission without writing a tuple lock (MultiXact) on every GET.
        LOCK TABLE portal.head IN SHARE MODE;
        SELECT revision INTO base FROM portal.head WHERE singleton;
        SELECT * INTO rel FROM portal.release WHERE revision=base;
        scope_status:='public';
    ELSE
        IF NOT pg_has_role(session_user,'andromeda_db2_editor','member') THEN
            RAISE EXCEPTION 'history_requires_editor_role' USING ERRCODE='42501';
        END IF;
        -- Even the historical payload is gated by the current set of owners.
        LOCK TABLE portal.head IN SHARE MODE;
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
    IF c.edition_id IS NOT NULL THEN
        PERFORM portal.authorize(t,'read',c.organization_id,card_id,rel.id::text,scope_status);
        IF historical IS NULL THEN PERFORM portal.lock_curriculum(c.organization_id,c.curriculum_release); END IF;
        SELECT CASE WHEN with_terms THEN p.route||jsonb_build_object('terms',p.terms) ELSE p.route END
            INTO STRICT plan_data FROM portal.plan_projection p
            WHERE (p.organization_id,p.curriculum_release,p.edition_id)=
                  (c.organization_id,c.curriculum_release,c.edition_id);
    END IF;
    PERFORM portal.authorize(t,'read',c.organization_id,card_id,rel.id::text,scope_status);
    FOREACH partner IN ARRAY portal.owners(c) LOOP
        IF partner<>c.organization_id THEN
            PERFORM portal.authorize(t,'read',partner,card_id,rel.id::text,scope_status);
        END IF;
    END LOOP;
    IF historical IS NULL THEN
        -- The projection is maintained by activate in the transaction that
        -- advances head. Read the exact delta after rechecking current grants.
        SELECT l.body INTO STRICT summary_data FROM portal.list_item l
            WHERE (l.card_key,l.revision,l.organization_id)=(d.card_key,d.revision,c.organization_id);
        RETURN summary_data||jsonb_build_object('release_id',rel.id,'plan',plan_data);
    END IF;
    RETURN portal.summary(c,d,rel.id)||jsonb_build_object('plan',plan_data);
END $$;

-- Set equivalent of gov._access_reason for the one list endpoint. An explicit
-- object grant can retrieve one item but must not reveal a list or its facets.
-- The caller holds the global gate and checks the session and grants twice.
CREATE FUNCTION portal.visible_organizations(t text, rel uuid) RETURNS uuid[]
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
DECLARE s record; today date:=(clock_timestamp() AT TIME ZONE 'UTC')::date; allowed uuid[];
BEGIN
    SELECT * INTO s FROM gov._resolve_session(t);
    IF s.authorization_version IS DISTINCT FROM gov.ensure_global_epoch() THEN
        RAISE EXCEPTION 'stale_epoch' USING ERRCODE='42501';
    END IF;
    WITH grants AS MATERIALIZED (
        SELECT g.organization_scope_kind kind, g.organization_scope_value org
        FROM gov.permission_grant g WHERE (g.actor_id=s.actor_id OR g.role_code=ANY(s.roles))
            AND g.permission_code='read' AND g.object_scope_kind='unrestricted'
            AND (g.module_scope_kind='unrestricted' OR (g.module_scope_kind='explicit' AND g.module_scope_value='portal'))
            AND (g.release_scope_kind='unrestricted' OR (g.release_scope_kind='explicit' AND g.release_scope_value=rel::text))
            AND (g.operation_scope_kind='unrestricted' OR (g.operation_scope_kind='explicit' AND g.operation_scope_value='read'))
            AND (g.data_status_scope_kind='unrestricted' OR (g.data_status_scope_kind='explicit' AND g.data_status_scope_value='public'))
            AND g.status='active' AND g.revoked_at IS NULL
            AND (g.valid_from<=today OR (g.valid_from_open AND g.valid_from IS NULL))
            AND (g.valid_to>today OR (g.valid_to_open AND g.valid_to IS NULL))
    ) SELECT array_agg(organization_id ORDER BY organization_id) INTO allowed FROM core.organization AS registered(organization_id)
       WHERE EXISTS(SELECT FROM grants WHERE kind='unrestricted')
          OR organization_id::text IN (SELECT org FROM grants WHERE kind='explicit');
    IF allowed IS NULL THEN RAISE EXCEPTION 'access_denied' USING ERRCODE='42501'; END IF;
    RETURN allowed;
END $$;

CREATE FUNCTION portal.catalog(t text, query_string text, slug_filter text, year_filter integer,
                               max_rows integer, after_key text DEFAULT NULL, expected uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp SET timezone='UTC' AS $$
DECLARE
    base bigint; rel portal.release; visible uuid[]; result jsonb;
BEGIN
    max_rows:=coalesce(max_rows,100);
    PERFORM cur.check(max_rows BETWEEN 1 AND 500
        AND (after_key IS NULL OR (expected IS NOT NULL AND after_key ~ '^[a-zA-Z0-9_-]{1,160}$'))
        AND (year_filter IS NULL OR year_filter BETWEEN 1900 AND 2300)
        AND coalesce(length(query_string),0)<=320,'invalid_search');
    LOCK TABLE portal.head IN SHARE MODE;
    SELECT revision INTO base FROM portal.head WHERE singleton;
    SELECT * INTO rel FROM portal.release WHERE revision=base;
    IF NOT FOUND THEN RAISE EXCEPTION 'catalog_unavailable' USING ERRCODE='P0001'; END IF;
    IF expected IS NOT NULL AND rel.id IS DISTINCT FROM expected THEN
        RAISE EXCEPTION 'stale_release' USING ERRCODE='P0001';
    END IF;
    PERFORM pg_advisory_xact_lock_shared(hashtextextended('gov:access:global',0));
    visible:=portal.visible_organizations(t,rel.id);
    PERFORM pg_advisory_xact_lock_shared(hashtextextended('gov:access:org:'||org::text,0))
        FROM unnest(visible) AS owners(org) ORDER BY org;
    -- The common validator also checks transaction isolation and attached runs.
    PERFORM portal.authorize(t,'read',visible[1],'catalog',rel.id::text,'public');
    PERFORM FROM cur.head h WHERE h.organization_id=ANY(visible) ORDER BY h.organization_id FOR SHARE;
    result:=portal.complete_page(visible,rel,query_string,slug_filter,year_filter,max_rows,after_key);
    IF result IS NULL THEN
    WITH allowed AS MATERIALIZED (
        SELECT c,d,i.slug FROM portal.current_card a JOIN portal.delta d USING(card_key,revision)
        JOIN portal.card c USING(card_key,delivery_id) JOIN portal.institution i USING(organization_id)
        JOIN prg.program_version pv ON pv.version_id=c.program_version_id
        JOIN prg.program mp ON mp.id=pv.entity_id
        JOIN prg.direction dir ON dir.id=mp.direction_id AND dir.organization_id=ANY(visible)
        LEFT JOIN prg.implementation_version iv ON iv.version_id=c.implementation_version_id
        WHERE NOT d.withdrawn AND c.organization_id=ANY(visible)
          AND NOT EXISTS (SELECT FROM prg.program_owner po WHERE po.program_id=pv.entity_id
                          AND NOT po.organization_id=ANY(visible))
          AND NOT EXISTS (SELECT FROM prg.program_version v WHERE v.entity_id=pv.entity_id
                          AND NOT v.organization_id=ANY(visible))
          AND NOT EXISTS (SELECT FROM prg.implementation_participant ip WHERE ip.implementation_id=iv.entity_id
                          AND NOT ip.organization_id=ANY(visible))
          AND (iv.entity_id IS NULL OR (
               NOT EXISTS (SELECT FROM prg.implementation_version v WHERE v.entity_id=iv.entity_id AND
                 (v.standard_id IS NOT NULL OR v.joint_agreement_id IS NOT NULL OR v.profile_id IS NOT NULL
                  OR NOT v.organization_id=ANY(visible)))
               AND NOT EXISTS (SELECT FROM prg.implementation_unit u WHERE u.implementation_id=iv.entity_id)
               AND NOT EXISTS (SELECT FROM prg.implementation_campus x WHERE x.implementation_id=iv.entity_id))
               OR portal.owners(c)<@visible)
          AND (c.curriculum_release IS NULL OR EXISTS(
             SELECT FROM cur.head h JOIN cur.release r ON (r.organization_id,r.id)=(h.organization_id,h.active_release)
             WHERE h.organization_id=c.organization_id AND r.id=c.curriculum_release AND h.revision=r.revision))
    ), candidates AS MATERIALIZED (
        SELECT * FROM allowed WHERE (slug_filter IS NULL OR slug=slug_filter)
         AND (after_key IS NULL OR (c).card_key>after_key)
         AND (year_filter IS NULL OR (c).cohort=year_filter)
         AND (nullif(btrim(query_string),'') IS NULL OR strpos(
             lower(concat_ws(' ',(c).title,(c).code,(c).university,(c).direction,(c).campus,slug) COLLATE "und-x-icu"),
             lower(btrim(query_string) COLLATE "und-x-icu"))>0)
        ORDER BY (c).card_key LIMIT max_rows+1
    ), matches AS MATERIALIZED (
        SELECT * FROM candidates ORDER BY (c).card_key LIMIT max_rows
    )
    SELECT jsonb_build_object('release_id',rel.id,'manifest_sha256',rel.manifest_sha256,
        'next_after',CASE WHEN (SELECT count(*) FROM candidates)>max_rows
            THEN (SELECT max((c).card_key) FROM matches) END,
        'items',coalesce((SELECT jsonb_agg(portal.summary(m.c,m.d,rel.id) ORDER BY (m.c).card_key)
            FROM matches m),'[]'::jsonb),
        'facets',jsonb_build_object(
            'organizations',coalesce((SELECT jsonb_agg(jsonb_build_object('organization',slug,'university',title)
                ORDER BY slug) FROM (SELECT slug,min((c).university) AS title FROM allowed GROUP BY slug) u),'[]'::jsonb),
            'years',coalesce((SELECT jsonb_agg(DISTINCT (c).cohort ORDER BY (c).cohort)
                FROM allowed WHERE (c).cohort IS NOT NULL),'[]'::jsonb))) INTO result;
    END IF;
    IF visible IS DISTINCT FROM portal.visible_organizations(t,rel.id) THEN
        RAISE EXCEPTION 'stale_permissions' USING ERRCODE='42501';
    END IF;
    RETURN result;
END $$;

DO $$
DECLARE tab text;
BEGIN
    FOR tab IN SELECT tablename FROM pg_tables WHERE schemaname='portal' LOOP
        EXECUTE format('ALTER TABLE portal.%I ENABLE ROW LEVEL SECURITY',tab);
        IF tab NOT IN ('head','current_card','list_item','list_facet') THEN
            EXECUTE format('CREATE TRIGGER immutable BEFORE UPDATE OR DELETE ON portal.%I
                           FOR EACH ROW EXECUTE FUNCTION prv.immutable_row()',tab);
        END IF;
    END LOOP;
END $$;
REVOKE ALL ON ALL TABLES IN SCHEMA portal FROM PUBLIC;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA portal FROM PUBLIC;
GRANT USAGE ON SCHEMA portal TO andromeda_db2_reader,andromeda_db2_editor,andromeda_db2_importer,andromeda_db2_reviewer;
GRANT EXECUTE ON FUNCTION portal.check_input(text,uuid,jsonb) TO andromeda_db2_importer;
GRANT EXECUTE ON FUNCTION portal.stage(text,uuid,uuid,jsonb) TO andromeda_db2_importer;
GRANT EXECUTE ON FUNCTION portal.review_delivery(text,uuid,uuid,text,text) TO andromeda_db2_reviewer;
GRANT EXECUTE ON FUNCTION portal.activate(text,uuid,uuid,uuid,text,uuid,text,jsonb,uuid) TO andromeda_db2_editor;
GRANT EXECUTE ON FUNCTION portal.card_at(text,text,uuid,uuid,boolean) TO andromeda_db2_reader,andromeda_db2_editor;
GRANT EXECUTE ON FUNCTION portal.catalog(text,text,text,integer,integer,text,uuid) TO andromeda_db2_reader,andromeda_db2_editor;
GRANT EXECUTE ON FUNCTION portal.academic_binding(text,uuid,text,text,integer,jsonb) TO andromeda_db2_editor;
