-- The applied pointer chain and the effective-time graph answer distinct
-- questions. A long acyclic chain is valid. UNION visits each UUID only once.
CREATE OR REPLACE FUNCTION idn.canonical_identity(p_kind text, p_id uuid) RETURNS uuid
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    leaf uuid;
BEGIN
    WITH RECURSIVE path(id) AS (
        SELECT p_id
        UNION
        SELECT i.merged_into_id FROM path p JOIN idn.identity i ON i.entity_id=p.id
        WHERE i.entity_kind=p_kind AND i.merged_into_id IS NOT NULL
    )
    SELECT p.id INTO leaf FROM path p
    WHERE NOT EXISTS (SELECT FROM idn.identity i WHERE i.entity_kind=p_kind
                      AND i.entity_id=p.id AND i.merged_into_id IS NOT NULL);
    IF NOT FOUND THEN RAISE EXCEPTION 'identity_cycle' USING ERRCODE='23514'; END IF;
    RETURN leaf;
END $$;

-- Use the same half-open edges for the set and scalar historical APIs.
-- Even if two split branches later converge, a caller asking for a single
-- entity must acknowledge the split and use the explicit set operation.
CREATE FUNCTION idn._historical_targets(p_kind text, p_id uuid, p_at timestamptz, single_only boolean)
RETURNS uuid[] LANGUAGE plpgsql STABLE SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    leaves uuid[];
    branched boolean;
BEGIN
    IF p_at IS NULL THEN RAISE EXCEPTION 'missing_time' USING ERRCODE='22023'; END IF;
    SELECT array_agg(p.id ORDER BY p.id) FILTER (WHERE r.id IS NULL),
           bool_or(r.relation_kind='split')
      INTO leaves,branched
      FROM idn._lineage_ids(p_kind,p_id,p_at) p(id)
      LEFT JOIN idn.identity_redirect r ON r.from_kind=p_kind AND r.from_id=p.id
       AND r.to_kind=p_kind AND r.valid_from<=p_at AND (r.valid_to IS NULL OR p_at<r.valid_to);
    IF single_only AND (branched OR cardinality(leaves)>1) THEN
        RAISE EXCEPTION 'ambiguous_identity_split' USING ERRCODE='23514';
    END IF;
    IF leaves IS NULL THEN RAISE EXCEPTION 'identity_cycle' USING ERRCODE='23514'; END IF;
    RETURN leaves;
END $$;
REVOKE ALL ON FUNCTION idn._historical_targets FROM PUBLIC;

CREATE OR REPLACE FUNCTION idn.resolve_identity_at(p_kind text, p_id uuid, p_at timestamptz)
RETURNS uuid LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,pg_temp
AS $$ SELECT (idn._historical_targets(p_kind,p_id,p_at,true))[1] $$;

CREATE OR REPLACE FUNCTION idn.resolve_identity_targets_at(p_kind text, p_id uuid, p_at timestamptz)
RETURNS uuid[] LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,pg_temp
AS $$ SELECT idn._historical_targets(p_kind,p_id,p_at,false) $$;

CREATE OR REPLACE FUNCTION idn.merge_identity(
    p_token text, p_organization_id uuid, p_source_kind text, p_source_id uuid,
    p_target_kind text, p_target_id uuid, p_decision_id uuid, p_effective_at timestamptz,
    p_idempotency_key text DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'idn.merge_identity:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_actor uuid;
    v_source idn.identity%ROWTYPE;
    v_target idn.identity%ROWTYPE;
    v_change uuid;
    v_before jsonb;
    v_after jsonb;
    v_result jsonb;
    v_src_orgs uuid[];
    v_tgt_orgs uuid[];
    v_orgs uuid[];
BEGIN
    PERFORM gov._resolve_session(p_token);
    v_actor := gov.require_permission(p_token, 'edit', p_organization_id, idn._identity_module(p_source_kind),
        'identity', p_source_kind || ':' || p_source_id::text, 'not_applicable', 'canonical');
    IF NOT EXISTS (SELECT 1 FROM gov.editorial_decision d
                   WHERE d.id = p_decision_id AND d.organization_id = p_organization_id
                     AND d.decision_kind = 'merge' AND d.status = 'effective') THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_merge_decision', ERRCODE = '23503';
    END IF;
    IF p_effective_at IS NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'missing_effective_at', ERRCODE = '22023';
    END IF;
    IF p_source_kind <> p_target_kind THEN
        RAISE EXCEPTION USING MESSAGE = 'type_mismatch', ERRCODE = '23514';
    END IF;
    IF p_source_id = p_target_id THEN
        RAISE EXCEPTION USING MESSAGE = 'self_merge', ERRCODE = '23514';
    END IF;
    v_src_orgs := ext.owner_orgs(p_source_kind, p_source_id);
    v_tgt_orgs := ext.owner_orgs(p_target_kind, p_target_id);
    IF v_src_orgs IS NULL OR cardinality(v_src_orgs) = 0 OR v_tgt_orgs IS NULL OR cardinality(v_tgt_orgs) = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'entity_not_found', ERRCODE = '23503';
    END IF;
    SELECT array_agg(DISTINCT x ORDER BY x) INTO v_orgs
      FROM unnest(v_src_orgs || v_tgt_orgs || ARRAY[p_organization_id]) x
     WHERE x IS NOT NULL;
    IF NOT (p_organization_id = ANY(v_src_orgs) OR p_organization_id = ANY(v_tgt_orgs)) THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'merge_organization_not_owner', ERRCODE = '42501';
    END IF;
    PERFORM gov.authorize_joint(p_token, 'edit', v_orgs, idn._identity_module(p_source_kind),
        'identity', p_source_kind || ':' || p_source_id::text, 'not_applicable', 'canonical');
    PERFORM gov.authorize_joint(p_token,'edit',v_tgt_orgs,idn._identity_module(p_target_kind),
        'identity',p_target_kind || ':' || p_target_id::text,'not_applicable','canonical');
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := idn._mutation_digest(v_scope,p_idempotency_key,jsonb_build_object('org', p_organization_id,
            'sk', p_source_kind, 'sid', p_source_id, 'tk', p_target_kind, 'tid', p_target_id,
            'dec', p_decision_id, 'eff', p_effective_at),p_effective_at);
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    PERFORM idn._advance_lineage(p_effective_at);
    SELECT * INTO v_source FROM idn.identity
     WHERE entity_kind = p_source_kind AND entity_id = p_source_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'entity_not_found', ERRCODE = '23503';
    END IF;
    SELECT * INTO v_target FROM idn.identity
     WHERE entity_kind = p_target_kind AND entity_id = p_target_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'entity_not_found', ERRCODE = '23503';
    END IF;
    -- A split source has no single current successor. A subsequent merge
    -- must not hide an open split interval from the historical resolver.
    IF EXISTS (
        SELECT 1 FROM idn.identity_redirect
         WHERE from_kind = p_source_kind AND from_id IN (p_source_id, p_target_id)
           AND relation_kind = 'split' AND active
    ) THEN
        RAISE EXCEPTION USING MESSAGE = 'already_split', ERRCODE = '23514';
    END IF;
    IF EXISTS (
        SELECT 1 FROM idn.identity_redirect
         WHERE from_kind = p_source_kind AND from_id = p_source_id
           AND relation_kind = 'merge' AND valid_to > p_effective_at
    ) THEN
        RAISE EXCEPTION USING MESSAGE = 'identity_period_overlap', ERRCODE = '23514';
    END IF;
    IF v_source.status = 'merged' THEN
        RAISE EXCEPTION USING MESSAGE = 'already_merged', ERRCODE = '23514';
    END IF;
    IF v_target.status = 'merged' THEN
        IF EXISTS (SELECT FROM idn._lineage_ids(p_target_kind,p_target_id,NULL) node
                   WHERE node=p_source_id) THEN
            RAISE EXCEPTION USING MESSAGE = 'cycle_detected', ERRCODE = '23514';
        END IF;
        RAISE EXCEPTION USING MESSAGE = 'already_merged', ERRCODE = '23514';
    END IF;
    v_before := jsonb_build_object('source', idn._identity_json(p_source_kind, p_source_id),
        'target', idn._identity_json(p_target_kind, p_target_id));
    UPDATE idn.identity SET status = 'merged', merged_into_kind = p_target_kind,
        merged_into_id = p_target_id
     WHERE entity_kind = p_source_kind AND entity_id = p_source_id;
    v_after := jsonb_build_object('source', idn._identity_json(p_source_kind, p_source_id),
        'target', idn._identity_json(p_target_kind, p_target_id));
    INSERT INTO idn.identity_change(organization_id, change_kind, effective_at, decision_id,
        before_snapshot, after_snapshot, before_digest, after_digest, status, actor_id)
    VALUES (p_organization_id, 'merge', p_effective_at, p_decision_id,
        v_before, v_after, '0', '0', 'applied', v_actor)
    RETURNING id INTO v_change;
    INSERT INTO idn.identity_change_source(change_id, entity_kind, entity_id)
    VALUES (v_change, p_source_kind, p_source_id);
    INSERT INTO idn.identity_change_target(change_id, entity_kind, entity_id)
    VALUES (v_change, p_target_kind, p_target_id);
    INSERT INTO idn.identity_redirect(from_kind, from_id, to_kind, to_id, relation_kind,
        change_id, valid_from, valid_to, active)
    VALUES (p_source_kind, p_source_id, p_target_kind, p_target_id, 'merge',
        v_change, p_effective_at, NULL, true);
    v_result := jsonb_build_object('change_id', v_change, 'source_id', p_source_id,
        'target_id', p_target_id, 'status', 'applied');
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;
