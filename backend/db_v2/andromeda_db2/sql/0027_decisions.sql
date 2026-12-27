-- A decision issued for a registry entry, review step or ADM supplement
-- cannot authorize any other row that consumes an editorial decision.
-- Derive the consumers from the installed FKs, including alternate names
-- such as resolution_decision_id. Test against the full ORM FK set.
CREATE FUNCTION gov._check_decision_use() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE d uuid;
BEGIN
    CASE TG_ARGV[0]
        WHEN 'decision' THEN d := NEW.decision;
        WHEN 'decision_id' THEN d := NEW.decision_id;
        WHEN 'resolution_decision_id' THEN d := NEW.resolution_decision_id;
        WHEN 'academic_decision_id' THEN d := NEW.academic_decision_id;
        ELSE RAISE EXCEPTION 'unregistered_decision_reference' USING ERRCODE='23514';
    END CASE;
    IF d IS NULL THEN RETURN NEW; END IF;
    -- Snapshot isolation must not see a reference without its binding.
    -- The decision and its typed row are committed in the same transaction.
    IF NOT EXISTS (SELECT FROM gov.editorial_decision ed WHERE ed.id=d) THEN
        RAISE EXCEPTION 'unknown_decision_reference' USING ERRCODE='23503';
    END IF;
    IF EXISTS (SELECT FROM ext.vocabulary x WHERE x.decision_id=d)
        OR EXISTS (SELECT FROM ext.extension_definition x WHERE x.decision_id=d)
        OR EXISTS (SELECT FROM prv.source_priority_policy x WHERE x.decision_id=d)
        OR EXISTS (SELECT FROM adm.detail_revision x WHERE x.decision_id=d)
        OR (TG_RELID <> 'prv.accepted_fact'::regclass
            AND EXISTS (SELECT FROM gov.proposal_event x WHERE x.decision_id=d))
    THEN
        RAISE EXCEPTION 'decision_scope_mismatch' USING ERRCODE='23514';
    END IF;
    -- accepted_fact has an additional deferred guard that checks the exact
    -- approval, target, time, policy, canonical revision and receipt UUID.
    RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION gov._check_decision_use() FROM PUBLIC;

DO $$
DECLARE x record;
BEGIN
    FOR x IN
        SELECT n.nspname AS ns,c.relname AS item,a.attname AS field
        FROM pg_catalog.pg_constraint f
        JOIN pg_catalog.pg_class c ON c.oid=f.conrelid
        JOIN pg_catalog.pg_namespace n ON n.oid=c.relnamespace
        JOIN pg_catalog.pg_attribute a ON a.attrelid=c.oid AND a.attnum=f.conkey[1]
        WHERE f.contype='f' AND f.confrelid='gov.editorial_decision'::regclass
          AND n.nspname IN ('adm','cls','core','ext','gov','idn','portal','prg','prv','pub')
          AND c.oid NOT IN ('ext.vocabulary'::regclass,'ext.extension_definition'::regclass,
              'prv.source_priority_policy'::regclass,'gov.proposal_event'::regclass,
              'adm.detail_revision'::regclass)
        ORDER BY n.nspname,c.relname,a.attname
    LOOP
        IF x.field NOT IN ('decision','decision_id','resolution_decision_id','academic_decision_id') THEN
            RAISE EXCEPTION 'unregistered_decision_reference' USING ERRCODE='23514';
        END IF;
        EXECUTE format('CREATE TRIGGER review_decision_use BEFORE INSERT OR UPDATE OF %I
            ON %I.%I FOR EACH ROW EXECUTE FUNCTION gov._check_decision_use(%L)',
            x.field,x.ns,x.item,x.field);
    END LOOP;
END $$;
