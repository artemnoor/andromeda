-- REQ-PUB-03. Replace 0028's activation function without editing the
-- previous migration. Preserve all earlier receipts, events and manifests.
-- A withdrawal is a decision, not a public change to the card's note.
LOCK TABLE portal.head IN SHARE ROW EXCLUSIVE MODE;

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
       AND (op='revoke' OR ((op='publish')=(correction IS NOT NULL))) AND ((op='rollback')=(restore_from IS NOT NULL)),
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
    -- A null payload can replay an identical, already completed pre-0038
    -- command. It can never create a new withdrawal or supply a reason
    -- retrospectively. Include the normalized input in the command identity.
    IF op='revoke' AND correction IS NOT NULL THEN
        PERFORM cur.check(jsonb_typeof(correction)='object' AND
            correction - 'reason'='{}'::jsonb AND jsonb_typeof(correction->'reason')='string',
            'invalid_withdrawal_reason');
        correction := jsonb_build_object('reason',
            regexp_replace((correction->>'reason') COLLATE "und-x-icu",'^[[:space:]]+|[[:space:]]+$','','g'));
        PERFORM cur.check(portal.with_text(correction->>'reason',500) AND
            portal.label_key(correction->>'reason')<>'portal revoke','invalid_withdrawal_reason');
    END IF;
    fingerprint_input := cur.hash(jsonb_build_array(o,actor,expected,op,batch,card_id,correction,restore_from));
    SELECT * INTO existing FROM portal.release WHERE command_id=command_key;
    IF FOUND THEN
        IF existing.fingerprint IS DISTINCT FROM fingerprint_input
        THEN RAISE EXCEPTION 'command_conflict' USING ERRCODE='23505'; END IF;
        RETURN portal.receipt(existing,card_id,true);
    END IF;
    PERFORM cur.check(op<>'revoke' OR correction IS NOT NULL,'missing_withdrawal_reason');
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
               CASE WHEN op='revoke' THEN correction->>'reason'
                    WHEN op='rollback' THEN 'Restore portal release '||restore_from::text
                    ELSE correction->>'note' END,ARRAY[card_id,expected::text],
               ARRAY[doc_hash,CASE WHEN op='rollback' THEN coalesce(chosen.locator,c.locator)
                        ELSE coalesce(correction->>'locator',old.locator,c.locator) END],
               old.revision::text,CASE WHEN op='revoke' THEN op ELSE coalesce(restore_from::text,correction::text) END)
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

-- Only the withdrawal event for this exact id and revision is examinable.
-- Gate on today's permissions for every participant, even for an old event.
-- No global read, no fallback to the current revision, no public attribution.
CREATE FUNCTION portal.withdrawal_at(t text, card_id text, target uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp SET timezone='UTC' AS $$
DECLARE
    rel portal.release;
    event portal.delta;
    c portal.card;
    explanation text;
    doc_hash text;
BEGIN
    LOCK TABLE portal.head IN SHARE MODE;
    SELECT * INTO rel FROM portal.release WHERE id=target AND action='revoke';
    SELECT * INTO event FROM portal.delta WHERE revision=rel.revision AND card_key=card_id
        AND withdrawn AND decision_id=rel.decision_id;
    IF NOT FOUND THEN RAISE EXCEPTION 'unknown_program' USING ERRCODE='P0002'; END IF;
    SELECT * INTO STRICT c FROM portal.card WHERE delivery_id=event.delivery_id
        AND card_key=card_id AND organization_id=rel.organization_id;
    PERFORM portal.authorize(t,'read',c.organization_id,card_id,rel.id::text,'history');
    PERFORM portal.partners(t,'read',c.organization_id,event.delivery_id,card_id,card_id,rel.id::text,'history');
    SELECT sha256 INTO STRICT doc_hash FROM portal.source WHERE id=c.source_id;
    SELECT NULLIF(d.rationale,'Portal revoke') INTO STRICT explanation
        FROM gov.editorial_decision d WHERE d.id=rel.decision_id AND d.actor_id=rel.actor_id
        AND d.organization_id=rel.organization_id AND d.decision_kind='retract';
    RETURN jsonb_build_object('id',card_id,'release_id',rel.id,'previous_release_id',rel.previous_id,
        'decision_id',rel.decision_id,'recorded_at',rel.recorded_at,'source_sha256',doc_hash,
        'reason',explanation,'reason_status',CASE WHEN explanation IS NULL THEN 'legacy_unknown' ELSE 'recorded' END);
END $$;

REVOKE ALL ON FUNCTION portal.withdrawal_at(text,text,uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION portal.withdrawal_at(text,text,uuid) TO andromeda_db2_editor;
