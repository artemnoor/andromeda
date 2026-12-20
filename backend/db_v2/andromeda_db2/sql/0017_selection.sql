-- Both previews and cross-channel traversals must use the same relation history.
CREATE OR REPLACE FUNCTION pub._limited_versions(v date,k timestamptz,with_domains boolean,
                                    only_kind text,only_id uuid,subject_keys pub._subject_key[])
RETURNS TABLE(kind text,version_id uuid,entity_id uuid,root_org uuid,channel text,state text)
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp SET jit=off AS $$
 WITH RECURSIVE relations AS MATERIALIZED (
    SELECT * FROM pub._relation_states(v,k)
     WHERE only_kind IS NULL OR only_kind='org_relation'
 ), versions AS MATERIALIZED (
    SELECT a.kind,a.version_id,a.entity_id,a.supersedes_version_id,
           NULL::uuid AS root_org,'academic'::text AS channel,
           coalesce(m.state,pub._period_state(a.valid_from,a.valid_to,a.valid_from_open,a.valid_to_open,v)) AS state
      FROM pub.academic_period a
      LEFT JOIN relations m ON a.kind='org_relation' AND m.id=a.version_id
     WHERE (subject_keys IS NULL OR cardinality(subject_keys)>0) AND a.recorded_at<=k
       AND (only_kind IS NULL OR only_kind=a.kind)
       AND (only_id IS NULL OR only_id=a.entity_id)
       AND (subject_keys IS NULL OR (a.kind,a.entity_id) IN (
            SELECT p.kind,p.subject FROM unnest(subject_keys) p
       ))
    UNION ALL
    SELECT d.kind,d.version_id,d.entity_id,d.supersedes_version_id,d.root_org,d.channel,
           pub._period_state(d.valid_from,d.valid_to,d.valid_from_open,d.valid_to_open,v)
      FROM pub.domain_catalog d
     WHERE with_domains AND d.recorded_at<=k AND (only_kind IS NULL OR only_kind=d.kind)
       AND (only_id IS NULL OR only_id=d.entity_id)
 ), displaced(kind,entity_id,ref) AS (
    SELECT x.kind,x.entity_id,x.supersedes_version_id FROM versions x
     WHERE x.state<>'outside' AND x.supersedes_version_id IS NOT NULL
    UNION
    SELECT p.kind,p.entity_id,p.supersedes_version_id
      FROM displaced s JOIN versions p ON p.kind=s.kind AND p.entity_id=s.entity_id AND p.version_id=s.ref
     WHERE p.supersedes_version_id IS NOT NULL
 ), eligible AS (
    SELECT x.*,bool_or(x.state='active') OVER (PARTITION BY x.kind,x.entity_id) AS definite
      FROM versions x
     WHERE x.state<>'outside' AND NOT EXISTS (
         SELECT FROM displaced s WHERE s.kind=x.kind AND s.entity_id=x.entity_id AND s.ref=x.version_id)
 )
 -- Unknown bounds cannot prove applicability against a definite version.
 -- Retain uncertainty when it is the only evidence. Multiple applicable
 -- versions are returned together, never resolved by arbitrary row order.
 SELECT e.kind,e.version_id,e.entity_id,e.root_org,e.channel,e.state
   FROM eligible e WHERE e.state='active' OR NOT e.definite
$$;

CREATE OR REPLACE FUNCTION core.create_org_relation(
    p_token text, p_organization_id uuid, p_relation_kind text,
    p_from_kind text, p_from_id uuid, p_to_kind text, p_to_id uuid, p_target_unknown boolean,
    p_verification_status text, p_valid_from date, p_valid_to date,
    p_valid_from_open boolean, p_valid_to_open boolean, p_note text,
    p_supersedes_id uuid, p_observation_id uuid, p_decision_id uuid,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'core.create_org_relation:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_id uuid;
    v_from_org uuid;
    v_to_orgs uuid[];
    v_prior_orgs uuid[];
    v_orgs uuid[];
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'org_relation', p_from_id::text, 'not_applicable', 'canonical');
    IF p_from_kind = 'organization' THEN
        IF NOT EXISTS (SELECT 1 FROM core.organization WHERE id = p_from_id) THEN
            RAISE EXCEPTION USING MESSAGE = 'endpoint_not_found', ERRCODE = '23503';
        END IF;
        v_from_org := p_from_id;
    ELSIF p_from_kind = 'org_unit' THEN
        SELECT organization_id INTO v_from_org FROM core.org_unit WHERE id = p_from_id;
        IF NOT FOUND THEN
            RAISE EXCEPTION USING MESSAGE = 'endpoint_not_found', ERRCODE = '23503';
        END IF;
    ELSE
        RAISE EXCEPTION USING MESSAGE = 'endpoint_not_found', ERRCODE = '23503';
    END IF;
    IF p_to_id IS NOT NULL THEN
        IF p_to_kind = 'organization' THEN
            IF NOT EXISTS (SELECT 1 FROM core.organization WHERE id = p_to_id) THEN
                RAISE EXCEPTION USING MESSAGE = 'endpoint_not_found', ERRCODE = '23503';
            END IF;
            v_to_orgs := ARRAY[p_to_id];
        ELSIF p_to_kind = 'org_unit' THEN
            SELECT array_agg(DISTINCT organization_id) INTO v_to_orgs FROM core.org_unit WHERE id = p_to_id;
            IF v_to_orgs IS NULL OR cardinality(v_to_orgs) = 0 THEN
                RAISE EXCEPTION USING MESSAGE = 'endpoint_not_found', ERRCODE = '23503';
            END IF;
        ELSIF p_to_kind = 'campus' THEN
            IF NOT EXISTS (SELECT 1 FROM core.campus WHERE id = p_to_id) THEN
                RAISE EXCEPTION USING MESSAGE = 'endpoint_not_found', ERRCODE = '23503';
            END IF;
            v_to_orgs := prv.canonical_owner_orgs('campus', p_to_id);
        END IF;
    END IF;
    SELECT array_agg(DISTINCT x ORDER BY x) INTO v_orgs
      FROM unnest(ARRAY[v_from_org] || COALESCE(v_to_orgs, ARRAY[]::uuid[])) x
     WHERE x IS NOT NULL;
    IF v_orgs IS NULL OR cardinality(v_orgs) = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'missing_organization_scope', ERRCODE = '42501';
    END IF;
    IF NOT (p_organization_id = ANY(v_orgs)) THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'relation_organization_not_owner', ERRCODE = '42501';
    END IF;
    -- An explicit replacement also withdraws the predecessor in its
    -- affected window. Include all affected partners in the joint edit.
    IF p_supersedes_id IS NOT NULL THEN
        v_prior_orgs:=prv.canonical_owner_orgs('org_relation',p_supersedes_id);
        IF coalesce(cardinality(v_prior_orgs),0)=0 THEN
            RAISE EXCEPTION 'invalid_supersedes' USING ERRCODE='23514';
        END IF;
    END IF;
    SELECT array_agg(DISTINCT x ORDER BY x) INTO v_orgs
      FROM unnest(v_orgs || v_prior_orgs || ARRAY[p_organization_id]) x WHERE x IS NOT NULL;
    PERFORM gov.authorize_joint(p_token, 'edit', v_orgs, 'academic',
        'org_relation', p_from_id::text, 'not_applicable', 'canonical');
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'kind', p_relation_kind,
            'fk', p_from_kind, 'fid', p_from_id, 'tk', p_to_kind, 'tid', p_to_id,
            'unknown', p_target_unknown, 'ver', p_verification_status, 'vf', p_valid_from,
            'vt', p_valid_to, 'vfo', p_valid_from_open, 'vto', p_valid_to_open, 'note', p_note,
            'sup', p_supersedes_id, 'obs', p_observation_id, 'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN (v_stored ->> 'id')::uuid; END IF;
    END IF;
    v_id := CASE WHEN p_idempotency_key IS NOT NULL
        THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':relation')
        ELSE gen_random_uuid() END;
    INSERT INTO core.org_relation(id, organization_id, relation_kind, from_kind, from_id,
        to_kind, to_id, target_unknown, verification_status, valid_from, valid_to,
        valid_from_open, valid_to_open, note, supersedes_id, observation_id, decision_id, recorded_at)
    VALUES (v_id, p_organization_id, p_relation_kind, p_from_kind, p_from_id,
        p_to_kind, p_to_id, COALESCE(p_target_unknown,false), p_verification_status,
        p_valid_from, p_valid_to, COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        p_note, p_supersedes_id, p_observation_id, p_decision_id,
        COALESCE(p_recorded_at, clock_timestamp()));
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, jsonb_build_object('id', v_id));
    END IF;
    RETURN v_id;
END $$;
