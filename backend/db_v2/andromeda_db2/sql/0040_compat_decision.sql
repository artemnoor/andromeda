-- Compatibility is a single, permanently withdrawable BMSTU snapshot.
-- Its immutable publication and withdrawal timestamps remain authoritative.
-- Only commands accepted after this migration acquire a decision. A missing
-- decision in an old copy has unknown provenance and must stay unknown.
CREATE TABLE compat.decision_event (
    decision_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    release_key text NOT NULL REFERENCES compat.publication(release_key),
    action text NOT NULL CHECK (action IN ('publish','withdraw')),
    actor text NOT NULL CHECK (length(actor)>0),
    reason text NOT NULL CHECK (length(reason) BETWEEN 1 AND 500),
    UNIQUE (release_key,action)
);
ALTER TABLE compat.decision_event ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE compat.decision_event FROM PUBLIC;
CREATE TRIGGER immutable BEFORE UPDATE OR DELETE ON compat.decision_event
    FOR EACH ROW EXECUTE FUNCTION prv.immutable_row();

-- Keep the entire original allow-list and projection validation. The importer
-- can no longer invoke that implementation without recording the decision.
ALTER FUNCTION compat.install(text,text) RENAME TO _install_reviewed;
REVOKE ALL ON FUNCTION compat._install_reviewed(text,text)
    FROM PUBLIC, andromeda_db2_importer;

CREATE FUNCTION compat.install(digest text, projection text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE receipt jsonb;
BEGIN
    receipt := compat._install_reviewed(digest, projection);
    IF NOT (receipt->>'replayed')::boolean THEN
        INSERT INTO compat.decision_event(release_key,action,actor,reason)
            VALUES(receipt->>'release_key','publish',session_user::text,
                   'Registered BMSTU bundle and projection verified under the 0026 compatibility policy');
    END IF;
    RETURN receipt;
END $$;

-- A one-argument caller can repeat only a completed pre-migration withdrawal.
-- It may neither create a new withdrawal nor obscure a recorded reason.
CREATE OR REPLACE FUNCTION compat.withdraw(expected text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    PERFORM cur.check(current_setting('transaction_isolation')='read committed','requires read committed');
    PERFORM pg_advisory_xact_lock(260026,1);
    PERFORM cur.check(
        EXISTS (SELECT FROM compat.withdrawal WHERE release_key=expected) AND
        NOT EXISTS (SELECT FROM compat.decision_event WHERE release_key=expected AND action='withdraw'),
        'withdrawal_reason_required');
END $$;

CREATE FUNCTION compat.withdraw(expected text, reason text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp SET TimeZone='UTC' AS $$
DECLARE
    rationale text := regexp_replace(reason COLLATE "und-x-icu",'^[[:space:]]+|[[:space:]]+$','','g');
    command_actor text := session_user::text;
    old_event compat.decision_event;
    event_id uuid;
    removed_at timestamptz;
    repeated boolean;
BEGIN
    PERFORM cur.check(current_setting('transaction_isolation')='read committed','requires read committed');
    PERFORM cur.check(rationale IS NOT NULL AND portal.with_text(rationale,500)
        AND portal.label_key(rationale)<>'portal revoke','invalid_withdrawal_reason');
    PERFORM pg_advisory_xact_lock(260026,1);
    SELECT withdrawn_at INTO removed_at FROM compat.withdrawal WHERE release_key=expected;
    repeated := FOUND;
    IF repeated THEN
        SELECT * INTO old_event FROM compat.decision_event
            WHERE release_key=expected AND action='withdraw';
        IF NOT FOUND OR old_event.actor IS DISTINCT FROM command_actor
                     OR old_event.reason IS DISTINCT FROM rationale THEN
            RAISE EXCEPTION 'withdrawal_conflict' USING ERRCODE='23505';
        END IF;
        event_id := old_event.decision_id;
    ELSE
        -- The original withdrawal trigger clears all live attempts. Any
        -- failure below rolls back that cleanup and the withdrawal itself.
        INSERT INTO compat.withdrawal(release_key) VALUES(expected)
            RETURNING withdrawn_at INTO removed_at;
        INSERT INTO compat.decision_event(release_key,action,actor,reason)
            VALUES(expected,'withdraw',command_actor,rationale)
            RETURNING decision_id INTO event_id;
    END IF;
    RETURN jsonb_build_object('release_key',expected,'decision_id',event_id,
        'withdrawn_at',removed_at,'replayed',repeated);
END $$;

CREATE FUNCTION compat.publication_history(expected text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp SET TimeZone='UTC' AS $$
DECLARE events jsonb;
BEGIN
    PERFORM cur.check(current_setting('transaction_isolation')='read committed','requires read committed');
    PERFORM pg_advisory_xact_lock_shared(260026,1);
    SELECT jsonb_agg(jsonb_build_object(
        'release_key',p.release_key,'action',e.action,'occurred_at',e.occurred_at,
        'source_bundle_sha256',p.source_bundle_sha256,'projection_sha256',p.projection_sha256,
        'decision_id',d.decision_id,'actor',d.actor,'reason',d.reason,
        'status',CASE WHEN d.decision_id IS NULL THEN 'legacy_unknown' ELSE 'recorded' END
    ) ORDER BY e.ordinal)
    INTO events
    FROM compat.publication p
    LEFT JOIN compat.withdrawal w ON w.release_key=p.release_key
    CROSS JOIN LATERAL (VALUES (1,'publish',p.activated_at),(2,'withdraw',w.withdrawn_at))
        AS e(ordinal,action,occurred_at)
    LEFT JOIN compat.decision_event d ON d.release_key=p.release_key AND d.action=e.action
    WHERE p.release_key=expected AND e.occurred_at IS NOT NULL;
    RETURN coalesce(events,'[]'::jsonb);
END $$;

REVOKE ALL ON FUNCTION compat.install(text,text), compat.withdraw(text,text),
    compat.publication_history(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION compat.install(text,text) TO andromeda_db2_importer;
GRANT EXECUTE ON FUNCTION compat.withdraw(text,text) TO andromeda_db2_editor;
GRANT USAGE ON SCHEMA compat TO andromeda_db2_reviewer;
GRANT EXECUTE ON FUNCTION compat.publication_history(text) TO andromeda_db2_reviewer;
