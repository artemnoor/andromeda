CREATE OR REPLACE FUNCTION prv.resolve_legacy_claim(
    p_token text, p_claim_id uuid, p_replacement_id uuid, p_decision_id uuid
) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    q db2_meta.legacy_claim_review%ROWTYPE;
    c prv.claim%ROWTYPE;
    subject prv.claim%ROWTYPE;
    v_actor uuid;
BEGIN
    -- Authenticate before touching claim data. Authorize the original subject and
    -- every recorded candidate before looking up any proposed replacement.
    PERFORM gov._resolve_session(p_token);
    BEGIN
        SELECT * INTO STRICT q FROM db2_meta.legacy_claim_review WHERE claim_id = p_claim_id;
        SELECT * INTO STRICT subject FROM prv.claim WHERE id = p_claim_id;
        v_actor := prv.require_owner_action(p_token, 'decide', subject.subject_kind, subject.subject_id,
            array_remove(q.candidate_orgs || ARRAY[q.previous_assignment], NULL), 'provenance',
            'claim', p_claim_id::text, 'not_applicable', 'canonical');
        SELECT * INTO STRICT c FROM prv.claim
         WHERE id = p_replacement_id AND subject_kind = subject.subject_kind
           AND subject_id = subject.subject_id AND organization_id = ANY(q.candidate_orgs);
    EXCEPTION WHEN no_data_found OR insufficient_privilege THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', ERRCODE = '42501';
    END;
    IF NOT EXISTS (
        SELECT 1 FROM prv.claim old
        JOIN gov.editorial_decision d ON d.id = p_decision_id
        JOIN prv.evidence_link el ON el.claim_id = p_replacement_id
        WHERE old.id = p_claim_id AND old.subject_kind = c.subject_kind
          AND old.subject_id = c.subject_id AND old.predicate = c.predicate
          AND c.claim_status IN ('candidate', 'accepted') AND c.recorded_at >= q.recorded_at
          AND el.observation_id = c.observation_id AND el.organization_id = c.organization_id
          AND EXISTS (SELECT 1 FROM prv.supporting_evidence se WHERE se.id = el.id)
          AND d.organization_id = c.organization_id AND d.status = 'effective'
          AND d.decision_kind = 'resolve' AND d.actor_id = v_actor
          AND d.target_refs @> ARRAY[p_claim_id::text, p_replacement_id::text]
          AND d.evidence_refs @> ARRAY[el.id::text] AND d.recorded_at >= el.recorded_at
    ) THEN
        RAISE EXCEPTION USING MESSAGE = 'legacy_resolution_missing_basis', ERRCODE = '23514';
    END IF;
    PERFORM prv.require_provenance(c.observation_id, p_decision_id, c.organization_id, clock_timestamp());
    INSERT INTO db2_meta.legacy_claim_resolution(claim_id, replacement_id, decision_id, actor_id)
    VALUES (p_claim_id, p_replacement_id, p_decision_id, v_actor);
    RETURN p_replacement_id;
END $$;

-- Validate the historical interval guard where possible. Retain the original
-- timestamps and NOT VALID guard if an installation still has anomalies.
DO $$
BEGIN
    ALTER TABLE pub.release_activation VALIDATE CONSTRAINT release_activation_nonnegative_interval;
EXCEPTION WHEN check_violation THEN
    RAISE WARNING 'release_activation_nonnegative_interval remains NOT VALID: review legacy intervals';
END $$;
