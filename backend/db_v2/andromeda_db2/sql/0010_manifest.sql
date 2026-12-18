CREATE OR REPLACE FUNCTION pub._collect_manifest_errors(
    p_release_id uuid, p_policy_key text, p_policy_version text, p_val_release_org uuid
) RETURNS text[]
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    draft boolean := (SELECT status='draft' FROM pub.release WHERE id=p_release_id);
    v_errors text[] := '{}';
    v_policy pub.publication_policy%ROWTYPE;
    v_entry pub.release_manifest_entry%ROWTYPE;
    v_actual jsonb;
    v_digest char(64);
    v_refs jsonb;
    v_computed jsonb;
    v_part text[];
    v_missing text[];
BEGIN
    SELECT * INTO v_policy FROM pub.publication_policy
     WHERE policy_key = p_policy_key AND policy_version = p_policy_version;
    IF NOT FOUND OR v_policy.status <> 'active' THEN
        RETURN array_append(v_errors, 'policy_missing_or_inactive');
    END IF;
    IF v_policy.sealed_digest <> pub.compute_policy_digest(v_policy.policy_key, v_policy.policy_version,
            v_policy.channel, v_policy.validator_version, v_policy.required_components) THEN
        v_errors := array_append(v_errors, 'policy_integrity_mismatch');
    END IF;
    IF v_policy.channel <> (SELECT channel FROM pub.release WHERE id = p_release_id) THEN
        v_errors := array_append(v_errors, 'policy_channel_mismatch');
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pub.release_manifest_entry WHERE release_id = p_release_id) THEN
        v_errors := array_append(v_errors, 'manifest_empty');
        RETURN v_errors;
    END IF;
    -- A legacy draft may be inspected or replayed. A successor must
    -- acquire fresh proof under the current writer and validator.
    IF EXISTS (SELECT 1 FROM pub.release r JOIN pub.release_manifest_entry e ON e.release_id = r.id
                WHERE r.id = p_release_id AND r.status = 'draft' AND (e.canonicalization_version = 1 OR e.writer_zone IS NULL)) THEN
        v_errors := array_append(v_errors, 'legacy_successor_required');
    END IF;
    FOR v_entry IN
        SELECT * FROM pub.release_manifest_entry
         WHERE release_id = p_release_id
         ORDER BY component_kind, row_version_ref
    LOOP
        BEGIN
            v_actual := pub._entry_content(v_entry);
            v_digest := prv.json_digest(v_actual);
        EXCEPTION WHEN OTHERS THEN
            v_errors := array_append(v_errors, 'manifest_unknown_or_missing_entry:' ||
                v_entry.component_kind || ':' || v_entry.row_version_ref::text);
            CONTINUE;
        END;
        IF v_digest IS DISTINCT FROM v_entry.content_digest OR
           (draft AND v_entry.frozen_content IS NOT NULL AND
            v_actual IS DISTINCT FROM pub.manifest_content(v_entry.component_kind,v_entry.row_version_ref)) THEN
            v_errors := array_append(v_errors, 'entry_digest_mismatch:' ||
                v_entry.component_kind || ':' || v_entry.row_version_ref::text);
        END IF;
        SELECT COALESCE(jsonb_agg(jsonb_build_object('kind', r.referenced_kind, 'ref', r.referenced_ref)
                ORDER BY r.referenced_kind, r.referenced_ref), '[]'::jsonb)
          INTO v_refs
          FROM pub.release_manifest_reference r WHERE r.entry_id = v_entry.id;
        IF NOT draft AND v_entry.component_kind='joint_agreement' AND v_entry.writer_zone IS NOT NULL THEN
            -- Rebuild participant edges from the original projection. The
            -- agreement's own program and organization FKs are immutable.
            SELECT COALESCE(jsonb_agg(jsonb_build_object('kind',k,'ref',id) ORDER BY k,id),'[]')
              INTO v_computed FROM (
                SELECT 'organization' AS k,(p->>'organization_id')::uuid AS id
                  FROM jsonb_array_elements(v_actual#>'{fields,participants}') p
                UNION
                SELECT 'organization',a.organization_id FROM core.joint_agreement a
                  JOIN core.joint_agreement_version v ON a.id=v.entity_id WHERE v.version_id=v_entry.row_version_ref
                UNION
                SELECT 'program',a.program_id FROM core.joint_agreement a
                  JOIN core.joint_agreement_version v ON a.id=v.entity_id WHERE v.version_id=v_entry.row_version_ref
              ) edges;
        ELSE
        SELECT COALESCE(jsonb_agg(jsonb_build_object('kind', x.ref_kind, 'ref', x.ref_id)
                ORDER BY x.ref_kind, x.ref_id), '[]'::jsonb)
          INTO v_computed
          FROM pub.entry_references(v_entry.component_kind, v_entry.row_version_ref) x;
        END IF;
        IF v_refs IS DISTINCT FROM v_computed THEN
            v_errors := array_append(v_errors, 'manifest_reference_mismatch:' ||
                v_entry.component_kind || ':' || v_entry.row_version_ref::text);
        END IF;
    END LOOP;

    -- Stored edges were compared with the typed adapter above. Reuse them
    -- for both closure and cardinality instead of two more adapter passes.
    WITH entries AS MATERIALIZED (
        SELECT e.id,e.component_kind,e.row_version_ref,
               pub.entry_entity_id(e.component_kind,e.row_version_ref) AS entity_id
          FROM pub.release_manifest_entry e WHERE e.release_id=p_release_id
    ), members AS (
        -- Arrange definitions and uses in a single stream. A join to
        -- grouped targets can rescan 10k subjects per edge when the new
        -- release is not yet represented in PostgreSQL statistics.
        SELECT e.component_kind AS kind,e.entity_id AS subject,
               NULL::text AS source_kind,NULL::uuid AS source_ref
          FROM entries e
        UNION ALL
        SELECT x.referenced_kind,x.referenced_ref,e.component_kind,e.row_version_ref
          FROM entries e JOIN pub.release_manifest_reference x ON x.entry_id=e.id
    ), counted AS (
        SELECT *, count(*) FILTER (WHERE source_kind IS NULL)
                 OVER (PARTITION BY kind,subject) AS n
          FROM members
    ), errors AS (
        SELECT DISTINCT CASE WHEN source_kind IS NULL
                   THEN 'manifest_duplicate_entity_version:' || kind || ':' || subject
               ELSE (CASE WHEN n=0 THEN 'manifest_reference_not_closed:'
                          ELSE 'manifest_ambiguous_reference:' END)
                    || source_kind || ':' || source_ref || '->' || kind || ':' || subject
               END AS issue
          FROM counted WHERE n<>1
    )
    SELECT COALESCE(array_agg(issue ORDER BY issue),'{}') INTO v_part FROM errors;
    v_errors := v_errors || v_part;

    -- During activation and verification the original set must still be
    -- bound to the attestation, even when today's live selector differs.
    SELECT pub._proof_errors(v) INTO v_part FROM pub.release_validation v
     WHERE v.release_id=p_release_id AND v.validation_status='passed'
       AND v.policy_key=p_policy_key AND v.policy_version=p_policy_version
     ORDER BY v.validated_at DESC,v.id DESC LIMIT 1;
    v_errors := v_errors || COALESCE(v_part,'{}');

    SELECT COALESCE(array_agg('manifest_incomplete:' || x), '{}')
      INTO v_missing
      FROM unnest(v_policy.required_components) x
     WHERE NOT EXISTS (SELECT 1 FROM pub.release_manifest_entry e
                        WHERE e.release_id = p_release_id AND e.component_kind = x);
    v_errors := v_errors || v_missing;
    RETURN v_errors;
END $$;
