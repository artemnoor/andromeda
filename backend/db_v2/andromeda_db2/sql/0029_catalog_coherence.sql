-- Replace 0025 listing and read functions, preserving the original ACLs.
-- cur.receive and cur.catalog invalidate a curriculum before its next
-- publication. A filtered page must never imply that these cards vanished.
LOCK TABLE portal.head IN SHARE ROW EXCLUSIVE MODE;

CREATE OR REPLACE FUNCTION portal.complete_page(visible uuid[],rel portal.release,query_string text,
    slug_filter text,year_filter integer,max_rows integer,after_key text) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path=pg_catalog,pg_temp SET plan_cache_mode=force_custom_plan AS $$
DECLARE result jsonb;
BEGIN
    IF EXISTS (SELECT FROM core.organization o WHERE NOT o.id=ANY(visible)) THEN
        RETURN NULL;
    END IF;
    -- Facets describe the full visible scope, regardless of filter or cursor.
    -- Each distinct (organization, curriculum release) is represented here.
    IF EXISTS (
        SELECT FROM portal.list_facet f WHERE f.curriculum_release IS NOT NULL
          AND NOT EXISTS (
            SELECT FROM cur.head h JOIN cur.release r
              ON (h.organization_id,h.active_release,h.revision)=(r.organization_id,r.id,r.revision)
            WHERE (h.organization_id,h.active_release)=(f.organization_id,f.curriculum_release)
          )
    ) THEN RAISE EXCEPTION 'catalog_unavailable' USING ERRCODE='P0001'; END IF;
    WITH groups AS MATERIALIZED (
        SELECT f.slug,f.university,f.cohort FROM portal.list_facet f
    ), candidates AS MATERIALIZED (
        SELECT l.card_key,l.body FROM portal.list_item l
        WHERE (slug_filter IS NULL OR l.slug=slug_filter)
          AND (after_key IS NULL OR l.card_key>after_key)
          AND (year_filter IS NULL OR l.cohort=year_filter)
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

CREATE OR REPLACE FUNCTION portal.catalog(t text, query_string text, slug_filter text, year_filter integer,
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
    -- Apply the same rule as complete_page after the visibility check. Cards
    -- outside this principal's scope must never influence results or errors.
    SELECT CASE WHEN EXISTS (
        SELECT FROM allowed a WHERE (a.c).curriculum_release IS NOT NULL
          AND NOT EXISTS (
            SELECT FROM cur.head h JOIN cur.release r
              ON (h.organization_id,h.active_release,h.revision)=(r.organization_id,r.id,r.revision)
            WHERE (h.organization_id,h.active_release)=((a.c).organization_id,(a.c).curriculum_release)
          )
    ) THEN NULL ELSE jsonb_build_object('release_id',rel.id,'manifest_sha256',rel.manifest_sha256,
        'next_after',CASE WHEN (SELECT count(*) FROM candidates)>max_rows
            THEN (SELECT max((c).card_key) FROM matches) END,
        'items',coalesce((SELECT jsonb_agg(portal.summary(m.c,m.d,rel.id) ORDER BY (m.c).card_key)
            FROM matches m),'[]'::jsonb),
        'facets',jsonb_build_object(
            'organizations',coalesce((SELECT jsonb_agg(jsonb_build_object('organization',slug,'university',title)
                ORDER BY slug) FROM (SELECT slug,min((c).university) AS title FROM allowed GROUP BY slug) u),'[]'::jsonb),
            'years',coalesce((SELECT jsonb_agg(DISTINCT (c).cohort ORDER BY (c).cohort)
                FROM allowed WHERE (c).cohort IS NOT NULL),'[]'::jsonb))) END INTO result;
    IF result IS NULL THEN RAISE EXCEPTION 'catalog_unavailable' USING ERRCODE='P0001'; END IF;
    END IF;
    IF visible IS DISTINCT FROM portal.visible_organizations(t,rel.id) THEN
        RAISE EXCEPTION 'stale_permissions' USING ERRCODE='42501';
    END IF;
    RETURN result;
END $$;

CREATE OR REPLACE FUNCTION portal.card_at(t text, card_id text, historical uuid, expected uuid, with_terms boolean)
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
    -- Check all current owners before exposing a curriculum's availability.
    PERFORM portal.authorize(t,'read',c.organization_id,card_id,rel.id::text,scope_status);
    FOREACH partner IN ARRAY portal.owners(c) LOOP
        IF partner<>c.organization_id THEN
            PERFORM portal.authorize(t,'read',partner,card_id,rel.id::text,scope_status);
        END IF;
    END LOOP;
    IF c.edition_id IS NOT NULL THEN
        PERFORM portal.authorize(t,'read',c.organization_id,card_id,rel.id::text,scope_status);
        IF historical IS NULL THEN PERFORM portal.lock_curriculum(c.organization_id,c.curriculum_release); END IF;
        SELECT CASE WHEN with_terms THEN p.route||jsonb_build_object('terms',p.terms) ELSE p.route END
            INTO STRICT plan_data FROM portal.plan_projection p
            WHERE (p.organization_id,p.curriculum_release,p.edition_id)=
                  (c.organization_id,c.curriculum_release,c.edition_id);
    END IF;
    IF historical IS NULL THEN
        -- The projection is maintained by activate in the transaction that
        -- advances head. Read the exact delta after rechecking current grants.
        SELECT l.body INTO STRICT summary_data FROM portal.list_item l
            WHERE (l.card_key,l.revision,l.organization_id)=(d.card_key,d.revision,c.organization_id);
        RETURN summary_data||jsonb_build_object('release_id',rel.id,'plan',plan_data);
    END IF;
    RETURN portal.summary(c,d,rel.id)||jsonb_build_object('plan',plan_data);
END $$;

-- An operator must still be able to compare, review and repair a publication
-- while a curriculum is out of sync. Return only the release identifier,
-- with the same scope authorization, currency, and transaction barriers.
CREATE FUNCTION portal.publication_base(t text, expected uuid) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp SET timezone='UTC' AS $$
DECLARE base bigint; rel portal.release; visible uuid[];
BEGIN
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
    IF visible IS DISTINCT FROM portal.visible_organizations(t,rel.id) THEN
        RAISE EXCEPTION 'stale_permissions' USING ERRCODE='42501';
    END IF;
    RETURN jsonb_build_object('release_id',rel.id);
END $$;
REVOKE ALL ON FUNCTION portal.publication_base(text,uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION portal.publication_base(text,uuid) TO andromeda_db2_reader;
