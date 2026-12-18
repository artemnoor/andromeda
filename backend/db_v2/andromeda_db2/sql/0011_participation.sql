-- Business participation drives inclusion. Authorization remains the union
-- of custodians of actual data, including signers in the original document.
-- A relationship can seed a root only inside its own visible interval.
CREATE FUNCTION pub._academic_scope(org uuid,v date,k timestamptz)
RETURNS TABLE(kind text,subject uuid)
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
 WITH programs AS MATERIALIZED (
    SELECT p.id FROM prg.program p JOIN prg.direction d ON p.direction_id=d.id
     WHERE d.organization_id=org
    UNION
    SELECT o.program_id FROM prg.program_owner o
     WHERE o.organization_id=org AND o.recorded_at<=k
       AND pub._period_state(o.valid_from,o.valid_to,o.valid_from_open,o.valid_to_open,v)<>'outside'
 ), agreements AS MATERIALIZED (
    SELECT a.id FROM core.joint_agreement a
     WHERE a.organization_id=org OR a.program_id IN (SELECT id FROM programs)
    UNION
    SELECT p.agreement_id FROM core.joint_agreement_participant p
     WHERE p.participant_organization_id=org AND p.recorded_at<=k
       AND pub._period_state(p.valid_from,p.valid_to,p.valid_from_open,p.valid_to_open,v)<>'outside'
 ), implementations AS MATERIALIZED (
    SELECT i.id FROM prg.implementation i WHERE i.program_id IN (SELECT id FROM programs)
    UNION
    SELECT p.implementation_id FROM prg.implementation_participant p
     WHERE p.organization_id=org AND p.recorded_at<=k
       AND pub._period_state(p.valid_from,p.valid_to,p.valid_from_open,p.valid_to_open,v)<>'outside'
    UNION
    SELECT i.entity_id FROM prg.implementation_version i
     WHERE i.joint_agreement_id IN (SELECT id FROM agreements)
       AND i.recorded_at<=k
       AND pub._period_state(i.valid_from,i.valid_to,i.valid_from_open,i.valid_to_open,v)<>'outside'
       AND NOT EXISTS (SELECT FROM prg.implementation_version s WHERE s.entity_id=i.entity_id
                      AND s.supersedes_version_id=i.version_id AND s.recorded_at<=k)
 ), campuses AS MATERIALIZED (
    SELECT c.entity_id AS id FROM core.campus_version c
     WHERE c.organization_id=org AND c.recorded_at<=k
       AND pub._period_state(c.valid_from,c.valid_to,c.valid_from_open,c.valid_to_open,v)<>'outside'
       AND NOT EXISTS (SELECT FROM core.campus_version s WHERE s.entity_id=c.entity_id
                      AND s.supersedes_version_id=c.version_id AND s.recorded_at<=k)
    UNION
    SELECT c.campus_id FROM core.campus_organization c
     WHERE org IN (c.organization_id,c.target_organization_id) AND c.recorded_at<=k
       AND pub._period_state(c.valid_from,c.valid_to,c.valid_from_open,c.valid_to_open,v)<>'outside'
 ), catalogs AS MATERIALIZED (
    SELECT t.id FROM cls.taxonomy_version t JOIN cls.taxonomy a ON t.taxonomy_id=a.id
     WHERE org IN (t.organization_id,a.organization_id) AND t.recorded_at<=k
       AND NOT EXISTS (SELECT FROM cls.taxonomy_version s WHERE s.taxonomy_id=t.taxonomy_id
                      AND s.supersedes_id=t.id AND s.recorded_at<=k)
 ), subjects(kind,id) AS MATERIALIZED (
    SELECT 'organization',org
    UNION ALL SELECT 'external_organization',id FROM core.external_organization WHERE organization_id=org
    UNION ALL SELECT 'org_unit',id FROM core.org_unit WHERE organization_id=org
    UNION ALL SELECT 'direction',id FROM prg.direction WHERE organization_id=org
    UNION ALL SELECT 'education_standard',id FROM prg.education_standard WHERE organization_id=org
    UNION ALL SELECT 'campus',id FROM campuses
    UNION ALL SELECT 'program',id FROM programs
    UNION ALL SELECT 'profile',id FROM prg.profile WHERE program_id IN (SELECT id FROM programs)
    UNION ALL SELECT 'implementation',id FROM implementations
    UNION ALL SELECT 'joint_agreement',id FROM agreements
    UNION ALL SELECT 'taxonomy_version',id FROM catalogs
    UNION ALL SELECT 'taxonomy_category',id FROM cls.taxonomy_category
              WHERE taxonomy_version_id IN (SELECT id FROM catalogs)
 )
 SELECT kind,id FROM subjects
 -- A current participant may have joined after the document was
 -- signed. Include the organization independently of frozen signer edges.
 UNION ALL SELECT 'organization',p.participant_organization_id FROM core.joint_agreement_participant p
    WHERE p.agreement_id IN (SELECT id FROM agreements) AND p.recorded_at<=k
      AND pub._period_state(p.valid_from,p.valid_to,p.valid_from_open,p.valid_to_open,v)<>'outside'
 UNION ALL SELECT 'organization',c.target_organization_id FROM core.campus_organization c
    WHERE c.campus_id IN (SELECT id FROM campuses) AND c.recorded_at<=k
      AND pub._period_state(c.valid_from,c.valid_to,c.valid_from_open,c.valid_to_open,v)<>'outside'
 UNION ALL SELECT 'designation',d.id FROM core.entity_designation d
    WHERE d.status<>'historical'
      AND NOT EXISTS (SELECT FROM core.entity_designation s WHERE s.supersedes_id=d.id AND s.recorded_at<=k)
      AND (d.organization_id=org OR (d.subject_kind,d.subject_id) IN (SELECT kind,id FROM subjects))
 UNION ALL SELECT 'org_relation',r.id FROM core.org_relation r
    WHERE (r.retracted_at IS NULL OR r.retracted_at>k)
      AND (r.organization_id=org OR (r.from_kind,r.from_id) IN (SELECT kind,id FROM subjects)
         OR (r.to_kind,r.to_id) IN (SELECT kind,id FROM subjects))
 UNION ALL SELECT 'program_owner',id FROM prg.program_owner WHERE program_id IN (SELECT id FROM programs)
 UNION ALL SELECT 'program_unit',id FROM prg.program_unit WHERE program_id IN (SELECT id FROM programs)
 UNION ALL SELECT 'implementation_unit',id FROM prg.implementation_unit
    WHERE implementation_id IN (SELECT id FROM implementations)
 UNION ALL SELECT 'implementation_campus',id FROM prg.implementation_campus
    WHERE implementation_id IN (SELECT id FROM implementations)
 UNION ALL SELECT 'implementation_participant',id FROM prg.implementation_participant
    WHERE implementation_id IN (SELECT id FROM implementations)
 UNION ALL SELECT 'program_relation',id FROM prg.program_relation
    WHERE organization_id=org OR source_program_id IN (SELECT id FROM programs)
       OR target_program_id IN (SELECT id FROM programs)
 UNION ALL SELECT 'classifier_entry',id FROM prg.classifier_entry
    WHERE organization_id=org OR standard_id IN (SELECT id FROM prg.education_standard WHERE organization_id=org)
$$;
REVOKE ALL ON FUNCTION pub._academic_scope(uuid,date,timestamptz) FROM PUBLIC;

CREATE OR REPLACE FUNCTION pub._selection(org uuid,ch text,v date,k timestamptz)
RETURNS TABLE(component_kind text,row_version_ref uuid,entity_id uuid,period_state text)
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
 WITH RECURSIVE versions AS MATERIALIZED (
    SELECT a.kind,a.version_id,a.entity_id,a.recorded_at,a.supersedes_version_id,
           a.valid_from,a.valid_to,a.valid_from_open,a.valid_to_open,NULL::uuid AS root_org FROM pub.academic_period a
     WHERE ch='academic' AND a.recorded_at<=k
    UNION ALL
    SELECT d.kind,d.version_id,d.entity_id,d.recorded_at,d.supersedes_version_id,
           d.valid_from,d.valid_to,d.valid_from_open,d.valid_to_open,d.root_org
      FROM pub.domain_revision d WHERE ch<>'academic' AND d.channel=ch AND d.recorded_at<=k
 ), candidates AS MATERIALIZED (
    SELECT x.kind,x.version_id,x.entity_id,x.root_org,
           pub._period_state(x.valid_from,x.valid_to,x.valid_from_open,x.valid_to_open,v) AS state
      FROM versions x
     WHERE (x.valid_from IS NULL OR x.valid_from<=v) AND (x.valid_to IS NULL OR v<x.valid_to)
       AND NOT EXISTS (SELECT FROM versions s WHERE s.kind=x.kind AND s.entity_id=x.entity_id
                          AND s.supersedes_version_id=x.version_id)
 ), roots AS (
    SELECT c.kind AS component_kind,c.version_id AS row_version_ref
      FROM pub._academic_scope(org,v,k) a JOIN candidates c ON c.kind=a.kind AND c.entity_id=a.subject
     WHERE ch='academic'
    UNION ALL
    SELECT kind,version_id FROM candidates WHERE root_org=org
 ), reachable(kind,ref) AS (
    SELECT c.kind,c.version_id FROM roots r JOIN candidates c
      ON c.kind=r.component_kind AND c.version_id=r.row_version_ref
    UNION
    SELECT c.kind,c.version_id FROM reachable r
     CROSS JOIN LATERAL pub.entry_references(r.kind,r.ref) edge
     JOIN candidates c ON c.kind=edge.ref_kind AND c.entity_id=edge.ref_id
 )
 SELECT c.kind,c.version_id,c.entity_id,
        CASE WHEN count(*) OVER (PARTITION BY c.kind,c.entity_id)>1 THEN 'ambiguous' ELSE c.state END
   FROM reachable r JOIN candidates c ON c.kind=r.kind AND c.version_id=r.ref
$$;

-- Newly created owner and participant rows inherit the same business
-- interval as the joint program. Never rewrite a pre-0011 relationship.
CREATE OR REPLACE FUNCTION prg.create_joint_program(
    p_token text, p_organization_id uuid, p_direction_id uuid, p_name text,
    p_partner_organization_ids uuid[], p_agreement_title text, p_document_edition_id uuid,
    p_first_admission_year integer DEFAULT NULL, p_description text DEFAULT NULL,
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_status text DEFAULT 'active',
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'prg.create_joint_program:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_program uuid;
    v_program_version uuid;
    v_agreement uuid;
    v_agreement_version uuid;
    v_owner_lead uuid;
    v_owner_partner uuid;
    v_part_lead uuid;
    v_part_partner uuid;
    v_recorded timestamptz := COALESCE(p_recorded_at, clock_timestamp());
    v_partner uuid;
    v_result jsonb;
    v_orgs uuid[];
    v_ed_org uuid;
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'program', 'new', 'not_applicable', 'canonical');
    IF p_partner_organization_ids IS NULL OR cardinality(p_partner_organization_ids) < 1 THEN
        RAISE EXCEPTION USING MESSAGE = 'joint_program_requires_multiple_owners', ERRCODE = '23514';
    END IF;
    IF p_organization_id = ANY(p_partner_organization_ids) THEN
        RAISE EXCEPTION USING MESSAGE = 'joint_program_invalid_participants', ERRCODE = '23514';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM prg.direction WHERE id = p_direction_id AND organization_id = p_organization_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'direction_scope_mismatch', ERRCODE = '23514';
    END IF;
    IF p_document_edition_id IS NOT NULL THEN
        SELECT organization_id INTO v_ed_org FROM prv.document_edition WHERE id = p_document_edition_id;
        IF NOT FOUND THEN
            RAISE EXCEPTION USING MESSAGE = 'document_edition_not_found', ERRCODE = '23503';
        END IF;
    END IF;
    v_orgs := ARRAY[p_organization_id];
    FOREACH v_partner IN ARRAY p_partner_organization_ids LOOP
        IF NOT EXISTS (SELECT 1 FROM core.organization WHERE id = v_partner) THEN
            RAISE EXCEPTION USING MESSAGE = 'organization_not_found', ERRCODE = '23503';
        END IF;
        v_orgs := array_append(v_orgs, v_partner);
    END LOOP;
    IF p_document_edition_id IS NOT NULL AND NOT (v_ed_org = ANY(v_orgs)) THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'document_edition_outside_joint_scope', ERRCODE = '42501';
    END IF;
    SELECT array_agg(DISTINCT x ORDER BY x) INTO v_orgs FROM unnest(v_orgs) x WHERE x IS NOT NULL;
    PERFORM gov.authorize_joint(p_token, 'edit', v_orgs, 'academic',
        'program', 'new', 'not_applicable', 'canonical');
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'direction', p_direction_id,
            'name', p_name, 'partners', p_partner_organization_ids, 'title', p_agreement_title,
            'edition', p_document_edition_id, 'year', p_first_admission_year, 'description', p_description,
            'vf', p_valid_from, 'vt', p_valid_to, 'vfo', p_valid_from_open, 'vto', p_valid_to_open,
            'status', p_status, 'obs', p_observation_id, 'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    IF p_idempotency_key IS NOT NULL THEN
        v_program := prv.deterministic_uuid(v_scope, p_idempotency_key || ':program');
        v_program_version := prv.deterministic_uuid(v_scope, p_idempotency_key || ':program_version');
        v_agreement := prv.deterministic_uuid(v_scope, p_idempotency_key || ':agreement');
        v_agreement_version := prv.deterministic_uuid(v_scope, p_idempotency_key || ':agreement_version');
        v_owner_lead := prv.deterministic_uuid(v_scope, p_idempotency_key || ':owner:lead');
        v_part_lead := prv.deterministic_uuid(v_scope, p_idempotency_key || ':participant:lead');
    ELSE
        v_program := gen_random_uuid();
        v_program_version := gen_random_uuid();
        v_agreement := gen_random_uuid();
        v_agreement_version := gen_random_uuid();
        v_owner_lead := gen_random_uuid();
        v_part_lead := gen_random_uuid();
    END IF;
    INSERT INTO prg.program(id, direction_id) VALUES (v_program, p_direction_id);
    INSERT INTO idn.identity(entity_kind, entity_id, status) VALUES ('program', v_program, 'active');
    INSERT INTO prg.program_version(version_id, entity_id, organization_id, name, program_kind, status,
        first_admission_year, description, valid_from, valid_to, valid_from_open, valid_to_open,
        recorded_at, observation_id, decision_id)
    VALUES (v_program_version, v_program, p_organization_id, p_name, 'joint', COALESCE(p_status,'active'),
        p_first_admission_year, p_description, p_valid_from, p_valid_to,
        COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        v_recorded, p_observation_id, p_decision_id);
    INSERT INTO prg.program_owner(id, program_id, organization_id, provenance_organization_id, role,
        valid_from, valid_to, valid_from_open, valid_to_open, observation_id, decision_id, recorded_at)
    VALUES (v_owner_lead, v_program, p_organization_id, p_organization_id, 'lead',
        p_valid_from, p_valid_to, COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        p_observation_id, p_decision_id, v_recorded);
    FOREACH v_partner IN ARRAY p_partner_organization_ids LOOP
        v_owner_partner := CASE WHEN p_idempotency_key IS NOT NULL
            THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':owner:partner:' || v_partner::text)
            ELSE gen_random_uuid() END;
        INSERT INTO prg.program_owner(id, program_id, organization_id, provenance_organization_id, role,
            valid_from, valid_to, valid_from_open, valid_to_open, observation_id, decision_id, recorded_at)
        VALUES (v_owner_partner, v_program, v_partner, p_organization_id, 'partner',
            p_valid_from, p_valid_to, COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        p_observation_id, p_decision_id, v_recorded);
    END LOOP;
    INSERT INTO core.joint_agreement(id, organization_id, program_id)
    VALUES (v_agreement, p_organization_id, v_program);
    INSERT INTO idn.identity(entity_kind, entity_id, status) VALUES ('joint_agreement', v_agreement, 'active');
    INSERT INTO core.joint_agreement_version(version_id, entity_id, organization_id, title, document_edition_id,
        status, valid_from, valid_to, valid_from_open, valid_to_open, recorded_at,
        observation_id, decision_id)
    VALUES (v_agreement_version, v_agreement, p_organization_id, p_agreement_title, p_document_edition_id,
        'active', p_valid_from, p_valid_to, COALESCE(p_valid_from_open,false),
        COALESCE(p_valid_to_open,false), v_recorded, p_observation_id, p_decision_id);
    INSERT INTO core.joint_agreement_participant(id, organization_id, provenance_organization_id,
        agreement_id, participant_organization_id, role, access_scope,
        valid_from, valid_to, valid_from_open, valid_to_open, observation_id, decision_id, recorded_at)
    VALUES (v_part_lead, p_organization_id, p_organization_id, v_agreement, p_organization_id, 'lead', 'lead',
        p_valid_from, p_valid_to, COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        p_observation_id, p_decision_id, v_recorded);
    FOREACH v_partner IN ARRAY p_partner_organization_ids LOOP
        v_part_partner := CASE WHEN p_idempotency_key IS NOT NULL
            THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':participant:partner:' || v_partner::text)
            ELSE gen_random_uuid() END;
        INSERT INTO core.joint_agreement_participant(id, organization_id, provenance_organization_id,
            agreement_id, participant_organization_id, role, access_scope,
            valid_from, valid_to, valid_from_open, valid_to_open, observation_id, decision_id, recorded_at)
        VALUES (v_part_partner, p_organization_id, p_organization_id, v_agreement, v_partner, 'partner', 'partner',
            p_valid_from, p_valid_to, COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        p_observation_id, p_decision_id, v_recorded);
    END LOOP;
    v_result := jsonb_build_object('entity_id', v_program, 'version_id', v_program_version,
        'agreement_id', v_agreement, 'agreement_version_id', v_agreement_version);
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;

-- Hot keyed lookup for ownership and closure. Avoid planning all JSON
-- serializers in version_catalog on each single-version lookup.
CREATE OR REPLACE FUNCTION pub._academic_entity(p_kind text, p_ref uuid) RETURNS uuid
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_id uuid;
BEGIN
    CASE p_kind
        WHEN 'organization' THEN SELECT entity_id INTO v_id FROM core.organization_version WHERE version_id=p_ref;
        WHEN 'external_organization' THEN SELECT entity_id INTO v_id FROM core.external_organization_version WHERE version_id=p_ref;
        WHEN 'org_unit' THEN SELECT entity_id INTO v_id FROM core.org_unit_version WHERE version_id=p_ref;
        WHEN 'campus' THEN SELECT entity_id INTO v_id FROM core.campus_version WHERE version_id=p_ref;
        WHEN 'joint_agreement' THEN SELECT entity_id INTO v_id FROM core.joint_agreement_version WHERE version_id=p_ref;
        WHEN 'direction' THEN SELECT entity_id INTO v_id FROM prg.direction_version WHERE version_id=p_ref;
        WHEN 'education_standard' THEN SELECT entity_id INTO v_id FROM prg.education_standard_version WHERE version_id=p_ref;
        WHEN 'program' THEN SELECT entity_id INTO v_id FROM prg.program_version WHERE version_id=p_ref;
        WHEN 'profile' THEN SELECT entity_id INTO v_id FROM prg.profile_version WHERE version_id=p_ref;
        WHEN 'implementation' THEN SELECT entity_id INTO v_id FROM prg.implementation_version WHERE version_id=p_ref;
        WHEN 'taxonomy_version' THEN SELECT id INTO v_id FROM cls.taxonomy_version WHERE id=p_ref;
        WHEN 'taxonomy_category' THEN SELECT id INTO v_id FROM cls.taxonomy_category WHERE id=p_ref;
        WHEN 'designation','org_relation','program_owner','program_unit','implementation_unit',
             'implementation_campus','implementation_participant','program_relation','classifier_entry'
        THEN v_id := p_ref;
        ELSE v_id := NULL;
    END CASE;
    IF v_id IS NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'canonical_entry_missing', ERRCODE = '23503';
    END IF;
    RETURN v_id;
END $$;

-- The UrFU slice distinguishes two levels sharing the same direction code.
-- An independent dictionary entry prevents lossy mapping to bachelor/other.
INSERT INTO prg.education_level(code,name,description)
VALUES ('basic_higher','Базовое высшее образование','Basic higher education');
