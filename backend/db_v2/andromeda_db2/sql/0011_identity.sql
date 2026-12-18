-- Split records lineage, never an inferred domain row. Claim only an actual
-- target, and check both sets of owners before returning even a cached result.
CREATE FUNCTION idn._require_split_target(
    p_token text, p_org uuid, p_kind text, p_source uuid, p_change uuid, p_target uuid
) RETURNS void LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    source_orgs uuid[];
    target_orgs uuid[];
BEGIN
    PERFORM gov.require_permission(p_token,'edit',p_org,'academic','identity',
        p_kind || ':' || p_source::text,'not_applicable','canonical');
    PERFORM pg_advisory_xact_lock(hashtextextended('idn:identity:mutation',0));
    source_orgs := prv.canonical_owner_orgs(p_kind,p_source);
    IF (p_org = ANY(source_orgs)) IS NOT TRUE THEN
        RAISE EXCEPTION USING MESSAGE='permission_denied', ERRCODE='42501';
    END IF;
    PERFORM gov.authorize_joint(p_token,'edit',source_orgs,'academic','identity',
        p_kind || ':' || p_source::text,'not_applicable','canonical');
    IF NOT EXISTS (
        SELECT FROM idn.identity_change c
        JOIN idn.identity_change_source s ON s.change_id=c.id AND s.entity_kind=p_kind AND s.entity_id=p_source
        JOIN idn.identity_change_target t ON t.change_id=c.id AND t.entity_kind=p_kind AND t.entity_id=p_target
        JOIN idn.identity_redirect r ON r.change_id=c.id AND r.relation_kind='split'
             AND r.from_kind=p_kind AND r.from_id=p_source AND r.to_kind=p_kind AND r.to_id=p_target
             AND r.valid_from=c.effective_at AND r.active
        JOIN gov.editorial_decision d ON d.id=c.decision_id AND d.organization_id=p_org
             AND d.decision_kind='split' AND d.status='effective'
        WHERE c.id=p_change AND c.organization_id=p_org AND c.change_kind='split'
          AND c.status='applied' AND c.effective_at<=clock_timestamp()
    ) THEN
        RAISE EXCEPTION USING MESSAGE='split_target_not_effective', ERRCODE='23514';
    END IF;
    PERFORM 1 FROM idn.identity WHERE entity_kind=p_kind AND entity_id=p_target AND status='active'
        FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE='split_target_not_active', ERRCODE='23514';
    END IF;
    target_orgs := prv.canonical_owner_orgs(p_kind,p_target)
        || ARRAY[CASE WHEN p_kind='organization' THEN p_target ELSE p_org END];
    PERFORM gov.authorize_joint(p_token,'edit',target_orgs,'academic',p_kind,
        p_target::text,'not_applicable','canonical');
END $$;
REVOKE ALL ON FUNCTION idn._require_split_target(text,uuid,text,uuid,uuid,uuid) FROM PUBLIC;

CREATE FUNCTION prg.materialize_split_program(
    p_token text, p_organization_id uuid, p_source_id uuid, p_change_id uuid, p_target_id uuid,
    p_direction_id uuid, p_name text, p_program_kind text, p_status text,
    p_observation_id uuid, p_decision_id uuid, p_first_admission_year integer DEFAULT NULL,
    p_description text DEFAULT NULL, p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp SET DateStyle='ISO, YMD' AS $$
DECLARE
    scope_key text := 'prg.materialize_split_program:' || p_change_id::text;
    result jsonb;
    owner_id uuid;
BEGIN
    PERFORM idn._require_split_target(p_token,p_organization_id,'program',p_source_id,p_change_id,p_target_id);
    PERFORM gov.require_permission(p_token,'edit',p_organization_id,'academic',
        'program','new','not_applicable','canonical');
    IF p_program_kind IS NULL OR p_program_kind='joint' OR p_status IS NULL THEN
        RAISE EXCEPTION USING MESSAGE='explicit_nonjoint_program_required', ERRCODE='23514';
    END IF;
    PERFORM prv.require_owner_action(p_token,'edit','direction',p_direction_id,
        ARRAY[p_organization_id],'academic','direction',p_direction_id::text,'not_applicable','canonical');
    IF NOT EXISTS (SELECT FROM prg.direction WHERE id=p_direction_id AND organization_id=p_organization_id) THEN
        RAISE EXCEPTION USING MESSAGE='direction_scope_mismatch', ERRCODE='23514';
    END IF;
    result := ing.idempotent_lookup(scope_key,p_target_id::text,prv.json_digest(jsonb_build_array(
        p_organization_id,p_source_id,p_direction_id,p_name,p_program_kind,p_status,p_observation_id,
        p_decision_id,p_first_admission_year,p_description,p_valid_from,p_valid_to,p_valid_from_open,p_valid_to_open)));
    IF result IS NOT NULL THEN RETURN result; END IF;
    INSERT INTO prg.program(id,direction_id) VALUES(p_target_id,p_direction_id);
    result := prg.add_program_version(p_token,p_organization_id,p_target_id,p_name,p_program_kind,
        p_status,p_first_admission_year,p_description,NULL,p_valid_from,p_valid_to,p_valid_from_open,
        p_valid_to_open,p_observation_id,p_decision_id);
    owner_id := prg.add_program_owner(p_token,p_organization_id,p_target_id,p_organization_id,
        'owner',p_observation_id,p_decision_id);
    result := result || jsonb_build_object('owner_id',owner_id,'change_id',p_change_id);
    PERFORM ing.idempotent_finish(scope_key,p_target_id::text,result);
    RETURN result;
END $$;

CREATE FUNCTION core.materialize_split_organization(
    p_token text, p_source_id uuid, p_change_id uuid, p_target_id uuid,
    p_official_name text, p_organization_kind text, p_legal_form text, p_official_site text,
    p_status text, p_observation_id uuid, p_decision_id uuid,
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp SET DateStyle='ISO, YMD' AS $$
DECLARE
    scope_key text := 'core.materialize_split_organization:' || p_change_id::text;
    result jsonb;
BEGIN
    PERFORM idn._require_split_target(p_token,p_source_id,'organization',p_source_id,p_change_id,p_target_id);
    result := ing.idempotent_lookup(scope_key,p_target_id::text,prv.json_digest(jsonb_build_array(
        p_source_id,p_official_name,p_organization_kind,p_legal_form,p_official_site,p_status,
        p_observation_id,p_decision_id,p_valid_from,p_valid_to,p_valid_from_open,p_valid_to_open)));
    IF result IS NOT NULL THEN RETURN result; END IF;
    INSERT INTO core.organization(id) VALUES(p_target_id);
    result := core.add_organization_version(p_token,p_target_id,p_target_id,p_official_name,
        p_organization_kind,p_legal_form,p_official_site,p_status,p_valid_from,p_valid_to,
        p_valid_from_open,p_valid_to_open,NULL,p_observation_id,p_decision_id)
        || jsonb_build_object('change_id',p_change_id);
    PERFORM ing.idempotent_finish(scope_key,p_target_id::text,result);
    RETURN result;
END $$;

REVOKE ALL ON FUNCTION prg.materialize_split_program,core.materialize_split_organization FROM PUBLIC;
GRANT EXECUTE ON FUNCTION prg.materialize_split_program,core.materialize_split_organization TO andromeda_db2_editor;
