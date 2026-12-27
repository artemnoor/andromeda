-- A restored archive can contain links erased at its source. Respect the
-- original result store switch even when called by a newer definer function.
CREATE OR REPLACE FUNCTION compat.resolve_for_delivery(token_hash text)
RETURNS TABLE(payload jsonb, expires_at timestamptz)
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    IF NOT has_function_privilege('andromeda_db2_reader','compat.resolve_result(text)','EXECUTE')
       OR NOT has_function_privilege('andromeda_db2_reader','compat.save_result(text,text,text)','EXECUTE')
       OR NOT has_function_privilege(session_user,'compat.resolve_result(text)','EXECUTE') THEN
        RAISE EXCEPTION 'result_store_sealed' USING ERRCODE='42501';
    END IF;
    payload := compat.resolve_result(token_hash);
    IF payload IS NOT NULL THEN
        SELECT r.expires_at INTO STRICT expires_at FROM compat.result r
          WHERE r.token_sha256=token_hash;
    END IF;
    RETURN NEXT;
END $$;

-- Upgrading a sealed 0040 archive passes through 0041. Do not retain the
-- new entry point or any partial reader grants until reconciliation succeeds.
DO $$
BEGIN
    IF NOT has_function_privilege('andromeda_db2_reader','compat.resolve_result(text)','EXECUTE')
       OR NOT has_function_privilege('andromeda_db2_reader','compat.save_result(text,text,text)','EXECUTE')
       OR NOT has_function_privilege('andromeda_db2_reader','compat.resolve_for_delivery(text)','EXECUTE')
       OR NOT has_function_privilege('andromeda_db2_reader',
          'compat.save_attempt(text,text,text,text,text,timestamptz,timestamptz,timestamptz)','EXECUTE') THEN
        REVOKE EXECUTE ON FUNCTION compat.resolve_result(text), compat.save_result(text,text,text),
            compat.resolve_for_delivery(text),
            compat.save_attempt(text,text,text,text,text,timestamptz,timestamptz,timestamptz)
            FROM andromeda_db2_reader;
    END IF;
END $$;
