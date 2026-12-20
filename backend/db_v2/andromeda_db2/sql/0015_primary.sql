-- A command selects one primary link. Matching evidence added after that
-- selection must never replace it or inflate a new run's REUSE count.
-- Older receipts with no recorded link can prove only a unique candidate.
CREATE FUNCTION ing._primary_keys(cid uuid, refs jsonb, historical boolean) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    selected uuid[];
    keys jsonb := coalesce(refs, '[]'::jsonb);
BEGIN
    IF NOT keys @> '[{"rel":"prv.claim"}]'::jsonb THEN
        keys := keys || jsonb_build_array(jsonb_build_object(
            'rel','prv.claim','pk',jsonb_build_object('id',cid)));
    END IF;
    IF NOT keys @> '[{"rel":"prv.evidence_link"}]'::jsonb THEN
        SELECT ARRAY(
            SELECT e.id FROM prv.evidence_link e
            JOIN prv.claim c ON c.id=e.claim_id AND c.observation_id=e.observation_id
                AND c.organization_id=e.organization_id
            WHERE e.claim_id=cid AND e.fragment_id IS NULL AND e.evidence_role='supports'
              AND e.strength='primary' AND e.quoted_text IS NULL AND e.availability_status='available'
            ORDER BY e.recorded_at,e.id LIMIT 2
        ) INTO selected;
        IF cardinality(selected)=0 THEN
            RAISE EXCEPTION 'missing_primary_evidence' USING ERRCODE='23514';
        END IF;
        IF historical AND cardinality(selected)>1 THEN
            RAISE EXCEPTION 'ambiguous_primary_evidence' USING ERRCODE='23514';
        END IF;
        keys := keys || jsonb_build_array(jsonb_build_object(
            'rel','prv.evidence_link','pk',jsonb_build_object('id',selected[1])));
    END IF;
    RETURN keys;
END $$;
REVOKE ALL ON FUNCTION ing._primary_keys FROM PUBLIC;

-- Include pre-existing evidence even when the first call ran outside an
-- import. An inserted claim also has claim_scope, which must be preserved.
CREATE OR REPLACE FUNCTION ing._primary_receipt() RETURNS trigger
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    prior jsonb := NEW.effect_refs;
    entry jsonb;
BEGIN
    NEW.effect_refs := ing._primary_keys((NEW.result_json->>'id')::uuid,prior,false);
    IF prior IS DISTINCT FROM NEW.effect_refs THEN
        FOR entry IN SELECT value FROM jsonb_array_elements(NEW.effect_refs)
                     WHERE NOT coalesce(prior,'[]'::jsonb) @> jsonb_build_array(value)
        LOOP
            PERFORM ing._reuse_returned(entry->>'rel',entry->'pk');
        END LOOP;
    END IF;
    RETURN NEW;
END $$;
DROP TRIGGER primary_receipt ON ing.idempotency_record;
CREATE TRIGGER primary_receipt BEFORE UPDATE OF state ON ing.idempotency_record
    FOR EACH ROW WHEN (NEW.state='completed' AND split_part(NEW.scope,':',1)='primary_claim')
    EXECUTE FUNCTION ing._primary_receipt();

CREATE OR REPLACE FUNCTION ing.idempotent_lookup(p_scope text,p_key text,p_digest text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    stored jsonb;
    op text;
    rel text;
    obj jsonb;
    refs jsonb;
    tx text;
BEGIN
    stored := ing._lookup_v11(p_scope,p_key,p_digest);
    IF stored IS NULL THEN RETURN NULL; END IF;
    tx:=ing._transaction_key();
    SELECT effect_refs INTO refs FROM ing.idempotency_record
        WHERE scope=p_scope AND idempotency_key=p_key;
    IF split_part(p_scope,':',1)='primary_claim' THEN
        -- A standalone retry returns the prior result without reconstructing
        -- any effects. Require unambiguous keys only for a new attribution.
        IF NOT EXISTS (SELECT FROM ing.run_command WHERE transaction_id=tx)
           AND NOT EXISTS (SELECT FROM ing.idempotency_record
                           WHERE capture_tx=tx AND state='in_progress') THEN
            RETURN stored;
        END IF;
        refs := ing._primary_keys((stored->>'id')::uuid,refs,true);
    END IF;
    -- A nested replay can contribute evidence to an enclosing operation,
    -- including one which was first executed outside any import.
    IF jsonb_array_length(refs)>0 THEN
        UPDATE ing.idempotency_record SET effect_refs=effect_refs||refs
            WHERE capture_tx=tx AND state='in_progress';
    END IF;
    IF NOT EXISTS (SELECT FROM ing.run_command WHERE transaction_id=tx) THEN RETURN stored; END IF;
    op := split_part(p_scope,':',1);
    IF jsonb_array_length(refs)>0 THEN
        FOR obj IN SELECT DISTINCT value FROM jsonb_array_elements(refs) LOOP
            rel:=obj->>'rel';
            -- A returned version already represents its immutable entity
            -- header. Count one logical reuse, not three, for a campus.
            IF (rel='idn.identity' AND op NOT LIKE 'idn.%')
               OR refs @> jsonb_build_array(jsonb_build_object('rel',rel||'_version'))
            THEN CONTINUE; END IF;
            PERFORM ing._replay_key(rel,obj->'pk');
        END LOOP;
        RETURN stored;
    END IF;

    -- Old receipts have no captured keys. Restrict reconstruction to the
    -- actual stored result references. Never expand all rows of an entity.
    IF stored ? 'change_id' AND op LIKE 'idn.%' THEN
        PERFORM ing._replay_key('idn.identity_change',jsonb_build_object('id',stored->'change_id'));
        IF stored ? 'designation_id' THEN
            PERFORM ing._replay_key('core.entity_designation',jsonb_build_object('id',stored->'designation_id'));
        END IF;
        IF stored ? 'identifier_id' THEN
            PERFORM ing._replay_key('idn.external_identifier',jsonb_build_object('id',stored->'identifier_id'));
        END IF;
    ELSIF op='prv.accept_fact' THEN
        SELECT ing._snapshot(f) INTO STRICT obj FROM prv.accepted_fact f WHERE id=(stored->>'id')::uuid;
        PERFORM ing._effect('prv.accepted_fact','REUSE',obj,ARRAY['id']);
        FOR obj IN SELECT ing._snapshot(ac) FROM prv.accepted_fact_claim ac
            WHERE accepted_fact_id=(stored->>'id')::uuid LOOP
            PERFORM ing._effect('prv.accepted_fact_claim','REUSE',obj,ARRAY['accepted_fact_id','claim_id']);
        END LOOP;
    ELSIF op='ext.put_revision' THEN
        SELECT ing._snapshot(v) INTO STRICT obj FROM ext.revision v
            WHERE version_id=(stored->>'version_id')::uuid;
        PERFORM ing._effect('ext.revision','REUSE',obj,ARRAY['version_id']);
        FOR obj IN SELECT ing._snapshot(e) FROM ext.edge e
            WHERE version_id=(stored->>'version_id')::uuid LOOP
            PERFORM ing._effect('ext.edge','REUSE',obj,ARRAY['version_id','ref_kind','ref_id']);
        END LOOP;
    ELSIF op IN ('prg.create_joint_program','prg.materialize_split_program','prg.rename_program') THEN
        PERFORM ing._replay_key('prg.program_version',jsonb_build_object('version_id',stored->'version_id'));
        IF stored ? 'agreement_version_id' THEN
            PERFORM ing._replay_key('core.joint_agreement_version',
                jsonb_build_object('version_id',stored->'agreement_version_id'));
        END IF;
    ELSIF stored ? 'version_id' AND op ~ '^(core|prg)\.(create_[a-z_]+|materialize_split_[a-z_]+|add_[a-z_]+_version)$' THEN
        -- Only known version relations. Never interpolate caller input.
        SELECT n.nspname||'.'||c.relname INTO rel FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
          WHERE n.nspname IN ('core','prg') AND c.relkind='r' AND right(c.relname,8)='_version'
            AND op IN (n.nspname||'.create_'||left(c.relname,-8),n.nspname||'.add_'||c.relname,
                       n.nspname||'.materialize_split_'||left(c.relname,-8));
        IF rel IS NOT NULL THEN
            EXECUTE format('SELECT ing._snapshot(v) FROM %s v WHERE version_id=$1',rel::regclass)
                INTO STRICT obj USING (stored->>'version_id')::uuid;
            PERFORM ing._effect(rel,'REUSE',obj,ARRAY['version_id']);
        END IF;
    ELSIF stored ? 'id' THEN
        rel:=CASE op
            WHEN 'idn.register_external_identifier' THEN 'idn.external_identifier'
            WHEN 'idn.propose_match' THEN 'idn.identity_match'
            WHEN 'cls.create_taxonomy' THEN 'cls.taxonomy'
            WHEN 'cls.create_taxonomy_version' THEN 'cls.taxonomy_version'
            WHEN 'cls.create_taxonomy_category' THEN 'cls.taxonomy_category'
            WHEN 'core.add_campus_organization' THEN 'core.campus_organization'
            WHEN 'core.add_designation' THEN 'core.entity_designation'
            WHEN 'core.create_org_relation' THEN 'core.org_relation'
            WHEN 'core.add_joint_agreement_participant' THEN 'core.joint_agreement_participant'
            WHEN 'prg.create_classifier_entry' THEN 'prg.classifier_entry'
            WHEN 'prg.add_program_owner' THEN 'prg.program_owner'
            WHEN 'prg.add_program_unit' THEN 'prg.program_unit'
            WHEN 'prg.add_implementation_unit' THEN 'prg.implementation_unit'
            WHEN 'prg.add_implementation_campus' THEN 'prg.implementation_campus'
            WHEN 'prg.add_implementation_participant' THEN 'prg.implementation_participant'
            WHEN 'prg.create_program_relation' THEN 'prg.program_relation'
        END;
        IF rel IS NOT NULL THEN
            PERFORM ing._replay_key(rel,jsonb_build_object('id',stored->'id'));
        END IF;
    END IF;
    RETURN stored;
END $$;

DROP FUNCTION ing._reuse_primary(uuid);
