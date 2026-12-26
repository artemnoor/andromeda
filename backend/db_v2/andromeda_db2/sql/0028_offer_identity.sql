-- Do not allow a concurrent activation between validating the old catalogue
-- and installing the guard. Use the same publication barrier as portal.activate.
LOCK TABLE portal.head IN SHARE ROW EXCLUSIVE MODE;

-- Unicode 16.0 Default_Ignorable_Code_Point, including standard and
-- supplementary variation selectors. Match code-point ranges, not locale
-- sort order. Strip before NFKC so combining marks can compose across an
-- invisible separator. Never modify the attributed observation or card.
-- https://www.unicode.org/Public/16.0.0/ucd/DerivedCoreProperties.txt
CREATE OR REPLACE FUNCTION portal.label_key(v text) RETURNS text
LANGUAGE sql IMMUTABLE STRICT SET search_path=pg_catalog,pg_temp AS $$
    SELECT btrim(regexp_replace(lower(normalize(regexp_replace(v COLLATE "C",
        U&'[\00AD\034F\061C\115F-\1160\17B4\17B5\180B-\180F\200B-\200F\202A-\202E\2060-\206F\3164\FE00-\FE0F\FEFF\FFA0\FFF0-\FFF8\+01BCA0-\+01BCA3\+01D173-\+01D17A\+0E0000-\+0E0FFF]',
        '', 'g'),NFKC) COLLATE "und-x-icu"),'[[:space:]]+',' ','g'))
$$;

-- An opaque upstream program / route identifier is not a display label.
-- Only the campus comparison uses the semantic key. NULL remains a distinct
-- absence of information. Include the current pointer of every tombstone.
CREATE FUNCTION portal.require_offer_keys(o uuid, items jsonb) RETURNS void
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    PERFORM cur.check(NOT EXISTS (
        WITH incoming AS (
            SELECT j->>'id' AS id, j->>'program' AS program,
                   (j->>'cohort')::integer AS cohort,
                   portal.label_key(j->>'campus') AS campus_key,
                   j#>>'{route,program}' AS academic, j#>>'{route,scope}' AS scope,
                   j#>>'{route,code}' AS route_code
              FROM jsonb_array_elements(items) j
        )
        SELECT FROM incoming GROUP BY program,cohort,campus_key HAVING count(*)>1
        UNION ALL
        SELECT FROM incoming x JOIN portal.card c
          ON c.organization_id=o AND c.program_key=x.program AND c.card_key<>x.id
         AND (c.cohort,portal.label_key(c.campus)) IS NOT DISTINCT FROM (x.cohort,x.campus_key)
        JOIN portal.delta d USING(card_key,delivery_id)
        JOIN portal.current_card k USING(card_key,revision)
        UNION ALL
        -- Also catch the inverse error before issuing academic commands.
        -- An existing ID cannot change its upstream identity or campus key.
        SELECT FROM incoming x JOIN portal.current_card k ON k.card_key=x.id
        JOIN portal.delta d USING(card_key,revision)
        JOIN portal.card c USING(card_key,delivery_id)
        WHERE (c.organization_id,c.program_key,c.cohort,portal.label_key(c.campus),
               c.academic_key,c.route_scope,c.publisher_code)
           IS DISTINCT FROM (o,x.program,x.cohort,x.campus_key,x.academic,x.scope,x.route_code)
    ),'identity_conflict');
END $$;

-- Existing field, source and academic checks retain their original ordering.
-- Reuse the private 0025 validator for check_input and direct staging.
ALTER FUNCTION portal.require_batch(uuid,jsonb) RENAME TO require_batch_fields;
CREATE FUNCTION portal.require_batch(o uuid, items jsonb) RETURNS void
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    PERFORM portal.require_batch_fields(o,items);
    PERFORM portal.require_offer_keys(o,items);
END $$;

-- Keep the 0025 staging contract and extend its safe list of stable receipt
-- codes with identity_conflict. Never return arbitrary SQL exception text.
CREATE OR REPLACE FUNCTION portal.stage(t text, o uuid, batch uuid, items jsonb) RETURNS jsonb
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
           ('invalid_card','invalid_route','inconsistent_batch','ambiguous_source','mixed_editions','conflicting_exams','owner_conflict','identity_conflict','campaign_scope','curriculum_scope','source_fields',
            'source_origin_conflict','academic_scope','empty_batch','unbound_evidence','invalid_exam','unknown_education_level') THEN SQLERRM ELSE 'invalid_input_'||SQLSTATE END;
        INSERT INTO portal.delivery(id,organization_id,actor_id,fingerprint,payload,issue)
            VALUES(batch,o,actor,fingerprint_input,items,fault);
    END;
    PERFORM portal.partners(t,'ingest',o,batch,NULL,'batch','staging','draft');
    RETURN jsonb_build_object('id',batch,'replayed',false,'issue',fault,'sha256',fingerprint_input);
END $$;

-- Check the raw input again for a pending review created under 0025-0027.
-- This also covers two competing, previously valid independent reviews.
-- A failure rolls back the release and its editorial decision in one statement.
CREATE FUNCTION portal.require_install_keys(o uuid, items jsonb) RETURNS void
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    PERFORM portal.require_offer_keys(o,items);
    PERFORM portal.require_extract(value - ARRAY['observation_id','academic_decision_id',
        'program_version_id','direction_version_id','implementation_version_id','edition_id','curriculum_release'])
      FROM jsonb_array_elements(items);
END $$;

REVOKE ALL ON FUNCTION portal.require_offer_keys(uuid,jsonb),
    portal.require_batch(uuid,jsonb),portal.require_install_keys(uuid,jsonb) FROM PUBLIC;

-- Preserve the published 0025 API and its barrier. Refactor both legacy
-- identity checks into the shared function above before installing.
CREATE OR REPLACE FUNCTION portal.activate(t text, o uuid, expected uuid, command_key uuid, op text,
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
        -- Use exactly the same identity rule for staged data, tombstones and
        -- activation. An equivalent spelling keeps the ID and the raw source.
        PERFORM portal.require_install_keys(o,(SELECT payload FROM portal.delivery WHERE id=batch));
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

-- Refuse an inconsistent upgrade atomically. First withdraw affected cards
-- on the old revision, with an authorized decision, then retry. An archived
-- answer remains available as history and cannot be reactivated by renaming.
DO $$
DECLARE prior record;
BEGIN
    FOR prior IN
        SELECT d.organization_id, jsonb_agg(j.value) AS items
        FROM portal.delivery d CROSS JOIN LATERAL jsonb_array_elements(
             CASE WHEN d.issue IS NULL THEN d.payload ELSE '[]'::jsonb END) j
        JOIN portal.current_card k ON k.card_key=j.value->>'id'
        JOIN portal.delta x USING(card_key,revision)
        WHERE x.delivery_id=d.id AND NOT x.withdrawn
        GROUP BY d.organization_id
    LOOP
        PERFORM portal.require_install_keys(prior.organization_id,prior.items);
    END LOOP;
END $$;
