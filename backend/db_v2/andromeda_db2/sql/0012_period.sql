-- Only new assertions. Existing rows remain readable, including legacy corrections.
-- Every date pair in the academic catalogue, identities and receipts uses [lo, hi).
CREATE FUNCTION prv._nonempty_period() RETURNS trigger
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    IF NEW.valid_from >= NEW.valid_to OR NOT isfinite(NEW.valid_from) OR NOT isfinite(NEW.valid_to) THEN
        RAISE EXCEPTION 'invalid_interval' USING ERRCODE='23514';
    END IF;
    RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION prv._nonempty_period() FROM PUBLIC;

DO $$
DECLARE relation regclass;
BEGIN
    FOR relation IN
        SELECT t.oid::regclass
          FROM pg_catalog.pg_class t
          JOIN pg_catalog.pg_namespace n ON n.oid=t.relnamespace
          JOIN pg_catalog.pg_attribute a ON a.attrelid=t.oid
         WHERE t.relkind='r' AND n.nspname IN ('core','cls','prg','idn','prv')
           AND a.attname IN ('valid_from','valid_to') AND a.atttypid='date'::regtype
           AND NOT a.attisdropped
         GROUP BY t.oid HAVING count(*)=2
    LOOP
        EXECUTE format('CREATE TRIGGER nonempty_period BEFORE INSERT ON %s
                        FOR EACH ROW EXECUTE FUNCTION prv._nonempty_period()', relation);
    END LOOP;
END $$;
