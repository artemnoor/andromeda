-- A transaction attaches to one bound run. A command proves that a role
-- joined a transaction, never that a particular row changed. Only owner
-- triggers on the actual tables supply INSERT/UPDATE/DELETE evidence.
ALTER TABLE ing.ingestion_run ADD COLUMN effect_contract text,
    ADD COLUMN effect_worker text, ADD COLUMN effect_backend integer;
-- Do not apply a default to previously imported data, even an open attempt.
ALTER TABLE ing.ingestion_run ALTER COLUMN effect_contract SET DEFAULT 'effects-v1';

-- A receipt may originate in a manual transaction, long before an import.
-- Keep only relation names and primary keys. Never infer membership from
-- timestamps or from another statement on the same connection.
ALTER TABLE ing.idempotency_record ADD COLUMN capture_tx text,
    ADD COLUMN effect_refs jsonb;
CREATE INDEX idempotency_capture_idx ON ing.idempotency_record(capture_tx)
    WHERE state='in_progress';

CREATE TABLE ing.run_command (
    transaction_id text PRIMARY KEY,
    run_id uuid NOT NULL REFERENCES ing.ingestion_run(id),
    actor_id uuid NOT NULL REFERENCES gov.actor(id),
    operation text NOT NULL CHECK (operation IN ('ingest','edit','decide'))
);
CREATE INDEX run_command_run_idx ON ing.run_command(run_id);
CREATE TABLE ing.run_effect (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    transaction_id text NOT NULL REFERENCES ing.run_command(transaction_id),
    relation_name text NOT NULL,
    action text NOT NULL CHECK (action IN ('INSERT','UPDATE','DELETE','REUSE')),
    row_key jsonb NOT NULL,
    row_digest text NOT NULL,
    observation_id uuid REFERENCES prv.observation(id),
    artifact_id uuid REFERENCES prv.source_artifact(id)
);
CREATE INDEX run_effect_command_idx ON ing.run_effect(transaction_id);
ALTER TABLE ing.run_command ENABLE ROW LEVEL SECURITY;
ALTER TABLE ing.run_effect ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON ing.run_command, ing.run_effect FROM PUBLIC;
CREATE TRIGGER immutable_command BEFORE UPDATE OR DELETE ON ing.run_command
    FOR EACH ROW EXECUTE FUNCTION prv.immutable_row();
CREATE TRIGGER immutable_effect BEFORE UPDATE OR DELETE ON ing.run_effect
    FOR EACH ROW EXECUTE FUNCTION prv.immutable_row();

-- Keep the original reservation, validation and session lock. Issue a new
-- capability on EVERY successful claim, never in the saved result. Store
-- only a digest. A crashed worker's delegates lose access on disconnect.
ALTER FUNCTION ing.claim_bound_run(text,uuid,text,text,text,uuid[]) RENAME TO _claim_v11;
REVOKE ALL ON FUNCTION ing._claim_v11(text,uuid,text,text,text,uuid[])
    FROM PUBLIC, andromeda_db2_importer;

CREATE FUNCTION ing.claim_bound_run(
    p_token text, p_organization_id uuid, p_run_key text,
    p_source_revision text, p_payload_digest text, p_ids uuid[]
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    answer jsonb;
    ticket uuid;
BEGIN
    answer := ing._claim_v11(p_token,p_organization_id,p_run_key,p_source_revision,p_payload_digest,p_ids);
    IF answer ? 'lock_key' THEN
        ticket := gen_random_uuid();
        UPDATE ing.ingestion_run SET effect_worker=prv.text_digest(ticket::text),
            effect_backend=pg_backend_pid() WHERE id=(answer->>'run_id')::uuid;
        RETURN answer || jsonb_build_object('ticket',ticket);
    END IF;
    RETURN answer;
END $$;

-- A logical restore can reuse the source cluster's transaction numbers.
-- Include the transaction start, stable across subtransactions and SETs.
CREATE FUNCTION ing._transaction_key() RETURNS text LANGUAGE sql STABLE
SET search_path=pg_catalog,pg_temp AS $$
    SELECT pg_current_xact_id_if_assigned()::text || '/' ||
           (extract(epoch FROM transaction_timestamp()) * 1000000)::bigint::text
$$;

-- An attachment identifies the actor of the following API calls. Do not
-- let a second valid token on the same connection impersonate that actor.
ALTER FUNCTION gov.require_permission(text,text,uuid,text,text,text,text,text) RENAME TO _permission_v11;
REVOKE ALL ON FUNCTION gov._permission_v11(text,text,uuid,text,text,text,text,text)
    FROM PUBLIC, andromeda_db2_importer, andromeda_db2_editor, andromeda_db2_reviewer,
         andromeda_db2_reader, andromeda_db2_service;

CREATE FUNCTION gov.require_permission(
    p_token text, p_operation text, p_org_id uuid, p_module text,
    p_object_kind text, p_object_key text, p_release_key text, p_data_status text
) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    actor uuid;
    cmd ing.run_command;
BEGIN
    actor := gov._permission_v11(p_token,p_operation,p_org_id,p_module,p_object_kind,
                                 p_object_key,p_release_key,p_data_status);
    IF pg_current_xact_id_if_assigned() IS NOT NULL THEN
        SELECT * INTO cmd FROM ing.run_command WHERE transaction_id=ing._transaction_key();
        IF FOUND THEN
            IF cmd.actor_id IS DISTINCT FROM actor THEN
                RAISE EXCEPTION 'attachment_actor_mismatch' USING ERRCODE='42501';
            END IF;
            IF p_operation IN ('ingest','edit','decide') AND p_operation<>cmd.operation THEN
                RAISE EXCEPTION 'attachment_operation_mismatch' USING ERRCODE='42501';
            END IF;
            -- An editor can seal its own run atomically with the last work.
            -- A new attempt or another run needs its own transaction.
            IF p_module='ingestion' AND p_object_kind='run' AND
               (p_operation<>'edit' OR p_object_key IS DISTINCT FROM cmd.run_id::text) THEN
                RAISE EXCEPTION 'nested_run_lifecycle' USING ERRCODE='23514';
            END IF;
        END IF;
    END IF;
    RETURN actor;
END $$;
REVOKE ALL ON FUNCTION gov.require_permission(text,text,uuid,text,text,text,text,text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION gov.require_permission(text,text,uuid,text,text,text,text,text)
    TO andromeda_db2_importer, andromeda_db2_editor, andromeda_db2_reviewer,
       andromeda_db2_reader, andromeda_db2_service;

-- Validate the explicit target before the old writer's replay path and
-- before locking a second run. Detached manual submissions remain valid.
ALTER FUNCTION ing.quarantine_row(text,uuid,uuid,text,integer,text,text,jsonb,uuid)
    RENAME TO _quarantine_v11;
REVOKE ALL ON FUNCTION ing._quarantine_v11 FROM PUBLIC,andromeda_db2_importer;
CREATE FUNCTION ing.quarantine_row(
    p_token text,p_organization_id uuid,p_run_id uuid,p_family text,p_source_line integer,
    p_external_key text,p_reason text,p_raw_payload jsonb,p_observation_id uuid DEFAULT NULL
) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    IF EXISTS (SELECT FROM ing.run_command WHERE transaction_id=ing._transaction_key()
               AND run_id IS DISTINCT FROM p_run_id) THEN
        RAISE EXCEPTION 'attachment_run_mismatch' USING ERRCODE='23514';
    END IF;
    RETURN ing._quarantine_v11(p_token,p_organization_id,p_run_id,p_family,p_source_line,
        p_external_key,p_reason,p_raw_payload,p_observation_id);
END $$;
REVOKE ALL ON FUNCTION ing.quarantine_row FROM PUBLIC;
GRANT EXECUTE ON FUNCTION ing.quarantine_row TO andromeda_db2_importer;

CREATE FUNCTION ing.attach_run(
    p_token text,p_organization_id uuid,p_run_id uuid,p_operation text,p_ticket uuid DEFAULT NULL
) RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    actor uuid;
    r ing.ingestion_run;
    k bigint := hashtextextended('ing.run:'||p_run_id::text,0);
BEGIN
    IF p_operation IS NULL OR p_operation NOT IN ('ingest','decide','edit') THEN
        RAISE EXCEPTION 'invalid_run_operation' USING ERRCODE='22023';
    END IF;
    actor := gov.require_permission(p_token,p_operation,p_organization_id,
        CASE WHEN p_operation='decide' THEN 'academic' ELSE 'ingestion' END,
        'run',p_run_id::text,'not_applicable',
        CASE WHEN p_operation='ingest' THEN 'raw' ELSE 'canonical' END);
    -- Physical update fences stale REPEATABLE READ finishers. The row
    -- stays locked until this transaction's effects have committed.
    UPDATE ing.ingestion_run SET intake_version=intake_version+1
        WHERE id=p_run_id AND organization_id=p_organization_id AND status='running'
        RETURNING * INTO r;
    IF NOT FOUND THEN RAISE EXCEPTION 'run_not_running' USING ERRCODE='55000'; END IF;
    IF r.input_artifacts IS NULL THEN
        RAISE EXCEPTION 'input_artifacts_required' USING ERRCODE='23514';
    END IF;
    IF r.effect_worker IS DISTINCT FROM prv.text_digest(p_ticket::text)
       OR (r.effect_worker IS NOT NULL AND NOT EXISTS (
           SELECT FROM pg_locks WHERE locktype='advisory' AND pid=r.effect_backend
             AND granted AND mode='ExclusiveLock' AND objsubid=1
             AND classid=((k>>32)&4294967295)::oid AND objid=(k&4294967295)::oid
             AND database=(SELECT oid FROM pg_database WHERE datname=current_database())
       )) THEN RAISE EXCEPTION 'invalid_worker_ticket' USING ERRCODE='42501'; END IF;
    INSERT INTO ing.run_command VALUES (ing._transaction_key(),r.id,actor,p_operation);
END $$;

-- Canonical row bytes for both trigger capture and receipt replays.
CREATE FUNCTION ing._snapshot(x anyelement) RETURNS jsonb LANGUAGE sql STABLE
SET search_path=pg_catalog,pg_temp SET TimeZone='UTC' SET DateStyle='ISO, YMD'
SET bytea_output='hex' SET extra_float_digits=3 SET IntervalStyle='iso_8601'
AS $$ SELECT to_jsonb(x) $$;
REVOKE ALL ON FUNCTION ing._snapshot(anyelement) FROM PUBLIC;

-- Snapshot the actual primary key and a digest, never raw values, ticket
-- or token. Inspect direct and indirect provenance in the same transaction.
CREATE FUNCTION ing._effect(rel text, verb text, row_data jsonb, keys text[])
RETURNS void LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    r ing.ingestion_run;
    tx text := ing._transaction_key();
    org uuid;
    obs uuid;
    art uuid;
    pk jsonb;
BEGIN
    SELECT i.* INTO r FROM ing.run_command c JOIN ing.ingestion_run i ON i.id=c.run_id
        WHERE c.transaction_id=tx;
    IF NOT FOUND THEN RETURN; END IF;
    IF r.status<>'running' THEN
        RAISE EXCEPTION 'ingestion_run_sealed' USING ERRCODE='55000';
    END IF;
    -- Payload field names are user-defined. Only the typed revision
    -- supplies provenance, even if a field happens to be called artifact_id.
    IF left(rel,4)='ext.' AND rel NOT IN ('ext.subject','ext.revision') THEN
        SELECT organization_id,observation_id INTO STRICT org,obs FROM ext.revision
            WHERE version_id=(row_data->>'version_id')::uuid;
    ELSE
        obs := (row_data->>'observation_id')::uuid;
        art := (row_data->>'artifact_id')::uuid;
        org := CASE WHEN rel='core.organization' THEN (row_data->>'id')::uuid
                ELSE COALESCE(row_data->>'provenance_organization_id',row_data->>'organization_id')::uuid END;
    END IF;
    IF org IS NOT NULL AND org<>r.organization_id THEN
        RAISE EXCEPTION 'effect_organization_mismatch' USING ERRCODE='23514';
    END IF;
    IF rel='prv.observation' THEN obs := (row_data->>'id')::uuid;
    ELSIF rel='prv.source_artifact' THEN art := (row_data->>'id')::uuid;
    ELSIF rel IN ('prv.accepted_fact_claim','prv.claim_scope') THEN
        SELECT observation_id INTO STRICT obs FROM prv.claim
            WHERE id=(row_data->>'claim_id')::uuid AND organization_id=r.organization_id;
    ELSIF rel='idn.identity_match_evidence' THEN
        CASE row_data->>'evidence_kind'
            WHEN 'observation' THEN obs := (row_data->>'evidence_id')::uuid;
            WHEN 'claim' THEN
                SELECT observation_id INTO STRICT obs FROM prv.claim
                 WHERE id=(row_data->>'evidence_id')::uuid AND organization_id=r.organization_id;
            WHEN 'external_identifier' THEN
                SELECT observation_id INTO STRICT obs FROM idn.external_identifier
                 WHERE id=(row_data->>'evidence_id')::uuid AND organization_id=r.organization_id;
        END CASE;
    ELSIF rel='prv.evidence_link' AND row_data->>'fragment_id' IS NOT NULL THEN
        SELECT artifact_id INTO STRICT art FROM prv.document_fragment
            WHERE id=(row_data->>'fragment_id')::uuid AND organization_id=r.organization_id;
        IF art IS NULL OR NOT art=ANY(r.input_artifacts)
           OR (obs IS NOT NULL AND NOT EXISTS (
               SELECT FROM prv.observation WHERE id=obs AND fragment_id=(row_data->>'fragment_id')::uuid
           )) THEN RAISE EXCEPTION 'effect_fragment_mismatch' USING ERRCODE='23514'; END IF;
    END IF;
    IF rel IN ('prv.claim','prv.evidence_link') AND obs IS NULL AND art IS NULL THEN
        RAISE EXCEPTION 'effect_input_missing' USING ERRCODE='23514';
    END IF;
    IF obs IS NOT NULL THEN
        SELECT artifact_id INTO art FROM prv.observation
            WHERE id=obs AND organization_id=r.organization_id;
        IF art IS NULL THEN RAISE EXCEPTION 'effect_observation_mismatch' USING ERRCODE='23514'; END IF;
    END IF;
    IF art IS NOT NULL AND NOT art=ANY(r.input_artifacts) THEN
        RAISE EXCEPTION 'effect_artifact_mismatch' USING ERRCODE='23514';
    END IF;
    SELECT jsonb_object_agg(k,row_data->k) INTO pk FROM unnest(keys) k;
    INSERT INTO ing.run_effect(transaction_id,relation_name,action,row_key,row_digest,observation_id,artifact_id)
        VALUES (tx,rel,verb,pk,prv.json_digest(row_data),obs,art);
END $$;

CREATE FUNCTION ing._capture() RETURNS trigger LANGUAGE plpgsql
SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    tx text:=ing._transaction_key();
    rel text:=TG_TABLE_SCHEMA||'.'||TG_TABLE_NAME;
    obj jsonb;
    pk jsonb;
BEGIN
    IF TG_OP<>'DELETE' AND EXISTS (SELECT FROM ing.idempotency_record
                                    WHERE state='in_progress' AND capture_tx=tx) THEN
        obj:=ing._snapshot(NEW);
        SELECT jsonb_object_agg(k,obj->k) INTO pk FROM unnest(TG_ARGV) k;
        -- Every enclosing operation owns the actual changes made between
        -- its lookup and finish. Completed siblings are already off-stack.
        UPDATE ing.idempotency_record
           SET effect_refs=effect_refs||jsonb_build_array(jsonb_build_object('rel',rel,'pk',pk))
         WHERE capture_tx=tx AND state='in_progress';
    END IF;
    IF EXISTS (SELECT FROM ing.run_command WHERE transaction_id=tx) THEN
        PERFORM ing._effect(rel,TG_OP,CASE WHEN TG_OP='DELETE' THEN ing._snapshot(OLD)
                                         ELSE coalesce(obj,ing._snapshot(NEW)) END,TG_ARGV);
    END IF;
    RETURN NULL;
END $$;

-- A new typed table can opt in by calling this owner-only helper from
-- its migration. Keys are read from the database, including composite PKs.
CREATE FUNCTION ing._track(tab regclass) RETURNS void LANGUAGE plpgsql
SET search_path=pg_catalog,pg_temp AS $$
DECLARE keys text;
BEGIN
    SELECT string_agg(quote_literal(a.attname),',' ORDER BY pos) INTO STRICT keys
      FROM pg_constraint c CROSS JOIN LATERAL unnest(c.conkey) WITH ORDINALITY AS k(num,pos)
      JOIN pg_attribute a ON a.attrelid=c.conrelid AND a.attnum=k.num
     WHERE c.conrelid=tab AND c.contype='p';
    IF keys IS NULL THEN RAISE EXCEPTION 'tracked_table_requires_key: %',tab; END IF;
    EXECUTE format('CREATE TRIGGER capture_run AFTER INSERT OR UPDATE OR DELETE ON %s
                    FOR EACH ROW EXECUTE FUNCTION ing._capture(%s)',tab,keys);
END $$;

SELECT ing._track(oid) FROM pg_class WHERE relkind='r' AND (
    relnamespace::regnamespace::text IN ('core','prg','cls','idn','prv')
    OR (relnamespace='gov'::regnamespace AND relname='editorial_decision')
    OR (relnamespace::regnamespace::text='ext' AND relname IN ('subject','revision','edge'))
);

-- A first primary_claim receipt can adopt an exact, pre-existing claim.
-- Distinguish that case from a first insert. Do not invent a write.
CREATE FUNCTION ing._reuse_primary(cid uuid) RETURNS void
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    obj jsonb;
    tx text := ing._transaction_key();
BEGIN
    SELECT ing._snapshot(c) INTO STRICT obj FROM prv.claim c WHERE id=cid;
    IF NOT EXISTS (SELECT FROM ing.run_effect WHERE transaction_id=tx
        AND relation_name='prv.claim' AND row_key=jsonb_build_object('id',cid)) THEN
        PERFORM ing._effect('prv.claim','REUSE',obj,ARRAY['id']);
    END IF;
    SELECT ing._snapshot(e) INTO STRICT obj FROM prv.evidence_link e
      WHERE claim_id=cid AND observation_id=(obj->>'observation_id')::uuid
        AND fragment_id IS NULL AND evidence_role='supports' AND strength='primary'
        AND quoted_text IS NULL AND availability_status='available' ORDER BY id LIMIT 1;
    IF NOT EXISTS (SELECT FROM ing.run_effect WHERE transaction_id=tx
        AND relation_name='prv.evidence_link' AND row_key=jsonb_build_object('id',obj->'id')) THEN
        PERFORM ing._effect('prv.evidence_link','REUSE',obj,ARRAY['id']);
    END IF;
END $$;

CREATE FUNCTION ing._primary_receipt() RETURNS trigger
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    IF EXISTS (SELECT FROM ing.run_command WHERE transaction_id=ing._transaction_key()) THEN
        IF split_part(NEW.scope,':',1)='primary_claim' THEN
            PERFORM ing._reuse_primary((NEW.result_json->>'id')::uuid);
        ELSIF NEW.result_json->>'outcome'='idempotent_duplicate' THEN
            PERFORM ing._effect('idn.external_identifier','REUSE',ing._snapshot(i),ARRAY['id'])
                FROM idn.external_identifier i WHERE id=(NEW.result_json->>'id')::uuid;
        END IF;
    END IF;
    RETURN NULL;
END $$;
CREATE TRIGGER primary_receipt AFTER UPDATE OF state ON ing.idempotency_record
    FOR EACH ROW WHEN (NEW.state='completed' AND split_part(NEW.scope,':',1)
                        IN ('primary_claim','idn.register_external_identifier'))
    EXECUTE FUNCTION ing._primary_receipt();
REVOKE ALL ON FUNCTION ing._primary_receipt(), ing._reuse_primary(uuid) FROM PUBLIC;

-- Resolve typed replays from owner-only receipts. A second call may
-- return a real version without an INSERT. A REUSE is never a mutation.
CREATE FUNCTION ing._replay_key(rel text, pk jsonb) RETURNS void
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    tab regclass:=rel::regclass;
    predicate text;
    keys text[];
    obj jsonb;
BEGIN
    -- Names are generated by _track, never read from an adapter payload.
    -- Convert only the key, leaving the indexed table columns uncast.
    SELECT string_agg(format('t.%1$I=(jsonb_populate_record(NULL::%2$s,$1)).%1$I',k,tab),' AND '),
           array_agg(k) INTO predicate,keys FROM jsonb_object_keys(pk) k;
    EXECUTE format('SELECT ing._snapshot(t) FROM %s t WHERE %s',tab,predicate)
       INTO STRICT obj USING pk;
    PERFORM ing._effect(rel,'REUSE',obj,keys);
END $$;
REVOKE ALL ON FUNCTION ing._replay_key(text,jsonb) FROM PUBLIC;

ALTER FUNCTION ing.idempotent_lookup(text,text,text) RENAME TO _lookup_v11;
CREATE FUNCTION ing.idempotent_lookup(p_scope text,p_key text,p_digest text) RETURNS jsonb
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
    IF nullif(btrim(p_key),'') IS NULL THEN RETURN stored; END IF;
    tx:=ing._transaction_key();
    IF stored IS NULL THEN
        UPDATE ing.idempotency_record SET capture_tx=tx,effect_refs='[]'
         WHERE scope=p_scope AND idempotency_key=p_key AND state='in_progress';
        RETURN NULL;
    END IF;
    SELECT effect_refs INTO refs FROM ing.idempotency_record
        WHERE scope=p_scope AND idempotency_key=p_key;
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
        -- The original command may have adopted an existing claim and
        -- inserted only its missing primary evidence link.
        IF op='primary_claim' AND NOT refs @> '[{"rel":"prv.claim"}]'::jsonb THEN
            PERFORM ing._reuse_primary((stored->>'id')::uuid);
        END IF;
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
    ELSIF op='primary_claim' THEN
        PERFORM ing._reuse_primary((stored->>'id')::uuid);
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

-- Natural-key APIs return pre-existing rows without using the generic
-- receipt. Check the returned key only after the actual writer succeeds.
CREATE FUNCTION ing._reuse_returned(rel text, pk jsonb) RETURNS void
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
DECLARE tx text:=ing._transaction_key();
BEGIN
    IF EXISTS (SELECT FROM ing.run_command WHERE transaction_id=tx)
       AND NOT EXISTS (SELECT FROM ing.run_effect WHERE transaction_id=tx
                       AND relation_name=rel AND row_key=pk) THEN
        PERFORM ing._replay_key(rel,pk);
    END IF;
END $$;
REVOKE ALL ON FUNCTION ing._reuse_returned FROM PUBLIC;

ALTER FUNCTION gov.create_decision(text,uuid,text,text[],text,text[],text,text,text)
    RENAME TO _decision_unbound;
REVOKE ALL ON FUNCTION gov._decision_unbound FROM PUBLIC,andromeda_db2_reviewer;
CREATE FUNCTION gov.create_decision(
    p_token text,p_organization_id uuid,p_decision_kind text,p_target_refs text[],p_rationale text,
    p_evidence_refs text[] DEFAULT '{}',p_before_value text DEFAULT NULL,
    p_after_value text DEFAULT NULL,p_idempotency_key text DEFAULT NULL
) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE did uuid;
BEGIN
    did:=gov._decision_unbound(p_token,p_organization_id,p_decision_kind,p_target_refs,p_rationale,
        p_evidence_refs,p_before_value,p_after_value,p_idempotency_key);
    PERFORM ing._reuse_returned('gov.editorial_decision',jsonb_build_object('id',did));
    RETURN did;
END $$;
REVOKE ALL ON FUNCTION gov.create_decision FROM PUBLIC;
GRANT EXECUTE ON FUNCTION gov.create_decision TO andromeda_db2_reviewer;

ALTER FUNCTION prv.register_document_edition(text,uuid,uuid,text,uuid,text,text,text,text,text,text,date)
    RENAME TO _edition_unbound;
REVOKE ALL ON FUNCTION prv._edition_unbound FROM PUBLIC,andromeda_db2_importer;
CREATE FUNCTION prv.register_document_edition(
    p_token text,p_organization_id uuid,p_artifact_id uuid,p_issuer_kind text,p_issuer_id uuid,
    p_title text,p_document_type text,p_document_number text,p_series text,p_language text,
    p_edition_label text,p_publication_date date DEFAULT NULL
) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE eid uuid;
BEGIN
    eid:=prv._edition_unbound(p_token,p_organization_id,p_artifact_id,p_issuer_kind,p_issuer_id,
        p_title,p_document_type,p_document_number,p_series,p_language,p_edition_label,p_publication_date);
    IF EXISTS (SELECT FROM ing.run_command WHERE transaction_id=ing._transaction_key()) THEN
        IF NOT EXISTS (SELECT FROM prv.edition_artifact
                       WHERE edition_id=eid AND artifact_id=p_artifact_id AND role='source_copy') THEN
            RAISE EXCEPTION 'effect_artifact_mismatch' USING ERRCODE='23514';
        END IF;
        PERFORM ing._reuse_returned('prv.edition_artifact',jsonb_build_object(
            'edition_id',eid,'artifact_id',p_artifact_id,'role','source_copy'));
        PERFORM ing._reuse_returned('prv.document_edition',jsonb_build_object('id',eid));
        PERFORM ing._reuse_returned('prv.document',jsonb_build_object('id',e.document_id))
            FROM prv.document_edition e WHERE e.id=eid;
    END IF;
    RETURN eid;
END $$;
REVOKE ALL ON FUNCTION prv.register_document_edition FROM PUBLIC;
GRANT EXECUTE ON FUNCTION prv.register_document_edition TO andromeda_db2_importer;

ALTER FUNCTION prv.record_observation(text,uuid,uuid,uuid,text,text,text,text,text,timestamptz,text,text,text,text)
    RENAME TO _observation_v11;
REVOKE ALL ON FUNCTION prv._observation_v11(text,uuid,uuid,uuid,text,text,text,text,text,timestamptz,text,text,text,text)
    FROM PUBLIC, andromeda_db2_importer;

CREATE FUNCTION prv.record_observation(
    p_token text, p_organization_id uuid, p_artifact_id uuid, p_edition_id uuid,
    p_locator_type text, p_locator_value text, p_raw_value text,
    p_dataset_name text, p_extraction_method text, p_observed_at timestamptz,
    p_extraction_status text, p_epistemic_status text DEFAULT 'known',
    p_adapter_version text DEFAULT NULL, p_availability_status text DEFAULT 'available'
) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    obs uuid;
BEGIN
    obs := prv._observation_v11(p_token,p_organization_id,p_artifact_id,p_edition_id,
        p_locator_type,p_locator_value,p_raw_value,p_dataset_name,p_extraction_method,p_observed_at,
        p_extraction_status,p_epistemic_status,p_adapter_version,p_availability_status);
    PERFORM ing._reuse_returned('prv.observation',jsonb_build_object('id',obs));
    PERFORM ing._reuse_returned('prv.document_fragment',jsonb_build_object('id',o.fragment_id))
        FROM prv.observation o WHERE id=obs AND o.fragment_id IS NOT NULL;
    RETURN obs;
END $$;

-- canonical_total counts distinct input observations which supplied at
-- least one version. A program and profile on the same row count once.
-- Never conflate this with the physical per-relation mutation counts.
CREATE FUNCTION ing._effect_proof(r ing.ingestion_run, counts jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    totals jsonb;
    changes jsonb;
    links jsonb;
    adapter_keys jsonb;
    line_count bigint;
    line_families jsonb;
    proof jsonb;
BEGIN
    WITH effects AS (
        SELECT e.* FROM ing.run_command c JOIN ing.run_effect e USING(transaction_id)
         WHERE c.run_id=r.id AND e.action IN ('INSERT','REUSE')
    )
    SELECT jsonb_build_object(
        'canonical_total', count(DISTINCT observation_id) FILTER (
            WHERE relation_name ~ '^(core|prg)\..+_version$' OR relation_name='ext.revision'),
        'provenance',jsonb_build_object(
            'claims',count(DISTINCT row_key) FILTER (WHERE relation_name='prv.claim'),
            'evidence_links',count(DISTINCT row_key) FILTER (WHERE relation_name='prv.evidence_link'),
            'accepted_facts',count(DISTINCT row_key) FILTER (WHERE relation_name='prv.accepted_fact'))
    ) INTO totals FROM effects;

    -- Optional link metrics are distinct typed results, not calls. The
    -- same operation can be replayed several times during crash recovery.
    WITH linked AS (
        SELECT DISTINCT e.relation_name AS rel,(e.row_key->>'id')::uuid AS id
          FROM ing.run_command c JOIN ing.run_effect e USING(transaction_id)
         WHERE c.run_id=r.id AND e.action IN ('INSERT','REUSE')
           AND e.relation_name IN ('core.org_relation','prg.implementation_unit',
                                   'prg.implementation_campus','idn.external_identifier')
    )
    SELECT jsonb_build_object(
        'relations',count(*) FILTER (WHERE rel='core.org_relation'),
        'site_relations',count(*) FILTER (WHERE o.relation_kind='site_location'),
        'unknown_admin_relations',count(*) FILTER (
            WHERE o.relation_kind='administrative_subordination' AND o.target_unknown),
        'implementation_units',count(*) FILTER (WHERE rel='prg.implementation_unit'),
        'implementation_campus_links',count(*) FILTER (WHERE rel='prg.implementation_campus'),
        'external_identifiers',count(*) FILTER (WHERE rel='idn.external_identifier')
    ) INTO links FROM linked l LEFT JOIN core.org_relation o ON l.rel='core.org_relation' AND o.id=l.id;
    SELECT coalesce(jsonb_agg(k ORDER BY k COLLATE "C"),'[]') INTO adapter_keys
      FROM jsonb_object_keys(counts) k
     WHERE NOT links ? k AND k NOT IN ('rows','source_rows_total','observations_total','families',
          'canonical_total','provenance','effects','source_revision','quarantine','quarantined_total',
          'quarantine_by_family','quarantine_by_reason');

    -- Optional row metrics refer to distinct line/row observations, not
    -- file-level parser output. Families use the dataset's final segment.
    WITH inputs AS (
        SELECT e.observation_id, e.relation_name ~ '^(core|prg)\..+_version$'
                                  OR e.relation_name='ext.revision' AS canonical
          FROM ing.run_command c JOIN ing.run_effect e USING(transaction_id)
         WHERE c.run_id=r.id AND e.action IN ('INSERT','REUSE')
        UNION ALL
        SELECT observation_id,false FROM ing.quarantine_item WHERE run_id=r.id
    ), families AS (
        SELECT split_part(o.dataset_name,':',-1) family, count(DISTINCT o.id) n,
               count(DISTINCT o.id) FILTER (WHERE i.canonical) n_canonical
          FROM inputs i JOIN prv.observation o ON o.id=i.observation_id
          JOIN prv.document_fragment f ON f.id=o.fragment_id
         WHERE f.locator_type IN ('line','row') GROUP BY 1
    )
    SELECT coalesce(sum(n),0),coalesce(jsonb_object_agg(family,
        jsonb_build_object('source_rows',n,'observations',n,'canonical',n_canonical)),'{}')
        INTO line_count,line_families FROM families;

    IF r.input_artifacts IS NOT NULL AND (
        EXISTS (SELECT FROM jsonb_each(links) x WHERE counts ? x.key AND counts->x.key IS DISTINCT FROM x.value)
        OR
        EXISTS (SELECT FROM unnest(ARRAY['rows','source_rows_total','observations_total']) k
            WHERE counts ? k AND counts->k IS DISTINCT FROM to_jsonb(line_count))
        OR EXISTS (SELECT FROM jsonb_each(counts->'families') f
            CROSS JOIN unnest(ARRAY['canonical','observations','source_rows']) k
            WHERE f.value ? k AND f.value->k IS DISTINCT FROM coalesce(line_families->f.key->k,'0'::jsonb))
        OR (counts ? 'canonical_total' AND counts->'canonical_total' IS DISTINCT FROM totals->'canonical_total')
        OR (counts ? 'provenance' AND counts->'provenance' IS DISTINCT FROM totals->'provenance')
    ) THEN RAISE EXCEPTION 'ingestion_effect_mismatch' USING ERRCODE='23514'; END IF;

    SELECT coalesce(jsonb_object_agg(relation_name,metrics),'{}') INTO changes FROM (
        SELECT relation_name,jsonb_object_agg(action,n) metrics FROM (
            SELECT relation_name,action,count(*) n
              FROM ing.run_command c JOIN ing.run_effect e USING(transaction_id)
             WHERE c.run_id=r.id GROUP BY relation_name,action
        ) by_action GROUP BY relation_name
    ) by_table;

    SELECT jsonb_build_object(
        'contract','effects-v1','coverage',CASE WHEN r.effect_contract IS NULL THEN 'since_upgrade'
                                               ELSE 'attached_transactions' END,
        'transactions',count(DISTINCT transaction_id),
        'unchanged',count(DISTINCT transaction_id) - count(DISTINCT transaction_id)
            FILTER (WHERE e.action IN ('INSERT','UPDATE','DELETE')),
        'mutations',count(*) FILTER (WHERE e.action IN ('INSERT','UPDATE','DELETE')),
        'reuses',count(*) FILTER (WHERE e.action='REUSE'),
        'line_count',line_count,'line_families',line_families,
        'by_table',changes,'distinct_inputs',totals,'links',links,'adapter_assertion_keys',adapter_keys,
        'digest',prv.json_digest(coalesce(jsonb_agg(jsonb_build_array(
            transaction_id,c.actor_id,c.operation,e.id,e.relation_name,e.action,e.row_key,
            e.row_digest,e.observation_id,e.artifact_id)
            ORDER BY transaction_id COLLATE "C",e.id),'[]'::jsonb))
    ) INTO proof FROM ing.run_command c LEFT JOIN ing.run_effect e USING(transaction_id)
      WHERE c.run_id=r.id;
    IF counts ? 'effects' AND counts->'effects' IS DISTINCT FROM proof THEN
        RAISE EXCEPTION 'ingestion_effect_mismatch' USING ERRCODE='23514';
    END IF;
    RETURN proof;
END $$;

ALTER FUNCTION ing._queue_proof(ing.ingestion_run,jsonb) RENAME TO _queue_v11;
CREATE FUNCTION ing._queue_proof(r ing.ingestion_run,counts jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    IF r.status<>'running' AND r.effect_contract IS NULL AND r.result#>'{receipt,effects}' IS NULL THEN
        RETURN ing._queue_v11(r,counts);
    END IF;
    RETURN ing._queue_v11(r,counts) || jsonb_build_object('effects',ing._effect_proof(r,counts));
END $$;

-- Existing results must replay byte-for-byte, with no synthetic attribution.
ALTER FUNCTION ing._checked_result(ing.ingestion_run) RENAME TO _result_v11;
CREATE FUNCTION ing._checked_result(r ing.ingestion_run) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path=pg_catalog,pg_temp AS $$
DECLARE answer jsonb;
BEGIN
    answer := ing._result_v11(r);
    IF (r.effect_contract IS NOT NULL OR answer#>'{receipt,effects}' IS NOT NULL)
       AND answer->'receipt' IS DISTINCT FROM ing._queue_proof(r,r.counts) THEN
        RAISE EXCEPTION 'ingestion_receipt_inconsistent' USING ERRCODE='23514';
    END IF;
    RETURN answer;
END $$;

REVOKE ALL ON FUNCTION ing.attach_run(text,uuid,uuid,text,uuid),
    ing.claim_bound_run(text,uuid,text,text,text,uuid[]),
    ing._transaction_key(), ing._effect(text,text,jsonb,text[]), ing._capture(), ing._track(regclass),
    ing._effect_proof(ing.ingestion_run,jsonb), ing._queue_proof(ing.ingestion_run,jsonb),
    ing._checked_result(ing.ingestion_run),ing.idempotent_lookup(text,text,text),
    prv.record_observation(text,uuid,uuid,uuid,text,text,text,text,text,timestamptz,text,text,text,text)
    FROM PUBLIC;
GRANT EXECUTE ON FUNCTION ing.attach_run(text,uuid,uuid,text,uuid)
    TO andromeda_db2_importer, andromeda_db2_editor, andromeda_db2_reviewer;
GRANT EXECUTE ON FUNCTION ing.claim_bound_run(text,uuid,text,text,text,uuid[]),
    prv.record_observation(text,uuid,uuid,uuid,text,text,text,text,text,timestamptz,text,text,text,text)
    TO andromeda_db2_importer;
