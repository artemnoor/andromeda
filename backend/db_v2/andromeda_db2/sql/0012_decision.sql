-- An editorial label is not an approval. A publication decision can bind one
-- release of the issuing organization, after checking every participant.
-- Old decisions stay byte-for-byte unchanged (release_proof IS NULL).
ALTER TABLE gov.editorial_decision ADD COLUMN release_proof text;

CREATE FUNCTION pub._decision_proof(r pub.release, digest text, orgs uuid[]) RETURNS text
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
    SELECT prv.json_digest(jsonb_build_array('release-decision-v1',r.id,r.scope_org_id,
        r.channel,r.release_key,r.coverage_kind,r.coverage_criteria,digest,orgs))::text
$$;

CREATE FUNCTION pub._capture_decision(tok text, org uuid, refs text[]) RETURNS text
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    r pub.release;
    orgs uuid[];
    target text := refs[1];
BEGIN
    IF cardinality(refs) IS DISTINCT FROM 1 OR target IS NULL THEN RETURN NULL; END IF;
    -- UUID-shaped keys cannot alias another release. Require a release UUID
    -- for ambiguous keys, even when two channels share a root organization.
    IF pg_input_is_valid(target,'uuid') THEN
        SELECT * INTO STRICT r FROM pub.release WHERE scope_org_id=org AND id=target::uuid;
    ELSE
        SELECT * INTO STRICT r FROM pub.release WHERE scope_org_id=org AND release_key=target;
    END IF;
    orgs:=pub.release_required_orgs(r.id);
    PERFORM gov.authorize_joint(tok,'decide',orgs,'publication','release',r.id::text,r.release_key,'canonical');
    RETURN pub._decision_proof(r,pub.compute_manifest_digest(r.id),orgs);
EXCEPTION WHEN no_data_found OR too_many_rows OR insufficient_privilege THEN
    -- The general decision API must not reveal if a foreign target exists.
    -- Unbound decisions may document a failed attempt but cannot issue a release.
    RETURN NULL;
END $$;

CREATE OR REPLACE FUNCTION gov.create_decision(
    p_token text, p_organization_id uuid, p_decision_kind text,
    p_target_refs text[], p_rationale text,
    p_evidence_refs text[] DEFAULT '{}', p_before_value text DEFAULT NULL,
    p_after_value text DEFAULT NULL, p_idempotency_key text DEFAULT NULL
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp
AS $$
DECLARE
    actor uuid;
    existing gov.editorial_decision%ROWTYPE;
    decision_id uuid;
    proof text;
BEGIN
    actor := gov.require_permission(p_token, 'decide', p_organization_id, 'academic',
        'decision', 'global', 'not_applicable', 'canonical');
    IF p_decision_kind IS NULL OR p_rationale IS NULL OR btrim(p_rationale) = '' THEN
        RAISE EXCEPTION 'missing_basis' USING ERRCODE='23514';
    END IF;
    IF p_idempotency_key IS NOT NULL THEN
        SELECT * INTO existing FROM gov.editorial_decision
         WHERE organization_id = p_organization_id
           AND decision_kind = p_decision_kind
           AND idempotency_key = p_idempotency_key;
        IF FOUND THEN
            IF existing.rationale IS DISTINCT FROM p_rationale
               OR existing.target_refs IS DISTINCT FROM COALESCE(p_target_refs, '{}')
               OR existing.evidence_refs IS DISTINCT FROM COALESCE(p_evidence_refs, '{}')
               OR (p_decision_kind IN ('publish','retract') AND (
                   existing.before_value IS DISTINCT FROM p_before_value
                   OR existing.after_value IS DISTINCT FROM p_after_value
                   OR existing.actor_id IS DISTINCT FROM actor)) THEN
                RAISE EXCEPTION 'idempotency_conflict' USING ERRCODE='23514';
            END IF;
            RETURN existing.id;
        END IF;
    END IF;
    IF p_decision_kind IN ('publish','retract') THEN
        proof:=pub._capture_decision(p_token,p_organization_id,p_target_refs);
    END IF;
    INSERT INTO gov.editorial_decision(organization_id, decision_kind, actor_id, rationale,
        target_refs, evidence_refs, before_value, after_value, idempotency_key, release_proof)
    VALUES (p_organization_id, p_decision_kind, actor, p_rationale,
        COALESCE(p_target_refs, '{}'), COALESCE(p_evidence_refs, '{}'),
        p_before_value, p_after_value, p_idempotency_key, proof)
    RETURNING id INTO decision_id;
    RETURN decision_id;
END $$;

CREATE FUNCTION pub._check_publish_decision(r pub.release, v pub.release_validation,
                                             d gov.editorial_decision) RETURNS void
LANGUAGE plpgsql STABLE SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    IF d.decision_kind IS DISTINCT FROM 'publish' OR d.status IS DISTINCT FROM 'effective'
       OR d.organization_id IS DISTINCT FROM r.scope_org_id OR d.actor_id IS DISTINCT FROM v.actor_id
       OR d.release_proof IS NULL THEN
        RAISE EXCEPTION 'invalid_release_decision' USING ERRCODE='23514';
    END IF;
    IF d.release_proof=pub._decision_proof(r,v.manifest_digest,v.required_orgs) THEN RETURN; END IF;
    -- A failed attempt authorizes no additions. Even the same reviewer
    -- must issue a new decision when the composition or scope changes.
    RAISE EXCEPTION 'release_decision_stale' USING ERRCODE='23514';
END $$;

CREATE FUNCTION pub._approval_guard() RETURNS trigger
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    r pub.release;
    d gov.editorial_decision;
    v pub.release_validation;
BEGIN
    SELECT * INTO STRICT r FROM pub.release WHERE id=NEW.release_id;
    SELECT * INTO STRICT d FROM gov.editorial_decision WHERE id=NEW.decision_id;
    IF TG_TABLE_NAME='release_validation' THEN
        PERFORM pub._check_publish_decision(r,NEW,d);
    ELSIF NEW.event_type='retracted' THEN
        IF d.decision_kind IS DISTINCT FROM 'retract' OR d.status IS DISTINCT FROM 'effective'
           OR d.organization_id IS DISTINCT FROM r.scope_org_id
           OR d.release_proof IS DISTINCT FROM pub._decision_proof(r,NEW.manifest_digest,pub.release_required_orgs(r.id))
        THEN RAISE EXCEPTION 'invalid_retraction_decision' USING ERRCODE='23514'; END IF;
    ELSE
        SELECT val.* INTO STRICT v FROM pub.release_activation a
          JOIN pub.release_validation val ON val.id=a.validation_id
         WHERE a.id=NEW.activation_id AND val.release_id=r.id AND val.decision_id=d.id
           AND val.validation_status='passed' AND val.manifest_digest=NEW.manifest_digest;
        IF d.release_proof IS NULL THEN
            -- Only a pre-upgrade successful validation can enter this branch.
            -- It attests the digest, but no 0012 decision proof is inferred.
            IF d.decision_kind IS DISTINCT FROM 'publish' OR d.status IS DISTINCT FROM 'effective'
               OR d.organization_id IS DISTINCT FROM r.scope_org_id
               OR (d.target_refs IS DISTINCT FROM ARRAY[r.id::text] AND
                   (d.target_refs IS DISTINCT FROM ARRAY[r.release_key] OR pg_input_is_valid(r.release_key,'uuid')
                     OR EXISTS (SELECT FROM pub.release x WHERE x.scope_org_id=r.scope_org_id
                                  AND x.release_key=r.release_key AND x.id<>r.id)))
            THEN RAISE EXCEPTION 'invalid_legacy_release_decision' USING ERRCODE='23514'; END IF;
        ELSE
            PERFORM pub._check_publish_decision(r,v,d);
        END IF;
    END IF;
    RETURN NEW;
END $$;

REVOKE ALL ON FUNCTION pub._decision_proof(pub.release,text,uuid[]),
    pub._capture_decision(text,uuid,text[]),
    pub._check_publish_decision(pub.release,pub.release_validation,gov.editorial_decision),
    pub._approval_guard() FROM PUBLIC;
CREATE TRIGGER approval_guard BEFORE INSERT ON pub.release_validation
    FOR EACH ROW WHEN (NEW.validation_status='passed') EXECUTE FUNCTION pub._approval_guard();
CREATE TRIGGER publication_decision_guard BEFORE INSERT ON pub.publication_event
    FOR EACH ROW WHEN (NEW.event_type IN ('published','retracted')) EXECUTE FUNCTION pub._approval_guard();

-- The existing writer holds the draft row lock. Make an actual row version
-- as well, or a stale REPEATABLE READ transaction could seal an earlier set
-- of entries. Skip work if this very transaction already wrote the draft.
-- Comparing to the full xid8 as text deliberately avoids truncating its
-- epoch. After wraparound or in subtransactions this can only add work.
CREATE FUNCTION pub._mark_composition() RETURNS trigger
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    UPDATE pub.release r SET status=r.status
     WHERE r.id=NEW.release_id AND r.status='draft' AND r.xmin::text<>pg_current_xact_id()::text;
    RETURN NULL;
END $$;
REVOKE ALL ON FUNCTION pub._mark_composition() FROM PUBLIC;
CREATE TRIGGER mark_composition AFTER INSERT ON pub.release_manifest_entry
    FOR EACH ROW EXECUTE FUNCTION pub._mark_composition();
