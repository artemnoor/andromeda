-- Distinguish a direct assignment from each assertion inherited from an
-- agreement. 0012 and earlier rows stay byte-for-byte evidence. No guessed
-- signer keys, no changes to sealed manifests, no weakening of custodian
-- checks. A direct role remains unique, even though its source is NULL.
ALTER TABLE prg.implementation_participant
    ADD COLUMN agreement_participant_id uuid REFERENCES core.joint_agreement_participant(id),
    DROP CONSTRAINT implementation_participant_implementation_id_organization_i_key,
    ADD CONSTRAINT implementation_member_key UNIQUE (implementation_id,agreement_participant_id);

CREATE FUNCTION prg._legacy_member_id(impl uuid,org uuid,r text) RETURNS uuid
LANGUAGE sql IMMUTABLE STRICT
RETURN prv.deterministic_uuid('prg._copy_joint_participants:'||impl::text,org::text||':'||r);
REVOKE ALL ON FUNCTION prg._legacy_member_id FROM PUBLIC;

-- A copied pre-upgrade row has no signer FK either. It cannot consume
-- the slot reserved for an independently assigned role.
CREATE UNIQUE INDEX direct_member_key ON prg.implementation_participant
    (implementation_id,organization_id,role)
    WHERE agreement_participant_id IS NULL
      AND id<>prg._legacy_member_id(implementation_id,organization_id,role);

CREATE FUNCTION prg._implementation_role(signer_role text) RETURNS text
LANGUAGE sql IMMUTABLE STRICT
RETURN CASE WHEN signer_role IN ('lead','awarding') THEN 'awarding' ELSE 'partner' END;

-- 0006 through 0012 used a fixed constructor namespace. Its exact row key
-- proves a derived role but cannot recover a particular signer ID. Rows
-- without this evidence preserve their independent historical status.
CREATE FUNCTION prg._inherited_role(p prg.implementation_participant) RETURNS boolean
LANGUAGE sql STABLE
RETURN (p).agreement_participant_id IS NOT NULL OR (p).id=prg._legacy_member_id(
    (p).implementation_id,(p).organization_id,(p).role);

CREATE FUNCTION prg._verify_signer() RETURNS trigger
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    IF NOT EXISTS (
        SELECT FROM core.joint_agreement_participant a
          JOIN prg.implementation_version v ON v.joint_agreement_id=a.agreement_id
         WHERE a.id=NEW.agreement_participant_id AND v.entity_id=NEW.implementation_id
           AND v.organization_id=NEW.provenance_organization_id
           AND v.observation_id=NEW.observation_id AND v.decision_id=NEW.decision_id
           AND v.recorded_at=NEW.recorded_at AND a.recorded_at<=NEW.recorded_at
           AND a.participant_organization_id=NEW.organization_id
           AND prg._implementation_role(a.role)=NEW.role
           AND (a.access_scope,a.valid_from,a.valid_to,a.valid_from_open,a.valid_to_open)
             IS NOT DISTINCT FROM
               (NEW.access_scope,NEW.valid_from,NEW.valid_to,NEW.valid_from_open,NEW.valid_to_open)
    ) THEN RAISE EXCEPTION 'implementation_signer_mismatch' USING ERRCODE='23514'; END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER implementation_signer BEFORE INSERT ON prg.implementation_participant
    FOR EACH ROW WHEN (NEW.agreement_participant_id IS NOT NULL) EXECUTE FUNCTION prg._verify_signer();

CREATE OR REPLACE FUNCTION prg._copy_joint_participants(
    p_implementation_id uuid,p_agreement_id uuid,p_provenance_org_id uuid,
    p_observation_id uuid,p_decision_id uuid,p_recorded_at timestamptz
) RETURNS void
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    INSERT INTO prg.implementation_participant(id,implementation_id,organization_id,
        provenance_organization_id,role,access_scope,observation_id,decision_id,recorded_at,
        valid_from,valid_to,valid_from_open,valid_to_open,agreement_participant_id)
    SELECT prv.deterministic_uuid('prg.implementation_member:'||p_implementation_id::text,p.id::text),
           p_implementation_id,p.participant_organization_id,p_provenance_org_id,
           prg._implementation_role(p.role),p.access_scope,p_observation_id,p_decision_id,p_recorded_at,
           p.valid_from,p.valid_to,p.valid_from_open,p.valid_to_open,p.id
      FROM core.joint_agreement_participant p
     WHERE p.agreement_id=p_agreement_id AND p.recorded_at<=p_recorded_at
     ORDER BY p.id
    ON CONFLICT ON CONSTRAINT implementation_member_key DO NOTHING;
END $$;
REVOKE ALL ON FUNCTION prg._implementation_role(text),
    prg._inherited_role(prg.implementation_participant),prg._verify_signer() FROM PUBLIC;

-- Include the concrete signer in the content of new assertions only.
-- Earlier structural entries retain the exact 0005 serializer.
CREATE OR REPLACE FUNCTION pub.canonical_entry(p_kind text,p_ref uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path=pg_catalog,pg_temp AS $$
DECLARE v_json jsonb; signer uuid;
BEGIN
    IF p_kind<>'joint_agreement' AND EXISTS (SELECT FROM idn.builtin_writer WHERE kind=p_kind) THEN
        SELECT canonical_json INTO v_json FROM prv.academic_version_catalog
         WHERE kind=p_kind AND version_id=p_ref;
        IF NOT FOUND THEN RAISE EXCEPTION 'canonical_entry_missing' USING ERRCODE='23503'; END IF;
        RETURN v_json;
    END IF;
    v_json:=pub._structural_entry(p_kind,p_ref);
    IF p_kind='implementation_participant' THEN
        SELECT agreement_participant_id INTO signer FROM prg.implementation_participant WHERE id=p_ref;
        IF signer IS NOT NULL THEN
            v_json:=jsonb_set(v_json,'{fields,agreement_participant_id}',to_jsonb(signer));
        END IF;
    END IF;
    RETURN v_json;
END $$;

-- The old row digest predates the new nullable FK. A REUSE of an older
-- effect must compare equal to its original receipt. Preserve NULLs in
-- all other columns and on any other relation, including custom payloads.
CREATE OR REPLACE FUNCTION ing._snapshot(x anyelement) RETURNS jsonb LANGUAGE sql STABLE
SET search_path=pg_catalog,pg_temp SET TimeZone='UTC' SET DateStyle='ISO, YMD'
SET bytea_output='hex' SET extra_float_digits=3 SET IntervalStyle='iso_8601'
AS $$
 SELECT CASE WHEN pg_typeof(x)='prg.implementation_participant'::regtype
                  AND to_jsonb(x)->'agreement_participant_id'='null'::jsonb
             THEN to_jsonb(x)-'agreement_participant_id'
             ELSE to_jsonb(x) END
$$;
