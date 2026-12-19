-- Old 0006 splits could point at already typed rows. 0007+ required
-- new targets but legacy taxonomy writers could reuse them by key.
-- Neither prior ownership nor intent can be inferred from dates.
DO $$
BEGIN
    IF EXISTS (
        SELECT FROM idn.identity_redirect r
        WHERE r.relation_kind='split' AND (
            (r.to_kind='taxonomy_version' AND EXISTS (SELECT FROM cls.taxonomy_version t WHERE t.id=r.to_id))
         OR (r.to_kind='taxonomy_category' AND EXISTS (SELECT FROM cls.taxonomy_category t WHERE t.id=r.to_id))
        )
    ) THEN
        RAISE WARNING 'review_preexisting_taxonomy_split_targets';
    END IF;
END $$;

CREATE INDEX identity_split_target_idx ON idn.identity_redirect(to_kind,to_id) WHERE relation_kind='split';

-- A module wildcard must never match an unregistered extension.
-- The existing exclusive advisory lock orders graph changes but cannot
-- refresh a REPEATABLE READ snapshot. Every successful mutation also writes
-- one guard row. A stale writer then gets SQLSTATE 40001, even when two
-- changes have disjoint endpoints on a longer historical path. No new lock
-- is taken for ordinary lookups. The counter is not a commit timestamp.
CREATE FUNCTION idn._advance_lineage(at_time timestamptz) RETURNS void
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    IF NOT isfinite(at_time) THEN
        RAISE EXCEPTION 'invalid_effective_at' USING ERRCODE='23514';
    END IF;
    PERFORM pg_advisory_xact_lock(hashtextextended('idn:identity:mutation',0));
    PERFORM gov._advance_epoch('identity_lineage');
END $$;

CREATE FUNCTION idn._check_lineage_snapshot() RETURNS void
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    IF current_setting('transaction_isolation') IN ('repeatable read','serializable') THEN
        PERFORM 1 FROM gov.mutation_epoch WHERE scope='identity_lineage' FOR SHARE;
        IF NOT FOUND THEN RAISE EXCEPTION 'lineage_epoch_missing' USING ERRCODE='23514'; END IF;
    END IF;
END $$;
REVOKE ALL ON FUNCTION idn._advance_lineage,idn._check_lineage_snapshot FROM PUBLIC;

CREATE FUNCTION idn._identity_module(p_kind text) RETURNS text
LANGUAGE plpgsql STABLE SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    module_name text := ext._module(p_kind);
BEGIN
    IF module_name IS NULL THEN
        RAISE EXCEPTION USING MESSAGE='permission_denied', ERRCODE='42501';
    END IF;
    RETURN module_name;
END $$;
REVOKE ALL ON FUNCTION idn._identity_module(text) FROM PUBLIC;

-- New receipts always serialize the effective instant in UTC. Preserve
-- replay of a pre-upgrade digest in its original session time zone.
CREATE FUNCTION idn._mutation_digest(p_scope text,p_key text,p_body jsonb,p_at timestamptz,p_field text DEFAULT 'eff')
RETURNS text LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp SET TimeZone='UTC' AS $$
    SELECT CASE WHEN EXISTS (
        SELECT FROM ing.idempotency_record r WHERE r.scope=p_scope AND r.idempotency_key=p_key
          AND r.payload_digest=prv.json_digest(p_body)
    ) THEN prv.json_digest(p_body)
      ELSE prv.json_digest(p_body || jsonb_build_object(p_field,p_at)) END
$$;
REVOKE ALL ON FUNCTION idn._mutation_digest(text,text,jsonb,timestamptz,text) FROM PUBLIC;

-- Preserve signatures, role grants and the 0007 mutation barriers. The
-- module and all owners now come from the same registry as the writers.
CREATE OR REPLACE FUNCTION idn.split_identity(
    p_token text, p_organization_id uuid, p_source_kind text, p_source_id uuid,
    p_target_ids uuid[], p_decision_id uuid, p_effective_at timestamptz,
    p_idempotency_key text DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'idn.split_identity:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_actor uuid;
    v_source idn.identity%ROWTYPE;
    v_target uuid;
    v_targets int;
    v_change uuid;
    v_before jsonb;
    v_after jsonb;
    v_result jsonb;
    v_ids jsonb;
    v_orgs uuid[];
BEGIN
    PERFORM gov._resolve_session(p_token);
    v_actor := gov.require_permission(p_token, 'edit', p_organization_id, idn._identity_module(p_source_kind),
        'identity', p_source_kind || ':' || p_source_id::text, 'not_applicable', 'canonical');
    IF NOT EXISTS (SELECT 1 FROM gov.editorial_decision d
                   WHERE d.id = p_decision_id AND d.organization_id = p_organization_id
                     AND d.decision_kind = 'split' AND d.status = 'effective') THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_split_decision', ERRCODE = '23503';
    END IF;
    IF p_effective_at IS NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'missing_effective_at', ERRCODE = '22023';
    END IF;
    IF p_target_ids IS NULL OR array_ndims(p_target_ids) <> 1 OR cardinality(p_target_ids) < 2 THEN
        RAISE EXCEPTION USING MESSAGE = 'split_requires_multiple_targets', ERRCODE = '23514';
    END IF;
    IF p_source_id = ANY(p_target_ids) THEN
        RAISE EXCEPTION USING MESSAGE = 'split_self_target', ERRCODE = '23514';
    END IF;
    SELECT count(DISTINCT x) INTO v_targets FROM unnest(p_target_ids) x;
    IF v_targets <> cardinality(p_target_ids) THEN
        RAISE EXCEPTION USING MESSAGE = 'split_duplicate_targets', ERRCODE = '23514';
    END IF;
    v_orgs := ext.owner_orgs(p_source_kind, p_source_id);
    IF v_orgs IS NULL OR cardinality(v_orgs) = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'entity_not_found', ERRCODE = '23503';
    END IF;
    IF NOT (p_organization_id = ANY(v_orgs)) THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'split_organization_not_owner', ERRCODE = '42501';
    END IF;
    PERFORM gov.authorize_joint(p_token, 'edit', v_orgs, idn._identity_module(p_source_kind),
        'identity', p_source_kind || ':' || p_source_id::text, 'not_applicable', 'canonical');
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := idn._mutation_digest(v_scope,p_idempotency_key,jsonb_build_object('org', p_organization_id,
            'sk', p_source_kind, 'sid', p_source_id, 'targets', p_target_ids,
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
    IF v_source.status <> 'active' THEN
        RAISE EXCEPTION USING MESSAGE = 'source_not_active', ERRCODE = '23514';
    END IF;
    IF EXISTS (
        SELECT 1 FROM idn.identity_change c
        JOIN idn.identity_change_source s ON s.change_id = c.id
        WHERE c.change_kind = 'split' AND c.status = 'applied'
          AND s.entity_kind = p_source_kind AND s.entity_id = p_source_id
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
    INSERT INTO idn.identity(entity_kind, entity_id, status)
        SELECT p_source_kind, x, 'active' FROM unnest(p_target_ids) x ORDER BY x
        ON CONFLICT (entity_kind, entity_id) DO NOTHING;
    GET DIAGNOSTICS v_targets = ROW_COUNT;
    IF v_targets <> cardinality(p_target_ids) THEN
        RAISE EXCEPTION USING MESSAGE = 'split_target_exists', ERRCODE = '23514';
    END IF;
    v_before := jsonb_build_object('source', idn._identity_json(p_source_kind, p_source_id));
    v_after := jsonb_build_object('source', idn._identity_json(p_source_kind, p_source_id),
        'targets', (SELECT jsonb_agg(idn._identity_json(p_source_kind, t)) FROM unnest(p_target_ids) t));
    INSERT INTO idn.identity_change(organization_id, change_kind, effective_at, decision_id,
        before_snapshot, after_snapshot, before_digest, after_digest, status, actor_id)
    VALUES (p_organization_id, 'split', p_effective_at, p_decision_id,
        v_before, v_after, '0', '0', 'applied', v_actor)
    RETURNING id INTO v_change;
    INSERT INTO idn.identity_change_source(change_id, entity_kind, entity_id)
    VALUES (v_change, p_source_kind, p_source_id);
    FOREACH v_target IN ARRAY p_target_ids LOOP
        INSERT INTO idn.identity_change_target(change_id, entity_kind, entity_id)
        VALUES (v_change, p_source_kind, v_target);
        INSERT INTO idn.identity_redirect(from_kind, from_id, to_kind, to_id, relation_kind,
            change_id, valid_from, valid_to, active)
        VALUES (p_source_kind, p_source_id, p_source_kind, v_target, 'split',
            v_change, p_effective_at, NULL, true);
    END LOOP;
    SELECT jsonb_agg(t) INTO v_ids FROM unnest(p_target_ids) t;
    v_result := jsonb_build_object('change_id', v_change, 'source_id', p_source_id,
        'target_ids', v_ids, 'status', 'applied');
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;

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
    v_cur uuid;
    v_change uuid;
    v_before jsonb;
    v_after jsonb;
    v_result jsonb;
    v_hops int := 0;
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
        v_cur := v_target.merged_into_id;
        v_hops := 0;
        WHILE v_cur IS NOT NULL AND v_hops < 32 LOOP
            IF v_cur = v_source.entity_id THEN
                RAISE EXCEPTION USING MESSAGE = 'cycle_detected', ERRCODE = '23514';
            END IF;
            SELECT merged_into_id INTO v_cur FROM idn.identity
             WHERE entity_kind = p_target_kind AND entity_id = v_cur;
            v_hops := v_hops + 1;
        END LOOP;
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

CREATE OR REPLACE FUNCTION idn.unmerge_identity(
    p_token text, p_organization_id uuid, p_merge_change_id uuid, p_decision_id uuid,
    p_effective_at timestamptz, p_idempotency_key text DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'idn.unmerge_identity:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_actor uuid;
    v_change idn.identity_change%ROWTYPE;
    v_source_kind text; v_source_id uuid;
    v_target_kind text; v_target_id uuid;
    v_source idn.identity%ROWTYPE;
    v_before jsonb;
    v_after jsonb;
    v_new_change uuid;
    v_result jsonb;
    v_redirect idn.identity_redirect%ROWTYPE;
BEGIN
    PERFORM gov._resolve_session(p_token);
    SELECT s.entity_kind INTO v_source_kind FROM idn.identity_change_source s
        JOIN idn.identity_change c ON c.id=s.change_id
        WHERE c.id=p_merge_change_id AND c.organization_id=p_organization_id LIMIT 1;
    v_actor := gov.require_permission(p_token, 'edit', p_organization_id, idn._identity_module(v_source_kind),
        'identity', p_merge_change_id::text, 'not_applicable', 'canonical');
    IF NOT EXISTS (SELECT 1 FROM gov.editorial_decision d
                   WHERE d.id = p_decision_id AND d.organization_id = p_organization_id
                     AND d.decision_kind = 'unmerge' AND d.status = 'effective') THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_unmerge_decision', ERRCODE = '23503';
    END IF;
    IF p_effective_at IS NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'missing_effective_at', ERRCODE = '22023';
    END IF;
    SELECT * INTO v_change FROM idn.identity_change
     WHERE id = p_merge_change_id AND organization_id = p_organization_id;
    IF NOT FOUND OR v_change.change_kind <> 'merge' THEN
        RAISE EXCEPTION USING MESSAGE = 'unmerge_without_merge', ERRCODE = '23514';
    END IF;
    SELECT entity_kind, entity_id INTO v_source_kind, v_source_id
      FROM idn.identity_change_source WHERE change_id = p_merge_change_id LIMIT 1;
    SELECT entity_kind, entity_id INTO v_target_kind, v_target_id
      FROM idn.identity_change_target WHERE change_id = p_merge_change_id LIMIT 1;
    IF v_source_id IS NULL OR v_target_id IS NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'unmerge_without_merge', ERRCODE = '23514';
    END IF;
    PERFORM gov.authorize_joint(p_token,'edit',ext.owner_orgs(v_source_kind,v_source_id),
        idn._identity_module(v_source_kind),'identity',p_merge_change_id::text,'not_applicable','canonical');
    PERFORM gov.authorize_joint(p_token,'edit',ext.owner_orgs(v_target_kind,v_target_id),
        idn._identity_module(v_target_kind),'identity',p_merge_change_id::text,'not_applicable','canonical');
    PERFORM gov.authorize_joint(p_token,'edit',ext.owner_orgs(v_source_kind,v_source_id),
        idn._identity_module(v_source_kind),'identity',v_source_kind || ':' || v_source_id::text,
        'not_applicable','canonical');
    PERFORM gov.authorize_joint(p_token,'edit',ext.owner_orgs(v_target_kind,v_target_id),
        idn._identity_module(v_target_kind),'identity',v_target_kind || ':' || v_target_id::text,
        'not_applicable','canonical');
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := idn._mutation_digest(v_scope,p_idempotency_key,jsonb_build_object('org', p_organization_id,
            'merge', p_merge_change_id, 'dec', p_decision_id, 'eff', p_effective_at),p_effective_at);
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    PERFORM idn._advance_lineage(p_effective_at);
    SELECT * INTO v_change FROM idn.identity_change WHERE id = p_merge_change_id FOR UPDATE;
    IF v_change.status <> 'applied' THEN
        RAISE EXCEPTION USING MESSAGE = 'unmerge_without_merge', ERRCODE = '23514';
    END IF;
    SELECT * INTO v_source FROM idn.identity
     WHERE entity_kind = v_source_kind AND entity_id = v_source_id FOR UPDATE;
    IF v_source.status <> 'merged' OR v_source.merged_into_id <> v_target_id THEN
        RAISE EXCEPTION USING MESSAGE = 'unmerge_without_merge', ERRCODE = '23514';
    END IF;
    SELECT * INTO v_redirect FROM idn.identity_redirect
     WHERE change_id = p_merge_change_id AND relation_kind = 'merge' AND active FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'unmerge_without_merge', ERRCODE = '23514';
    END IF;
    IF p_effective_at <= v_redirect.valid_from THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_effective_at', ERRCODE = '23514';
    END IF;
    v_before := jsonb_build_object('source', idn._identity_json(v_source_kind, v_source_id),
        'target', idn._identity_json(v_target_kind, v_target_id));
    UPDATE idn.identity SET status = 'active', merged_into_kind = NULL, merged_into_id = NULL
     WHERE entity_kind = v_source_kind AND entity_id = v_source_id;
    UPDATE idn.identity_redirect SET valid_to = p_effective_at, active = false
     WHERE change_id = p_merge_change_id AND relation_kind = 'merge';
    v_after := jsonb_build_object('source', idn._identity_json(v_source_kind, v_source_id),
        'target', idn._identity_json(v_target_kind, v_target_id));
    INSERT INTO idn.identity_change(organization_id, change_kind, effective_at, decision_id,
        before_snapshot, after_snapshot, before_digest, after_digest, status, actor_id,
        reverts_change_id)
    VALUES (p_organization_id, 'unmerge', p_effective_at, p_decision_id,
        v_before, v_after, '0', '0', 'applied', v_actor, p_merge_change_id)
    RETURNING id INTO v_new_change;
    INSERT INTO idn.identity_change_source(change_id, entity_kind, entity_id)
    VALUES (v_new_change, v_source_kind, v_source_id);
    INSERT INTO idn.identity_change_target(change_id, entity_kind, entity_id)
    VALUES (v_new_change, v_target_kind, v_target_id);
    UPDATE idn.identity_change SET status = 'reverted', reverted_by_change_id = v_new_change
     WHERE id = p_merge_change_id;
    v_result := jsonb_build_object('change_id', v_new_change, 'merge_change_id', p_merge_change_id,
        'source_id', v_source_id, 'target_id', v_target_id, 'status', 'applied',
        'effective_at', p_effective_at);
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;

-- Authorize every ID in the path. Organization-level access alone does
-- not imply object access to another ID, even within the same tenant.
CREATE FUNCTION idn._lineage_ids(p_kind text, p_id uuid, p_at timestamptz)
RETURNS SETOF uuid LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
    WITH RECURSIVE path(id) AS (
        SELECT p_id
        UNION
        SELECT r.to_id FROM path p JOIN idn.identity_redirect r ON r.from_id = p.id
         WHERE r.from_kind = p_kind AND r.to_kind = p_kind
           AND ((p_at IS NULL AND r.active AND r.relation_kind = 'merge')
             OR (r.valid_from <= p_at AND (r.valid_to IS NULL OR p_at < r.valid_to)))
    )
    SELECT id FROM path
$$;
REVOKE ALL ON FUNCTION idn._lineage_ids FROM PUBLIC;

CREATE OR REPLACE FUNCTION idn._lineage_orgs(p_kind text, p_id uuid, p_at timestamptz)
RETURNS uuid[] LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT ARRAY(
        SELECT DISTINCT x FROM idn._lineage_ids(p_kind,p_id,p_at) node
        CROSS JOIN LATERAL unnest(ext.owner_orgs(p_kind, node)) x
        ORDER BY x
    )
$$;

CREATE FUNCTION idn._require_lineage_read(p_token text,p_kind text,p_id uuid,p_at timestamptz)
RETURNS void LANGUAGE plpgsql STABLE SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    module_name text;
    node uuid;
    owners uuid[];
BEGIN
    PERFORM gov._resolve_session(p_token);
    module_name := idn._identity_module(p_kind);
    FOR node IN SELECT * FROM idn._lineage_ids(p_kind,p_id,p_at) LOOP
        owners := ext.owner_orgs(p_kind,node);
        IF node<>p_id AND coalesce(cardinality(owners),0)=0 THEN
            -- Only a reservation reached via its source may inherit scope.
            SELECT ARRAY(
                SELECT DISTINCT x FROM idn.identity_redirect r
                CROSS JOIN LATERAL unnest(ext.owner_orgs(p_kind,r.from_id)) x
                WHERE r.to_kind=p_kind AND r.to_id=node AND r.relation_kind='split'
                  AND r.valid_from<=p_at AND (r.valid_to IS NULL OR p_at<r.valid_to)
                ORDER BY x
            ) INTO owners;
        END IF;
        PERFORM gov.authorize_joint(p_token,'read',owners,module_name,
            'identity',p_kind || ':' || node::text,'not_applicable','canonical');
    END LOOP;
END $$;
REVOKE ALL ON FUNCTION idn._require_lineage_read FROM PUBLIC;

CREATE OR REPLACE FUNCTION idn.canonical_identity_checked(
    p_token text, p_kind text, p_id uuid
) RETURNS uuid LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    PERFORM idn._require_lineage_read(p_token,p_kind,p_id,NULL);
    RETURN idn.canonical_identity(p_kind,p_id);
END $$;

CREATE OR REPLACE FUNCTION idn.resolve_identity_at_checked(
    p_token text, p_kind text, p_id uuid, p_at timestamptz
) RETURNS uuid LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    PERFORM idn._require_lineage_read(p_token,p_kind,p_id,p_at);
    RETURN idn.resolve_identity_at(p_kind,p_id,p_at);
END $$;

CREATE OR REPLACE FUNCTION idn.resolve_identity_targets_at_checked(
    p_token text, p_kind text, p_id uuid, p_at timestamptz
) RETURNS uuid[] LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    PERFORM idn._require_lineage_read(p_token,p_kind,p_id,p_at);
    RETURN idn.resolve_identity_targets_at(p_kind,p_id,p_at);
END $$;

-- Resolve every branch of a split using the same half-open intervals as
-- _lineage_orgs. UNION also deduplicates paths that converge after merges.
CREATE OR REPLACE FUNCTION idn.resolve_identity_targets_at(
    p_kind text, p_id uuid, p_at timestamptz
) RETURNS uuid[]
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    leaves uuid[];
BEGIN
    IF p_at IS NULL THEN
        RAISE EXCEPTION USING MESSAGE='missing_time', ERRCODE='22023';
    END IF;
    SELECT array_agg(id ORDER BY id) INTO leaves FROM idn._lineage_ids(p_kind,p_id,p_at) p(id)
    WHERE NOT EXISTS (
        SELECT FROM idn.identity_redirect r WHERE r.from_kind = p_kind AND r.from_id = p.id
          AND r.to_kind = p_kind AND r.valid_from <= p_at AND (r.valid_to IS NULL OR p_at < r.valid_to)
    );
    IF leaves IS NULL THEN
        RAISE EXCEPTION USING MESSAGE='identity_cycle', ERRCODE='23514';
    END IF;
    RETURN leaves;
END $$;

-- A new identity cannot itself be split or participate in a merge before
-- the split that allocated it. The caller already holds the lineage lock.
CREATE FUNCTION idn._split_chronology() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF EXISTS (
        SELECT FROM idn.identity_redirect r
        WHERE r.to_kind = NEW.from_kind AND r.to_id IN (NEW.from_id, NEW.to_id)
          AND r.relation_kind = 'split' AND r.valid_from > NEW.valid_from
    ) THEN
        RAISE EXCEPTION USING MESSAGE='identity_before_split', ERRCODE='23514';
    END IF;
    -- A reverted merge is still visible during its old interval. Follow
    -- only paths with a common instant, preserving the exclusive upper
    -- bound so the opposite merge can start exactly when the first ends.
    IF NEW.relation_kind='merge' AND EXISTS (
        WITH RECURSIVE reach(id, span) AS (
            SELECT NEW.to_id, tstzrange(NEW.valid_from, NEW.valid_to, '[)')
            UNION
            SELECT r.to_id, p.span * tstzrange(r.valid_from, r.valid_to, '[)')
            FROM reach p JOIN idn.identity_redirect r
              ON r.from_kind=NEW.from_kind AND r.from_id=p.id
             AND r.to_kind=NEW.from_kind AND p.span && tstzrange(r.valid_from, r.valid_to, '[)')
        )
        SELECT FROM reach WHERE id=NEW.from_id
    ) THEN
        RAISE EXCEPTION USING MESSAGE='cycle_detected', ERRCODE='23514';
    END IF;
    RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION idn._split_chronology() FROM PUBLIC;
CREATE TRIGGER split_chronology BEFORE INSERT ON idn.identity_redirect
    FOR EACH ROW EXECUTE FUNCTION idn._split_chronology();

-- A split target remains marked active after a further split. Do not
-- serve stale cached results once it has successors.
-- Split records lineage, never an inferred domain row. Claim only an actual
-- target, and check both sets of owners before returning even a cached result.
CREATE OR REPLACE FUNCTION idn._require_split_target(
    p_token text, p_org uuid, p_kind text, p_source uuid, p_change uuid, p_target uuid
) RETURNS void LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    source_orgs uuid[];
    target_orgs uuid[];
BEGIN
    PERFORM gov._resolve_session(p_token);
    PERFORM gov.require_permission(p_token,'edit',p_org,idn._identity_module(p_kind),'identity',
        p_kind || ':' || p_source::text,'not_applicable','canonical');
    PERFORM pg_advisory_xact_lock(hashtextextended('idn:identity:mutation',0));
    PERFORM idn._check_lineage_snapshot();
    source_orgs := ext.owner_orgs(p_kind,p_source);
    IF (p_org = ANY(source_orgs)) IS NOT TRUE THEN
        RAISE EXCEPTION USING MESSAGE='permission_denied', ERRCODE='42501';
    END IF;
    PERFORM gov.authorize_joint(p_token,'edit',source_orgs,idn._identity_module(p_kind),'identity',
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
    -- Before 0007 one target could be shared by unrelated sources.
    IF EXISTS (
        SELECT FROM idn.identity_redirect r WHERE r.to_kind=p_kind AND r.to_id=p_target
          AND r.relation_kind='split' AND r.change_id<>p_change
    ) THEN
        RAISE EXCEPTION USING MESSAGE='ambiguous_split_reservation', ERRCODE='23514';
    END IF;
    PERFORM 1 FROM idn.identity WHERE entity_kind=p_kind AND entity_id=p_target AND status='active'
        FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE='split_target_not_active', ERRCODE='23514';
    END IF;
    IF EXISTS (
        SELECT FROM idn.identity_redirect r
        WHERE r.from_kind=p_kind AND r.from_id=p_target AND r.active
          AND r.valid_from <= clock_timestamp()
    ) THEN
        RAISE EXCEPTION USING MESSAGE='split_target_not_active', ERRCODE='23514';
    END IF;
    target_orgs := ext.owner_orgs(p_kind,p_target)
        || ARRAY[CASE WHEN p_kind='organization' THEN p_target ELSE p_org END];
    PERFORM gov.authorize_joint(p_token,'edit',target_orgs,idn._identity_module(p_kind),p_kind,
        p_target::text,'not_applicable','canonical');
END $$;
REVOKE ALL ON FUNCTION idn._require_split_target(text,uuid,text,uuid,uuid,uuid) FROM PUBLIC;

-- The two public paths share a single typed implementation for each
-- domain. Only the split entry point can supply a reserved identity. It
-- validates provenance of the reservation before any cache access, then
-- the ordinary domain checks run on writes and retries alike. The split
-- key is the target UUID, scoped by change; ordinary keys are unchanged.
-- No caller-controlled session settings or dynamic SQL are used.

CREATE FUNCTION core._create_external_organization(
    p_reserved_id uuid, p_change_id uuid,
    p_token text, p_organization_id uuid, p_legal_name text, p_inn text, p_kpp text, p_ogrn text,
    p_organization_role text[], p_status text,
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'core.create_external_organization:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_entity uuid;
    v_version uuid;
    v_result jsonb;
BEGIN
    IF p_reserved_id IS NOT NULL THEN
        v_scope := 'core.materialize_split_external_organization:' || p_change_id::text;
    END IF;
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'external_organization', 'new', 'not_applicable', 'canonical');
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'name', p_legal_name,
            'inn', p_inn, 'kpp', p_kpp, 'ogrn', p_ogrn, 'roles', p_organization_role, 'status', p_status,
            'vf', p_valid_from, 'vt', p_valid_to, 'vfo', p_valid_from_open, 'vto', p_valid_to_open,
            'obs', p_observation_id, 'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    v_entity := CASE WHEN p_reserved_id IS NOT NULL THEN p_reserved_id
        WHEN p_idempotency_key IS NOT NULL
        THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':entity')
        ELSE gen_random_uuid() END;
    v_version := CASE WHEN p_idempotency_key IS NOT NULL
        THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':version')
        ELSE gen_random_uuid() END;
    INSERT INTO core.external_organization(id, organization_id) VALUES (v_entity, p_organization_id);
    IF p_reserved_id IS NULL THEN
        INSERT INTO idn.identity(entity_kind, entity_id, status) VALUES ('external_organization', v_entity, 'active');
    END IF;
    INSERT INTO core.external_organization_version(version_id, entity_id, organization_id, legal_name, inn, kpp, ogrn,
        organization_role, status, valid_from, valid_to, valid_from_open, valid_to_open,
        recorded_at, observation_id, decision_id)
    VALUES (v_version, v_entity, p_organization_id, p_legal_name, p_inn, p_kpp, p_ogrn,
        p_organization_role, p_status, p_valid_from, p_valid_to,
        COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        COALESCE(p_recorded_at, clock_timestamp()), p_observation_id, p_decision_id);
    v_result := jsonb_build_object('entity_id', v_entity, 'version_id', v_version);
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;
REVOKE ALL ON FUNCTION core._create_external_organization FROM PUBLIC;

CREATE OR REPLACE FUNCTION core.create_external_organization(
    p_token text, p_organization_id uuid, p_legal_name text, p_inn text, p_kpp text, p_ogrn text,
    p_organization_role text[], p_status text,
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    SELECT core._create_external_organization(
        NULL, NULL, p_token, p_organization_id, p_legal_name, p_inn, p_kpp, p_ogrn, p_organization_role,
        p_status, p_valid_from, p_valid_to, p_valid_from_open, p_valid_to_open, p_observation_id,
        p_decision_id, p_idempotency_key, p_recorded_at)
$$;

CREATE FUNCTION core.materialize_split_external_organization(
    p_token text, p_organization_id uuid, p_source_id uuid, p_change_id uuid, p_target_id uuid,
    p_legal_name text, p_inn text, p_kpp text, p_ogrn text,
    p_organization_role text[], p_status text,
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp
SET DateStyle='ISO, YMD' SET TimeZone='UTC' AS $$
DECLARE
    result jsonb;
BEGIN
    PERFORM idn._require_split_target(p_token,p_organization_id,'external_organization',
        p_source_id,p_change_id,p_target_id);
    result := core._create_external_organization(
        p_target_id, p_change_id, p_token, p_organization_id, p_legal_name, p_inn, p_kpp, p_ogrn,
        p_organization_role, p_status, p_valid_from, p_valid_to, p_valid_from_open, p_valid_to_open,
        p_observation_id, p_decision_id, p_target_id::text, p_recorded_at);
    RETURN result || jsonb_build_object('change_id',p_change_id);
END $$;
REVOKE ALL ON FUNCTION core.materialize_split_external_organization FROM PUBLIC;
GRANT EXECUTE ON FUNCTION core.materialize_split_external_organization TO andromeda_db2_editor;

CREATE FUNCTION core._create_org_unit(
    p_reserved_id uuid, p_change_id uuid,
    p_token text, p_organization_id uuid, p_unit_type_code text, p_name text,
    p_official_code text, p_official_code_status text, p_status text, p_branch_status text,
    p_description text, p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'core.create_org_unit:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_entity uuid;
    v_version uuid;
    v_result jsonb;
BEGIN
    IF p_reserved_id IS NOT NULL THEN
        v_scope := 'core.materialize_split_org_unit:' || p_change_id::text;
    END IF;
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'org_unit', 'new', 'not_applicable', 'canonical');
    IF NOT EXISTS (SELECT 1 FROM core.organization WHERE id = p_organization_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'organization_not_found', ERRCODE = '23503';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM core.org_unit_type WHERE code = p_unit_type_code) THEN
        RAISE EXCEPTION USING MESSAGE = 'unknown_unit_type', ERRCODE = '23503';
    END IF;
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'type', p_unit_type_code,
            'name', p_name, 'code', p_official_code, 'code_status', p_official_code_status,
            'status', p_status, 'branch', p_branch_status, 'description', p_description,
            'vf', p_valid_from, 'vt', p_valid_to, 'vfo', p_valid_from_open, 'vto', p_valid_to_open,
            'obs', p_observation_id, 'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    v_entity := CASE WHEN p_reserved_id IS NOT NULL THEN p_reserved_id
        WHEN p_idempotency_key IS NOT NULL
        THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':entity')
        ELSE gen_random_uuid() END;
    v_version := CASE WHEN p_idempotency_key IS NOT NULL
        THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':version')
        ELSE gen_random_uuid() END;
    INSERT INTO core.org_unit(id, organization_id) VALUES (v_entity, p_organization_id);
    IF p_reserved_id IS NULL THEN
        INSERT INTO idn.identity(entity_kind, entity_id, status) VALUES ('org_unit', v_entity, 'active');
    END IF;
    INSERT INTO core.org_unit_version(version_id, entity_id, organization_id, unit_type_code, name,
        official_code, official_code_status, status, branch_status, description,
        valid_from, valid_to, valid_from_open, valid_to_open, recorded_at, observation_id, decision_id)
    VALUES (v_version, v_entity, p_organization_id, p_unit_type_code, p_name,
        p_official_code, p_official_code_status, p_status, COALESCE(p_branch_status,'unknown'), p_description,
        p_valid_from, p_valid_to, COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        COALESCE(p_recorded_at, clock_timestamp()), p_observation_id, p_decision_id);
    v_result := jsonb_build_object('entity_id', v_entity, 'version_id', v_version);
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;
REVOKE ALL ON FUNCTION core._create_org_unit FROM PUBLIC;

CREATE OR REPLACE FUNCTION core.create_org_unit(
    p_token text, p_organization_id uuid, p_unit_type_code text, p_name text,
    p_official_code text, p_official_code_status text, p_status text, p_branch_status text,
    p_description text, p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    SELECT core._create_org_unit(
        NULL, NULL, p_token, p_organization_id, p_unit_type_code, p_name, p_official_code,
        p_official_code_status, p_status, p_branch_status, p_description, p_valid_from, p_valid_to,
        p_valid_from_open, p_valid_to_open, p_observation_id, p_decision_id, p_idempotency_key,
        p_recorded_at)
$$;

CREATE FUNCTION core.materialize_split_org_unit(
    p_token text, p_organization_id uuid, p_source_id uuid, p_change_id uuid, p_target_id uuid,
    p_unit_type_code text, p_name text,
    p_official_code text, p_official_code_status text, p_status text, p_branch_status text,
    p_description text, p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp
SET DateStyle='ISO, YMD' SET TimeZone='UTC' AS $$
DECLARE
    result jsonb;
BEGIN
    PERFORM idn._require_split_target(p_token,p_organization_id,'org_unit',
        p_source_id,p_change_id,p_target_id);
    result := core._create_org_unit(
        p_target_id, p_change_id, p_token, p_organization_id, p_unit_type_code, p_name, p_official_code,
        p_official_code_status, p_status, p_branch_status, p_description, p_valid_from, p_valid_to,
        p_valid_from_open, p_valid_to_open, p_observation_id, p_decision_id, p_target_id::text,
        p_recorded_at);
    RETURN result || jsonb_build_object('change_id',p_change_id);
END $$;
REVOKE ALL ON FUNCTION core.materialize_split_org_unit FROM PUBLIC;
GRANT EXECUTE ON FUNCTION core.materialize_split_org_unit TO andromeda_db2_editor;

CREATE FUNCTION core._create_campus(
    p_reserved_id uuid, p_change_id uuid,
    p_token text, p_organization_id uuid, p_name text, p_name_status text,
    p_address text, p_city text, p_region text, p_coordinates text, p_status text,
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'core.create_campus:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_entity uuid;
    v_version uuid;
    v_result jsonb;
BEGIN
    IF p_reserved_id IS NOT NULL THEN
        v_scope := 'core.materialize_split_campus:' || p_change_id::text;
    END IF;
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'campus', 'new', 'not_applicable', 'canonical');
    IF NOT EXISTS (SELECT 1 FROM core.organization WHERE id = p_organization_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'organization_not_found', ERRCODE = '23503';
    END IF;
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'name', p_name,
            'name_status', p_name_status, 'address', p_address, 'city', p_city, 'region', p_region,
            'coords', p_coordinates, 'status', p_status, 'vf', p_valid_from, 'vt', p_valid_to,
            'vfo', p_valid_from_open, 'vto', p_valid_to_open, 'obs', p_observation_id,
            'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    v_entity := CASE WHEN p_reserved_id IS NOT NULL THEN p_reserved_id
        WHEN p_idempotency_key IS NOT NULL
        THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':entity')
        ELSE gen_random_uuid() END;
    v_version := CASE WHEN p_idempotency_key IS NOT NULL
        THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':version')
        ELSE gen_random_uuid() END;
    INSERT INTO core.campus(id) VALUES (v_entity);
    IF p_reserved_id IS NULL THEN
        INSERT INTO idn.identity(entity_kind, entity_id, status) VALUES ('campus', v_entity, 'active');
    END IF;
    INSERT INTO core.campus_version(version_id, entity_id, organization_id, name, name_status, address, city,
        region, coordinates, status, valid_from, valid_to, valid_from_open, valid_to_open,
        recorded_at, observation_id, decision_id)
    VALUES (v_version, v_entity, p_organization_id, p_name, p_name_status, p_address, p_city, p_region,
        p_coordinates, p_status, p_valid_from, p_valid_to,
        COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        COALESCE(p_recorded_at, clock_timestamp()), p_observation_id, p_decision_id);
    v_result := jsonb_build_object('entity_id', v_entity, 'version_id', v_version);
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;
REVOKE ALL ON FUNCTION core._create_campus FROM PUBLIC;

CREATE OR REPLACE FUNCTION core.create_campus(
    p_token text, p_organization_id uuid, p_name text, p_name_status text,
    p_address text, p_city text, p_region text, p_coordinates text, p_status text,
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    SELECT core._create_campus(
        NULL, NULL, p_token, p_organization_id, p_name, p_name_status, p_address, p_city, p_region,
        p_coordinates, p_status, p_valid_from, p_valid_to, p_valid_from_open, p_valid_to_open,
        p_observation_id, p_decision_id, p_idempotency_key, p_recorded_at)
$$;

CREATE FUNCTION core.materialize_split_campus(
    p_token text, p_organization_id uuid, p_source_id uuid, p_change_id uuid, p_target_id uuid,
    p_name text, p_name_status text,
    p_address text, p_city text, p_region text, p_coordinates text, p_status text,
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp
SET DateStyle='ISO, YMD' SET TimeZone='UTC' AS $$
DECLARE
    result jsonb;
BEGIN
    PERFORM idn._require_split_target(p_token,p_organization_id,'campus',
        p_source_id,p_change_id,p_target_id);
    result := core._create_campus(
        p_target_id, p_change_id, p_token, p_organization_id, p_name, p_name_status, p_address, p_city,
        p_region, p_coordinates, p_status, p_valid_from, p_valid_to, p_valid_from_open, p_valid_to_open,
        p_observation_id, p_decision_id, p_target_id::text, p_recorded_at);
    RETURN result || jsonb_build_object('change_id',p_change_id);
END $$;
REVOKE ALL ON FUNCTION core.materialize_split_campus FROM PUBLIC;
GRANT EXECUTE ON FUNCTION core.materialize_split_campus TO andromeda_db2_editor;

CREATE FUNCTION core._create_joint_agreement(
    p_reserved_id uuid, p_change_id uuid,
    p_token text, p_organization_id uuid, p_program_id uuid, p_title text,
    p_document_edition_id uuid, p_status text,
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'core.create_joint_agreement:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_entity uuid;
    v_version uuid;
    v_result jsonb;
    v_orgs uuid[];
BEGIN
    IF p_reserved_id IS NOT NULL THEN
        v_scope := 'core.materialize_split_joint_agreement:' || p_change_id::text;
    END IF;
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'joint_agreement', 'new', 'not_applicable', 'canonical');
    v_orgs := prv.canonical_owner_orgs('program', p_program_id);
    IF v_orgs IS NULL OR cardinality(v_orgs) = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'program_not_found', ERRCODE = '23503';
    END IF;
    IF NOT (p_organization_id = ANY(v_orgs)) THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'agreement_organization_not_owner', ERRCODE = '42501';
    END IF;
    IF p_document_edition_id IS NOT NULL THEN
        v_orgs := v_orgs || prv.linked_orgs('document_edition', p_document_edition_id);
    END IF;
    PERFORM prv.authorize_linked_edit(p_token, v_orgs, 'joint_agreement', p_program_id::text);
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'program', p_program_id,
            'title', p_title, 'edition', p_document_edition_id, 'status', p_status,
            'vf', p_valid_from, 'vt', p_valid_to, 'vfo', p_valid_from_open, 'vto', p_valid_to_open,
            'obs', p_observation_id, 'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    v_entity := CASE WHEN p_reserved_id IS NOT NULL THEN p_reserved_id
        WHEN p_idempotency_key IS NOT NULL
        THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':entity') ELSE gen_random_uuid() END;
    v_version := CASE WHEN p_idempotency_key IS NOT NULL
        THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':version') ELSE gen_random_uuid() END;
    INSERT INTO core.joint_agreement(id, organization_id, program_id)
    VALUES (v_entity, p_organization_id, p_program_id);
    IF p_reserved_id IS NULL THEN
        INSERT INTO idn.identity(entity_kind, entity_id, status) VALUES ('joint_agreement', v_entity, 'active');
    END IF;
    INSERT INTO core.joint_agreement_version(version_id, entity_id, organization_id, title, document_edition_id,
        status, valid_from, valid_to, valid_from_open, valid_to_open, recorded_at,
        observation_id, decision_id)
    VALUES (v_version, v_entity, p_organization_id, p_title, p_document_edition_id, COALESCE(p_status,'active'),
        p_valid_from, p_valid_to, COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        COALESCE(p_recorded_at, clock_timestamp()), p_observation_id, p_decision_id);
    v_result := jsonb_build_object('entity_id', v_entity, 'version_id', v_version);
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;
REVOKE ALL ON FUNCTION core._create_joint_agreement FROM PUBLIC;

CREATE OR REPLACE FUNCTION core.create_joint_agreement(
    p_token text, p_organization_id uuid, p_program_id uuid, p_title text,
    p_document_edition_id uuid, p_status text,
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    SELECT core._create_joint_agreement(
        NULL, NULL, p_token, p_organization_id, p_program_id, p_title, p_document_edition_id, p_status,
        p_valid_from, p_valid_to, p_valid_from_open, p_valid_to_open, p_observation_id, p_decision_id,
        p_idempotency_key, p_recorded_at)
$$;

CREATE FUNCTION core.materialize_split_joint_agreement(
    p_token text, p_organization_id uuid, p_source_id uuid, p_change_id uuid, p_target_id uuid,
    p_program_id uuid, p_title text,
    p_document_edition_id uuid, p_status text,
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp
SET DateStyle='ISO, YMD' SET TimeZone='UTC' AS $$
DECLARE
    result jsonb;
BEGIN
    PERFORM idn._require_split_target(p_token,p_organization_id,'joint_agreement',
        p_source_id,p_change_id,p_target_id);
    result := core._create_joint_agreement(
        p_target_id, p_change_id, p_token, p_organization_id, p_program_id, p_title,
        p_document_edition_id, p_status, p_valid_from, p_valid_to, p_valid_from_open, p_valid_to_open,
        p_observation_id, p_decision_id, p_target_id::text, p_recorded_at);
    RETURN result || jsonb_build_object('change_id',p_change_id);
END $$;
REVOKE ALL ON FUNCTION core.materialize_split_joint_agreement FROM PUBLIC;
GRANT EXECUTE ON FUNCTION core.materialize_split_joint_agreement TO andromeda_db2_editor;

CREATE FUNCTION cls._create_taxonomy_version(
    p_reserved_id uuid, p_change_id uuid,
    p_token text, p_organization_id uuid, p_taxonomy_id uuid, p_version_label text,
    p_definition_digest text, p_published_at timestamptz DEFAULT NULL, p_status text DEFAULT 'published',
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_supersedes_id uuid DEFAULT NULL, p_observation_id uuid DEFAULT NULL,
    p_decision_id uuid DEFAULT NULL, p_idempotency_key text DEFAULT NULL,
    p_recorded_at timestamptz DEFAULT NULL
) RETURNS uuid
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'cls.create_taxonomy_version:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_id uuid;
    v_owner uuid;
BEGIN
    IF p_reserved_id IS NOT NULL THEN
        v_scope := 'cls.materialize_split_taxonomy_version:' || p_change_id::text;
    END IF;
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'taxonomy_version', p_taxonomy_id::text, 'not_applicable', 'canonical');
    SELECT organization_id INTO v_owner FROM cls.taxonomy WHERE id = p_taxonomy_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'taxonomy_not_found', ERRCODE = '23503';
    END IF;
    IF v_owner <> p_organization_id THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'taxonomy_organization_not_owner', ERRCODE = '42501';
    END IF;
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'taxonomy', p_taxonomy_id,
            'label', p_version_label, 'digest', p_definition_digest, 'published', p_published_at,
            'status', p_status, 'vf', p_valid_from, 'vt', p_valid_to, 'vfo', p_valid_from_open,
            'vto', p_valid_to_open, 'sup', p_supersedes_id, 'obs', p_observation_id,
            'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN (v_stored ->> 'id')::uuid; END IF;
    END IF;
    v_id := CASE WHEN p_reserved_id IS NOT NULL THEN p_reserved_id
        WHEN p_idempotency_key IS NOT NULL
        THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':version') ELSE gen_random_uuid() END;
    IF p_reserved_id IS NULL THEN
        INSERT INTO idn.identity(entity_kind, entity_id, status) VALUES ('taxonomy_version', v_id, 'active');
    END IF;
    INSERT INTO cls.taxonomy_version(id, taxonomy_id, organization_id, version_label, definition_digest,
        published_at, status, valid_from, valid_to, valid_from_open, valid_to_open, supersedes_id,
        observation_id, decision_id, recorded_at)
    VALUES (v_id, p_taxonomy_id, p_organization_id, p_version_label, p_definition_digest::char(64),
        p_published_at, COALESCE(p_status,'published'), p_valid_from, p_valid_to,
        COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false), p_supersedes_id,
        p_observation_id, p_decision_id, COALESCE(p_recorded_at, clock_timestamp()));
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, jsonb_build_object('id', v_id));
    END IF;
    RETURN v_id;
END $$;
REVOKE ALL ON FUNCTION cls._create_taxonomy_version FROM PUBLIC;

CREATE OR REPLACE FUNCTION cls.create_taxonomy_version(
    p_token text, p_organization_id uuid, p_taxonomy_id uuid, p_version_label text,
    p_definition_digest text, p_published_at timestamptz DEFAULT NULL, p_status text DEFAULT 'published',
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_supersedes_id uuid DEFAULT NULL, p_observation_id uuid DEFAULT NULL,
    p_decision_id uuid DEFAULT NULL, p_idempotency_key text DEFAULT NULL,
    p_recorded_at timestamptz DEFAULT NULL
) RETURNS uuid
LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    SELECT cls._create_taxonomy_version(
        NULL, NULL, p_token, p_organization_id, p_taxonomy_id, p_version_label, p_definition_digest,
        p_published_at, p_status, p_valid_from, p_valid_to, p_valid_from_open, p_valid_to_open,
        p_supersedes_id, p_observation_id, p_decision_id, p_idempotency_key, p_recorded_at)
$$;

CREATE FUNCTION cls.materialize_split_taxonomy_version(
    p_token text, p_organization_id uuid, p_source_id uuid, p_change_id uuid, p_target_id uuid,
    p_taxonomy_id uuid, p_version_label text,
    p_definition_digest text, p_published_at timestamptz DEFAULT NULL, p_status text DEFAULT 'published',
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_supersedes_id uuid DEFAULT NULL, p_observation_id uuid DEFAULT NULL,
    p_decision_id uuid DEFAULT NULL,
   p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp
SET DateStyle='ISO, YMD' SET TimeZone='UTC' AS $$
DECLARE
    result uuid;
BEGIN
    PERFORM idn._require_split_target(p_token,p_organization_id,'taxonomy_version',
        p_source_id,p_change_id,p_target_id);
    result := cls._create_taxonomy_version(
        p_target_id, p_change_id, p_token, p_organization_id, p_taxonomy_id, p_version_label,
        p_definition_digest, p_published_at, p_status, p_valid_from, p_valid_to, p_valid_from_open,
        p_valid_to_open, p_supersedes_id, p_observation_id, p_decision_id, p_target_id::text,
        p_recorded_at);
    RETURN jsonb_build_object('entity_id', result, 'version_id', result) || jsonb_build_object('change_id',p_change_id);
END $$;
REVOKE ALL ON FUNCTION cls.materialize_split_taxonomy_version FROM PUBLIC;
GRANT EXECUTE ON FUNCTION cls.materialize_split_taxonomy_version TO andromeda_db2_editor;

CREATE FUNCTION cls._create_taxonomy_category(
    p_reserved_id uuid, p_change_id uuid,
    p_token text, p_organization_id uuid, p_taxonomy_version_id uuid, p_code text,
    p_name text, p_definition text, p_ordinal integer, p_parent_category_id uuid DEFAULT NULL,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS uuid
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'cls.create_taxonomy_category:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_id uuid;
    v_orgs uuid[];
BEGIN
    IF p_reserved_id IS NOT NULL THEN
        v_scope := 'cls.materialize_split_taxonomy_category:' || p_change_id::text;
    END IF;
    v_orgs := prv.canonical_owner_orgs('taxonomy_version', p_taxonomy_version_id);
    IF v_orgs IS NULL OR cardinality(v_orgs) = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'taxonomy_version_not_found', ERRCODE = '23503';
    END IF;
    IF NOT (p_organization_id = ANY(v_orgs)) THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'taxonomy_organization_not_owner', ERRCODE = '42501';
    END IF;
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'taxonomy_category', p_taxonomy_version_id::text, 'not_applicable', 'canonical');
    PERFORM gov.authorize_joint(p_token, 'edit', v_orgs, 'academic',
        'taxonomy_category', p_taxonomy_version_id::text, 'not_applicable', 'canonical');
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'version', p_taxonomy_version_id,
            'code', p_code, 'name', p_name, 'definition', p_definition, 'ordinal', p_ordinal,
            'parent', p_parent_category_id, 'obs', p_observation_id, 'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN (v_stored ->> 'id')::uuid; END IF;
    END IF;
    v_id := CASE WHEN p_reserved_id IS NOT NULL THEN p_reserved_id
        WHEN p_idempotency_key IS NOT NULL
        THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':category') ELSE gen_random_uuid() END;
    IF p_reserved_id IS NULL THEN
        INSERT INTO idn.identity(entity_kind, entity_id, status) VALUES ('taxonomy_category', v_id, 'active');
    END IF;
    INSERT INTO cls.taxonomy_category(id, taxonomy_version_id, organization_id, code, name, definition,
        ordinal, parent_category_id, observation_id, decision_id, recorded_at)
    VALUES (v_id, p_taxonomy_version_id, p_organization_id, p_code, p_name, p_definition,
        p_ordinal, p_parent_category_id, p_observation_id, p_decision_id,
        COALESCE(p_recorded_at, clock_timestamp()));
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, jsonb_build_object('id', v_id));
    END IF;
    RETURN v_id;
END $$;
REVOKE ALL ON FUNCTION cls._create_taxonomy_category FROM PUBLIC;

CREATE OR REPLACE FUNCTION cls.create_taxonomy_category(
    p_token text, p_organization_id uuid, p_taxonomy_version_id uuid, p_code text,
    p_name text, p_definition text, p_ordinal integer, p_parent_category_id uuid DEFAULT NULL,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS uuid
LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    SELECT cls._create_taxonomy_category(
        NULL, NULL, p_token, p_organization_id, p_taxonomy_version_id, p_code, p_name, p_definition,
        p_ordinal, p_parent_category_id, p_observation_id, p_decision_id, p_idempotency_key,
        p_recorded_at)
$$;

CREATE FUNCTION cls.materialize_split_taxonomy_category(
    p_token text, p_organization_id uuid, p_source_id uuid, p_change_id uuid, p_target_id uuid,
    p_taxonomy_version_id uuid, p_code text,
    p_name text, p_definition text, p_ordinal integer, p_parent_category_id uuid DEFAULT NULL,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp
SET DateStyle='ISO, YMD' SET TimeZone='UTC' AS $$
DECLARE
    result uuid;
BEGIN
    PERFORM idn._require_split_target(p_token,p_organization_id,'taxonomy_category',
        p_source_id,p_change_id,p_target_id);
    result := cls._create_taxonomy_category(
        p_target_id, p_change_id, p_token, p_organization_id, p_taxonomy_version_id, p_code, p_name,
        p_definition, p_ordinal, p_parent_category_id, p_observation_id, p_decision_id,
        p_target_id::text, p_recorded_at);
    RETURN jsonb_build_object('entity_id', result, 'version_id', result) || jsonb_build_object('change_id',p_change_id);
END $$;
REVOKE ALL ON FUNCTION cls.materialize_split_taxonomy_category FROM PUBLIC;
GRANT EXECUTE ON FUNCTION cls.materialize_split_taxonomy_category TO andromeda_db2_editor;

CREATE FUNCTION prg._create_direction(
    p_reserved_id uuid, p_change_id uuid,
    p_token text, p_organization_id uuid, p_level_code text, p_official_code text, p_name text,
    p_classifier_entry_id uuid DEFAULT NULL, p_qualification_label_observed text DEFAULT NULL,
    p_status text DEFAULT 'active',
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'prg.create_direction:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_entity uuid;
    v_version uuid;
    v_result jsonb;
    v_cls_orgs uuid[];
BEGIN
    IF p_reserved_id IS NOT NULL THEN
        v_scope := 'prg.materialize_split_direction:' || p_change_id::text;
    END IF;
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'direction', 'new', 'not_applicable', 'canonical');
    IF NOT EXISTS (SELECT 1 FROM core.organization WHERE id = p_organization_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'organization_not_found', ERRCODE = '23503';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM prg.education_level WHERE code = p_level_code) THEN
        RAISE EXCEPTION USING MESSAGE = 'unknown_education_level', ERRCODE = '23503';
    END IF;
    IF p_classifier_entry_id IS NOT NULL THEN
        IF NOT EXISTS (SELECT 1 FROM prg.classifier_entry WHERE id = p_classifier_entry_id) THEN
            RAISE EXCEPTION USING MESSAGE = 'classifier_entry_not_found', ERRCODE = '23503';
        END IF;
        v_cls_orgs := prv.canonical_owner_orgs('classifier_entry', p_classifier_entry_id);
        IF NOT (p_organization_id = ANY(v_cls_orgs)) THEN
            RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'classifier_organization_not_owner', ERRCODE = '42501';
        END IF;
        PERFORM gov.authorize_joint(p_token, 'edit', v_cls_orgs, 'academic',
            'direction', 'new', 'not_applicable', 'canonical');
    END IF;
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'level', p_level_code,
            'code', p_official_code, 'name', p_name, 'classifier', p_classifier_entry_id,
            'qualification', p_qualification_label_observed, 'status', p_status,
            'vf', p_valid_from, 'vt', p_valid_to, 'vfo', p_valid_from_open, 'vto', p_valid_to_open,
            'obs', p_observation_id, 'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    v_entity := CASE WHEN p_reserved_id IS NOT NULL THEN p_reserved_id
        WHEN p_idempotency_key IS NOT NULL
        THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':entity') ELSE gen_random_uuid() END;
    v_version := CASE WHEN p_idempotency_key IS NOT NULL
        THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':version') ELSE gen_random_uuid() END;
    INSERT INTO prg.direction(id, organization_id) VALUES (v_entity, p_organization_id);
    IF p_reserved_id IS NULL THEN
        INSERT INTO idn.identity(entity_kind, entity_id, status) VALUES ('direction', v_entity, 'active');
    END IF;
    INSERT INTO prg.direction_version(version_id, entity_id, organization_id, level_code, official_code, name,
        classifier_entry_id, qualification_label_observed, status, valid_from, valid_to,
        valid_from_open, valid_to_open, recorded_at, observation_id, decision_id)
    VALUES (v_version, v_entity, p_organization_id, p_level_code, p_official_code, p_name,
        p_classifier_entry_id, p_qualification_label_observed, COALESCE(p_status,'active'),
        p_valid_from, p_valid_to, COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        COALESCE(p_recorded_at, clock_timestamp()), p_observation_id, p_decision_id);
    v_result := jsonb_build_object('entity_id', v_entity, 'version_id', v_version);
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;
REVOKE ALL ON FUNCTION prg._create_direction FROM PUBLIC;

CREATE OR REPLACE FUNCTION prg.create_direction(
    p_token text, p_organization_id uuid, p_level_code text, p_official_code text, p_name text,
    p_classifier_entry_id uuid DEFAULT NULL, p_qualification_label_observed text DEFAULT NULL,
    p_status text DEFAULT 'active',
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    SELECT prg._create_direction(
        NULL, NULL, p_token, p_organization_id, p_level_code, p_official_code, p_name,
        p_classifier_entry_id, p_qualification_label_observed, p_status, p_valid_from, p_valid_to,
        p_valid_from_open, p_valid_to_open, p_observation_id, p_decision_id, p_idempotency_key,
        p_recorded_at)
$$;

CREATE FUNCTION prg.materialize_split_direction(
    p_token text, p_organization_id uuid, p_source_id uuid, p_change_id uuid, p_target_id uuid,
    p_level_code text, p_official_code text, p_name text,
    p_classifier_entry_id uuid DEFAULT NULL, p_qualification_label_observed text DEFAULT NULL,
    p_status text DEFAULT 'active',
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp
SET DateStyle='ISO, YMD' SET TimeZone='UTC' AS $$
DECLARE
    result jsonb;
BEGIN
    PERFORM idn._require_split_target(p_token,p_organization_id,'direction',
        p_source_id,p_change_id,p_target_id);
    result := prg._create_direction(
        p_target_id, p_change_id, p_token, p_organization_id, p_level_code, p_official_code, p_name,
        p_classifier_entry_id, p_qualification_label_observed, p_status, p_valid_from, p_valid_to,
        p_valid_from_open, p_valid_to_open, p_observation_id, p_decision_id, p_target_id::text,
        p_recorded_at);
    RETURN result || jsonb_build_object('change_id',p_change_id);
END $$;
REVOKE ALL ON FUNCTION prg.materialize_split_direction FROM PUBLIC;
GRANT EXECUTE ON FUNCTION prg.materialize_split_direction TO andromeda_db2_editor;

CREATE FUNCTION prg._create_education_standard(
    p_reserved_id uuid, p_change_id uuid,
    p_token text, p_organization_id uuid, p_standard_code text, p_version_label text,
    p_standard_name text, p_level_code text, p_document_edition_id uuid DEFAULT NULL,
    p_status text DEFAULT 'active',
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'prg.create_education_standard:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_entity uuid;
    v_version uuid;
    v_result jsonb;
    v_ed_org uuid;
BEGIN
    IF p_reserved_id IS NOT NULL THEN
        v_scope := 'prg.materialize_split_education_standard:' || p_change_id::text;
    END IF;
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'education_standard', 'new', 'not_applicable', 'canonical');
    IF NOT EXISTS (SELECT 1 FROM prg.education_level WHERE code = p_level_code) THEN
        RAISE EXCEPTION USING MESSAGE = 'unknown_education_level', ERRCODE = '23503';
    END IF;
    IF p_document_edition_id IS NOT NULL THEN
        SELECT organization_id INTO v_ed_org FROM prv.document_edition WHERE id = p_document_edition_id;
        IF NOT FOUND THEN
            RAISE EXCEPTION USING MESSAGE = 'document_edition_not_found', ERRCODE = '23503';
        END IF;
        IF v_ed_org IS DISTINCT FROM p_organization_id THEN
            RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'document_edition_scope_mismatch', ERRCODE = '42501';
        END IF;
    END IF;
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'code', p_standard_code,
            'version', p_version_label, 'name', p_standard_name, 'level', p_level_code,
            'edition', p_document_edition_id, 'status', p_status,
            'vf', p_valid_from, 'vt', p_valid_to, 'vfo', p_valid_from_open, 'vto', p_valid_to_open,
            'obs', p_observation_id, 'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    v_entity := CASE WHEN p_reserved_id IS NOT NULL THEN p_reserved_id
        WHEN p_idempotency_key IS NOT NULL
        THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':entity') ELSE gen_random_uuid() END;
    v_version := CASE WHEN p_idempotency_key IS NOT NULL
        THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':version') ELSE gen_random_uuid() END;
    INSERT INTO prg.education_standard(id, standard_code, version_label, organization_id)
    VALUES (v_entity, p_standard_code, p_version_label, p_organization_id);
    IF p_reserved_id IS NULL THEN
        INSERT INTO idn.identity(entity_kind, entity_id, status) VALUES ('education_standard', v_entity, 'active');
    END IF;
    INSERT INTO prg.education_standard_version(version_id, entity_id, organization_id, standard_code, version_label,
        standard_name, document_edition_id, level_code, status, valid_from, valid_to,
        valid_from_open, valid_to_open, recorded_at, observation_id, decision_id)
    VALUES (v_version, v_entity, p_organization_id, p_standard_code, p_version_label, p_standard_name,
        p_document_edition_id, p_level_code, COALESCE(p_status,'active'), p_valid_from, p_valid_to,
        COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        COALESCE(p_recorded_at, clock_timestamp()), p_observation_id, p_decision_id);
    v_result := jsonb_build_object('entity_id', v_entity, 'version_id', v_version);
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;
REVOKE ALL ON FUNCTION prg._create_education_standard FROM PUBLIC;

CREATE OR REPLACE FUNCTION prg.create_education_standard(
    p_token text, p_organization_id uuid, p_standard_code text, p_version_label text,
    p_standard_name text, p_level_code text, p_document_edition_id uuid DEFAULT NULL,
    p_status text DEFAULT 'active',
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    SELECT prg._create_education_standard(
        NULL, NULL, p_token, p_organization_id, p_standard_code, p_version_label, p_standard_name,
        p_level_code, p_document_edition_id, p_status, p_valid_from, p_valid_to, p_valid_from_open,
        p_valid_to_open, p_observation_id, p_decision_id, p_idempotency_key, p_recorded_at)
$$;

CREATE FUNCTION prg.materialize_split_education_standard(
    p_token text, p_organization_id uuid, p_source_id uuid, p_change_id uuid, p_target_id uuid,
    p_standard_code text, p_version_label text,
    p_standard_name text, p_level_code text, p_document_edition_id uuid DEFAULT NULL,
    p_status text DEFAULT 'active',
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp
SET DateStyle='ISO, YMD' SET TimeZone='UTC' AS $$
DECLARE
    result jsonb;
BEGIN
    PERFORM idn._require_split_target(p_token,p_organization_id,'education_standard',
        p_source_id,p_change_id,p_target_id);
    result := prg._create_education_standard(
        p_target_id, p_change_id, p_token, p_organization_id, p_standard_code, p_version_label,
        p_standard_name, p_level_code, p_document_edition_id, p_status, p_valid_from, p_valid_to,
        p_valid_from_open, p_valid_to_open, p_observation_id, p_decision_id, p_target_id::text,
        p_recorded_at);
    RETURN result || jsonb_build_object('change_id',p_change_id);
END $$;
REVOKE ALL ON FUNCTION prg.materialize_split_education_standard FROM PUBLIC;
GRANT EXECUTE ON FUNCTION prg.materialize_split_education_standard TO andromeda_db2_editor;

CREATE FUNCTION prg._create_profile(
    p_reserved_id uuid, p_change_id uuid,
    p_token text, p_organization_id uuid, p_program_id uuid, p_name text,
    p_profile_code text DEFAULT NULL, p_profile_code_status text DEFAULT 'not_stated',
    p_profile_kind text DEFAULT 'profile', p_status text DEFAULT 'active',
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'prg.create_profile:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_entity uuid;
    v_version uuid;
    v_result jsonb;
    v_orgs uuid[];
BEGIN
    IF p_reserved_id IS NOT NULL THEN
        v_scope := 'prg.materialize_split_profile:' || p_change_id::text;
    END IF;
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'profile', 'new', 'not_applicable', 'canonical');
    v_orgs := prv.canonical_owner_orgs('program', p_program_id);
    IF v_orgs IS NULL OR cardinality(v_orgs) = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'program_not_found', ERRCODE = '23503';
    END IF;
    IF NOT (p_organization_id = ANY(v_orgs)) THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'program_organization_not_owner', ERRCODE = '42501';
    END IF;
    PERFORM gov.authorize_joint(p_token, 'edit', v_orgs, 'academic',
        'profile', 'new', 'not_applicable', 'canonical');
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'program', p_program_id,
            'name', p_name, 'code', p_profile_code, 'code_status', p_profile_code_status,
            'kind', p_profile_kind, 'status', p_status, 'vf', p_valid_from, 'vt', p_valid_to,
            'vfo', p_valid_from_open, 'vto', p_valid_to_open, 'obs', p_observation_id,
            'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    v_entity := CASE WHEN p_reserved_id IS NOT NULL THEN p_reserved_id
        WHEN p_idempotency_key IS NOT NULL
        THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':entity') ELSE gen_random_uuid() END;
    v_version := CASE WHEN p_idempotency_key IS NOT NULL
        THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':version') ELSE gen_random_uuid() END;
    INSERT INTO prg.profile(id, program_id) VALUES (v_entity, p_program_id);
    IF p_reserved_id IS NULL THEN
        INSERT INTO idn.identity(entity_kind, entity_id, status) VALUES ('profile', v_entity, 'active');
    END IF;
    INSERT INTO prg.profile_version(version_id, entity_id, program_id, organization_id, name, profile_code,
        profile_code_status, profile_kind, status, valid_from, valid_to, valid_from_open,
        valid_to_open, recorded_at, observation_id, decision_id)
    VALUES (v_version, v_entity, p_program_id, p_organization_id, p_name, p_profile_code,
        COALESCE(p_profile_code_status,'not_stated'), COALESCE(p_profile_kind,'profile'),
        COALESCE(p_status,'active'), p_valid_from, p_valid_to,
        COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        COALESCE(p_recorded_at, clock_timestamp()), p_observation_id, p_decision_id);
    v_result := jsonb_build_object('entity_id', v_entity, 'version_id', v_version);
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;
REVOKE ALL ON FUNCTION prg._create_profile FROM PUBLIC;

CREATE OR REPLACE FUNCTION prg.create_profile(
    p_token text, p_organization_id uuid, p_program_id uuid, p_name text,
    p_profile_code text DEFAULT NULL, p_profile_code_status text DEFAULT 'not_stated',
    p_profile_kind text DEFAULT 'profile', p_status text DEFAULT 'active',
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    SELECT prg._create_profile(
        NULL, NULL, p_token, p_organization_id, p_program_id, p_name, p_profile_code,
        p_profile_code_status, p_profile_kind, p_status, p_valid_from, p_valid_to, p_valid_from_open,
        p_valid_to_open, p_observation_id, p_decision_id, p_idempotency_key, p_recorded_at)
$$;

CREATE FUNCTION prg.materialize_split_profile(
    p_token text, p_organization_id uuid, p_source_id uuid, p_change_id uuid, p_target_id uuid,
    p_program_id uuid, p_name text,
    p_profile_code text DEFAULT NULL, p_profile_code_status text DEFAULT 'not_stated',
    p_profile_kind text DEFAULT 'profile', p_status text DEFAULT 'active',
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp
SET DateStyle='ISO, YMD' SET TimeZone='UTC' AS $$
DECLARE
    result jsonb;
BEGIN
    PERFORM idn._require_split_target(p_token,p_organization_id,'profile',
        p_source_id,p_change_id,p_target_id);
    result := prg._create_profile(
        p_target_id, p_change_id, p_token, p_organization_id, p_program_id, p_name, p_profile_code,
        p_profile_code_status, p_profile_kind, p_status, p_valid_from, p_valid_to, p_valid_from_open,
        p_valid_to_open, p_observation_id, p_decision_id, p_target_id::text, p_recorded_at);
    RETURN result || jsonb_build_object('change_id',p_change_id);
END $$;
REVOKE ALL ON FUNCTION prg.materialize_split_profile FROM PUBLIC;
GRANT EXECUTE ON FUNCTION prg.materialize_split_profile TO andromeda_db2_editor;

CREATE FUNCTION prg._create_implementation(
    p_reserved_id uuid, p_change_id uuid,
    p_token text, p_organization_id uuid, p_program_id uuid, p_admission_year integer,
    p_profile_id uuid DEFAULT NULL,
    p_study_form text DEFAULT NULL, p_study_form_status text DEFAULT 'not_stated',
    p_language text DEFAULT NULL, p_language_status text DEFAULT 'not_stated',
    p_delivery_mode text DEFAULT NULL, p_duration_months integer DEFAULT NULL,
    p_duration_text text DEFAULT NULL, p_campus_state text DEFAULT 'unknown',
    p_standard_id uuid DEFAULT NULL, p_standard_state text DEFAULT 'unknown',
    p_joint_agreement_id uuid DEFAULT NULL, p_status text DEFAULT 'active',
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'prg.create_implementation:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_entity uuid;
    v_version uuid;
    v_result jsonb;
    v_kind text;
    v_recorded timestamptz := COALESCE(p_recorded_at, clock_timestamp());
    v_orgs uuid[];
BEGIN
    IF p_reserved_id IS NOT NULL THEN
        v_scope := 'prg.materialize_split_implementation:' || p_change_id::text;
    END IF;
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'implementation', 'new', 'not_applicable', 'canonical');
    v_orgs := prv.canonical_owner_orgs('program', p_program_id);
    IF v_orgs IS NULL OR cardinality(v_orgs) = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'program_not_found', ERRCODE = '23503';
    END IF;
    IF NOT (p_organization_id = ANY(v_orgs)) THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'program_organization_not_owner', ERRCODE = '42501';
    END IF;
    SELECT program_kind INTO v_kind FROM prg.program_version
     WHERE entity_id = p_program_id ORDER BY recorded_at DESC, version_id DESC LIMIT 1;
    IF v_kind = 'joint' AND p_joint_agreement_id IS NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'joint_implementation_requires_agreement', ERRCODE = '23514';
    END IF;
    IF p_profile_id IS NOT NULL AND NOT EXISTS (
        SELECT 1 FROM prg.profile WHERE id = p_profile_id AND program_id = p_program_id
    ) THEN
        RAISE EXCEPTION USING MESSAGE = 'profile_program_mismatch', ERRCODE = '23514';
    END IF;
    IF p_joint_agreement_id IS NOT NULL THEN
        PERFORM prg._assert_joint_agreement_ready(p_program_id, p_joint_agreement_id);
        v_orgs := v_orgs || prv.linked_orgs('joint_agreement', p_joint_agreement_id);
    END IF;
    IF p_profile_id IS NOT NULL THEN
        v_orgs := v_orgs || prv.linked_orgs('profile', p_profile_id);
    END IF;
    IF p_standard_id IS NOT NULL THEN
        v_orgs := v_orgs || prv.linked_orgs('education_standard', p_standard_id);
    END IF;
    IF p_standard_state = 'known' AND p_standard_id IS NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'standard_state_mismatch', ERRCODE = '23514';
    END IF;
    PERFORM prv.authorize_linked_edit(p_token, v_orgs, 'implementation', 'new');
    IF p_study_form_status IN ('known','unverified') AND p_study_form IS NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'study_form_status_mismatch', ERRCODE = '23514';
    END IF;
    IF p_study_form IS NOT NULL AND NOT EXISTS (SELECT 1 FROM prg.study_form WHERE code = p_study_form) THEN
        RAISE EXCEPTION USING MESSAGE = 'unknown_study_form', ERRCODE = '23503';
    END IF;
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'program', p_program_id,
            'year', p_admission_year, 'profile', p_profile_id, 'form', p_study_form,
            'form_status', p_study_form_status, 'language', p_language, 'language_status', p_language_status,
            'delivery', p_delivery_mode, 'duration_months', p_duration_months, 'duration_text', p_duration_text,
            'campus_state', p_campus_state, 'standard', p_standard_id, 'standard_state', p_standard_state,
            'agreement', p_joint_agreement_id, 'status', p_status, 'vf', p_valid_from, 'vt', p_valid_to,
            'vfo', p_valid_from_open, 'vto', p_valid_to_open, 'obs', p_observation_id,
            'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    v_entity := CASE WHEN p_reserved_id IS NOT NULL THEN p_reserved_id
        WHEN p_idempotency_key IS NOT NULL
        THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':entity') ELSE gen_random_uuid() END;
    v_version := CASE WHEN p_idempotency_key IS NOT NULL
        THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':version') ELSE gen_random_uuid() END;
    INSERT INTO prg.implementation(id, program_id) VALUES (v_entity, p_program_id);
    IF p_reserved_id IS NULL THEN
        INSERT INTO idn.identity(entity_kind, entity_id, status) VALUES ('implementation', v_entity, 'active');
    END IF;
    INSERT INTO prg.implementation_version(version_id, entity_id, program_id, organization_id, profile_id,
        study_form, study_form_status, language, language_status, delivery_mode, duration_months,
        duration_text, admission_year, campus_state, standard_id, standard_state, joint_agreement_id,
        status, valid_from, valid_to, valid_from_open, valid_to_open, recorded_at, observation_id, decision_id)
    VALUES (v_version, v_entity, p_program_id, p_organization_id, p_profile_id,
        p_study_form, COALESCE(p_study_form_status,'not_stated'), p_language,
        COALESCE(p_language_status,'not_stated'), p_delivery_mode, p_duration_months,
        p_duration_text, p_admission_year, COALESCE(p_campus_state,'unknown'), p_standard_id,
        COALESCE(p_standard_state,'unknown'), p_joint_agreement_id, COALESCE(p_status,'active'),
        p_valid_from, p_valid_to, COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        v_recorded, p_observation_id, p_decision_id);
    IF p_joint_agreement_id IS NOT NULL THEN
        PERFORM prg._copy_joint_participants(v_entity, p_joint_agreement_id, p_organization_id,
            p_observation_id, p_decision_id, v_recorded);
    END IF;
    v_result := jsonb_build_object('entity_id', v_entity, 'version_id', v_version);
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;
REVOKE ALL ON FUNCTION prg._create_implementation FROM PUBLIC;

CREATE OR REPLACE FUNCTION prg.create_implementation(
    p_token text, p_organization_id uuid, p_program_id uuid, p_admission_year integer,
    p_profile_id uuid DEFAULT NULL,
    p_study_form text DEFAULT NULL, p_study_form_status text DEFAULT 'not_stated',
    p_language text DEFAULT NULL, p_language_status text DEFAULT 'not_stated',
    p_delivery_mode text DEFAULT NULL, p_duration_months integer DEFAULT NULL,
    p_duration_text text DEFAULT NULL, p_campus_state text DEFAULT 'unknown',
    p_standard_id uuid DEFAULT NULL, p_standard_state text DEFAULT 'unknown',
    p_joint_agreement_id uuid DEFAULT NULL, p_status text DEFAULT 'active',
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    SELECT prg._create_implementation(
        NULL, NULL, p_token, p_organization_id, p_program_id, p_admission_year, p_profile_id,
        p_study_form, p_study_form_status, p_language, p_language_status, p_delivery_mode,
        p_duration_months, p_duration_text, p_campus_state, p_standard_id, p_standard_state,
        p_joint_agreement_id, p_status, p_valid_from, p_valid_to, p_valid_from_open, p_valid_to_open,
        p_observation_id, p_decision_id, p_idempotency_key, p_recorded_at)
$$;

CREATE FUNCTION prg.materialize_split_implementation(
    p_token text, p_organization_id uuid, p_source_id uuid, p_change_id uuid, p_target_id uuid,
    p_program_id uuid, p_admission_year integer,
    p_profile_id uuid DEFAULT NULL,
    p_study_form text DEFAULT NULL, p_study_form_status text DEFAULT 'not_stated',
    p_language text DEFAULT NULL, p_language_status text DEFAULT 'not_stated',
    p_delivery_mode text DEFAULT NULL, p_duration_months integer DEFAULT NULL,
    p_duration_text text DEFAULT NULL, p_campus_state text DEFAULT 'unknown',
    p_standard_id uuid DEFAULT NULL, p_standard_state text DEFAULT 'unknown',
    p_joint_agreement_id uuid DEFAULT NULL, p_status text DEFAULT 'active',
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp
SET DateStyle='ISO, YMD' SET TimeZone='UTC' AS $$
DECLARE
    result jsonb;
BEGIN
    PERFORM idn._require_split_target(p_token,p_organization_id,'implementation',
        p_source_id,p_change_id,p_target_id);
    result := prg._create_implementation(
        p_target_id, p_change_id, p_token, p_organization_id, p_program_id, p_admission_year,
        p_profile_id, p_study_form, p_study_form_status, p_language, p_language_status, p_delivery_mode,
        p_duration_months, p_duration_text, p_campus_state, p_standard_id, p_standard_state,
        p_joint_agreement_id, p_status, p_valid_from, p_valid_to, p_valid_from_open, p_valid_to_open,
        p_observation_id, p_decision_id, p_target_id::text, p_recorded_at);
    RETURN result || jsonb_build_object('change_id',p_change_id);
END $$;
REVOKE ALL ON FUNCTION prg.materialize_split_implementation FROM PUBLIC;
GRANT EXECUTE ON FUNCTION prg.materialize_split_implementation TO andromeda_db2_editor;

CREATE FUNCTION prg._create_joint_program(
    p_reserved_id uuid, p_change_id uuid,
    p_token text, p_organization_id uuid, p_direction_id uuid, p_name text,
    p_partner_organization_ids uuid[], p_agreement_title text, p_document_edition_id uuid,
    p_first_admission_year integer DEFAULT NULL, p_description text DEFAULT NULL,
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_status text DEFAULT 'active',
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql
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
    IF p_reserved_id IS NOT NULL THEN
        v_scope := 'prg.materialize_split_program:' || p_change_id::text;
    END IF;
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
        v_program := COALESCE(p_reserved_id, prv.deterministic_uuid(v_scope, p_idempotency_key || ':program'));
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
    IF p_reserved_id IS NULL THEN
        INSERT INTO idn.identity(entity_kind, entity_id, status) VALUES ('program', v_program, 'active');
    END IF;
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
REVOKE ALL ON FUNCTION prg._create_joint_program FROM PUBLIC;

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
LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    SELECT prg._create_joint_program(
        NULL, NULL, p_token, p_organization_id, p_direction_id, p_name, p_partner_organization_ids,
        p_agreement_title, p_document_edition_id, p_first_admission_year, p_description, p_valid_from,
        p_valid_to, p_valid_from_open, p_valid_to_open, p_status, p_observation_id, p_decision_id,
        p_idempotency_key, p_recorded_at)
$$;

CREATE FUNCTION prg.materialize_split_joint_program(
    p_token text, p_organization_id uuid, p_source_id uuid, p_change_id uuid, p_target_id uuid,
    p_direction_id uuid, p_name text,
    p_partner_organization_ids uuid[], p_agreement_title text, p_document_edition_id uuid,
    p_first_admission_year integer DEFAULT NULL, p_description text DEFAULT NULL,
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_status text DEFAULT 'active',
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp
SET DateStyle='ISO, YMD' SET TimeZone='UTC' AS $$
DECLARE
    result jsonb;
BEGIN
    PERFORM idn._require_split_target(p_token,p_organization_id,'program',
        p_source_id,p_change_id,p_target_id);
    result := prg._create_joint_program(
        p_target_id, p_change_id, p_token, p_organization_id, p_direction_id, p_name,
        p_partner_organization_ids, p_agreement_title, p_document_edition_id, p_first_admission_year,
        p_description, p_valid_from, p_valid_to, p_valid_from_open, p_valid_to_open, p_status,
        p_observation_id, p_decision_id, p_target_id::text, p_recorded_at);
    RETURN result || jsonb_build_object('change_id',p_change_id);
END $$;
REVOKE ALL ON FUNCTION prg.materialize_split_joint_program FROM PUBLIC;
GRANT EXECUTE ON FUNCTION prg.materialize_split_joint_program TO andromeda_db2_editor;
