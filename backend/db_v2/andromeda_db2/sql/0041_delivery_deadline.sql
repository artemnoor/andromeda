-- The publication, grant and curriculum locks already protect the scope of
-- each portal read. Keep its authenticated session and actor equally stable.
-- The remaining time-dependent boundaries are the end of the session and
-- the next UTC date (permission_grant.valid_from / valid_to are dates).
-- This function alone never authorizes reading a resource.
CREATE FUNCTION portal.delivery_deadline(t text) RETURNS timestamptz
LANGUAGE plpgsql SECURITY DEFINER
SET search_path=pg_catalog,pg_temp SET timezone='UTC' AS $$
DECLARE
    expiry timestamptz;
    identity_row record;
    midnight timestamptz := date_trunc('day',transaction_timestamp()) + interval '1 day';
BEGIN
    IF current_setting('transaction_isolation') <> 'read committed' THEN
        RAISE EXCEPTION 'emit_denied_isolation' USING ERRCODE='25001';
    END IF;
    SELECT s.expires_at INTO expiry
      FROM gov.server_session s JOIN gov.actor a ON a.id=s.actor_id
     WHERE s.token_hash=sha256(convert_to(t,'UTF8')) AND s.principal_role=session_user
       AND s.revoked_at IS NULL AND s.expires_at>clock_timestamp() AND a.status='active'
       FOR SHARE OF s,a;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'invalid_server_identity' USING ERRCODE='28000';
    END IF;
    SELECT * INTO identity_row FROM gov._resolve_session(t);
    IF identity_row.authorization_version IS DISTINCT FROM gov.ensure_global_epoch()
       OR midnight <= clock_timestamp() THEN
        RAISE EXCEPTION 'emit_denied_stale_epoch' USING ERRCODE='42501';
    END IF;
    RETURN least(expiry,midnight);
END $$;

-- The existing resolver locks the source row and records just one lookup.
-- Expose no deadline for a rejected or unknown result. The application must
-- keep the same transaction open through the last response frame.
CREATE FUNCTION compat.resolve_for_delivery(token_hash text)
RETURNS TABLE(payload jsonb, expires_at timestamptz)
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    payload := compat.resolve_result(token_hash);
    IF payload IS NOT NULL THEN
        SELECT r.expires_at INTO STRICT expires_at FROM compat.result r
          WHERE r.token_sha256=token_hash;
    END IF;
    RETURN NEXT;
END $$;

REVOKE ALL ON FUNCTION portal.delivery_deadline(text), compat.resolve_for_delivery(text)
    FROM PUBLIC;
GRANT EXECUTE ON FUNCTION portal.delivery_deadline(text) TO andromeda_db2_reader, andromeda_db2_editor;
GRANT EXECUTE ON FUNCTION compat.resolve_for_delivery(text) TO andromeda_db2_reader;
