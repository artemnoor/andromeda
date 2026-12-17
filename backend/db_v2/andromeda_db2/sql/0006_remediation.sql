-- Andromeda DB 2.0 Stage 05.1.1 remediation migration 0006
-- Forward-only fixes for independent audit findings F-01..F-19.
-- Published migrations 0001_foundation..0005_publication remain immutable.

-- ============================================================
-- 1. Deterministic UUID helper and provenance organization scope
-- ============================================================
CREATE OR REPLACE FUNCTION prv.deterministic_uuid(p_namespace text, p_value text)
RETURNS uuid
LANGUAGE sql IMMUTABLE STRICT
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT (
        substr(h, 1, 8) || '-' || substr(h, 9, 4) || '-4' ||
        substr(h, 14, 3) || '-8' || substr(h, 18, 3) || '-' || substr(h, 21, 12)
    )::uuid
      FROM (SELECT md5(p_namespace || chr(31) || p_value) AS h) s
$$;

ALTER TABLE prv.source ADD COLUMN IF NOT EXISTS organization_id uuid;
ALTER TABLE prv.source_artifact ADD COLUMN IF NOT EXISTS organization_id uuid;
ALTER TABLE prv.document ADD COLUMN IF NOT EXISTS organization_id uuid;
ALTER TABLE prv.document_edition ADD COLUMN IF NOT EXISTS organization_id uuid;
ALTER TABLE prv.document_fragment ADD COLUMN IF NOT EXISTS organization_id uuid;
ALTER TABLE prv.observation ADD COLUMN IF NOT EXISTS organization_id uuid;
ALTER TABLE prv.claim ADD COLUMN IF NOT EXISTS organization_id uuid;
ALTER TABLE prv.evidence_link ADD COLUMN IF NOT EXISTS organization_id uuid;

CREATE TABLE IF NOT EXISTS db2_meta.remediation_0006_report (
    id bigserial PRIMARY KEY,
    check_name text NOT NULL,
    table_name text NOT NULL,
    affected_rows bigint NOT NULL,
    details jsonb NOT NULL DEFAULT '{}'::jsonb,
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp()
);

-- Backfill provenance organization_id from unambiguous canonical/claim/quarantine links.
-- Ambiguous or unresolved rows are left NULL and reported; they are never deleted.
-- Immutability triggers are temporarily disabled for this owner-run maintenance backfill
-- and always re-enabled before migration completion (transactional DDL).
ALTER TABLE prv.source DISABLE TRIGGER source_immutable;
ALTER TABLE prv.source_artifact DISABLE TRIGGER source_artifact_immutable;
ALTER TABLE prv.document DISABLE TRIGGER document_immutable;
ALTER TABLE prv.document_edition DISABLE TRIGGER document_edition_immutable;
ALTER TABLE prv.document_fragment DISABLE TRIGGER document_fragment_immutable;
ALTER TABLE prv.observation DISABLE TRIGGER observation_immutable;
ALTER TABLE prv.claim DISABLE TRIGGER claim_immutable;
ALTER TABLE prv.evidence_link DISABLE TRIGGER evidence_link_immutable;
DO $$
DECLARE
    v_cnt bigint;
BEGIN
    CREATE TEMP TABLE _rem_obs_org ON COMMIT DROP AS
    SELECT obs_id, CASE WHEN count(DISTINCT org_id) = 1 THEN min(org_id::text)::uuid END AS organization_id,
           count(DISTINCT org_id) AS org_variants
      FROM (
        SELECT observation_id AS obs_id, organization_id AS org_id FROM core.organization_version WHERE observation_id IS NOT NULL
        UNION ALL SELECT observation_id, organization_id FROM core.external_organization_version WHERE observation_id IS NOT NULL
        UNION ALL SELECT observation_id, organization_id FROM core.org_unit_version WHERE observation_id IS NOT NULL
        UNION ALL SELECT observation_id, organization_id FROM core.campus_version WHERE observation_id IS NOT NULL
        UNION ALL SELECT observation_id, organization_id FROM core.entity_designation WHERE observation_id IS NOT NULL
        UNION ALL SELECT observation_id, organization_id FROM core.org_relation WHERE observation_id IS NOT NULL
        UNION ALL SELECT observation_id, organization_id FROM core.joint_agreement_version WHERE observation_id IS NOT NULL
        UNION ALL SELECT observation_id, provenance_organization_id FROM core.joint_agreement_participant WHERE observation_id IS NOT NULL
        UNION ALL SELECT observation_id, organization_id FROM cls.taxonomy WHERE observation_id IS NOT NULL
        UNION ALL SELECT observation_id, organization_id FROM cls.taxonomy_version WHERE observation_id IS NOT NULL
        UNION ALL SELECT observation_id, organization_id FROM cls.taxonomy_category WHERE observation_id IS NOT NULL
        UNION ALL SELECT observation_id, organization_id FROM prg.classifier_entry WHERE observation_id IS NOT NULL
        UNION ALL SELECT observation_id, organization_id FROM prg.education_standard_version WHERE observation_id IS NOT NULL
        UNION ALL SELECT observation_id, organization_id FROM prg.direction_version WHERE observation_id IS NOT NULL
        UNION ALL SELECT observation_id, organization_id FROM prg.program_version WHERE observation_id IS NOT NULL
        UNION ALL SELECT observation_id, provenance_organization_id FROM prg.program_owner WHERE observation_id IS NOT NULL
        UNION ALL SELECT observation_id, organization_id FROM prg.profile_version WHERE observation_id IS NOT NULL
        UNION ALL SELECT observation_id, organization_id FROM prg.implementation_version WHERE observation_id IS NOT NULL
        UNION ALL SELECT observation_id, provenance_organization_id FROM prg.program_unit WHERE observation_id IS NOT NULL
        UNION ALL SELECT observation_id, provenance_organization_id FROM prg.implementation_unit WHERE observation_id IS NOT NULL
        UNION ALL SELECT observation_id, provenance_organization_id FROM prg.implementation_campus WHERE observation_id IS NOT NULL
        UNION ALL SELECT observation_id, provenance_organization_id FROM prg.implementation_participant WHERE observation_id IS NOT NULL
        UNION ALL SELECT observation_id, organization_id FROM prg.program_relation WHERE observation_id IS NOT NULL
        UNION ALL SELECT observation_id, organization_id FROM idn.external_identifier WHERE observation_id IS NOT NULL
        UNION ALL SELECT c.observation_id, cs.scope_id
                   FROM prv.claim c JOIN prv.claim_scope cs ON cs.claim_id = c.id
                  WHERE c.observation_id IS NOT NULL AND cs.scope_kind = 'organization' AND cs.scope_id IS NOT NULL
        UNION ALL SELECT qi.observation_id, ir.organization_id
                   FROM ing.quarantine_item qi JOIN ing.ingestion_run ir ON ir.id = qi.run_id
                  WHERE qi.observation_id IS NOT NULL
      ) s
     WHERE obs_id IS NOT NULL AND org_id IS NOT NULL
     GROUP BY obs_id;

    UPDATE prv.observation o SET organization_id = x.organization_id
      FROM _rem_obs_org x
     WHERE o.id = x.obs_id AND o.organization_id IS NULL AND x.organization_id IS NOT NULL;
    GET DIAGNOSTICS v_cnt = ROW_COUNT;
    INSERT INTO db2_meta.remediation_0006_report(check_name, table_name, affected_rows, details)
    VALUES ('backfill_organization_id', 'prv.observation', v_cnt, jsonb_build_object('ambiguous_or_unresolved',
        (SELECT count(*) FROM prv.observation WHERE organization_id IS NULL)));

    UPDATE prv.document_fragment f SET organization_id = x.organization_id
      FROM (SELECT fragment_id, min(organization_id::text)::uuid AS organization_id
              FROM prv.observation WHERE fragment_id IS NOT NULL AND organization_id IS NOT NULL
             GROUP BY fragment_id HAVING count(DISTINCT organization_id) = 1) x
     WHERE f.id = x.fragment_id AND f.organization_id IS NULL;
    GET DIAGNOSTICS v_cnt = ROW_COUNT;
    INSERT INTO db2_meta.remediation_0006_report(check_name, table_name, affected_rows)
    VALUES ('backfill_organization_id', 'prv.document_fragment', v_cnt);

    UPDATE prv.source_artifact a SET organization_id = x.organization_id
      FROM (SELECT artifact_id, min(organization_id::text)::uuid AS organization_id
              FROM prv.observation WHERE organization_id IS NOT NULL
             GROUP BY artifact_id HAVING count(DISTINCT organization_id) = 1) x
     WHERE a.id = x.artifact_id AND a.organization_id IS NULL;
    GET DIAGNOSTICS v_cnt = ROW_COUNT;
    INSERT INTO db2_meta.remediation_0006_report(check_name, table_name, affected_rows)
    VALUES ('backfill_organization_id', 'prv.source_artifact', v_cnt);

    UPDATE prv.document_edition e SET organization_id = x.organization_id
      FROM (
        SELECT edition_id, min(organization_id::text)::uuid AS organization_id FROM (
            SELECT f.edition_id, f.organization_id FROM prv.document_fragment f WHERE f.organization_id IS NOT NULL
            UNION ALL
            SELECT ea.edition_id, a.organization_id FROM prv.edition_artifact ea JOIN prv.source_artifact a ON a.id = ea.artifact_id
             WHERE a.organization_id IS NOT NULL
        ) s GROUP BY edition_id HAVING count(DISTINCT organization_id) = 1
      ) x
     WHERE e.id = x.edition_id AND e.organization_id IS NULL;
    GET DIAGNOSTICS v_cnt = ROW_COUNT;
    INSERT INTO db2_meta.remediation_0006_report(check_name, table_name, affected_rows)
    VALUES ('backfill_organization_id', 'prv.document_edition', v_cnt);

    UPDATE prv.document d SET organization_id = x.organization_id
      FROM (SELECT document_id, min(organization_id::text)::uuid AS organization_id
              FROM prv.document_edition WHERE organization_id IS NOT NULL
             GROUP BY document_id HAVING count(DISTINCT organization_id) = 1) x
     WHERE d.id = x.document_id AND d.organization_id IS NULL;
    GET DIAGNOSTICS v_cnt = ROW_COUNT;
    INSERT INTO db2_meta.remediation_0006_report(check_name, table_name, affected_rows)
    VALUES ('backfill_organization_id', 'prv.document', v_cnt);

    UPDATE prv.source s SET organization_id = x.organization_id
      FROM (SELECT source_id, min(organization_id::text)::uuid AS organization_id
              FROM prv.source_artifact WHERE organization_id IS NOT NULL
             GROUP BY source_id HAVING count(DISTINCT organization_id) = 1) x
     WHERE s.id = x.source_id AND s.organization_id IS NULL;
    GET DIAGNOSTICS v_cnt = ROW_COUNT;
    INSERT INTO db2_meta.remediation_0006_report(check_name, table_name, affected_rows)
    VALUES ('backfill_organization_id', 'prv.source', v_cnt);

    UPDATE prv.claim c SET organization_id = COALESCE(
        (SELECT cs.scope_id FROM prv.claim_scope cs
          WHERE cs.claim_id = c.id AND cs.scope_kind = 'organization' AND cs.scope_id IS NOT NULL
          GROUP BY cs.scope_id HAVING count(*) >= 1 ORDER BY cs.scope_id LIMIT 1),
        (SELECT o.organization_id FROM prv.observation o WHERE o.id = c.observation_id))
     WHERE c.organization_id IS NULL;
    GET DIAGNOSTICS v_cnt = ROW_COUNT;
    INSERT INTO db2_meta.remediation_0006_report(check_name, table_name, affected_rows)
    VALUES ('backfill_organization_id', 'prv.claim', v_cnt);

    UPDATE prv.evidence_link el SET organization_id = c.organization_id
      FROM prv.claim c WHERE el.claim_id = c.id AND el.organization_id IS NULL;
    GET DIAGNOSTICS v_cnt = ROW_COUNT;
    INSERT INTO db2_meta.remediation_0006_report(check_name, table_name, affected_rows)
    VALUES ('backfill_organization_id', 'prv.evidence_link', v_cnt);

    INSERT INTO db2_meta.remediation_0006_report(check_name, table_name, affected_rows, details)
    SELECT 'unresolved_organization_id', tbl, cnt, jsonb_build_object('fail_closed', true)
      FROM (VALUES
        ('prv.source', (SELECT count(*) FROM prv.source WHERE organization_id IS NULL)),
        ('prv.source_artifact', (SELECT count(*) FROM prv.source_artifact WHERE organization_id IS NULL)),
        ('prv.document', (SELECT count(*) FROM prv.document WHERE organization_id IS NULL)),
        ('prv.document_edition', (SELECT count(*) FROM prv.document_edition WHERE organization_id IS NULL)),
        ('prv.document_fragment', (SELECT count(*) FROM prv.document_fragment WHERE organization_id IS NULL)),
        ('prv.observation', (SELECT count(*) FROM prv.observation WHERE organization_id IS NULL)),
        ('prv.claim', (SELECT count(*) FROM prv.claim WHERE organization_id IS NULL)),
        ('prv.evidence_link', (SELECT count(*) FROM prv.evidence_link WHERE organization_id IS NULL))
      ) s(tbl, cnt)
     WHERE cnt > 0;
END $$;
ALTER TABLE prv.source ENABLE TRIGGER source_immutable;
ALTER TABLE prv.source_artifact ENABLE TRIGGER source_artifact_immutable;
ALTER TABLE prv.document ENABLE TRIGGER document_immutable;
ALTER TABLE prv.document_edition ENABLE TRIGGER document_edition_immutable;
ALTER TABLE prv.document_fragment ENABLE TRIGGER document_fragment_immutable;
ALTER TABLE prv.observation ENABLE TRIGGER observation_immutable;
ALTER TABLE prv.claim ENABLE TRIGGER claim_immutable;
ALTER TABLE prv.evidence_link ENABLE TRIGGER evidence_link_immutable;

CREATE INDEX IF NOT EXISTS observation_organization_idx ON prv.observation(organization_id);
CREATE INDEX IF NOT EXISTS claim_organization_idx ON prv.claim(organization_id);
CREATE INDEX IF NOT EXISTS accepted_fact_version_predicate_idx
    ON prv.accepted_fact(canonical_target_kind, canonical_version_id, predicate)
    WHERE status = 'accepted';
CREATE INDEX IF NOT EXISTS evidence_link_claim_observation_idx
    ON prv.evidence_link(claim_id, observation_id);
CREATE INDEX IF NOT EXISTS claim_observation_idx ON prv.claim(observation_id);
CREATE INDEX IF NOT EXISTS accepted_fact_claim_claim_idx ON prv.accepted_fact_claim(claim_id);
CREATE INDEX IF NOT EXISTS direction_version_entity_idx
    ON prg.direction_version(entity_id, recorded_at DESC);
CREATE INDEX IF NOT EXISTS education_standard_version_entity_idx
    ON prg.education_standard_version(entity_id, recorded_at DESC);
CREATE INDEX IF NOT EXISTS joint_agreement_version_entity_idx
    ON core.joint_agreement_version(entity_id, recorded_at DESC);

-- ============================================================
-- 2. Publication coverage contract columns and audit report
-- ============================================================
ALTER TABLE pub.release ADD COLUMN IF NOT EXISTS coverage_kind text NOT NULL DEFAULT 'legacy_undeclared';
ALTER TABLE pub.release ADD COLUMN IF NOT EXISTS coverage_criteria jsonb NOT NULL DEFAULT '{}'::jsonb;
ALTER TABLE pub.release ADD COLUMN IF NOT EXISTS coverage_declared_at timestamptz;
ALTER TABLE pub.release DROP CONSTRAINT IF EXISTS release_coverage_kind_check;
ALTER TABLE pub.release ADD CONSTRAINT release_coverage_kind_check
    CHECK (coverage_kind IN ('full','bounded','legacy_undeclared'));

ALTER TABLE pub.release_validation ADD COLUMN IF NOT EXISTS coverage_kind text;
ALTER TABLE pub.release_validation ADD COLUMN IF NOT EXISTS coverage_criteria jsonb;
ALTER TABLE pub.release_validation ADD COLUMN IF NOT EXISTS coverage_report jsonb;
ALTER TABLE pub.release_validation ADD COLUMN IF NOT EXISTS required_orgs uuid[];
ALTER TABLE pub.release_validation ADD COLUMN IF NOT EXISTS evaluated_at timestamptz;

ALTER TABLE pub.release_activation DROP CONSTRAINT IF EXISTS release_activation_nonnegative_interval;
ALTER TABLE pub.release_activation ADD CONSTRAINT release_activation_nonnegative_interval
    CHECK (deactivated_at IS NULL OR deactivated_at >= activated_at) NOT VALID;

DO $$
DECLARE
    v_cnt bigint;
BEGIN
    SELECT count(*) INTO v_cnt FROM pub.release_activation WHERE deactivated_at < activated_at;
    INSERT INTO db2_meta.remediation_0006_report(check_name, table_name, affected_rows, details)
    VALUES ('existing_negative_activation_interval', 'pub.release_activation', v_cnt,
            jsonb_build_object('constraint_added_not_valid', 'release_activation_nonnegative_interval'));
    SELECT count(*) INTO v_cnt FROM pub.release WHERE coverage_kind = 'legacy_undeclared';
    INSERT INTO db2_meta.remediation_0006_report(check_name, table_name, affected_rows, details)
    VALUES ('legacy_release_coverage_undeclared', 'pub.release', v_cnt,
            jsonb_build_object('requires_explicit_revalidation', true));
END $$;

-- ============================================================
-- 3. Unified canonical owner organization resolution
-- ============================================================
CREATE OR REPLACE FUNCTION prv._implementation_base_orgs(p_implementation_id uuid)
RETURNS uuid[]
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_orgs uuid[];
BEGIN
    SELECT array_agg(DISTINCT x ORDER BY x) INTO v_orgs
      FROM (
        SELECT iv.organization_id AS x
          FROM prg.implementation_version iv WHERE iv.entity_id = p_implementation_id
        UNION
        SELECT po.organization_id
          FROM prg.implementation i
          JOIN prg.program_owner po ON po.program_id = i.program_id
         WHERE i.id = p_implementation_id
        UNION
        SELECT pv.organization_id
          FROM prg.implementation i
          JOIN prg.program_version pv ON pv.entity_id = i.program_id
         WHERE i.id = p_implementation_id
        UNION
        SELECT d.organization_id
          FROM prg.implementation i
          JOIN prg.program p ON p.id = i.program_id
          JOIN prg.direction d ON d.id = p.direction_id
         WHERE i.id = p_implementation_id
        UNION
        SELECT ip.organization_id
          FROM prg.implementation_participant ip WHERE ip.implementation_id = p_implementation_id
        UNION
        SELECT ja.organization_id
          FROM prg.implementation_version iv
          JOIN core.joint_agreement ja ON ja.id = iv.joint_agreement_id
         WHERE iv.entity_id = p_implementation_id
        UNION
        SELECT jp.participant_organization_id
          FROM prg.implementation_version iv
          JOIN core.joint_agreement_participant jp ON jp.agreement_id = iv.joint_agreement_id
         WHERE iv.entity_id = p_implementation_id
        UNION
        SELECT jp.organization_id
          FROM prg.implementation_version iv
          JOIN core.joint_agreement_participant jp ON jp.agreement_id = iv.joint_agreement_id
         WHERE iv.entity_id = p_implementation_id
      ) s
     WHERE x IS NOT NULL;
    RETURN COALESCE(v_orgs, ARRAY[]::uuid[]);
END $$;

CREATE OR REPLACE FUNCTION prv.canonical_owner_orgs(p_kind text, p_entity_id uuid)
RETURNS uuid[]
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_orgs uuid[];
BEGIN
    IF p_entity_id IS NULL THEN
        RETURN ARRAY[]::uuid[];
    END IF;
    CASE p_kind
        WHEN 'organization' THEN
            IF EXISTS (SELECT 1 FROM core.organization WHERE id = p_entity_id) THEN
                RETURN ARRAY[p_entity_id];
            END IF;
            RETURN ARRAY[]::uuid[];
        WHEN 'external_organization' THEN
            SELECT array_agg(DISTINCT x ORDER BY x) INTO v_orgs FROM (
                SELECT organization_id AS x FROM core.external_organization WHERE id = p_entity_id
                UNION SELECT organization_id FROM core.external_organization_version WHERE entity_id = p_entity_id
            ) s WHERE x IS NOT NULL;
            RETURN COALESCE(v_orgs, ARRAY[]::uuid[]);
        WHEN 'org_unit' THEN
            SELECT array_agg(DISTINCT x ORDER BY x) INTO v_orgs FROM (
                SELECT organization_id AS x FROM core.org_unit WHERE id = p_entity_id
                UNION SELECT organization_id FROM core.org_unit_version WHERE entity_id = p_entity_id
            ) s WHERE x IS NOT NULL;
            RETURN COALESCE(v_orgs, ARRAY[]::uuid[]);
        WHEN 'campus' THEN
            SELECT array_agg(DISTINCT x ORDER BY x) INTO v_orgs FROM (
                SELECT organization_id AS x FROM core.campus_version WHERE entity_id = p_entity_id
                UNION SELECT organization_id FROM core.campus_organization WHERE campus_id = p_entity_id
                UNION SELECT target_organization_id FROM core.campus_organization WHERE campus_id = p_entity_id
            ) s WHERE x IS NOT NULL;
            RETURN COALESCE(v_orgs, ARRAY[]::uuid[]);
        WHEN 'direction' THEN
            SELECT array_agg(DISTINCT x ORDER BY x) INTO v_orgs FROM (
                SELECT organization_id AS x FROM prg.direction WHERE id = p_entity_id
                UNION SELECT organization_id FROM prg.direction_version WHERE entity_id = p_entity_id
            ) s WHERE x IS NOT NULL;
            RETURN COALESCE(v_orgs, ARRAY[]::uuid[]);
        WHEN 'education_standard' THEN
            SELECT array_agg(DISTINCT x ORDER BY x) INTO v_orgs FROM (
                SELECT organization_id AS x FROM prg.education_standard WHERE id = p_entity_id
                UNION SELECT organization_id FROM prg.education_standard_version WHERE entity_id = p_entity_id
            ) s WHERE x IS NOT NULL;
            RETURN COALESCE(v_orgs, ARRAY[]::uuid[]);
        WHEN 'program' THEN
            SELECT array_agg(DISTINCT x ORDER BY x) INTO v_orgs FROM (
                SELECT organization_id AS x FROM prg.program_owner WHERE program_id = p_entity_id
                UNION SELECT organization_id FROM prg.program_version WHERE entity_id = p_entity_id
                UNION SELECT d.organization_id FROM prg.program p JOIN prg.direction d ON d.id = p.direction_id WHERE p.id = p_entity_id
            ) s WHERE x IS NOT NULL;
            RETURN COALESCE(v_orgs, ARRAY[]::uuid[]);
        WHEN 'profile' THEN
            SELECT array_agg(DISTINCT x ORDER BY x) INTO v_orgs FROM (
                SELECT organization_id AS x FROM prg.profile_version WHERE entity_id = p_entity_id
                UNION SELECT po.organization_id FROM prg.profile pr JOIN prg.program_owner po ON po.program_id = pr.program_id WHERE pr.id = p_entity_id
                UNION SELECT pv.organization_id FROM prg.profile pr JOIN prg.program_version pv ON pv.entity_id = pr.program_id WHERE pr.id = p_entity_id
                UNION SELECT d.organization_id FROM prg.profile pr JOIN prg.program p ON p.id = pr.program_id JOIN prg.direction d ON d.id = p.direction_id WHERE pr.id = p_entity_id
            ) s WHERE x IS NOT NULL;
            RETURN COALESCE(v_orgs, ARRAY[]::uuid[]);
        WHEN 'implementation' THEN
            SELECT array_agg(DISTINCT x ORDER BY x) INTO v_orgs FROM (
                SELECT unnest(prv._implementation_base_orgs(p_entity_id)) AS x
                UNION
                SELECT es.organization_id
                  FROM prg.implementation_version iv
                  JOIN prg.education_standard es ON es.id = iv.standard_id
                 WHERE iv.entity_id = p_entity_id
                UNION
                SELECT ou.organization_id
                  FROM prg.implementation_unit iu
                  JOIN core.org_unit ou ON ou.id = iu.org_unit_id
                 WHERE iu.implementation_id = p_entity_id
                UNION
                SELECT cv.organization_id
                  FROM prg.implementation_campus ic
                  JOIN core.campus_version cv ON cv.entity_id = ic.campus_id
                 WHERE ic.implementation_id = p_entity_id
                UNION
                SELECT co.target_organization_id
                  FROM prg.implementation_campus ic
                  JOIN core.campus_organization co ON co.campus_id = ic.campus_id
                 WHERE ic.implementation_id = p_entity_id
                UNION
                SELECT prfv.organization_id
                  FROM prg.implementation_version iv
                  JOIN prg.profile_version prfv ON prfv.entity_id = iv.profile_id
                 WHERE iv.entity_id = p_entity_id
            ) s WHERE x IS NOT NULL;
            RETURN COALESCE(v_orgs, ARRAY[]::uuid[]);
        WHEN 'taxonomy_version' THEN
            SELECT array_agg(DISTINCT x ORDER BY x) INTO v_orgs FROM (
                SELECT organization_id AS x FROM cls.taxonomy_version WHERE id = p_entity_id
                UNION SELECT t.organization_id FROM cls.taxonomy_version v JOIN cls.taxonomy t ON t.id = v.taxonomy_id WHERE v.id = p_entity_id
            ) s WHERE x IS NOT NULL;
            RETURN COALESCE(v_orgs, ARRAY[]::uuid[]);
        WHEN 'taxonomy_category' THEN
            SELECT array_agg(DISTINCT x ORDER BY x) INTO v_orgs FROM (
                SELECT organization_id AS x FROM cls.taxonomy_category WHERE id = p_entity_id
                UNION SELECT tv.organization_id FROM cls.taxonomy_category c JOIN cls.taxonomy_version tv ON tv.id = c.taxonomy_version_id WHERE c.id = p_entity_id
                UNION SELECT t.organization_id FROM cls.taxonomy_category c JOIN cls.taxonomy_version tv ON tv.id = c.taxonomy_version_id JOIN cls.taxonomy t ON t.id = tv.taxonomy_id WHERE c.id = p_entity_id
            ) s WHERE x IS NOT NULL;
            RETURN COALESCE(v_orgs, ARRAY[]::uuid[]);
        WHEN 'classifier_entry' THEN
            SELECT array_agg(DISTINCT x ORDER BY x) INTO v_orgs FROM (
                SELECT organization_id AS x FROM prg.classifier_entry WHERE id = p_entity_id
                UNION SELECT es.organization_id FROM prg.classifier_entry ce JOIN prg.education_standard es ON es.id = ce.standard_id WHERE ce.id = p_entity_id
            ) s WHERE x IS NOT NULL;
            RETURN COALESCE(v_orgs, ARRAY[]::uuid[]);
        WHEN 'joint_agreement' THEN
            SELECT array_agg(DISTINCT x ORDER BY x) INTO v_orgs FROM (
                SELECT organization_id AS x FROM core.joint_agreement WHERE id = p_entity_id
                UNION SELECT organization_id FROM core.joint_agreement_version WHERE entity_id = p_entity_id
                UNION SELECT participant_organization_id FROM core.joint_agreement_participant WHERE agreement_id = p_entity_id
                UNION SELECT organization_id FROM core.joint_agreement_participant WHERE agreement_id = p_entity_id
            ) s WHERE x IS NOT NULL;
            RETURN COALESCE(v_orgs, ARRAY[]::uuid[]);
        WHEN 'designation' THEN
            SELECT array_agg(DISTINCT x ORDER BY x) INTO v_orgs FROM (
                SELECT organization_id AS x FROM core.entity_designation WHERE id = p_entity_id
                UNION ALL
                SELECT unnest(prv.canonical_owner_orgs(d.subject_kind, d.subject_id))
                  FROM core.entity_designation d
                 WHERE d.id = p_entity_id
                   AND d.subject_kind IN ('organization','external_organization','org_unit','campus','direction',
                       'education_standard','program','profile','implementation','taxonomy_version','taxonomy_category')
            ) s WHERE x IS NOT NULL;
            RETURN COALESCE(v_orgs, ARRAY[]::uuid[]);
        WHEN 'org_relation' THEN
            SELECT array_agg(DISTINCT x ORDER BY x) INTO v_orgs FROM (
                SELECT organization_id AS x FROM core.org_relation WHERE id = p_entity_id
                UNION ALL
                SELECT CASE WHEN r.from_kind = 'organization' THEN r.from_id
                            WHEN r.from_kind = 'org_unit' THEN (SELECT organization_id FROM core.org_unit WHERE id = r.from_id)
                       END
                  FROM core.org_relation r WHERE r.id = p_entity_id
                UNION ALL
                SELECT CASE WHEN r.to_kind = 'organization' THEN r.to_id
                            WHEN r.to_kind = 'org_unit' THEN (SELECT organization_id FROM core.org_unit WHERE id = r.to_id)
                       END
                  FROM core.org_relation r WHERE r.id = p_entity_id
                UNION ALL
                SELECT unnest(prv.canonical_owner_orgs('campus', r.to_id))
                  FROM core.org_relation r
                 WHERE r.id = p_entity_id AND r.to_kind = 'campus' AND r.to_id IS NOT NULL
            ) s WHERE x IS NOT NULL;
            RETURN COALESCE(v_orgs, ARRAY[]::uuid[]);
        WHEN 'program_owner' THEN
            SELECT array_agg(DISTINCT x ORDER BY x) INTO v_orgs FROM (
                SELECT organization_id AS x FROM prg.program_owner WHERE id = p_entity_id
                UNION SELECT provenance_organization_id FROM prg.program_owner WHERE id = p_entity_id
                UNION SELECT po2.organization_id FROM prg.program_owner o JOIN prg.program_owner po2 ON po2.program_id = o.program_id WHERE o.id = p_entity_id
                UNION SELECT pv.organization_id FROM prg.program_owner o JOIN prg.program_version pv ON pv.entity_id = o.program_id WHERE o.id = p_entity_id
            ) s WHERE x IS NOT NULL;
            RETURN COALESCE(v_orgs, ARRAY[]::uuid[]);
        WHEN 'program_unit' THEN
            SELECT array_agg(DISTINCT x ORDER BY x) INTO v_orgs FROM (
                SELECT provenance_organization_id AS x FROM prg.program_unit WHERE id = p_entity_id
                UNION SELECT po.organization_id FROM prg.program_unit u JOIN prg.program_owner po ON po.program_id = u.program_id WHERE u.id = p_entity_id
                UNION SELECT pv.organization_id FROM prg.program_unit u JOIN prg.program_version pv ON pv.entity_id = u.program_id WHERE u.id = p_entity_id
                UNION SELECT ou.organization_id FROM prg.program_unit u JOIN core.org_unit ou ON ou.id = u.org_unit_id WHERE u.id = p_entity_id
            ) s WHERE x IS NOT NULL;
            RETURN COALESCE(v_orgs, ARRAY[]::uuid[]);
        WHEN 'implementation_unit' THEN
            SELECT array_agg(DISTINCT x ORDER BY x) INTO v_orgs FROM (
                SELECT provenance_organization_id AS x FROM prg.implementation_unit WHERE id = p_entity_id
                UNION SELECT unnest(prv._implementation_base_orgs(iu.implementation_id)) FROM prg.implementation_unit iu WHERE iu.id = p_entity_id
                UNION SELECT ou.organization_id FROM prg.implementation_unit iu JOIN core.org_unit ou ON ou.id = iu.org_unit_id WHERE iu.id = p_entity_id
            ) s WHERE x IS NOT NULL;
            RETURN COALESCE(v_orgs, ARRAY[]::uuid[]);
        WHEN 'implementation_campus' THEN
            SELECT array_agg(DISTINCT x ORDER BY x) INTO v_orgs FROM (
                SELECT provenance_organization_id AS x FROM prg.implementation_campus WHERE id = p_entity_id
                UNION SELECT unnest(prv._implementation_base_orgs(ic.implementation_id)) FROM prg.implementation_campus ic WHERE ic.id = p_entity_id
                UNION SELECT unnest(prv.canonical_owner_orgs('campus', ic.campus_id)) FROM prg.implementation_campus ic WHERE ic.id = p_entity_id
            ) s WHERE x IS NOT NULL;
            RETURN COALESCE(v_orgs, ARRAY[]::uuid[]);
        WHEN 'implementation_participant' THEN
            SELECT array_agg(DISTINCT x ORDER BY x) INTO v_orgs FROM (
                SELECT provenance_organization_id AS x FROM prg.implementation_participant WHERE id = p_entity_id
                UNION SELECT organization_id FROM prg.implementation_participant WHERE id = p_entity_id
                UNION SELECT unnest(prv._implementation_base_orgs(ip.implementation_id)) FROM prg.implementation_participant ip WHERE ip.id = p_entity_id
            ) s WHERE x IS NOT NULL;
            RETURN COALESCE(v_orgs, ARRAY[]::uuid[]);
        WHEN 'program_relation' THEN
            SELECT array_agg(DISTINCT x ORDER BY x) INTO v_orgs FROM (
                SELECT organization_id AS x FROM prg.program_relation WHERE id = p_entity_id
                UNION SELECT po.organization_id FROM prg.program_relation r JOIN prg.program_owner po ON po.program_id IN (r.source_program_id, r.target_program_id) WHERE r.id = p_entity_id
                UNION SELECT pv.organization_id FROM prg.program_relation r JOIN prg.program_version pv ON pv.entity_id IN (r.source_program_id, r.target_program_id) WHERE r.id = p_entity_id
            ) s WHERE x IS NOT NULL;
            RETURN COALESCE(v_orgs, ARRAY[]::uuid[]);
        ELSE
            RAISE EXCEPTION USING MESSAGE = 'unknown_canonical_kind', DETAIL = p_kind, ERRCODE = '22023';
    END CASE;
END $$;

CREATE OR REPLACE FUNCTION prv.require_owner_action(
    p_token text, p_operation text, p_kind text, p_entity_id uuid,
    p_extra_orgs uuid[], p_module text, p_object_kind text, p_object_key text,
    p_release_key text, p_data_status text
) RETURNS uuid
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_orgs uuid[];
BEGIN
    v_orgs := prv.canonical_owner_orgs(p_kind, p_entity_id);
    IF v_orgs IS NULL OR cardinality(v_orgs) = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'missing_organization_scope', ERRCODE = '42501';
    END IF;
    IF p_extra_orgs IS NOT NULL THEN
        SELECT array_agg(DISTINCT x ORDER BY x) INTO v_orgs
          FROM (SELECT unnest(v_orgs || p_extra_orgs) AS x) s WHERE x IS NOT NULL;
    END IF;
    RETURN gov.authorize_joint(p_token, p_operation, v_orgs, p_module,
        p_object_kind, p_object_key, p_release_key, p_data_status);
END $$;

CREATE OR REPLACE FUNCTION pub.entry_entity_id(p_kind text, p_ref uuid) RETURNS uuid
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_id uuid;
BEGIN
    IF p_kind IN ('organization','external_organization','org_unit','campus','direction',
                  'education_standard','program','profile','implementation','taxonomy_version',
                  'taxonomy_category') THEN
        SELECT entity_id INTO v_id FROM prv.version_catalog WHERE kind = p_kind AND version_id = p_ref;
    ELSIF p_kind = 'joint_agreement' THEN
        SELECT entity_id INTO v_id FROM core.joint_agreement_version WHERE version_id = p_ref;
    ELSIF p_kind IN ('designation','org_relation','program_owner','program_unit',
                     'implementation_unit','implementation_campus','implementation_participant',
                     'program_relation','classifier_entry') THEN
        v_id := p_ref;
    END IF;
    IF v_id IS NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'canonical_entry_missing', ERRCODE = '23503';
    END IF;
    RETURN v_id;
END $$;

CREATE OR REPLACE FUNCTION pub.entry_owner_orgs(p_kind text, p_ref uuid) RETURNS uuid[]
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_entity uuid;
BEGIN
    v_entity := pub.entry_entity_id(p_kind, p_ref);
    IF p_kind = 'joint_agreement' THEN
        RETURN prv.canonical_owner_orgs('joint_agreement', v_entity);
    END IF;
    RETURN prv.canonical_owner_orgs(p_kind, v_entity);
END $$;
-- ============================================================
-- 4. Governance: grant scope, revocation lock keys, emit gate, lease
-- ============================================================
CREATE OR REPLACE FUNCTION gov._session_has_global_admin(p_token text, p_admin_org uuid)
RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    s record;
    g record;
    v_today date := (clock_timestamp() AT TIME ZONE 'UTC')::date;
BEGIN
    SELECT * INTO s FROM gov._resolve_session(p_token);
    FOR g IN
        SELECT * FROM gov.permission_grant pg
         WHERE pg.status = 'active' AND pg.permission_code = 'administer'
           AND pg.organization_scope_kind = 'unrestricted'
           AND ((pg.actor_id IS NOT NULL AND pg.actor_id = s.actor_id)
                OR (pg.role_code IS NOT NULL AND pg.role_code = ANY(s.roles)))
    LOOP
        IF (g.valid_from IS NULL AND NOT g.valid_from_open)
           OR (g.valid_to IS NULL AND NOT g.valid_to_open) THEN
            CONTINUE;
        END IF;
        IF g.valid_from IS NOT NULL AND v_today < g.valid_from THEN CONTINUE; END IF;
        IF g.valid_to IS NOT NULL AND v_today >= g.valid_to THEN CONTINUE; END IF;
        IF g.valid_from IS NOT NULL AND g.valid_to IS NOT NULL AND g.valid_from >= g.valid_to THEN CONTINUE; END IF;
        IF gov._scope_matches(g.organization_scope_kind, g.organization_scope_value, p_admin_org::text)
           AND gov._scope_matches(g.module_scope_kind, g.module_scope_value, 'access')
           AND gov._scope_matches(g.object_scope_kind, g.object_scope_value, 'grant:global')
           AND gov._scope_matches(g.operation_scope_kind, g.operation_scope_value, 'administer')
           AND gov._scope_matches(g.release_scope_kind, g.release_scope_value, 'not_applicable')
           AND gov._scope_matches(g.data_status_scope_kind, g.data_status_scope_value, 'canonical') THEN
            RETURN true;
        END IF;
    END LOOP;
    RETURN false;
END $$;

CREATE OR REPLACE FUNCTION gov._grant_epoch_sync() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    key text;
    v_old_org text;
    v_new_org text;
BEGIN
    IF TG_OP = 'INSERT' THEN
        RETURN NEW;
    END IF;
    -- Determine the exclusive lock domain of the affected grant.
    -- Explicit organization grants serialize on the organization key used by emit_gate;
    -- unrestricted/global/role grants serialize on the global key used by every emit_gate.
    IF OLD.role_code IS NOT NULL OR OLD.organization_scope_kind <> 'explicit' OR OLD.organization_scope_value IS NULL THEN
        key := 'global';
    ELSE
        key := 'org:' || OLD.organization_scope_value;
    END IF;
    IF TG_OP = 'UPDATE' THEN
        IF NEW.role_code IS NOT NULL OR NEW.organization_scope_kind <> 'explicit' OR NEW.organization_scope_value IS NULL THEN
            v_new_org := 'global';
        ELSE
            v_new_org := 'org:' || NEW.organization_scope_value;
        END IF;
    ELSE
        v_new_org := key;
    END IF;
    IF key = 'global' OR v_new_org = 'global' THEN
        PERFORM pg_advisory_xact_lock(hashtextextended('gov:access:global', 0));
    END IF;
    IF key <> 'global' THEN
        PERFORM pg_advisory_xact_lock(hashtextextended('gov:access:' || key, 0));
    END IF;
    IF v_new_org <> key AND v_new_org <> 'global' THEN
        PERFORM pg_advisory_xact_lock(hashtextextended('gov:access:' || v_new_org, 0));
    END IF;
    INSERT INTO gov.access_epoch(scope_key, epoch) VALUES (key, 1)
        ON CONFLICT (scope_key) DO UPDATE SET epoch = gov.access_epoch.epoch + 1, updated_at = clock_timestamp();
    IF v_new_org <> key THEN
        INSERT INTO gov.access_epoch(scope_key, epoch) VALUES (v_new_org, 1)
            ON CONFLICT (scope_key) DO UPDATE SET epoch = gov.access_epoch.epoch + 1, updated_at = clock_timestamp();
    END IF;
    INSERT INTO gov.access_epoch(scope_key, epoch) VALUES ('global', 1)
        ON CONFLICT (scope_key) DO UPDATE SET epoch = gov.access_epoch.epoch + 1, updated_at = clock_timestamp();
    RETURN COALESCE(NEW, OLD);
END $$;

CREATE OR REPLACE FUNCTION gov.create_grant(
    p_token text, p_admin_organization_id uuid,
    p_organization_scope text, p_module_scope text, p_object_scope text,
    p_operation_scope text, p_release_scope text, p_data_status_scope text,
    p_actor_id uuid, p_role_code text, p_permission_code text,
    p_valid_from date, p_valid_to date, p_valid_from_open boolean, p_valid_to_open boolean,
    p_decision_id uuid
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    actor uuid;
    org_kind text; org_val text;
    mod_kind text; mod_val text;
    obj_kind text; obj_val text;
    op_kind text; op_val text;
    rel_kind text; rel_val text;
    st_kind text; st_val text;
    grant_id uuid;
    v_decision gov.editorial_decision%ROWTYPE;
    v_target_org uuid;
BEGIN
    actor := gov.require_permission(p_token, 'administer', p_admin_organization_id, 'access',
        'grant', 'global', 'not_applicable', 'canonical');
    IF (p_actor_id IS NULL) = (p_role_code IS NULL) THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_grant_subject', ERRCODE = '23514';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM gov.permission WHERE code = p_permission_code) THEN
        RAISE EXCEPTION USING MESSAGE = 'unknown_permission', ERRCODE = '23503';
    END IF;
    SELECT * INTO v_decision FROM gov.editorial_decision WHERE id = p_decision_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'missing_decision', ERRCODE = '23503';
    END IF;
    IF v_decision.status <> 'effective' OR v_decision.organization_id <> p_admin_organization_id
       OR v_decision.decision_kind NOT IN ('accept', 'correct', 'other') THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_decision', ERRCODE = '23514';
    END IF;
    IF p_actor_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM gov.actor WHERE id = p_actor_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'actor_not_found', ERRCODE = '23503';
    END IF;
    IF p_role_code IS NOT NULL AND NOT EXISTS (SELECT 1 FROM gov.role WHERE code = p_role_code) THEN
        RAISE EXCEPTION USING MESSAGE = 'role_not_found', ERRCODE = '23503';
    END IF;
    SELECT kind, value INTO org_kind, org_val FROM gov.parse_scope_descriptor(p_organization_scope);
    SELECT kind, value INTO mod_kind, mod_val FROM gov.parse_scope_descriptor(p_module_scope);
    SELECT kind, value INTO obj_kind, obj_val FROM gov.parse_scope_descriptor(p_object_scope);
    SELECT kind, value INTO op_kind, op_val FROM gov.parse_scope_descriptor(p_operation_scope);
    SELECT kind, value INTO rel_kind, rel_val FROM gov.parse_scope_descriptor(p_release_scope);
    SELECT kind, value INTO st_kind, st_val FROM gov.parse_scope_descriptor(p_data_status_scope);
    IF org_kind = 'explicit' THEN
        IF org_val IS NULL OR org_val !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
           OR NOT EXISTS (SELECT 1 FROM core.organization WHERE id = org_val::uuid) THEN
            RAISE EXCEPTION USING MESSAGE = 'invalid_grant_scope', ERRCODE = '23514';
        END IF;
        v_target_org := org_val::uuid;
        IF v_target_org <> p_admin_organization_id THEN
            PERFORM gov.require_permission(p_token, 'administer', v_target_org, 'access',
                'grant', p_actor_id::text, 'not_applicable', 'canonical');
        END IF;
    ELSE
        IF NOT gov._session_has_global_admin(p_token, p_admin_organization_id) THEN
            RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'missing_global_admin', ERRCODE = '42501';
        END IF;
    END IF;
    IF p_role_code IS NOT NULL AND NOT gov._session_has_global_admin(p_token, p_admin_organization_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'missing_global_admin', ERRCODE = '42501';
    END IF;
    INSERT INTO gov.permission_grant(
        actor_id, role_code, permission_code,
        organization_scope_kind, organization_scope_value,
        module_scope_kind, module_scope_value,
        object_scope_kind, object_scope_value,
        operation_scope_kind, operation_scope_value,
        release_scope_kind, release_scope_value,
        data_status_scope_kind, data_status_scope_value,
        valid_from, valid_to, valid_from_open, valid_to_open,
        granted_by, decision_id)
    VALUES (p_actor_id, p_role_code, p_permission_code,
        org_kind, org_val, mod_kind, mod_val, obj_kind, obj_val,
        op_kind, op_val, rel_kind, rel_val, st_kind, st_val,
        p_valid_from, p_valid_to, COALESCE(p_valid_from_open, false), COALESCE(p_valid_to_open, false),
        actor, p_decision_id)
    RETURNING id INTO grant_id;
    RETURN grant_id;
END $$;

CREATE OR REPLACE FUNCTION gov.revoke_grant(
    p_token text, p_admin_organization_id uuid, p_grant_id uuid, p_reason text
) RETURNS bigint
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    actor uuid;
    g gov.permission_grant%ROWTYPE;
    scope_key text;
    v_target_org uuid;
BEGIN
    actor := gov.require_permission(p_token, 'administer', p_admin_organization_id, 'access',
        'grant', p_grant_id::text, 'not_applicable', 'canonical');
    IF p_reason IS NULL OR btrim(p_reason) = '' THEN
        RAISE EXCEPTION USING MESSAGE = 'missing_reason', ERRCODE = '23514';
    END IF;
    SELECT * INTO g FROM gov.permission_grant WHERE id = p_grant_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'grant_not_found', ERRCODE = '23503';
    END IF;
    IF g.organization_scope_kind = 'explicit' AND g.organization_scope_value IS NOT NULL
       AND g.organization_scope_value ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
        v_target_org := g.organization_scope_value::uuid;
        IF v_target_org <> p_admin_organization_id THEN
            PERFORM gov.require_permission(p_token, 'administer', v_target_org, 'access',
                'grant', p_grant_id::text, 'not_applicable', 'canonical');
        END IF;
        IF g.role_code IS NOT NULL AND NOT gov._session_has_global_admin(p_token, p_admin_organization_id) THEN
            RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'missing_global_admin', ERRCODE = '42501';
        END IF;
    ELSE
        IF NOT gov._session_has_global_admin(p_token, p_admin_organization_id) THEN
            RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'missing_global_admin', ERRCODE = '42501';
        END IF;
    END IF;
    IF g.role_code IS NOT NULL OR g.organization_scope_kind <> 'explicit' OR g.organization_scope_value IS NULL THEN
        scope_key := 'global';
    ELSE
        scope_key := 'org:' || g.organization_scope_value;
    END IF;
    PERFORM pg_advisory_xact_lock(hashtextextended('gov:access:' || scope_key, 0));
    IF g.status = 'revoked' THEN
        RETURN gov.ensure_global_epoch();
    END IF;
    UPDATE gov.permission_grant
       SET status = 'revoked', revoked_at = clock_timestamp(), revoked_by = actor, revoke_reason = p_reason
     WHERE id = p_grant_id;
    INSERT INTO gov.access_audit(actor_id, operation, organization_id, module, object_ref, allowed, reason)
        VALUES (actor, 'revoke_grant', p_admin_organization_id, 'access', p_grant_id::text, true, p_reason);
    RETURN gov.ensure_global_epoch();
END $$;

CREATE OR REPLACE FUNCTION gov.capture_lease(p_token text, p_organization_id uuid) RETURNS bigint
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    s record;
    epoch bigint;
    v_today date := (clock_timestamp() AT TIME ZONE 'UTC')::date;
    v_has_org_grant boolean;
BEGIN
    IF p_organization_id IS NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'emit_denied_access', DETAIL = 'missing_organization_scope', ERRCODE = '42501';
    END IF;
    SELECT * INTO s FROM gov._resolve_session(p_token);
    epoch := gov.ensure_global_epoch();
    IF s.authorization_version <> epoch THEN
        RAISE EXCEPTION USING MESSAGE = 'emit_denied_stale_epoch', ERRCODE = '42501';
    END IF;
    SELECT EXISTS (
        SELECT 1 FROM gov.permission_grant pg
         WHERE pg.status = 'active'
           AND ((pg.actor_id IS NOT NULL AND pg.actor_id = s.actor_id)
                OR (pg.role_code IS NOT NULL AND pg.role_code = ANY(s.roles)))
           AND NOT (pg.valid_from IS NULL AND NOT pg.valid_from_open)
           AND NOT (pg.valid_to IS NULL AND NOT pg.valid_to_open)
           AND (pg.valid_from IS NULL OR v_today >= pg.valid_from)
           AND (pg.valid_to IS NULL OR (pg.valid_to_open AND pg.valid_to IS NULL) OR v_today < pg.valid_to)
           AND NOT (pg.valid_to IS NOT NULL AND pg.valid_from IS NOT NULL AND pg.valid_from >= pg.valid_to)
           AND gov._scope_matches(pg.organization_scope_kind, pg.organization_scope_value, p_organization_id::text)
    ) INTO v_has_org_grant;
    IF NOT v_has_org_grant THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'missing_organization_scope', ERRCODE = '42501';
    END IF;
    RETURN epoch;
END $$;

CREATE OR REPLACE FUNCTION gov.emit_gate(
    p_token text, p_lease_epoch bigint, p_operation text, p_org_id uuid, p_module text,
    p_object_kind text, p_object_key text, p_release_key text, p_data_status text
) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    s record;
    epoch bigint;
    reason text;
    v_orgs uuid[];
    v_org uuid;
    v_is_release boolean := false;
    v_release_id uuid;
BEGIN
    IF current_setting('transaction_isolation') <> 'read committed' THEN
        RAISE EXCEPTION USING MESSAGE = 'emit_denied_isolation', ERRCODE = '25001';
    END IF;
    IF p_org_id IS NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'emit_denied_access', DETAIL = 'missing_organization_scope', ERRCODE = '42501';
    END IF;
    PERFORM pg_advisory_xact_lock_shared(hashtextextended('gov:access:global', 0));
    PERFORM pg_advisory_xact_lock_shared(hashtextextended('gov:access:org:' || p_org_id::text, 0));
    SELECT * INTO s FROM gov._resolve_session(p_token);
    epoch := gov.ensure_global_epoch();
    IF p_lease_epoch IS NULL OR p_lease_epoch <> epoch OR s.authorization_version <> epoch THEN
        RAISE EXCEPTION USING MESSAGE = 'emit_denied_stale_epoch', ERRCODE = '42501';
    END IF;
    IF p_module = 'publication' AND p_object_kind = 'release' AND p_object_key IS NOT NULL
       AND p_object_key ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
        v_release_id := p_object_key::uuid;
        IF EXISTS (SELECT 1 FROM pub.release WHERE id = v_release_id) THEN
            v_is_release := true;
            v_orgs := pub.release_required_orgs(v_release_id);
            IF v_orgs IS NULL OR cardinality(v_orgs) = 0 THEN
                RAISE EXCEPTION USING MESSAGE = 'emit_denied_access', DETAIL = 'missing_organization_scope', ERRCODE = '42501';
            END IF;
            FOREACH v_org IN ARRAY v_orgs LOOP
                reason := gov._access_reason(p_token, p_operation, v_org, p_module,
                    p_object_kind, p_object_key, p_release_key, p_data_status);
                IF reason IS NOT NULL THEN
                    IF reason = 'grant_revoked' THEN
                        RAISE EXCEPTION USING MESSAGE = 'emit_denied_revoked', DETAIL = reason, ERRCODE = '42501';
                    END IF;
                    RAISE EXCEPTION USING MESSAGE = 'emit_denied_access', DETAIL = reason, ERRCODE = '42501';
                END IF;
            END LOOP;
            RETURN true;
        END IF;
    END IF;
    reason := gov._access_reason(p_token, p_operation, p_org_id, p_module,
        p_object_kind, p_object_key, p_release_key, p_data_status);
    IF reason IS NOT NULL THEN
        IF reason = 'grant_revoked' THEN
            RAISE EXCEPTION USING MESSAGE = 'emit_denied_revoked', DETAIL = reason, ERRCODE = '42501';
        END IF;
        RAISE EXCEPTION USING MESSAGE = 'emit_denied_access', DETAIL = reason, ERRCODE = '42501';
    END IF;
    RETURN true;
END $$;

-- ============================================================
-- 5. Provenance chain organization scope and guest/claim validation
-- ============================================================
CREATE OR REPLACE FUNCTION prv.claim_guard() RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    ptype text;
    applicable text[];
    nonnull_count int;
    v_obs prv.observation%ROWTYPE;
    v_sup prv.claim%ROWTYPE;
BEGIN
    IF NEW.organization_id IS NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'missing_organization_scope', ERRCODE = '23514';
    END IF;
    SELECT value_type, applicable_kinds INTO ptype, applicable FROM prv.predicate WHERE code = NEW.predicate;
    IF ptype IS NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'unknown_predicate', ERRCODE = '23503';
    END IF;
    IF NOT (NEW.subject_kind = ANY(applicable)) THEN
        RAISE EXCEPTION USING MESSAGE = 'predicate_scope_mismatch', ERRCODE = '23514';
    END IF;
    nonnull_count := (NEW.value_text IS NOT NULL)::int + (NEW.value_number IS NOT NULL)::int
                   + (NEW.value_boolean IS NOT NULL)::int + (NEW.value_date IS NOT NULL)::int
                   + (NEW.value_json IS NOT NULL)::int;
    IF NEW.epistemic_status = 'known' THEN
        IF nonnull_count <> 1 THEN
            RAISE EXCEPTION USING MESSAGE = 'value_type_mismatch', ERRCODE = '23514';
        END IF;
        IF NOT ((ptype = 'text' AND NEW.value_text IS NOT NULL)
             OR (ptype = 'number' AND NEW.value_number IS NOT NULL)
             OR (ptype = 'boolean' AND NEW.value_boolean IS NOT NULL)
             OR (ptype = 'date' AND NEW.value_date IS NOT NULL)
             OR (ptype = 'json' AND NEW.value_json IS NOT NULL)) THEN
            RAISE EXCEPTION USING MESSAGE = 'value_type_mismatch', ERRCODE = '23514';
        END IF;
    ELSE
        IF nonnull_count <> 0 THEN
            RAISE EXCEPTION USING MESSAGE = 'uncertain_value_forbidden', ERRCODE = '23514';
        END IF;
    END IF;
    IF NEW.observation_id IS NOT NULL THEN
        SELECT * INTO v_obs FROM prv.observation WHERE id = NEW.observation_id;
        IF NOT FOUND THEN
            RAISE EXCEPTION USING MESSAGE = 'observation_not_found', ERRCODE = '23503';
        END IF;
        IF v_obs.organization_id IS DISTINCT FROM NEW.organization_id THEN
            RAISE EXCEPTION USING MESSAGE = 'scope_mismatch', DETAIL = 'observation organization differs from claim scope', ERRCODE = '23514';
        END IF;
        IF v_obs.extraction_status <> 'ok' THEN
            RAISE EXCEPTION USING MESSAGE = 'observation_not_accepted', ERRCODE = '23514';
        END IF;
    END IF;
    IF NEW.supersedes_id IS NOT NULL THEN
        SELECT * INTO v_sup FROM prv.claim WHERE id = NEW.supersedes_id AND subject_kind = NEW.subject_kind
            AND subject_id = NEW.subject_id AND predicate = NEW.predicate;
        IF NOT FOUND THEN
            RAISE EXCEPTION USING MESSAGE = 'invalid_supersedes', ERRCODE = '23514';
        END IF;
        IF v_sup.organization_id IS NOT NULL AND v_sup.organization_id <> NEW.organization_id THEN
            RAISE EXCEPTION USING MESSAGE = 'scope_mismatch', ERRCODE = '23514';
        END IF;
    END IF;
    RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION prv.register_source(
    p_token text, p_organization_id uuid, p_source_key text, p_name text,
    p_source_type text, p_authority_level text,
    p_publisher_kind text DEFAULT 'unknown', p_publisher_id uuid DEFAULT NULL
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    existing prv.source%ROWTYPE;
    new_id uuid;
BEGIN
    PERFORM gov.require_permission(p_token, 'ingest', p_organization_id, 'ingestion',
        'source', p_source_key, 'not_applicable', 'raw');
    IF p_source_key IS NULL OR btrim(p_source_key) = '' OR p_name IS NULL OR btrim(p_name) = '' THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_source', ERRCODE = '23514';
    END IF;
    SELECT * INTO existing FROM prv.source WHERE source_key = p_source_key;
    IF FOUND THEN
        IF existing.organization_id IS NOT NULL AND existing.organization_id <> p_organization_id THEN
            RAISE EXCEPTION USING MESSAGE = 'scope_mismatch', DETAIL = 'source belongs to another organization', ERRCODE = '23514';
        END IF;
        IF existing.name IS DISTINCT FROM p_name
           OR existing.source_type IS DISTINCT FROM p_source_type
           OR existing.authority_level IS DISTINCT FROM p_authority_level
           OR existing.publisher_kind IS DISTINCT FROM COALESCE(p_publisher_kind, 'unknown')
           OR existing.publisher_id IS DISTINCT FROM p_publisher_id THEN
            RAISE EXCEPTION USING MESSAGE = 'source_conflict', ERRCODE = '23514';
        END IF;
        RETURN existing.id;
    END IF;
    INSERT INTO prv.source(source_key, name, source_type, publisher_kind, publisher_id, authority_level, organization_id)
    VALUES (p_source_key, p_name, p_source_type, COALESCE(p_publisher_kind, 'unknown'), p_publisher_id,
            p_authority_level, p_organization_id)
    RETURNING id INTO new_id;
    RETURN new_id;
END $$;

CREATE OR REPLACE FUNCTION prv.ingest_artifact(
    p_token text, p_organization_id uuid, p_source_id uuid,
    p_requested_url text, p_final_url text, p_fetched_at timestamptz,
    p_content_type text, p_payload bytea, p_storage_status text, p_artifact_kind text
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    existing prv.source_artifact%ROWTYPE;
    new_id uuid;
    digest char(64);
    v_source prv.source%ROWTYPE;
BEGIN
    PERFORM gov.require_permission(p_token, 'ingest', p_organization_id, 'ingestion',
        'artifact', p_source_id::text, 'not_applicable', 'raw');
    SELECT * INTO v_source FROM prv.source WHERE id = p_source_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'source_not_found', ERRCODE = '23503';
    END IF;
    IF v_source.organization_id IS DISTINCT FROM p_organization_id THEN
        RAISE EXCEPTION USING MESSAGE = 'scope_mismatch', DETAIL = 'source belongs to another organization', ERRCODE = '23514';
    END IF;
    IF p_storage_status = 'stored' AND p_payload IS NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'missing_payload', ERRCODE = '23514';
    END IF;
    IF p_payload IS NOT NULL THEN
        digest := encode(sha256(p_payload), 'hex');
        SELECT * INTO existing FROM prv.source_artifact
         WHERE source_id = p_source_id AND artifact_kind IS NOT DISTINCT FROM p_artifact_kind
           AND sha256 = digest;
        IF FOUND THEN
            RETURN existing.id;
        END IF;
    END IF;
    INSERT INTO prv.source_artifact(source_id, requested_url, final_url, fetched_at, content_type,
        payload, storage_status, artifact_kind, organization_id)
    VALUES (p_source_id, p_requested_url, p_final_url, p_fetched_at, p_content_type,
        p_payload, p_storage_status, p_artifact_kind, p_organization_id)
    RETURNING id INTO new_id;
    RETURN new_id;
END $$;

CREATE OR REPLACE FUNCTION prv.register_document_edition(
    p_token text, p_organization_id uuid, p_artifact_id uuid,
    p_issuer_kind text, p_issuer_id uuid, p_title text, p_document_type text,
    p_document_number text, p_series text, p_language text,
    p_edition_label text, p_publication_date date DEFAULT NULL
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    art prv.source_artifact%ROWTYPE;
    doc_id uuid;
    ed_id uuid;
    existing_ed prv.document_edition%ROWTYPE;
BEGIN
    PERFORM gov.require_permission(p_token, 'ingest', p_organization_id, 'ingestion',
        'document_edition', p_artifact_id::text, 'not_applicable', 'raw');
    SELECT * INTO art FROM prv.source_artifact WHERE id = p_artifact_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'artifact_not_found', ERRCODE = '23503';
    END IF;
    IF art.organization_id IS DISTINCT FROM p_organization_id THEN
        RAISE EXCEPTION USING MESSAGE = 'scope_mismatch', DETAIL = 'artifact belongs to another organization', ERRCODE = '23514';
    END IF;
    IF art.sha256 IS NULL OR art.storage_status <> 'stored' THEN
        RAISE EXCEPTION USING MESSAGE = 'artifact_payload_missing', ERRCODE = '23514';
    END IF;
    SELECT id INTO doc_id FROM prv.document
     WHERE issuer_kind = p_issuer_kind
       AND issuer_id IS NOT DISTINCT FROM p_issuer_id
       AND title = p_title AND document_type = p_document_type
       AND document_number IS NOT DISTINCT FROM p_document_number
       AND series IS NOT DISTINCT FROM p_series
       AND language IS NOT DISTINCT FROM p_language
       AND organization_id IS NOT DISTINCT FROM p_organization_id;
    IF doc_id IS NULL THEN
        INSERT INTO prv.document(issuer_kind, issuer_id, title, document_number, series, document_type,
            language, organization_id)
        VALUES (p_issuer_kind, p_issuer_id, p_title, p_document_number, p_series, p_document_type,
            p_language, p_organization_id)
        RETURNING id INTO doc_id;
    END IF;
    SELECT * INTO existing_ed FROM prv.document_edition
     WHERE document_id = doc_id AND edition_label IS NOT DISTINCT FROM p_edition_label;
    IF FOUND THEN
        IF existing_ed.content_digest IS DISTINCT FROM art.sha256 THEN
            RAISE EXCEPTION USING MESSAGE = 'edition_conflict', ERRCODE = '23514';
        END IF;
        RETURN existing_ed.id;
    END IF;
    INSERT INTO prv.document_edition(document_id, edition_label, publication_date, content_digest,
        status, organization_id)
    VALUES (doc_id, p_edition_label, p_publication_date, art.sha256, 'active', p_organization_id)
    RETURNING id INTO ed_id;
    INSERT INTO prv.edition_artifact(edition_id, artifact_id, role) VALUES (ed_id, p_artifact_id, 'source_copy');
    RETURN ed_id;
END $$;

CREATE OR REPLACE FUNCTION prv.record_observation(
    p_token text, p_organization_id uuid, p_artifact_id uuid, p_edition_id uuid,
    p_locator_type text, p_locator_value text, p_raw_value text,
    p_dataset_name text, p_extraction_method text, p_observed_at timestamptz,
    p_extraction_status text, p_epistemic_status text DEFAULT 'known',
    p_adapter_version text DEFAULT NULL, p_availability_status text DEFAULT 'available'
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    frag_id uuid;
    obs_id uuid;
    digest char(64);
    existing_obs prv.observation%ROWTYPE;
    v_art prv.source_artifact%ROWTYPE;
    v_ed prv.document_edition%ROWTYPE;
BEGIN
    PERFORM gov.require_permission(p_token, 'ingest', p_organization_id, 'ingestion',
        'observation', p_dataset_name, 'not_applicable', 'raw');
    IF p_observed_at IS NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'missing_observed_at', ERRCODE = '22023';
    END IF;
    SELECT * INTO v_art FROM prv.source_artifact WHERE id = p_artifact_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'artifact_not_found', ERRCODE = '23503';
    END IF;
    IF v_art.organization_id IS DISTINCT FROM p_organization_id THEN
        RAISE EXCEPTION USING MESSAGE = 'scope_mismatch', DETAIL = 'artifact belongs to another organization', ERRCODE = '23514';
    END IF;
    SELECT * INTO v_ed FROM prv.document_edition WHERE id = p_edition_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'edition_not_found', ERRCODE = '23503';
    END IF;
    IF v_ed.organization_id IS DISTINCT FROM p_organization_id THEN
        RAISE EXCEPTION USING MESSAGE = 'scope_mismatch', DETAIL = 'edition belongs to another organization', ERRCODE = '23514';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM prv.edition_artifact ea
                   WHERE ea.edition_id = p_edition_id AND ea.artifact_id = p_artifact_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'edition_artifact_mismatch', ERRCODE = '23514';
    END IF;
    digest := CASE WHEN p_raw_value IS NULL THEN NULL ELSE encode(sha256(convert_to(p_raw_value,'UTF8')), 'hex') END;
    SELECT id INTO frag_id FROM prv.document_fragment
     WHERE edition_id = p_edition_id AND artifact_id = p_artifact_id
       AND locator_type = p_locator_type AND locator_value = p_locator_value
       AND fragment_digest IS NOT DISTINCT FROM digest
       AND organization_id IS NOT DISTINCT FROM p_organization_id;
    IF frag_id IS NULL THEN
        INSERT INTO prv.document_fragment(edition_id, artifact_id, locator_type, locator_value,
            quoted_text, fragment_digest, availability_status, organization_id)
        VALUES (p_edition_id, p_artifact_id, p_locator_type, p_locator_value,
            p_raw_value, digest, COALESCE(p_availability_status, 'available'), p_organization_id)
        RETURNING id INTO frag_id;
    END IF;
    SELECT * INTO existing_obs FROM prv.observation
     WHERE artifact_id = p_artifact_id AND fragment_id = frag_id
       AND dataset_name = p_dataset_name AND extraction_method = p_extraction_method
       AND observed_at = p_observed_at AND extraction_status = p_extraction_status
       AND epistemic_status = COALESCE(p_epistemic_status, 'known')
       AND raw_value_digest IS NOT DISTINCT FROM digest;
    IF FOUND THEN
        RETURN existing_obs.id;
    END IF;
    INSERT INTO prv.observation(artifact_id, fragment_id, dataset_name, extraction_method,
        observed_at, raw_value, extraction_status, epistemic_status, adapter_version, organization_id)
    VALUES (p_artifact_id, frag_id, p_dataset_name, p_extraction_method,
        p_observed_at, p_raw_value, p_extraction_status, COALESCE(p_epistemic_status, 'known'),
        p_adapter_version, p_organization_id)
    RETURNING id INTO obs_id;
    RETURN obs_id;
END $$;

CREATE OR REPLACE FUNCTION prv.record_claim(
    p_token text, p_organization_id uuid, p_subject_kind text, p_subject_id uuid,
    p_predicate text, p_value_text text, p_value_number numeric, p_value_boolean boolean,
    p_value_date date, p_value_json jsonb, p_epistemic_status text,
    p_observation_id uuid, p_version text,
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_supersedes_id uuid DEFAULT NULL, p_asserted_at timestamptz DEFAULT NULL
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    claim_id uuid;
    v_orgs uuid[];
    v_obs prv.observation%ROWTYPE;
BEGIN
    PERFORM gov.require_permission(p_token, 'ingest', p_organization_id, 'ingestion',
        'claim', p_predicate, 'not_applicable', 'raw');
    IF NOT EXISTS (SELECT 1 FROM idn.identity WHERE entity_kind = p_subject_kind AND entity_id = p_subject_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'subject_not_found', ERRCODE = '23503';
    END IF;
    v_orgs := prv.canonical_owner_orgs(p_subject_kind, p_subject_id);
    IF v_orgs IS NULL OR cardinality(v_orgs) = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'missing_organization_scope', ERRCODE = '42501';
    END IF;
    PERFORM gov.authorize_joint(p_token, 'ingest', v_orgs, 'ingestion',
        'claim', p_predicate, 'not_applicable', 'raw');
    IF NOT (p_organization_id = ANY(v_orgs)) THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'claim_organization_not_owner', ERRCODE = '42501';
    END IF;
    IF p_observation_id IS NOT NULL THEN
        SELECT * INTO v_obs FROM prv.observation WHERE id = p_observation_id;
        IF NOT FOUND THEN
            RAISE EXCEPTION USING MESSAGE = 'observation_not_found', ERRCODE = '23503';
        END IF;
        IF v_obs.organization_id IS DISTINCT FROM p_organization_id THEN
            RAISE EXCEPTION USING MESSAGE = 'scope_mismatch', DETAIL = 'observation belongs to another organization', ERRCODE = '23514';
        END IF;
        IF v_obs.extraction_status <> 'ok' THEN
            RAISE EXCEPTION USING MESSAGE = 'observation_not_accepted', ERRCODE = '23514';
        END IF;
    END IF;
    INSERT INTO prv.claim(subject_kind, subject_id, predicate,
        value_text, value_number, value_boolean, value_date, value_json,
        epistemic_status, observation_id, version, valid_from, valid_to,
        valid_from_open, valid_to_open, supersedes_id, asserted_at, organization_id)
    VALUES (p_subject_kind, p_subject_id, p_predicate,
        p_value_text, p_value_number, p_value_boolean, p_value_date, p_value_json,
        COALESCE(p_epistemic_status, 'known'), p_observation_id, p_version,
        p_valid_from, p_valid_to, COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        p_supersedes_id, p_asserted_at, p_organization_id)
    RETURNING id INTO claim_id;
    INSERT INTO prv.claim_scope(claim_id, scope_kind, scope_id)
    VALUES (claim_id, 'organization', p_organization_id)
    ON CONFLICT DO NOTHING;
    RETURN claim_id;
END $$;

CREATE OR REPLACE FUNCTION prv.link_evidence(
    p_token text, p_organization_id uuid, p_claim_id uuid,
    p_observation_id uuid, p_fragment_id uuid, p_evidence_role text,
    p_strength text DEFAULT 'unknown', p_quoted_text text DEFAULT NULL,
    p_availability_status text DEFAULT 'available'
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    link_id uuid;
    v_claim prv.claim%ROWTYPE;
    v_obs prv.observation%ROWTYPE;
    v_frag prv.document_fragment%ROWTYPE;
BEGIN
    PERFORM gov.require_permission(p_token, 'ingest', p_organization_id, 'ingestion',
        'evidence_link', p_claim_id::text, 'not_applicable', 'raw');
    SELECT * INTO v_claim FROM prv.claim WHERE id = p_claim_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'claim_not_found', ERRCODE = '23503';
    END IF;
    IF v_claim.organization_id IS DISTINCT FROM p_organization_id THEN
        RAISE EXCEPTION USING MESSAGE = 'scope_mismatch', DETAIL = 'claim belongs to another organization', ERRCODE = '23514';
    END IF;
    IF p_observation_id IS NOT NULL THEN
        SELECT * INTO v_obs FROM prv.observation WHERE id = p_observation_id;
        IF NOT FOUND THEN
            RAISE EXCEPTION USING MESSAGE = 'observation_not_found', ERRCODE = '23503';
        END IF;
        IF v_obs.organization_id IS DISTINCT FROM p_organization_id THEN
            RAISE EXCEPTION USING MESSAGE = 'scope_mismatch', DETAIL = 'observation belongs to another organization', ERRCODE = '23514';
        END IF;
    END IF;
    IF p_fragment_id IS NOT NULL THEN
        SELECT * INTO v_frag FROM prv.document_fragment WHERE id = p_fragment_id;
        IF NOT FOUND THEN
            RAISE EXCEPTION USING MESSAGE = 'fragment_not_found', ERRCODE = '23503';
        END IF;
        IF v_frag.organization_id IS DISTINCT FROM p_organization_id THEN
            RAISE EXCEPTION USING MESSAGE = 'scope_mismatch', DETAIL = 'fragment belongs to another organization', ERRCODE = '23514';
        END IF;
    END IF;
    INSERT INTO prv.evidence_link(claim_id, observation_id, fragment_id, evidence_role,
        strength, quoted_text, availability_status, organization_id)
    VALUES (p_claim_id, p_observation_id, p_fragment_id, p_evidence_role,
        p_strength, p_quoted_text, COALESCE(p_availability_status,'available'), p_organization_id)
    RETURNING id INTO link_id;
    RETURN link_id;
END $$;

CREATE OR REPLACE FUNCTION prv.require_provenance(
    p_observation_id uuid, p_decision_id uuid, p_organization_id uuid, p_recorded_at timestamptz
) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    obs prv.observation%ROWTYPE;
    dec gov.editorial_decision%ROWTYPE;
    v_art prv.source_artifact%ROWTYPE;
    v_src prv.source%ROWTYPE;
BEGIN
    IF p_observation_id IS NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'missing_basis', DETAIL = 'observation_id is required', ERRCODE = '23514';
    END IF;
    IF p_decision_id IS NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'missing_decision', ERRCODE = '23514';
    END IF;
    SELECT * INTO obs FROM prv.observation WHERE id = p_observation_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'observation_not_found', ERRCODE = '23503';
    END IF;
    IF obs.extraction_status <> 'ok' THEN
        RAISE EXCEPTION USING MESSAGE = 'observation_not_accepted', ERRCODE = '23514';
    END IF;
    SELECT * INTO dec FROM gov.editorial_decision WHERE id = p_decision_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'missing_decision', ERRCODE = '23503';
    END IF;
    IF dec.status <> 'effective' THEN
        RAISE EXCEPTION USING MESSAGE = 'decision_not_effective', ERRCODE = '23514';
    END IF;
    IF dec.organization_id <> p_organization_id THEN
        RAISE EXCEPTION USING MESSAGE = 'decision_scope_mismatch', ERRCODE = '23514';
    END IF;
    IF dec.decision_kind NOT IN ('accept','correct','other','publish','rename','recode','resolve') THEN
        RAISE EXCEPTION USING MESSAGE = 'decision_kind_not_allowed', DETAIL = dec.decision_kind, ERRCODE = '23514';
    END IF;
    IF obs.organization_id IS DISTINCT FROM p_organization_id THEN
        RAISE EXCEPTION USING MESSAGE = 'scope_mismatch', DETAIL = 'observation organization differs from canonical organization', ERRCODE = '23514';
    END IF;
    SELECT * INTO v_art FROM prv.source_artifact WHERE id = obs.artifact_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'provenance_chain_broken', ERRCODE = '23503';
    END IF;
    IF v_art.organization_id IS NOT NULL AND v_art.organization_id <> p_organization_id THEN
        RAISE EXCEPTION USING MESSAGE = 'scope_mismatch', DETAIL = 'artifact organization differs from canonical organization', ERRCODE = '23514';
    END IF;
    SELECT * INTO v_src FROM prv.source WHERE id = v_art.source_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'provenance_chain_broken', ERRCODE = '23503';
    END IF;
    IF v_src.organization_id IS NOT NULL AND v_src.organization_id <> p_organization_id THEN
        RAISE EXCEPTION USING MESSAGE = 'scope_mismatch', DETAIL = 'source organization differs from canonical organization', ERRCODE = '23514';
    END IF;
    SELECT * INTO dec FROM gov.editorial_decision WHERE id = p_decision_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'missing_decision', ERRCODE = '23503';
    END IF;
    IF dec.status <> 'effective' THEN
        RAISE EXCEPTION USING MESSAGE = 'decision_not_effective', ERRCODE = '23514';
    END IF;
    IF dec.organization_id <> p_organization_id THEN
        RAISE EXCEPTION USING MESSAGE = 'decision_scope_mismatch', ERRCODE = '23514';
    END IF;
    IF dec.decision_kind NOT IN ('accept','correct','other','publish','rename','recode','resolve') THEN
        RAISE EXCEPTION USING MESSAGE = 'decision_kind_not_allowed', DETAIL = dec.decision_kind, ERRCODE = '23514';
    END IF;
    IF p_recorded_at IS NULL OR p_recorded_at < obs.observed_at OR p_recorded_at < obs.recorded_at THEN
        RAISE EXCEPTION USING MESSAGE = 'temporal_order_violation', ERRCODE = '23514';
    END IF;
    IF p_recorded_at < dec.decided_at OR p_recorded_at < dec.recorded_at THEN
        RAISE EXCEPTION USING MESSAGE = 'temporal_order_violation', ERRCODE = '23514';
    END IF;
END $$;

CREATE OR REPLACE FUNCTION idn.external_identifier_guard() RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_obs prv.observation%ROWTYPE;
    v_identity idn.identity%ROWTYPE;
BEGIN
    IF NEW.valid_from_open AND NEW.valid_from IS NOT NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'open_with_value', ERRCODE = '23514';
    END IF;
    IF NEW.valid_to_open AND NEW.valid_to IS NOT NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'open_with_value', ERRCODE = '23514';
    END IF;
    IF NEW.valid_from IS NOT NULL AND NEW.valid_to IS NOT NULL AND NEW.valid_from > NEW.valid_to THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_interval', ERRCODE = '23514';
    END IF;
    SELECT * INTO v_obs FROM prv.observation WHERE id = NEW.observation_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'observation_not_found', ERRCODE = '23503';
    END IF;
    IF v_obs.organization_id IS DISTINCT FROM NEW.organization_id THEN
        RAISE EXCEPTION USING MESSAGE = 'scope_mismatch', DETAIL = 'observation organization differs from external identifier organization', ERRCODE = '23514';
    END IF;
    IF v_obs.extraction_status <> 'ok' THEN
        RAISE EXCEPTION USING MESSAGE = 'observation_not_accepted', ERRCODE = '23514';
    END IF;
    IF NEW.recorded_at < v_obs.observed_at THEN
        RAISE EXCEPTION USING MESSAGE = 'temporal_order_violation', ERRCODE = '23514';
    END IF;
    SELECT * INTO v_identity FROM idn.identity
     WHERE entity_kind = NEW.subject_kind AND entity_id = NEW.subject_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'entity_not_found', ERRCODE = '23503';
    END IF;
    IF v_identity.status <> 'active' THEN
        RAISE EXCEPTION USING MESSAGE = 'subject_merged', ERRCODE = '23514';
    END IF;
    IF NEW.resolution_decision_id IS NOT NULL THEN
        IF NOT EXISTS (SELECT 1 FROM gov.editorial_decision d
                       WHERE d.id = NEW.resolution_decision_id AND d.status = 'effective'
                         AND d.organization_id = NEW.organization_id
                         AND d.decision_kind IN ('resolve','other','correct','accept','recode')) THEN
            RAISE EXCEPTION USING MESSAGE = 'invalid_overlap_decision', ERRCODE = '23503';
        END IF;
    END IF;
    RETURN NEW;
END $$;



-- ============================================================
-- 6. Identity operations: scope authorization, split/recode, unmerge effective_at
-- ============================================================
CREATE OR REPLACE FUNCTION idn.register_external_identifier(
    p_token text, p_organization_id uuid, p_scheme text, p_issuer text,
    p_publisher_kind text, p_publisher_id uuid, p_organization_scope_id uuid,
    p_entity_type text, p_value text, p_subject_kind text, p_subject_id uuid,
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_verification_status text DEFAULT 'unverified',
    p_observation_id uuid DEFAULT NULL,
    p_resolution_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'idn.register_external_identifier:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_lock_key text;
    v_existing idn.external_identifier%ROWTYPE;
    v_found_existing boolean := false;
    v_exact_id uuid;
    v_any_overlap boolean := false;
    v_any_unknown boolean := false;
    v_any_diff_subject boolean := false;
    v_any_same_subject boolean := false;
    v_outcome text;
    v_resolution text;
    v_verification text := p_verification_status;
    v_new_id uuid;
    v_result jsonb;
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'external_identifier', p_scheme || ':' || p_value, 'not_applicable', 'canonical');
    IF p_organization_scope_id IS NULL OR NOT EXISTS (SELECT 1 FROM core.organization WHERE id = p_organization_scope_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'organization_scope_not_found', ERRCODE = '23503';
    END IF;
    IF p_organization_scope_id <> p_organization_id THEN
        PERFORM gov.require_permission(p_token, 'edit', p_organization_scope_id, 'academic',
            'external_identifier', p_scheme || ':' || p_value, 'not_applicable', 'canonical');
    END IF;
    IF p_scheme IS NULL OR p_issuer IS NULL OR p_value IS NULL OR p_entity_type IS NULL
       OR p_subject_kind IS NULL OR p_entity_type <> p_subject_kind THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_external_identifier_scope', ERRCODE = '23514';
    END IF;
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object(
            'org', p_organization_id, 'scheme', p_scheme, 'issuer', p_issuer,
            'pub_kind', p_publisher_kind, 'pub_id', p_publisher_id,
            'org_scope', p_organization_scope_id, 'etype', p_entity_type, 'value', p_value,
            'sk', p_subject_kind, 'sid', p_subject_id, 'vf', p_valid_from, 'vt', p_valid_to,
            'vfo', p_valid_from_open, 'vto', p_valid_to_open, 'ver', p_verification_status,
            'obs', p_observation_id, 'decision', p_resolution_decision_id, 'rec', p_recorded_at,
            'dec_org', p_organization_id));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    v_lock_key := 'idn:ext:' || md5(concat_ws(chr(1), p_scheme, p_issuer, p_publisher_kind,
        COALESCE(p_publisher_id::text,''), p_organization_scope_id::text, p_entity_type, p_value));
    PERFORM pg_advisory_xact_lock(hashtextextended(v_lock_key, 0));
    IF idn.period_unknown(p_valid_from, p_valid_to, p_valid_from_open, p_valid_to_open) THEN
        v_any_unknown := true;
    END IF;
    FOR v_existing IN
        SELECT * FROM idn.external_identifier e
         WHERE e.scheme = p_scheme AND e.issuer = p_issuer
           AND e.publisher_kind = p_publisher_kind
           AND e.publisher_id IS NOT DISTINCT FROM p_publisher_id
           AND e.organization_scope_id = p_organization_scope_id
           AND e.entity_type = p_entity_type AND e.value = p_value
           AND e.retracted_at IS NULL
         ORDER BY e.recorded_at, e.id
    LOOP
        v_found_existing := true;
        IF v_existing.subject_kind = p_subject_kind AND v_existing.subject_id = p_subject_id
           AND v_existing.valid_from IS NOT DISTINCT FROM p_valid_from
           AND v_existing.valid_to IS NOT DISTINCT FROM p_valid_to
           AND v_existing.valid_from_open = p_valid_from_open
           AND v_existing.valid_to_open = p_valid_to_open THEN
            v_exact_id := v_existing.id;
        ELSIF idn.period_unknown(p_valid_from, p_valid_to, p_valid_from_open, p_valid_to_open)
              OR idn.period_unknown(v_existing.valid_from, v_existing.valid_to, v_existing.valid_from_open, v_existing.valid_to_open) THEN
            v_any_unknown := true;
        ELSIF idn.period_disjoint(p_valid_from, p_valid_to, p_valid_from_open, p_valid_to_open,
                                  v_existing.valid_from, v_existing.valid_to, v_existing.valid_from_open, v_existing.valid_to_open) THEN
            IF v_existing.subject_kind = p_subject_kind AND v_existing.subject_id = p_subject_id THEN
                v_any_same_subject := true;
            ELSE
                v_any_diff_subject := true;
            END IF;
        ELSE
            v_any_overlap := true;
        END IF;
    END LOOP;
    IF v_exact_id IS NOT NULL THEN
        v_result := jsonb_build_object('id', v_exact_id, 'outcome', 'idempotent_duplicate');
        IF p_idempotency_key IS NOT NULL THEN
            PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
        END IF;
        RETURN v_result;
    END IF;
    IF v_any_overlap THEN
        IF p_resolution_decision_id IS NULL THEN
            RAISE EXCEPTION USING MESSAGE = CASE WHEN v_any_diff_subject AND NOT v_any_same_subject
                THEN 'overlap_different_entity_conflict' ELSE 'overlap_conflict' END,
                ERRCODE = '23514';
        END IF;
        IF NOT EXISTS (SELECT 1 FROM gov.editorial_decision d
                       WHERE d.id = p_resolution_decision_id AND d.status = 'effective'
                         AND d.organization_id = p_organization_id
                         AND d.decision_kind IN ('resolve','other','correct','accept')) THEN
            RAISE EXCEPTION USING MESSAGE = 'invalid_overlap_decision', ERRCODE = '23503';
        END IF;
        v_outcome := 'editorial_overlap_allowed';
        v_resolution := 'editorial_overlap_allowed';
    ELSIF v_any_unknown THEN
        v_outcome := 'review_required_unknown_period';
        v_resolution := 'review_required_unknown_period';
        v_verification := 'unverified';
    ELSIF NOT v_found_existing THEN
        v_outcome := 'new_scope';
        v_resolution := 'new_scope';
    ELSIF v_any_diff_subject THEN
        v_outcome := 'reuse_after_period';
        v_resolution := 'reuse_after_period';
    ELSIF v_any_same_subject THEN
        v_outcome := 'disjoint_new';
        v_resolution := 'disjoint_new';
    ELSE
        v_outcome := 'new_scope';
        v_resolution := 'new_scope';
    END IF;
    INSERT INTO idn.external_identifier(
        organization_id, scheme, issuer, publisher_kind, publisher_id, organization_scope_id,
        entity_type, value, subject_kind, subject_id, valid_from, valid_to,
        valid_from_open, valid_to_open, verification_status, resolution_kind,
        resolution_decision_id, observation_id, recorded_at)
    VALUES (p_organization_id, p_scheme, p_issuer, p_publisher_kind, p_publisher_id,
        p_organization_scope_id, p_entity_type, p_value, p_subject_kind, p_subject_id,
        p_valid_from, p_valid_to, COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        v_verification, v_resolution,
        CASE WHEN v_resolution = 'editorial_overlap_allowed' THEN p_resolution_decision_id ELSE NULL END,
        p_observation_id, COALESCE(p_recorded_at, clock_timestamp()))
    RETURNING id INTO v_new_id;
    v_result := jsonb_build_object('id', v_new_id, 'outcome', v_outcome);
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;

CREATE OR REPLACE FUNCTION idn.recode_external_identifier(
    p_token text, p_organization_id uuid, p_identifier_id uuid, p_new_value text,
    p_decision_id uuid, p_observation_id uuid, p_idempotency_key text DEFAULT NULL,
    p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'idn.recode_external_identifier:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_old idn.external_identifier%ROWTYPE;
    v_existing idn.external_identifier%ROWTYPE;
    v_change uuid;
    v_new_id uuid;
    v_actor uuid;
    v_result jsonb;
    v_before jsonb;
    v_after jsonb;
    v_resolution text := 'new_scope';
    v_verification text;
    v_any_disjoint boolean := false;
    v_any_unknown boolean := false;
    v_any_overlap boolean := false;
    v_any_same boolean := false;
BEGIN
    v_actor := gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'external_identifier', p_identifier_id::text, 'not_applicable', 'canonical');
    IF NOT EXISTS (SELECT 1 FROM gov.editorial_decision d
                   WHERE d.id = p_decision_id AND d.organization_id = p_organization_id
                     AND d.decision_kind = 'recode' AND d.status = 'effective') THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_recode_decision', ERRCODE = '23503';
    END IF;
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'id', p_identifier_id,
            'value', p_new_value, 'dec', p_decision_id, 'obs', p_observation_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    PERFORM pg_advisory_xact_lock(hashtextextended('idn:identity:mutation', 0));
    SELECT * INTO v_old FROM idn.external_identifier WHERE id = p_identifier_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'external_identifier_not_found', ERRCODE = '23503';
    END IF;
    IF v_old.organization_id <> p_organization_id THEN
        RAISE EXCEPTION USING MESSAGE = 'scope_mismatch', ERRCODE = '23514';
    END IF;
    IF v_old.organization_scope_id <> p_organization_id THEN
        PERFORM gov.require_permission(p_token, 'edit', v_old.organization_scope_id, 'academic',
            'external_identifier', p_identifier_id::text, 'not_applicable', 'canonical');
    END IF;
    IF v_old.retracted_at IS NOT NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'external_identifier_retracted', ERRCODE = '23514';
    END IF;
    IF p_new_value IS NULL OR btrim(p_new_value) = '' THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_external_identifier_scope', ERRCODE = '23514';
    END IF;
    IF idn.period_unknown(v_old.valid_from, v_old.valid_to, v_old.valid_from_open, v_old.valid_to_open) THEN
        v_any_unknown := true;
    END IF;
    FOR v_existing IN
        SELECT * FROM idn.external_identifier e
         WHERE e.scheme = v_old.scheme AND e.issuer = v_old.issuer
           AND e.publisher_kind = v_old.publisher_kind
           AND e.publisher_id IS NOT DISTINCT FROM v_old.publisher_id
           AND e.organization_scope_id = v_old.organization_scope_id
           AND e.entity_type = v_old.entity_type AND e.value = p_new_value
           AND e.retracted_at IS NULL AND e.id <> v_old.id
    LOOP
        IF v_existing.subject_kind = v_old.subject_kind AND v_existing.subject_id = v_old.subject_id
           AND v_existing.valid_from IS NOT DISTINCT FROM v_old.valid_from
           AND v_existing.valid_to IS NOT DISTINCT FROM v_old.valid_to THEN
            RAISE EXCEPTION USING MESSAGE = 'external_identifier_conflict', ERRCODE = '23514';
        ELSIF idn.period_unknown(v_existing.valid_from, v_existing.valid_to,
                                 v_existing.valid_from_open, v_existing.valid_to_open) THEN
            v_any_unknown := true;
        ELSIF idn.period_disjoint(v_old.valid_from, v_old.valid_to, v_old.valid_from_open, v_old.valid_to_open,
                                  v_existing.valid_from, v_existing.valid_to, v_existing.valid_from_open, v_existing.valid_to_open) THEN
            v_any_disjoint := true;
            IF v_existing.subject_kind = v_old.subject_kind AND v_existing.subject_id = v_old.subject_id THEN
                v_any_same := true;
            END IF;
        ELSE
            v_any_overlap := true;
        END IF;
    END LOOP;
    IF v_any_overlap THEN
        RAISE EXCEPTION USING MESSAGE = 'overlap_conflict', ERRCODE = '23514';
    END IF;
    v_verification := v_old.verification_status;
    IF v_any_unknown THEN
        v_resolution := 'review_required_unknown_period';
        v_verification := 'unverified';
    ELSIF v_any_disjoint AND NOT v_any_same THEN
        v_resolution := 'reuse_after_period';
    ELSIF v_any_disjoint AND v_any_same THEN
        v_resolution := 'disjoint_new';
    ELSE
        v_resolution := 'new_scope';
    END IF;
    v_before := to_jsonb(v_old);
    INSERT INTO idn.external_identifier(
        organization_id, scheme, issuer, publisher_kind, publisher_id, organization_scope_id,
        entity_type, value, subject_kind, subject_id, valid_from, valid_to,
        valid_from_open, valid_to_open, verification_status, resolution_kind,
        resolution_decision_id, supersedes_id, observation_id, recorded_at)
    VALUES (v_old.organization_id, v_old.scheme, v_old.issuer, v_old.publisher_kind,
        v_old.publisher_id, v_old.organization_scope_id, v_old.entity_type, p_new_value,
        v_old.subject_kind, v_old.subject_id, v_old.valid_from, v_old.valid_to,
        v_old.valid_from_open, v_old.valid_to_open, v_verification, v_resolution,
        NULL, v_old.id, p_observation_id, COALESCE(p_recorded_at, clock_timestamp()))
    RETURNING id INTO v_new_id;
    SELECT to_jsonb(e) INTO v_after FROM idn.external_identifier e WHERE e.id = v_new_id;
    INSERT INTO idn.identity_change(organization_id, change_kind, effective_at, decision_id,
        before_snapshot, after_snapshot, before_digest, after_digest, status, actor_id)
    VALUES (p_organization_id, 'recode', clock_timestamp(), p_decision_id,
        v_before, v_after, '0', '0', 'applied', v_actor)
    RETURNING id INTO v_change;
    INSERT INTO idn.identity_change_source(change_id, entity_kind, entity_id)
    VALUES (v_change, v_old.subject_kind, v_old.subject_id);
    INSERT INTO idn.identity_change_target(change_id, entity_kind, entity_id)
    VALUES (v_change, v_old.subject_kind, v_old.subject_id);
    v_result := jsonb_build_object('change_id', v_change, 'identifier_id', v_new_id,
        'subject_kind', v_old.subject_kind, 'subject_id', v_old.subject_id,
        'resolution_kind', v_resolution);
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
    v_actor := gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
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
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id,
            'sk', p_source_kind, 'sid', p_source_id, 'tk', p_target_kind, 'tid', p_target_id,
            'dec', p_decision_id, 'eff', p_effective_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    v_src_orgs := prv.canonical_owner_orgs(p_source_kind, p_source_id);
    v_tgt_orgs := prv.canonical_owner_orgs(p_target_kind, p_target_id);
    IF v_src_orgs IS NULL OR cardinality(v_src_orgs) = 0 OR v_tgt_orgs IS NULL OR cardinality(v_tgt_orgs) = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'entity_not_found', ERRCODE = '23503';
    END IF;
    SELECT array_agg(DISTINCT x ORDER BY x) INTO v_orgs
      FROM unnest(v_src_orgs || v_tgt_orgs || ARRAY[p_organization_id]) x
     WHERE x IS NOT NULL;
    IF NOT (p_organization_id = ANY(v_src_orgs) OR p_organization_id = ANY(v_tgt_orgs)) THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'merge_organization_not_owner', ERRCODE = '42501';
    END IF;
    PERFORM gov.authorize_joint(p_token, 'edit', v_orgs, 'academic',
        'identity', p_source_kind || ':' || p_source_id::text, 'not_applicable', 'canonical');
    PERFORM pg_advisory_xact_lock(hashtextextended('idn:identity:mutation', 0));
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
    v_orgs uuid[];
BEGIN
    v_actor := gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'identity', p_merge_change_id::text, 'not_applicable', 'canonical');
    IF NOT EXISTS (SELECT 1 FROM gov.editorial_decision d
                   WHERE d.id = p_decision_id AND d.organization_id = p_organization_id
                     AND d.decision_kind = 'unmerge' AND d.status = 'effective') THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_unmerge_decision', ERRCODE = '23503';
    END IF;
    IF p_effective_at IS NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'missing_effective_at', ERRCODE = '22023';
    END IF;
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id,
            'merge', p_merge_change_id, 'dec', p_decision_id, 'eff', p_effective_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    PERFORM pg_advisory_xact_lock(hashtextextended('idn:identity:mutation', 0));
    SELECT * INTO v_change FROM idn.identity_change
     WHERE id = p_merge_change_id AND organization_id = p_organization_id FOR UPDATE;
    IF NOT FOUND OR v_change.change_kind <> 'merge' OR v_change.status <> 'applied' THEN
        RAISE EXCEPTION USING MESSAGE = 'unmerge_without_merge', ERRCODE = '23514';
    END IF;
    SELECT entity_kind, entity_id INTO v_source_kind, v_source_id
      FROM idn.identity_change_source WHERE change_id = p_merge_change_id LIMIT 1;
    SELECT entity_kind, entity_id INTO v_target_kind, v_target_id
      FROM idn.identity_change_target WHERE change_id = p_merge_change_id LIMIT 1;
    IF v_source_id IS NULL OR v_target_id IS NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'unmerge_without_merge', ERRCODE = '23514';
    END IF;
    SELECT array_agg(DISTINCT x ORDER BY x) INTO v_orgs FROM (
        SELECT unnest(COALESCE(prv.canonical_owner_orgs(v_source_kind, v_source_id), ARRAY[]::uuid[])) AS x
        UNION
        SELECT unnest(COALESCE(prv.canonical_owner_orgs(v_target_kind, v_target_id), ARRAY[]::uuid[]))
        UNION
        SELECT p_organization_id
    ) s WHERE x IS NOT NULL;
    PERFORM gov.authorize_joint(p_token, 'edit', v_orgs, 'academic',
        'identity', p_merge_change_id::text, 'not_applicable', 'canonical');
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
    IF p_effective_at < v_redirect.valid_from THEN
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
    v_target_orgs uuid[];
BEGIN
    v_actor := gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'identity', p_source_kind || ':' || p_source_id::text, 'not_applicable', 'canonical');
    IF NOT EXISTS (SELECT 1 FROM gov.editorial_decision d
                   WHERE d.id = p_decision_id AND d.organization_id = p_organization_id
                     AND d.decision_kind = 'split' AND d.status = 'effective') THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_split_decision', ERRCODE = '23503';
    END IF;
    IF p_effective_at IS NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'missing_effective_at', ERRCODE = '22023';
    END IF;
    IF p_target_ids IS NULL OR cardinality(p_target_ids) < 2 THEN
        RAISE EXCEPTION USING MESSAGE = 'split_requires_multiple_targets', ERRCODE = '23514';
    END IF;
    IF p_source_id = ANY(p_target_ids) THEN
        RAISE EXCEPTION USING MESSAGE = 'split_self_target', ERRCODE = '23514';
    END IF;
    SELECT count(DISTINCT x) INTO v_targets FROM unnest(p_target_ids) x;
    IF v_targets <> cardinality(p_target_ids) THEN
        RAISE EXCEPTION USING MESSAGE = 'split_duplicate_targets', ERRCODE = '23514';
    END IF;
    v_orgs := prv.canonical_owner_orgs(p_source_kind, p_source_id);
    IF v_orgs IS NULL OR cardinality(v_orgs) = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'entity_not_found', ERRCODE = '23503';
    END IF;
    IF NOT (p_organization_id = ANY(v_orgs)) THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'split_organization_not_owner', ERRCODE = '42501';
    END IF;
    FOREACH v_target IN ARRAY p_target_ids LOOP
        v_target_orgs := prv.canonical_owner_orgs(p_source_kind, v_target);
        IF v_target_orgs IS NOT NULL AND cardinality(v_target_orgs) > 0 THEN
            SELECT array_agg(DISTINCT x ORDER BY x) INTO v_orgs
              FROM unnest(v_orgs || v_target_orgs) x WHERE x IS NOT NULL;
        END IF;
    END LOOP;
    PERFORM gov.authorize_joint(p_token, 'edit', v_orgs, 'academic',
        'identity', p_source_kind || ':' || p_source_id::text, 'not_applicable', 'canonical');
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id,
            'sk', p_source_kind, 'sid', p_source_id, 'targets', p_target_ids,
            'dec', p_decision_id, 'eff', p_effective_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    PERFORM pg_advisory_xact_lock(hashtextextended('idn:identity:mutation', 0));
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
    FOREACH v_target IN ARRAY p_target_ids LOOP
        IF EXISTS (SELECT 1 FROM idn.identity
                   WHERE entity_kind = p_source_kind AND entity_id = v_target AND status <> 'active') THEN
            RAISE EXCEPTION USING MESSAGE = 'target_not_active', ERRCODE = '23514';
        END IF;
        IF NOT EXISTS (SELECT 1 FROM idn.identity
                       WHERE entity_kind = p_source_kind AND entity_id = v_target) THEN
            INSERT INTO idn.identity(entity_kind, entity_id, status)
            VALUES (p_source_kind, v_target, 'active');
        END IF;
    END LOOP;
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

CREATE OR REPLACE FUNCTION idn.rename_entity(
    p_token text, p_organization_id uuid, p_subject_kind text, p_subject_id uuid,
    p_designation_value text, p_designation_kind text, p_language text,
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_supersedes_id uuid DEFAULT NULL,
    p_decision_id uuid DEFAULT NULL, p_observation_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'idn.rename_entity:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_actor uuid;
    v_designation uuid;
    v_change uuid;
    v_before jsonb;
    v_after jsonb;
    v_result jsonb;
    v_subject idn.identity%ROWTYPE;
    v_orgs uuid[];
BEGIN
    v_actor := gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'identity', p_subject_kind || ':' || p_subject_id::text, 'not_applicable', 'canonical');
    IF NOT EXISTS (SELECT 1 FROM gov.editorial_decision d
                   WHERE d.id = p_decision_id AND d.organization_id = p_organization_id
                     AND d.decision_kind = 'rename' AND d.status = 'effective') THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_rename_decision', ERRCODE = '23503';
    END IF;
    v_orgs := prv.canonical_owner_orgs(p_subject_kind, p_subject_id);
    IF v_orgs IS NULL OR cardinality(v_orgs) = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'entity_not_found', ERRCODE = '23503';
    END IF;
    IF NOT (p_organization_id = ANY(v_orgs)) THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'rename_organization_not_owner', ERRCODE = '42501';
    END IF;
    PERFORM gov.authorize_joint(p_token, 'edit', v_orgs, 'academic',
        'identity', p_subject_kind || ':' || p_subject_id::text, 'not_applicable', 'canonical');
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id,
            'sk', p_subject_kind, 'sid', p_subject_id, 'value', p_designation_value,
            'kind', p_designation_kind, 'lang', p_language, 'vf', p_valid_from, 'vt', p_valid_to,
            'vfo', p_valid_from_open, 'vto', p_valid_to_open, 'sup', p_supersedes_id,
            'dec', p_decision_id, 'obs', p_observation_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    SELECT * INTO v_subject FROM idn.identity
     WHERE entity_kind = p_subject_kind AND entity_id = p_subject_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'entity_not_found', ERRCODE = '23503';
    END IF;
    IF p_idempotency_key IS NOT NULL THEN
        v_designation := prv.deterministic_uuid(v_scope, p_idempotency_key || ':designation');
    ELSE
        v_designation := gen_random_uuid();
    END IF;
    v_before := jsonb_build_object('identity', idn._identity_json(p_subject_kind, p_subject_id));
    INSERT INTO core.entity_designation(id, organization_id, subject_kind, subject_id,
        designation_value, designation_kind, language, valid_from, valid_to,
        valid_from_open, valid_to_open, status, supersedes_id, observation_id, decision_id, recorded_at)
    VALUES (v_designation, p_organization_id, p_subject_kind, p_subject_id, p_designation_value,
        p_designation_kind, p_language, p_valid_from, p_valid_to,
        COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false), 'active',
        p_supersedes_id, p_observation_id, p_decision_id, COALESCE(p_recorded_at, clock_timestamp()));
    v_after := jsonb_build_object('identity', idn._identity_json(p_subject_kind, p_subject_id),
        'designation_id', v_designation, 'designation_value', p_designation_value);
    INSERT INTO idn.identity_change(organization_id, change_kind, effective_at, decision_id,
        before_snapshot, after_snapshot, before_digest, after_digest, status, actor_id)
    VALUES (p_organization_id, 'rename', clock_timestamp(), p_decision_id,
        v_before, v_after, '0', '0', 'applied', v_actor)
    RETURNING id INTO v_change;
    INSERT INTO idn.identity_change_source(change_id, entity_kind, entity_id)
    VALUES (v_change, p_subject_kind, p_subject_id);
    INSERT INTO idn.identity_change_target(change_id, entity_kind, entity_id)
    VALUES (v_change, p_subject_kind, p_subject_id);
    v_result := jsonb_build_object('change_id', v_change, 'designation_id', v_designation,
        'subject_kind', p_subject_kind, 'subject_id', p_subject_id);
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;

CREATE OR REPLACE FUNCTION prg.rename_program(
    p_token text, p_organization_id uuid, p_program_id uuid, p_new_name text,
    p_decision_id uuid, p_observation_id uuid,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'prg.rename_program:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_actor uuid;
    v_prev prg.program_version%ROWTYPE;
    v_version uuid;
    v_designation uuid;
    v_change uuid;
    v_before jsonb;
    v_after jsonb;
    v_recorded timestamptz := COALESCE(p_recorded_at, clock_timestamp());
    v_result jsonb;
    v_direction uuid;
    v_orgs uuid[];
BEGIN
    v_actor := gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'program', p_program_id::text, 'not_applicable', 'canonical');
    IF NOT EXISTS (SELECT 1 FROM gov.editorial_decision d
                   WHERE d.id = p_decision_id AND d.organization_id = p_organization_id
                     AND d.decision_kind = 'rename' AND d.status = 'effective') THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_rename_decision', ERRCODE = '23503';
    END IF;
    v_orgs := prv.canonical_owner_orgs('program', p_program_id);
    IF v_orgs IS NULL OR cardinality(v_orgs) = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'program_not_found', ERRCODE = '23503';
    END IF;
    IF NOT (p_organization_id = ANY(v_orgs)) THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'rename_organization_not_owner', ERRCODE = '42501';
    END IF;
    PERFORM gov.authorize_joint(p_token, 'edit', v_orgs, 'academic',
        'program', p_program_id::text, 'not_applicable', 'canonical');
    SELECT p.direction_id INTO v_direction FROM prg.program p WHERE p.id = p_program_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'program_not_found', ERRCODE = '23503';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM prg.direction WHERE id = v_direction AND organization_id = p_organization_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'direction_scope_mismatch', ERRCODE = '23514';
    END IF;
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id,
            'program', p_program_id, 'name', p_new_name, 'dec', p_decision_id,
            'obs', p_observation_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    SELECT * INTO v_prev FROM prg.program_version WHERE entity_id = p_program_id
     ORDER BY recorded_at DESC, version_id DESC LIMIT 1;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'program_version_not_found', ERRCODE = '23503';
    END IF;
    v_version := CASE WHEN p_idempotency_key IS NOT NULL THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':version') ELSE gen_random_uuid() END;
    v_designation := CASE WHEN p_idempotency_key IS NOT NULL THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':designation') ELSE gen_random_uuid() END;
    v_before := jsonb_build_object('program', to_jsonb(v_prev));
    INSERT INTO prg.program_version(version_id, entity_id, organization_id, name, program_kind, status,
        first_admission_year, description, supersedes_version_id, recorded_at,
        observation_id, decision_id)
    VALUES (v_version, p_program_id, p_organization_id, p_new_name, v_prev.program_kind, v_prev.status,
        v_prev.first_admission_year, v_prev.description, v_prev.version_id, v_recorded,
        p_observation_id, p_decision_id);
    INSERT INTO core.entity_designation(id, organization_id, subject_kind, subject_id,
        designation_value, designation_kind, language, status, observation_id, decision_id, recorded_at)
    VALUES (v_designation, p_organization_id, 'program', p_program_id, p_new_name, 'official', 'ru', 'active',
        p_observation_id, p_decision_id, v_recorded);
    SELECT to_jsonb(v) INTO v_after FROM prg.program_version v WHERE v.version_id = v_version;
    v_after := jsonb_build_object('program', v_after, 'designation_id', v_designation);
    INSERT INTO idn.identity_change(organization_id, change_kind, effective_at, decision_id,
        before_snapshot, after_snapshot, before_digest, after_digest, status, actor_id)
    VALUES (p_organization_id, 'rename', v_recorded, p_decision_id,
        v_before, v_after, '0', '0', 'applied', v_actor)
    RETURNING id INTO v_change;
    INSERT INTO idn.identity_change_source(change_id, entity_kind, entity_id)
    VALUES (v_change, 'program', p_program_id);
    INSERT INTO idn.identity_change_target(change_id, entity_kind, entity_id)
    VALUES (v_change, 'program', p_program_id);
    v_result := jsonb_build_object('entity_id', p_program_id, 'version_id', v_version,
        'designation_id', v_designation, 'change_id', v_change);
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;


-- ============================================================
-- 7. Organizational core: ownership checks, deterministic IDs, global cycle locks
-- ============================================================
CREATE OR REPLACE FUNCTION core._assert_no_admin_cycle(
    p_organization_id uuid, p_from uuid, p_to uuid,
    p_from_date date, p_to_date date, p_from_open boolean, p_to_open boolean
) RETURNS void
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_new_span daterange;
    v_cycle boolean;
BEGIN
    IF p_to IS NULL THEN
        RETURN;
    END IF;
    IF p_from = p_to THEN
        RAISE EXCEPTION USING MESSAGE = 'self_loop', ERRCODE = '23514';
    END IF;
    v_new_span := core._period_span(p_from_date, p_to_date, p_from_open, p_to_open);
    WITH RECURSIVE edges(from_id, to_id, span) AS (
        SELECT r.from_id, r.to_id,
               core._period_span(r.valid_from, r.valid_to, r.valid_from_open, r.valid_to_open)
          FROM core.org_relation r
         WHERE r.relation_kind = 'administrative_subordination'
           AND r.retracted_at IS NULL
           AND r.to_id IS NOT NULL
    ), walk(current_id, span, visited) AS (
        SELECT p_to, v_new_span, ARRAY[p_to]
        UNION ALL
        SELECT e.to_id, w.span * e.span, w.visited || e.to_id
          FROM walk w
          JOIN edges e ON e.from_id = w.current_id
         WHERE NOT isempty(w.span * e.span)
           AND (e.to_id = p_from OR NOT e.to_id = ANY(w.visited))
    )
    SELECT EXISTS (
        SELECT 1 FROM walk WHERE current_id = p_from AND NOT isempty(span)
    ) INTO v_cycle;
    IF v_cycle THEN
        RAISE EXCEPTION USING MESSAGE = 'administrative_cycle', ERRCODE = '23514';
    END IF;
END $$;

CREATE OR REPLACE FUNCTION core.org_relation_insert_guard() RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    IF NEW.relation_kind = 'administrative_subordination' AND NEW.to_id IS NOT NULL AND NEW.from_id = NEW.to_id THEN
        RAISE EXCEPTION USING MESSAGE = 'self_loop', ERRCODE = '23514';
    END IF;
    IF NEW.relation_kind = 'administrative_subordination' THEN
        PERFORM pg_advisory_xact_lock(hashtextextended('core:org_relations:global', 0));
        IF NEW.to_id IS NOT NULL THEN
            PERFORM core._assert_no_admin_cycle(NEW.organization_id, NEW.from_id, NEW.to_id,
                NEW.valid_from, NEW.valid_to, NEW.valid_from_open, NEW.valid_to_open);
        END IF;
    END IF;
    IF NEW.supersedes_id IS NOT NULL THEN
        IF NOT EXISTS (SELECT 1 FROM core.org_relation
                       WHERE id = NEW.supersedes_id
                         AND relation_kind = NEW.relation_kind
                         AND from_kind = NEW.from_kind AND from_id = NEW.from_id) THEN
            RAISE EXCEPTION USING MESSAGE = 'invalid_supersedes', ERRCODE = '23514';
        END IF;
    END IF;
    RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION core.create_organization(
    p_token text, p_organization_id uuid, p_official_name text, p_organization_kind text,
    p_legal_form text, p_official_site text, p_status text,
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'core.create_organization:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_version uuid;
    v_result jsonb;
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'organization', p_organization_id::text, 'not_applicable', 'canonical');
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object(
            'org', p_organization_id, 'name', p_official_name, 'kind', p_organization_kind,
            'legal_form', p_legal_form, 'site', p_official_site, 'status', p_status,
            'vf', p_valid_from, 'vt', p_valid_to, 'vfo', p_valid_from_open, 'vto', p_valid_to_open,
            'obs', p_observation_id, 'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    v_version := CASE WHEN p_idempotency_key IS NOT NULL
        THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':version')
        ELSE gen_random_uuid() END;
    INSERT INTO core.organization(id) VALUES (p_organization_id);
    INSERT INTO idn.identity(entity_kind, entity_id, status) VALUES ('organization', p_organization_id, 'active');
    INSERT INTO core.organization_version(version_id, entity_id, organization_id, official_name,
        organization_kind, legal_form, official_site, status, valid_from, valid_to,
        valid_from_open, valid_to_open, recorded_at, observation_id, decision_id)
    VALUES (v_version, p_organization_id, p_organization_id, p_official_name, p_organization_kind,
        p_legal_form, p_official_site, p_status, p_valid_from, p_valid_to,
        COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        COALESCE(p_recorded_at, clock_timestamp()), p_observation_id, p_decision_id);
    v_result := jsonb_build_object('entity_id', p_organization_id, 'version_id', v_version);
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;

CREATE OR REPLACE FUNCTION core.add_organization_version(
    p_token text, p_organization_id uuid, p_entity_id uuid, p_official_name text,
    p_organization_kind text, p_legal_form text, p_official_site text, p_status text,
    p_valid_from date, p_valid_to date, p_valid_from_open boolean, p_valid_to_open boolean,
    p_supersedes_version_id uuid, p_observation_id uuid, p_decision_id uuid,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'core.add_organization_version:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_version uuid;
    v_result jsonb;
BEGIN
    PERFORM prv.require_owner_action(p_token, 'edit', 'organization', p_entity_id,
        ARRAY[p_organization_id], 'academic', 'organization', p_entity_id::text, 'not_applicable', 'canonical');
    IF p_organization_id <> p_entity_id THEN
        RAISE EXCEPTION USING MESSAGE = 'organization_scope_mismatch', ERRCODE = '23514';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM core.organization WHERE id = p_entity_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'entity_not_found', ERRCODE = '23503';
    END IF;
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object(
            'entity', p_entity_id, 'name', p_official_name, 'kind', p_organization_kind,
            'legal_form', p_legal_form, 'site', p_official_site, 'status', p_status,
            'vf', p_valid_from, 'vt', p_valid_to, 'vfo', p_valid_from_open, 'vto', p_valid_to_open,
            'sup', p_supersedes_version_id, 'obs', p_observation_id, 'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    v_version := CASE WHEN p_idempotency_key IS NOT NULL
        THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':version')
        ELSE gen_random_uuid() END;
    INSERT INTO core.organization_version(version_id, entity_id, organization_id, official_name,
        organization_kind, legal_form, official_site, status, valid_from, valid_to,
        valid_from_open, valid_to_open, supersedes_version_id, recorded_at, observation_id, decision_id)
    VALUES (v_version, p_entity_id, p_organization_id, p_official_name, p_organization_kind,
        p_legal_form, p_official_site, p_status, p_valid_from, p_valid_to,
        COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        p_supersedes_version_id, COALESCE(p_recorded_at, clock_timestamp()), p_observation_id, p_decision_id);
    v_result := jsonb_build_object('entity_id', p_entity_id, 'version_id', v_version);
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;

CREATE OR REPLACE FUNCTION core.create_external_organization(
    p_token text, p_organization_id uuid, p_legal_name text, p_inn text, p_kpp text, p_ogrn text,
    p_organization_role text[], p_status text,
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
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
    v_entity := CASE WHEN p_idempotency_key IS NOT NULL
        THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':entity')
        ELSE gen_random_uuid() END;
    v_version := CASE WHEN p_idempotency_key IS NOT NULL
        THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':version')
        ELSE gen_random_uuid() END;
    INSERT INTO core.external_organization(id, organization_id) VALUES (v_entity, p_organization_id);
    INSERT INTO idn.identity(entity_kind, entity_id, status) VALUES ('external_organization', v_entity, 'active');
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

CREATE OR REPLACE FUNCTION core.add_external_organization_version(
    p_token text, p_organization_id uuid, p_entity_id uuid, p_legal_name text,
    p_inn text, p_kpp text, p_ogrn text, p_organization_role text[], p_status text,
    p_valid_from date, p_valid_to date, p_valid_from_open boolean, p_valid_to_open boolean,
    p_supersedes_version_id uuid, p_observation_id uuid, p_decision_id uuid,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'core.add_external_organization_version:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_version uuid;
    v_result jsonb;
    v_owner_orgs uuid[];
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'external_organization', p_entity_id::text, 'not_applicable', 'canonical');
    v_owner_orgs := prv.canonical_owner_orgs('external_organization', p_entity_id);
    IF v_owner_orgs IS NULL OR cardinality(v_owner_orgs) = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'entity_not_found', ERRCODE = '23503';
    END IF;
    IF NOT (p_organization_id = ANY(v_owner_orgs)) THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'organization_not_owner', ERRCODE = '42501';
    END IF;
    PERFORM gov.authorize_joint(p_token, 'edit', v_owner_orgs, 'academic',
        'external_organization', p_entity_id::text, 'not_applicable', 'canonical');
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('entity', p_entity_id, 'org', p_organization_id,
            'name', p_legal_name, 'inn', p_inn, 'kpp', p_kpp, 'ogrn', p_ogrn,
            'roles', p_organization_role, 'status', p_status, 'vf', p_valid_from, 'vt', p_valid_to,
            'vfo', p_valid_from_open, 'vto', p_valid_to_open, 'sup', p_supersedes_version_id,
            'obs', p_observation_id, 'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    v_version := CASE WHEN p_idempotency_key IS NOT NULL
        THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':version')
        ELSE gen_random_uuid() END;
    INSERT INTO core.external_organization_version(version_id, entity_id, organization_id, legal_name, inn, kpp, ogrn,
        organization_role, status, valid_from, valid_to, valid_from_open, valid_to_open,
        supersedes_version_id, recorded_at, observation_id, decision_id)
    VALUES (v_version, p_entity_id, p_organization_id, p_legal_name, p_inn, p_kpp, p_ogrn,
        p_organization_role, p_status, p_valid_from, p_valid_to,
        COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        p_supersedes_version_id, COALESCE(p_recorded_at, clock_timestamp()), p_observation_id, p_decision_id);
    v_result := jsonb_build_object('entity_id', p_entity_id, 'version_id', v_version);
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;

CREATE OR REPLACE FUNCTION core.create_org_unit(
    p_token text, p_organization_id uuid, p_unit_type_code text, p_name text,
    p_official_code text, p_official_code_status text, p_status text, p_branch_status text,
    p_description text, p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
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
    v_entity := CASE WHEN p_idempotency_key IS NOT NULL
        THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':entity')
        ELSE gen_random_uuid() END;
    v_version := CASE WHEN p_idempotency_key IS NOT NULL
        THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':version')
        ELSE gen_random_uuid() END;
    INSERT INTO core.org_unit(id, organization_id) VALUES (v_entity, p_organization_id);
    INSERT INTO idn.identity(entity_kind, entity_id, status) VALUES ('org_unit', v_entity, 'active');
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

CREATE OR REPLACE FUNCTION core.add_org_unit_version(
    p_token text, p_organization_id uuid, p_entity_id uuid, p_unit_type_code text, p_name text,
    p_official_code text, p_official_code_status text, p_status text, p_branch_status text,
    p_description text, p_valid_from date, p_valid_to date, p_valid_from_open boolean, p_valid_to_open boolean,
    p_supersedes_version_id uuid, p_observation_id uuid, p_decision_id uuid,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'core.add_org_unit_version:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_version uuid;
    v_result jsonb;
    v_orgs uuid[];
BEGIN
    v_orgs := prv.canonical_owner_orgs('org_unit', p_entity_id);
    IF v_orgs IS NULL OR cardinality(v_orgs) = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'entity_not_found', ERRCODE = '23503';
    END IF;
    IF NOT (p_organization_id = ANY(v_orgs)) THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'organization_not_owner', ERRCODE = '42501';
    END IF;
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'org_unit', p_entity_id::text, 'not_applicable', 'canonical');
    PERFORM gov.authorize_joint(p_token, 'edit', v_orgs, 'academic',
        'org_unit', p_entity_id::text, 'not_applicable', 'canonical');
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('entity', p_entity_id, 'org', p_organization_id,
            'type', p_unit_type_code, 'name', p_name, 'code', p_official_code,
            'code_status', p_official_code_status, 'status', p_status, 'branch', p_branch_status,
            'description', p_description, 'vf', p_valid_from, 'vt', p_valid_to,
            'vfo', p_valid_from_open, 'vto', p_valid_to_open, 'sup', p_supersedes_version_id,
            'obs', p_observation_id, 'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    v_version := CASE WHEN p_idempotency_key IS NOT NULL
        THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':version')
        ELSE gen_random_uuid() END;
    INSERT INTO core.org_unit_version(version_id, entity_id, organization_id, unit_type_code, name,
        official_code, official_code_status, status, branch_status, description,
        valid_from, valid_to, valid_from_open, valid_to_open, supersedes_version_id,
        recorded_at, observation_id, decision_id)
    VALUES (v_version, p_entity_id, p_organization_id, p_unit_type_code, p_name,
        p_official_code, p_official_code_status, p_status, COALESCE(p_branch_status,'unknown'), p_description,
        p_valid_from, p_valid_to, COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        p_supersedes_version_id, COALESCE(p_recorded_at, clock_timestamp()), p_observation_id, p_decision_id);
    v_result := jsonb_build_object('entity_id', p_entity_id, 'version_id', v_version);
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;

CREATE OR REPLACE FUNCTION core.create_campus(
    p_token text, p_organization_id uuid, p_name text, p_name_status text,
    p_address text, p_city text, p_region text, p_coordinates text, p_status text,
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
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
    v_entity := CASE WHEN p_idempotency_key IS NOT NULL
        THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':entity')
        ELSE gen_random_uuid() END;
    v_version := CASE WHEN p_idempotency_key IS NOT NULL
        THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':version')
        ELSE gen_random_uuid() END;
    INSERT INTO core.campus(id) VALUES (v_entity);
    INSERT INTO idn.identity(entity_kind, entity_id, status) VALUES ('campus', v_entity, 'active');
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

CREATE OR REPLACE FUNCTION core.add_campus_version(
    p_token text, p_organization_id uuid, p_entity_id uuid, p_name text, p_name_status text,
    p_address text, p_city text, p_region text, p_coordinates text, p_status text,
    p_valid_from date, p_valid_to date, p_valid_from_open boolean, p_valid_to_open boolean,
    p_supersedes_version_id uuid, p_observation_id uuid, p_decision_id uuid,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'core.add_campus_version:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_version uuid;
    v_result jsonb;
    v_orgs uuid[];
BEGIN
    v_orgs := prv.canonical_owner_orgs('campus', p_entity_id);
    IF v_orgs IS NULL OR cardinality(v_orgs) = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'entity_not_found', ERRCODE = '23503';
    END IF;
    IF NOT (p_organization_id = ANY(v_orgs)) THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'organization_not_owner', ERRCODE = '42501';
    END IF;
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'campus', p_entity_id::text, 'not_applicable', 'canonical');
    PERFORM gov.authorize_joint(p_token, 'edit', v_orgs, 'academic',
        'campus', p_entity_id::text, 'not_applicable', 'canonical');
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('entity', p_entity_id, 'org', p_organization_id,
            'name', p_name, 'name_status', p_name_status, 'address', p_address, 'city', p_city,
            'region', p_region, 'coords', p_coordinates, 'status', p_status, 'vf', p_valid_from,
            'vt', p_valid_to, 'vfo', p_valid_from_open, 'vto', p_valid_to_open,
            'sup', p_supersedes_version_id, 'obs', p_observation_id, 'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    v_version := CASE WHEN p_idempotency_key IS NOT NULL
        THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':version')
        ELSE gen_random_uuid() END;
    INSERT INTO core.campus_version(version_id, entity_id, organization_id, name, name_status, address, city,
        region, coordinates, status, valid_from, valid_to, valid_from_open, valid_to_open,
        supersedes_version_id, recorded_at, observation_id, decision_id)
    VALUES (v_version, p_entity_id, p_organization_id, p_name, p_name_status, p_address, p_city, p_region,
        p_coordinates, p_status, p_valid_from, p_valid_to,
        COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        p_supersedes_version_id, COALESCE(p_recorded_at, clock_timestamp()), p_observation_id, p_decision_id);
    v_result := jsonb_build_object('entity_id', p_entity_id, 'version_id', v_version);
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;


CREATE OR REPLACE FUNCTION core.add_campus_organization(
    p_token text, p_organization_id uuid, p_campus_id uuid, p_target_organization_id uuid,
    p_role text, p_valid_from date, p_valid_to date, p_valid_from_open boolean, p_valid_to_open boolean,
    p_observation_id uuid, p_decision_id uuid,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'core.add_campus_organization:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_id uuid;
    v_orgs uuid[];
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'campus', p_campus_id::text, 'not_applicable', 'canonical');
    v_orgs := prv.canonical_owner_orgs('campus', p_campus_id);
    IF v_orgs IS NULL OR cardinality(v_orgs) = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'campus_not_found', ERRCODE = '23503';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM core.organization WHERE id = p_target_organization_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'organization_not_found', ERRCODE = '23503';
    END IF;
    SELECT array_agg(DISTINCT x ORDER BY x) INTO v_orgs
      FROM unnest(v_orgs || ARRAY[p_target_organization_id, p_organization_id]) x WHERE x IS NOT NULL;
    PERFORM gov.authorize_joint(p_token, 'edit', v_orgs, 'academic',
        'campus', p_campus_id::text, 'not_applicable', 'canonical');
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'campus', p_campus_id,
            'target', p_target_organization_id, 'role', p_role, 'vf', p_valid_from, 'vt', p_valid_to,
            'vfo', p_valid_from_open, 'vto', p_valid_to_open, 'obs', p_observation_id,
            'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN (v_stored ->> 'id')::uuid; END IF;
    END IF;
    v_id := CASE WHEN p_idempotency_key IS NOT NULL
        THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':row')
        ELSE gen_random_uuid() END;
    INSERT INTO core.campus_organization(id, organization_id, provenance_organization_id, campus_id,
        target_organization_id, role, valid_from, valid_to, valid_from_open, valid_to_open,
        observation_id, decision_id, recorded_at)
    VALUES (v_id, p_organization_id, p_organization_id, p_campus_id, p_target_organization_id, p_role,
        p_valid_from, p_valid_to, COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        p_observation_id, p_decision_id, COALESCE(p_recorded_at, clock_timestamp()));
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, jsonb_build_object('id', v_id));
    END IF;
    RETURN v_id;
END $$;

CREATE OR REPLACE FUNCTION core.add_designation(
    p_token text, p_organization_id uuid, p_subject_kind text, p_subject_id uuid,
    p_designation_value text, p_designation_kind text, p_language text,
    p_valid_from date, p_valid_to date, p_valid_from_open boolean, p_valid_to_open boolean,
    p_status text, p_supersedes_id uuid, p_observation_id uuid, p_decision_id uuid,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'core.add_designation:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_id uuid;
    v_orgs uuid[];
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'designation', p_subject_id::text, 'not_applicable', 'canonical');
    IF NOT EXISTS (SELECT 1 FROM idn.identity WHERE entity_kind = p_subject_kind AND entity_id = p_subject_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'subject_not_found', ERRCODE = '23503';
    END IF;
    v_orgs := prv.canonical_owner_orgs(p_subject_kind, p_subject_id);
    IF v_orgs IS NULL OR cardinality(v_orgs) = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'missing_organization_scope', ERRCODE = '42501';
    END IF;
    IF NOT (p_organization_id = ANY(v_orgs)) THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'designation_organization_not_owner', ERRCODE = '42501';
    END IF;
    PERFORM gov.authorize_joint(p_token, 'edit', v_orgs, 'academic',
        'designation', p_subject_id::text, 'not_applicable', 'canonical');
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'sk', p_subject_kind,
            'sid', p_subject_id, 'value', p_designation_value, 'kind', p_designation_kind,
            'lang', p_language, 'vf', p_valid_from, 'vt', p_valid_to, 'vfo', p_valid_from_open,
            'vto', p_valid_to_open, 'status', p_status, 'sup', p_supersedes_id,
            'obs', p_observation_id, 'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN (v_stored ->> 'id')::uuid; END IF;
    END IF;
    v_id := CASE WHEN p_idempotency_key IS NOT NULL
        THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':designation')
        ELSE gen_random_uuid() END;
    INSERT INTO core.entity_designation(id, organization_id, subject_kind, subject_id, designation_value,
        designation_kind, language, valid_from, valid_to, valid_from_open, valid_to_open,
        status, supersedes_id, observation_id, decision_id, recorded_at)
    VALUES (v_id, p_organization_id, p_subject_kind, p_subject_id, p_designation_value,
        p_designation_kind, p_language, p_valid_from, p_valid_to,
        COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        p_status, p_supersedes_id, p_observation_id, p_decision_id,
        COALESCE(p_recorded_at, clock_timestamp()));
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, jsonb_build_object('id', v_id));
    END IF;
    RETURN v_id;
END $$;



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
    SELECT array_agg(DISTINCT x ORDER BY x) INTO v_orgs
      FROM unnest(v_orgs || ARRAY[p_organization_id]) x WHERE x IS NOT NULL;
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

CREATE OR REPLACE FUNCTION core.retract_org_relation(
    p_token text, p_organization_id uuid, p_relation_id uuid
) RETURNS timestamptz
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_ts timestamptz;
    v_orgs uuid[];
    v_rel_id uuid;
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'org_relation', p_relation_id::text, 'not_applicable', 'canonical');
    PERFORM pg_advisory_xact_lock(hashtextextended('core:org_relations:global', 0));
    SELECT id INTO v_rel_id FROM core.org_relation WHERE id = p_relation_id AND retracted_at IS NULL FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'relation_not_found_or_already_retracted', ERRCODE = '23503';
    END IF;
    v_orgs := prv.canonical_owner_orgs('org_relation', p_relation_id);
    IF NOT (p_organization_id = ANY(v_orgs)) THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'relation_organization_not_owner', ERRCODE = '42501';
    END IF;
    PERFORM gov.authorize_joint(p_token, 'edit', v_orgs, 'academic',
        'org_relation', p_relation_id::text, 'not_applicable', 'canonical');
    v_ts := clock_timestamp();
    UPDATE core.org_relation SET retracted_at = v_ts
     WHERE id = p_relation_id AND retracted_at IS NULL;
    RETURN v_ts;
END $$;

CREATE OR REPLACE FUNCTION core.create_joint_agreement(
    p_token text, p_organization_id uuid, p_program_id uuid, p_title text,
    p_document_edition_id uuid, p_status text,
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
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
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'joint_agreement', 'new', 'not_applicable', 'canonical');
    v_orgs := prv.canonical_owner_orgs('program', p_program_id);
    IF v_orgs IS NULL OR cardinality(v_orgs) = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'program_not_found', ERRCODE = '23503';
    END IF;
    IF NOT (p_organization_id = ANY(v_orgs)) THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'agreement_organization_not_owner', ERRCODE = '42501';
    END IF;
    PERFORM gov.authorize_joint(p_token, 'edit', v_orgs, 'academic',
        'joint_agreement', p_program_id::text, 'not_applicable', 'canonical');
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'program', p_program_id,
            'title', p_title, 'edition', p_document_edition_id, 'status', p_status,
            'vf', p_valid_from, 'vt', p_valid_to, 'vfo', p_valid_from_open, 'vto', p_valid_to_open,
            'obs', p_observation_id, 'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    v_entity := CASE WHEN p_idempotency_key IS NOT NULL
        THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':entity') ELSE gen_random_uuid() END;
    v_version := CASE WHEN p_idempotency_key IS NOT NULL
        THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':version') ELSE gen_random_uuid() END;
    INSERT INTO core.joint_agreement(id, organization_id, program_id)
    VALUES (v_entity, p_organization_id, p_program_id);
    INSERT INTO idn.identity(entity_kind, entity_id, status) VALUES ('joint_agreement', v_entity, 'active');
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

CREATE OR REPLACE FUNCTION core.add_joint_agreement_version(
    p_token text, p_organization_id uuid, p_entity_id uuid, p_title text,
    p_document_edition_id uuid, p_status text,
    p_valid_from date, p_valid_to date, p_valid_from_open boolean, p_valid_to_open boolean,
    p_supersedes_version_id uuid, p_observation_id uuid, p_decision_id uuid,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'core.add_joint_agreement_version:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_version uuid;
    v_result jsonb;
    v_orgs uuid[];
BEGIN
    v_orgs := prv.canonical_owner_orgs('joint_agreement', p_entity_id);
    IF v_orgs IS NULL OR cardinality(v_orgs) = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'agreement_not_found', ERRCODE = '23503';
    END IF;
    IF NOT (p_organization_id = ANY(v_orgs)) THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'agreement_organization_not_owner', ERRCODE = '42501';
    END IF;
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'joint_agreement', p_entity_id::text, 'not_applicable', 'canonical');
    PERFORM gov.authorize_joint(p_token, 'edit', v_orgs, 'academic',
        'joint_agreement', p_entity_id::text, 'not_applicable', 'canonical');
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'entity', p_entity_id,
            'title', p_title, 'edition', p_document_edition_id, 'status', p_status,
            'vf', p_valid_from, 'vt', p_valid_to, 'vfo', p_valid_from_open, 'vto', p_valid_to_open,
            'sup', p_supersedes_version_id, 'obs', p_observation_id, 'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    v_version := CASE WHEN p_idempotency_key IS NOT NULL
        THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':version') ELSE gen_random_uuid() END;
    INSERT INTO core.joint_agreement_version(version_id, entity_id, organization_id, title, document_edition_id,
        status, valid_from, valid_to, valid_from_open, valid_to_open, supersedes_version_id,
        recorded_at, observation_id, decision_id)
    VALUES (v_version, p_entity_id, p_organization_id, p_title, p_document_edition_id, p_status,
        p_valid_from, p_valid_to, COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        p_supersedes_version_id, COALESCE(p_recorded_at, clock_timestamp()), p_observation_id, p_decision_id);
    v_result := jsonb_build_object('entity_id', p_entity_id, 'version_id', v_version);
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;

CREATE OR REPLACE FUNCTION core.add_joint_agreement_participant(
    p_token text, p_organization_id uuid, p_agreement_id uuid, p_participant_organization_id uuid,
    p_role text, p_access_scope text, p_valid_from date, p_valid_to date,
    p_valid_from_open boolean, p_valid_to_open boolean,
    p_observation_id uuid, p_decision_id uuid,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'core.add_joint_agreement_participant:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_id uuid;
    v_orgs uuid[];
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'joint_agreement', p_agreement_id::text, 'not_applicable', 'canonical');
    IF NOT EXISTS (SELECT 1 FROM core.organization WHERE id = p_participant_organization_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'organization_not_found', ERRCODE = '23503';
    END IF;
    v_orgs := prv.canonical_owner_orgs('joint_agreement', p_agreement_id);
    IF v_orgs IS NULL OR cardinality(v_orgs) = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'agreement_not_found', ERRCODE = '23503';
    END IF;
    IF NOT (p_organization_id = ANY(v_orgs)) THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'agreement_organization_not_owner', ERRCODE = '42501';
    END IF;
    SELECT array_agg(DISTINCT x ORDER BY x) INTO v_orgs
      FROM unnest(v_orgs || ARRAY[p_participant_organization_id, p_organization_id]) x WHERE x IS NOT NULL;
    PERFORM gov.authorize_joint(p_token, 'edit', v_orgs, 'academic',
        'joint_agreement', p_agreement_id::text, 'not_applicable', 'canonical');
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'agreement', p_agreement_id,
            'participant', p_participant_organization_id, 'role', p_role, 'scope', p_access_scope,
            'vf', p_valid_from, 'vt', p_valid_to, 'vfo', p_valid_from_open, 'vto', p_valid_to_open,
            'obs', p_observation_id, 'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN (v_stored ->> 'id')::uuid; END IF;
    END IF;
    v_id := CASE WHEN p_idempotency_key IS NOT NULL
        THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':participant') ELSE gen_random_uuid() END;
    INSERT INTO core.joint_agreement_participant(id, organization_id, provenance_organization_id,
        agreement_id, participant_organization_id, role, access_scope,
        valid_from, valid_to, valid_from_open, valid_to_open, observation_id, decision_id, recorded_at)
    VALUES (v_id, p_organization_id, p_organization_id, p_agreement_id, p_participant_organization_id,
        p_role, p_access_scope, p_valid_from, p_valid_to, COALESCE(p_valid_from_open,false),
        COALESCE(p_valid_to_open,false), p_observation_id, p_decision_id,
        COALESCE(p_recorded_at, clock_timestamp()));
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, jsonb_build_object('id', v_id));
    END IF;
    RETURN v_id;
END $$;


-- ============================================================
-- 8. Academic core: deterministic IDs, ownership authorization, global cycle checks
-- ============================================================
CREATE OR REPLACE FUNCTION cls.create_taxonomy(
    p_token text, p_organization_id uuid, p_taxonomy_key text, p_name text, p_purpose text,
    p_publisher_ref text DEFAULT NULL, p_status text DEFAULT 'active',
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'cls.create_taxonomy:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_id uuid;
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'taxonomy', 'new', 'not_applicable', 'canonical');
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'key', p_taxonomy_key,
            'name', p_name, 'purpose', p_purpose, 'publisher', p_publisher_ref, 'status', p_status,
            'obs', p_observation_id, 'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN (v_stored ->> 'id')::uuid; END IF;
    END IF;
    v_id := CASE WHEN p_idempotency_key IS NOT NULL
        THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':taxonomy') ELSE gen_random_uuid() END;
    INSERT INTO cls.taxonomy(id, organization_id, taxonomy_key, name, purpose, publisher_ref, status,
        observation_id, decision_id, recorded_at)
    VALUES (v_id, p_organization_id, p_taxonomy_key, p_name, p_purpose, p_publisher_ref,
        COALESCE(p_status,'active'), p_observation_id, p_decision_id,
        COALESCE(p_recorded_at, clock_timestamp()));
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, jsonb_build_object('id', v_id));
    END IF;
    RETURN v_id;
END $$;

CREATE OR REPLACE FUNCTION cls.create_taxonomy_version(
    p_token text, p_organization_id uuid, p_taxonomy_id uuid, p_version_label text,
    p_definition_digest text, p_published_at timestamptz DEFAULT NULL, p_status text DEFAULT 'published',
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_supersedes_id uuid DEFAULT NULL, p_observation_id uuid DEFAULT NULL,
    p_decision_id uuid DEFAULT NULL, p_idempotency_key text DEFAULT NULL,
    p_recorded_at timestamptz DEFAULT NULL
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'cls.create_taxonomy_version:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_id uuid;
    v_owner uuid;
BEGIN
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
    v_id := CASE WHEN p_idempotency_key IS NOT NULL
        THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':version') ELSE gen_random_uuid() END;
    INSERT INTO idn.identity(entity_kind, entity_id, status)
    VALUES ('taxonomy_version', v_id, 'active') ON CONFLICT DO NOTHING;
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

CREATE OR REPLACE FUNCTION cls.create_taxonomy_category(
    p_token text, p_organization_id uuid, p_taxonomy_version_id uuid, p_code text,
    p_name text, p_definition text, p_ordinal integer, p_parent_category_id uuid DEFAULT NULL,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'cls.create_taxonomy_category:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_id uuid;
    v_orgs uuid[];
BEGIN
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
    v_id := CASE WHEN p_idempotency_key IS NOT NULL
        THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':category') ELSE gen_random_uuid() END;
    INSERT INTO idn.identity(entity_kind, entity_id, status)
    VALUES ('taxonomy_category', v_id, 'active') ON CONFLICT DO NOTHING;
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

CREATE OR REPLACE FUNCTION prg.create_classifier_entry(
    p_token text, p_organization_id uuid, p_classifier_key text, p_classifier_version text,
    p_code text, p_name text, p_level_code text, p_standard_id uuid DEFAULT NULL,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'prg.create_classifier_entry:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_id uuid;
    v_std_org uuid;
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'classifier_entry', p_classifier_key, 'not_applicable', 'canonical');
    IF NOT EXISTS (SELECT 1 FROM prg.education_level WHERE code = p_level_code) THEN
        RAISE EXCEPTION USING MESSAGE = 'unknown_education_level', ERRCODE = '23503';
    END IF;
    IF p_standard_id IS NOT NULL THEN
        SELECT organization_id INTO v_std_org FROM prg.education_standard WHERE id = p_standard_id;
        IF NOT FOUND THEN
            RAISE EXCEPTION USING MESSAGE = 'standard_not_found', ERRCODE = '23503';
        END IF;
        IF v_std_org <> p_organization_id THEN
            RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'standard_organization_not_owner', ERRCODE = '42501';
        END IF;
    END IF;
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'key', p_classifier_key,
            'version', p_classifier_version, 'code', p_code, 'name', p_name, 'level', p_level_code,
            'standard', p_standard_id, 'obs', p_observation_id, 'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN (v_stored ->> 'id')::uuid; END IF;
    END IF;
    v_id := CASE WHEN p_idempotency_key IS NOT NULL
        THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':classifier') ELSE gen_random_uuid() END;
    INSERT INTO prg.classifier_entry(id, organization_id, classifier_key, classifier_version, code,
        name, level_code, standard_id, observation_id, decision_id, recorded_at)
    VALUES (v_id, p_organization_id, p_classifier_key, p_classifier_version, p_code, p_name,
        p_level_code, p_standard_id, p_observation_id, p_decision_id,
        COALESCE(p_recorded_at, clock_timestamp()));
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, jsonb_build_object('id', v_id));
    END IF;
    RETURN v_id;
END $$;

CREATE OR REPLACE FUNCTION prg.create_direction(
    p_token text, p_organization_id uuid, p_level_code text, p_official_code text, p_name text,
    p_classifier_entry_id uuid DEFAULT NULL, p_qualification_label_observed text DEFAULT NULL,
    p_status text DEFAULT 'active',
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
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
    v_entity := CASE WHEN p_idempotency_key IS NOT NULL
        THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':entity') ELSE gen_random_uuid() END;
    v_version := CASE WHEN p_idempotency_key IS NOT NULL
        THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':version') ELSE gen_random_uuid() END;
    INSERT INTO prg.direction(id, organization_id) VALUES (v_entity, p_organization_id);
    INSERT INTO idn.identity(entity_kind, entity_id, status) VALUES ('direction', v_entity, 'active');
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

CREATE OR REPLACE FUNCTION prg.add_direction_version(
    p_token text, p_organization_id uuid, p_entity_id uuid, p_level_code text,
    p_official_code text, p_name text, p_classifier_entry_id uuid DEFAULT NULL,
    p_qualification_label_observed text DEFAULT NULL, p_status text DEFAULT 'active',
    p_supersedes_version_id uuid DEFAULT NULL,
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'prg.add_direction_version:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_version uuid;
    v_result jsonb;
    v_orgs uuid[];
BEGIN
    v_orgs := prv.canonical_owner_orgs('direction', p_entity_id);
    IF v_orgs IS NULL OR cardinality(v_orgs) = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'entity_not_found', ERRCODE = '23503';
    END IF;
    IF NOT (p_organization_id = ANY(v_orgs)) THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'organization_not_owner', ERRCODE = '42501';
    END IF;
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'direction', p_entity_id::text, 'not_applicable', 'canonical');
    PERFORM gov.authorize_joint(p_token, 'edit', v_orgs, 'academic',
        'direction', p_entity_id::text, 'not_applicable', 'canonical');
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'entity', p_entity_id,
            'level', p_level_code, 'code', p_official_code, 'name', p_name, 'classifier', p_classifier_entry_id,
            'qualification', p_qualification_label_observed, 'status', p_status, 'sup', p_supersedes_version_id,
            'vf', p_valid_from, 'vt', p_valid_to, 'vfo', p_valid_from_open, 'vto', p_valid_to_open,
            'obs', p_observation_id, 'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    v_version := CASE WHEN p_idempotency_key IS NOT NULL
        THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':version') ELSE gen_random_uuid() END;
    INSERT INTO prg.direction_version(version_id, entity_id, organization_id, level_code, official_code, name,
        classifier_entry_id, qualification_label_observed, status, valid_from, valid_to,
        valid_from_open, valid_to_open, supersedes_version_id, recorded_at, observation_id, decision_id)
    VALUES (v_version, p_entity_id, p_organization_id, p_level_code, p_official_code, p_name,
        p_classifier_entry_id, p_qualification_label_observed, COALESCE(p_status,'active'),
        p_valid_from, p_valid_to, COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        p_supersedes_version_id, COALESCE(p_recorded_at, clock_timestamp()), p_observation_id, p_decision_id);
    v_result := jsonb_build_object('entity_id', p_entity_id, 'version_id', v_version);
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;

CREATE OR REPLACE FUNCTION prg.create_education_standard(
    p_token text, p_organization_id uuid, p_standard_code text, p_version_label text,
    p_standard_name text, p_level_code text, p_document_edition_id uuid DEFAULT NULL,
    p_status text DEFAULT 'active',
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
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
    v_entity := CASE WHEN p_idempotency_key IS NOT NULL
        THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':entity') ELSE gen_random_uuid() END;
    v_version := CASE WHEN p_idempotency_key IS NOT NULL
        THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':version') ELSE gen_random_uuid() END;
    INSERT INTO prg.education_standard(id, standard_code, version_label, organization_id)
    VALUES (v_entity, p_standard_code, p_version_label, p_organization_id);
    INSERT INTO idn.identity(entity_kind, entity_id, status) VALUES ('education_standard', v_entity, 'active');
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


CREATE OR REPLACE FUNCTION prg.create_program(
    p_token text, p_organization_id uuid, p_direction_id uuid, p_name text,
    p_program_kind text DEFAULT 'main', p_status text DEFAULT 'active',
    p_first_admission_year integer DEFAULT NULL, p_description text DEFAULT NULL,
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'prg.create_program:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_entity uuid;
    v_version uuid;
    v_owner uuid;
    v_result jsonb;
    v_recorded timestamptz := COALESCE(p_recorded_at, clock_timestamp());
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'program', 'new', 'not_applicable', 'canonical');
    IF p_program_kind = 'joint' THEN
        RAISE EXCEPTION USING MESSAGE = 'joint_program_requires_agreement', ERRCODE = '23514';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM prg.direction WHERE id = p_direction_id AND organization_id = p_organization_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'direction_scope_mismatch', ERRCODE = '23514';
    END IF;
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'direction', p_direction_id,
            'name', p_name, 'kind', p_program_kind, 'status', p_status, 'year', p_first_admission_year,
            'description', p_description, 'vf', p_valid_from, 'vt', p_valid_to,
            'vfo', p_valid_from_open, 'vto', p_valid_to_open, 'obs', p_observation_id,
            'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    v_entity := CASE WHEN p_idempotency_key IS NOT NULL
        THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':entity') ELSE gen_random_uuid() END;
    v_version := CASE WHEN p_idempotency_key IS NOT NULL
        THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':version') ELSE gen_random_uuid() END;
    v_owner := CASE WHEN p_idempotency_key IS NOT NULL
        THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':owner') ELSE gen_random_uuid() END;
    INSERT INTO prg.program(id, direction_id) VALUES (v_entity, p_direction_id);
    INSERT INTO idn.identity(entity_kind, entity_id, status) VALUES ('program', v_entity, 'active');
    INSERT INTO prg.program_version(version_id, entity_id, organization_id, name, program_kind, status,
        first_admission_year, description, valid_from, valid_to, valid_from_open, valid_to_open,
        recorded_at, observation_id, decision_id)
    VALUES (v_version, v_entity, p_organization_id, p_name, COALESCE(p_program_kind,'main'),
        COALESCE(p_status,'active'), p_first_admission_year, p_description, p_valid_from, p_valid_to,
        COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        v_recorded, p_observation_id, p_decision_id);
    INSERT INTO prg.program_owner(id, program_id, organization_id, provenance_organization_id, role,
        observation_id, decision_id, recorded_at)
    VALUES (v_owner, v_entity, p_organization_id, p_organization_id, 'owner',
        p_observation_id, p_decision_id, v_recorded);
    v_result := jsonb_build_object('entity_id', v_entity, 'version_id', v_version, 'owner_id', v_owner);
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;

CREATE OR REPLACE FUNCTION prg.add_program_version(
    p_token text, p_organization_id uuid, p_program_id uuid, p_name text,
    p_program_kind text DEFAULT NULL, p_status text DEFAULT 'active',
    p_first_admission_year integer DEFAULT NULL, p_description text DEFAULT NULL,
    p_supersedes_version_id uuid DEFAULT NULL,
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'prg.add_program_version:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_version uuid;
    v_result jsonb;
    v_kind text;
    v_direction uuid;
    v_orgs uuid[];
BEGIN
    v_orgs := prv.canonical_owner_orgs('program', p_program_id);
    IF v_orgs IS NULL OR cardinality(v_orgs) = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'entity_not_found', ERRCODE = '23503';
    END IF;
    IF NOT (p_organization_id = ANY(v_orgs)) THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'organization_not_owner', ERRCODE = '42501';
    END IF;
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'program', p_program_id::text, 'not_applicable', 'canonical');
    PERFORM gov.authorize_joint(p_token, 'edit', v_orgs, 'academic',
        'program', p_program_id::text, 'not_applicable', 'canonical');
    SELECT p.direction_id INTO v_direction FROM prg.program p WHERE p.id = p_program_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'entity_not_found', ERRCODE = '23503';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM prg.direction WHERE id = v_direction AND organization_id = p_organization_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'direction_scope_mismatch', ERRCODE = '23514';
    END IF;
    IF p_program_kind IS NULL THEN
        SELECT program_kind INTO v_kind FROM prg.program_version
         WHERE entity_id = p_program_id ORDER BY recorded_at DESC, version_id DESC LIMIT 1;
        v_kind := COALESCE(v_kind, 'main');
    ELSE
        v_kind := p_program_kind;
    END IF;
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'entity', p_program_id,
            'name', p_name, 'kind', v_kind, 'status', p_status, 'year', p_first_admission_year,
            'description', p_description, 'sup', p_supersedes_version_id, 'vf', p_valid_from,
            'vt', p_valid_to, 'vfo', p_valid_from_open, 'vto', p_valid_to_open,
            'obs', p_observation_id, 'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    v_version := CASE WHEN p_idempotency_key IS NOT NULL
        THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':version') ELSE gen_random_uuid() END;
    INSERT INTO prg.program_version(version_id, entity_id, organization_id, name, program_kind, status,
        first_admission_year, description, valid_from, valid_to, valid_from_open, valid_to_open,
        supersedes_version_id, recorded_at, observation_id, decision_id)
    VALUES (v_version, p_program_id, p_organization_id, p_name, v_kind, COALESCE(p_status,'active'),
        p_first_admission_year, p_description, p_valid_from, p_valid_to,
        COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false), p_supersedes_version_id,
        COALESCE(p_recorded_at, clock_timestamp()), p_observation_id, p_decision_id);
    v_result := jsonb_build_object('entity_id', p_program_id, 'version_id', v_version);
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;

CREATE OR REPLACE FUNCTION prg.add_program_owner(
    p_token text, p_organization_id uuid, p_program_id uuid, p_owner_organization_id uuid,
    p_role text DEFAULT 'owner', p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'prg.add_program_owner:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_id uuid;
    v_orgs uuid[];
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'program', p_program_id::text, 'not_applicable', 'canonical');
    IF NOT EXISTS (SELECT 1 FROM prg.program WHERE id = p_program_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'program_not_found', ERRCODE = '23503';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM core.organization WHERE id = p_owner_organization_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'organization_not_found', ERRCODE = '23503';
    END IF;
    v_orgs := prv.canonical_owner_orgs('program', p_program_id);
    IF v_orgs IS NULL OR cardinality(v_orgs) = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'program_not_found', ERRCODE = '23503';
    END IF;
    IF NOT (p_organization_id = ANY(v_orgs)) THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'program_organization_not_owner', ERRCODE = '42501';
    END IF;
    SELECT array_agg(DISTINCT x ORDER BY x) INTO v_orgs
      FROM unnest(v_orgs || ARRAY[p_owner_organization_id, p_organization_id]) x WHERE x IS NOT NULL;
    PERFORM gov.authorize_joint(p_token, 'edit', v_orgs, 'academic',
        'program', p_program_id::text, 'not_applicable', 'canonical');
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'program', p_program_id,
            'owner', p_owner_organization_id, 'role', p_role, 'obs', p_observation_id,
            'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN (v_stored ->> 'id')::uuid; END IF;
    END IF;
    v_id := CASE WHEN p_idempotency_key IS NOT NULL
        THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':owner') ELSE gen_random_uuid() END;
    INSERT INTO prg.program_owner(id, program_id, organization_id, provenance_organization_id, role,
        observation_id, decision_id, recorded_at)
    VALUES (v_id, p_program_id, p_owner_organization_id, p_organization_id, p_role,
        p_observation_id, p_decision_id, COALESCE(p_recorded_at, clock_timestamp()));
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, jsonb_build_object('id', v_id));
    END IF;
    RETURN v_id;
END $$;

CREATE OR REPLACE FUNCTION prg.create_profile(
    p_token text, p_organization_id uuid, p_program_id uuid, p_name text,
    p_profile_code text DEFAULT NULL, p_profile_code_status text DEFAULT 'not_stated',
    p_profile_kind text DEFAULT 'profile', p_status text DEFAULT 'active',
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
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
    v_entity := CASE WHEN p_idempotency_key IS NOT NULL
        THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':entity') ELSE gen_random_uuid() END;
    v_version := CASE WHEN p_idempotency_key IS NOT NULL
        THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':version') ELSE gen_random_uuid() END;
    INSERT INTO prg.profile(id, program_id) VALUES (v_entity, p_program_id);
    INSERT INTO idn.identity(entity_kind, entity_id, status) VALUES ('profile', v_entity, 'active');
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

CREATE OR REPLACE FUNCTION prg.add_profile_version(
    p_token text, p_organization_id uuid, p_profile_id uuid, p_name text,
    p_profile_code text DEFAULT NULL, p_profile_code_status text DEFAULT 'not_stated',
    p_profile_kind text DEFAULT 'profile', p_status text DEFAULT 'active',
    p_supersedes_version_id uuid DEFAULT NULL,
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'prg.add_profile_version:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_program uuid;
    v_version uuid;
    v_result jsonb;
    v_orgs uuid[];
BEGIN
    v_orgs := prv.canonical_owner_orgs('profile', p_profile_id);
    IF v_orgs IS NULL OR cardinality(v_orgs) = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'profile_not_found', ERRCODE = '23503';
    END IF;
    IF NOT (p_organization_id = ANY(v_orgs)) THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'organization_not_owner', ERRCODE = '42501';
    END IF;
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'profile', p_profile_id::text, 'not_applicable', 'canonical');
    PERFORM gov.authorize_joint(p_token, 'edit', v_orgs, 'academic',
        'profile', p_profile_id::text, 'not_applicable', 'canonical');
    SELECT program_id INTO v_program FROM prg.profile WHERE id = p_profile_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'profile_not_found', ERRCODE = '23503';
    END IF;
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'profile', p_profile_id,
            'name', p_name, 'code', p_profile_code, 'code_status', p_profile_code_status,
            'kind', p_profile_kind, 'status', p_status, 'sup', p_supersedes_version_id,
            'vf', p_valid_from, 'vt', p_valid_to, 'vfo', p_valid_from_open, 'vto', p_valid_to_open,
            'obs', p_observation_id, 'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    v_version := CASE WHEN p_idempotency_key IS NOT NULL
        THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':version') ELSE gen_random_uuid() END;
    INSERT INTO prg.profile_version(version_id, entity_id, program_id, organization_id, name, profile_code,
        profile_code_status, profile_kind, status, valid_from, valid_to, valid_from_open,
        valid_to_open, supersedes_version_id, recorded_at, observation_id, decision_id)
    VALUES (v_version, p_profile_id, v_program, p_organization_id, p_name, p_profile_code,
        COALESCE(p_profile_code_status,'not_stated'), COALESCE(p_profile_kind,'profile'),
        COALESCE(p_status,'active'), p_valid_from, p_valid_to,
        COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        p_supersedes_version_id, COALESCE(p_recorded_at, clock_timestamp()),
        p_observation_id, p_decision_id);
    v_result := jsonb_build_object('entity_id', p_profile_id, 'version_id', v_version);
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;


CREATE OR REPLACE FUNCTION prg._copy_joint_participants(
    p_implementation_id uuid, p_agreement_id uuid, p_provenance_org_id uuid,
    p_observation_id uuid, p_decision_id uuid, p_recorded_at timestamptz
) RETURNS void
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    INSERT INTO prg.implementation_participant(id, implementation_id, organization_id,
        provenance_organization_id, role, access_scope, observation_id, decision_id, recorded_at)
    SELECT prv.deterministic_uuid(
               'prg._copy_joint_participants:' || p_implementation_id::text,
               p.participant_organization_id::text || ':' ||
               CASE WHEN p.role IN ('lead','awarding') THEN 'awarding' ELSE 'partner' END),
           p_implementation_id, p.participant_organization_id, p_provenance_org_id,
           CASE WHEN p.role IN ('lead','awarding') THEN 'awarding' ELSE 'partner' END,
           p.access_scope, p_observation_id, p_decision_id, p_recorded_at
      FROM core.joint_agreement_participant p
     WHERE p.agreement_id = p_agreement_id
    ON CONFLICT (implementation_id, organization_id, role) DO NOTHING;
END $$;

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
LANGUAGE plpgsql SECURITY DEFINER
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
    v_std_org uuid;
BEGIN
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
        SELECT array_agg(DISTINCT x ORDER BY x) INTO v_orgs
          FROM unnest(v_orgs || COALESCE(prv.canonical_owner_orgs('joint_agreement', p_joint_agreement_id), ARRAY[]::uuid[])) x
         WHERE x IS NOT NULL;
    END IF;
    IF p_standard_id IS NOT NULL THEN
        SELECT organization_id INTO v_std_org FROM prg.education_standard WHERE id = p_standard_id;
        IF v_std_org IS NULL THEN
            RAISE EXCEPTION USING MESSAGE = 'standard_not_found', ERRCODE = '23503';
        END IF;
    END IF;
    IF p_standard_state = 'known' AND p_standard_id IS NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'standard_state_mismatch', ERRCODE = '23514';
    END IF;
    PERFORM gov.authorize_joint(p_token, 'edit', v_orgs, 'academic',
        'implementation', 'new', 'not_applicable', 'canonical');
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
    v_entity := CASE WHEN p_idempotency_key IS NOT NULL
        THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':entity') ELSE gen_random_uuid() END;
    v_version := CASE WHEN p_idempotency_key IS NOT NULL
        THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':version') ELSE gen_random_uuid() END;
    INSERT INTO prg.implementation(id, program_id) VALUES (v_entity, p_program_id);
    INSERT INTO idn.identity(entity_kind, entity_id, status) VALUES ('implementation', v_entity, 'active');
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

CREATE OR REPLACE FUNCTION prg.add_implementation_version(
    p_token text, p_organization_id uuid, p_implementation_id uuid, p_admission_year integer,
    p_profile_id uuid DEFAULT NULL,
    p_study_form text DEFAULT NULL, p_study_form_status text DEFAULT 'not_stated',
    p_language text DEFAULT NULL, p_language_status text DEFAULT 'not_stated',
    p_delivery_mode text DEFAULT NULL, p_duration_months integer DEFAULT NULL,
    p_duration_text text DEFAULT NULL, p_campus_state text DEFAULT 'unknown',
    p_standard_id uuid DEFAULT NULL, p_standard_state text DEFAULT 'unknown',
    p_joint_agreement_id uuid DEFAULT NULL, p_status text DEFAULT 'active',
    p_supersedes_version_id uuid DEFAULT NULL,
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'prg.add_implementation_version:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_program uuid;
    v_version uuid;
    v_result jsonb;
    v_recorded timestamptz := COALESCE(p_recorded_at, clock_timestamp());
    v_orgs uuid[];
    v_ext uuid[];
    v_kind text;
BEGIN
    v_orgs := prv.canonical_owner_orgs('implementation', p_implementation_id);
    IF v_orgs IS NULL OR cardinality(v_orgs) = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'implementation_not_found', ERRCODE = '23503';
    END IF;
    IF NOT (p_organization_id = ANY(v_orgs)) THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'implementation_organization_not_owner', ERRCODE = '42501';
    END IF;
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'implementation', p_implementation_id::text, 'not_applicable', 'canonical');
    SELECT program_id INTO v_program FROM prg.implementation WHERE id = p_implementation_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'implementation_not_found', ERRCODE = '23503';
    END IF;
    IF p_profile_id IS NOT NULL AND NOT EXISTS (
        SELECT 1 FROM prg.profile WHERE id = p_profile_id AND program_id = v_program
    ) THEN
        RAISE EXCEPTION USING MESSAGE = 'profile_program_mismatch', ERRCODE = '23514';
    END IF;
    SELECT program_kind INTO v_kind FROM prg.program_version
     WHERE entity_id = v_program ORDER BY recorded_at DESC, version_id DESC LIMIT 1;
    IF v_kind = 'joint' AND p_joint_agreement_id IS NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'joint_implementation_requires_agreement', ERRCODE = '23514';
    END IF;
    IF p_joint_agreement_id IS NOT NULL THEN
        PERFORM prg._assert_joint_agreement_ready(v_program, p_joint_agreement_id);
        v_ext := prv.canonical_owner_orgs('joint_agreement', p_joint_agreement_id);
        IF v_ext IS NOT NULL AND cardinality(v_ext) > 0 THEN
            SELECT array_agg(DISTINCT x ORDER BY x) INTO v_orgs
              FROM unnest(v_orgs || v_ext) x WHERE x IS NOT NULL;
        END IF;
    END IF;
    IF p_standard_id IS NOT NULL THEN
        v_ext := prv.canonical_owner_orgs('education_standard', p_standard_id);
        IF v_ext IS NULL OR cardinality(v_ext) = 0 THEN
            RAISE EXCEPTION USING MESSAGE = 'standard_not_found', ERRCODE = '23503';
        END IF;
        SELECT array_agg(DISTINCT x ORDER BY x) INTO v_orgs
          FROM unnest(v_orgs || v_ext) x WHERE x IS NOT NULL;
    END IF;
    IF p_standard_state = 'known' AND p_standard_id IS NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'standard_state_mismatch', ERRCODE = '23514';
    END IF;
    PERFORM gov.authorize_joint(p_token, 'edit', v_orgs, 'academic',
        'implementation', p_implementation_id::text, 'not_applicable', 'canonical');
    IF p_study_form_status IN ('known','unverified') AND p_study_form IS NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'study_form_status_mismatch', ERRCODE = '23514';
    END IF;
    IF p_study_form IS NOT NULL AND NOT EXISTS (SELECT 1 FROM prg.study_form WHERE code = p_study_form) THEN
        RAISE EXCEPTION USING MESSAGE = 'unknown_study_form', ERRCODE = '23503';
    END IF;
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'impl', p_implementation_id,
            'year', p_admission_year, 'profile', p_profile_id, 'form', p_study_form,
            'form_status', p_study_form_status, 'language', p_language, 'language_status', p_language_status,
            'delivery', p_delivery_mode, 'duration_months', p_duration_months, 'duration_text', p_duration_text,
            'campus_state', p_campus_state, 'standard', p_standard_id, 'standard_state', p_standard_state,
            'agreement', p_joint_agreement_id, 'status', p_status, 'sup', p_supersedes_version_id,
            'vf', p_valid_from, 'vt', p_valid_to, 'vfo', p_valid_from_open, 'vto', p_valid_to_open,
            'obs', p_observation_id, 'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    v_version := CASE WHEN p_idempotency_key IS NOT NULL
        THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':version') ELSE gen_random_uuid() END;
    INSERT INTO prg.implementation_version(version_id, entity_id, program_id, organization_id, profile_id,
        study_form, study_form_status, language, language_status, delivery_mode, duration_months,
        duration_text, admission_year, campus_state, standard_id, standard_state, joint_agreement_id,
        status, valid_from, valid_to, valid_from_open, valid_to_open, supersedes_version_id,
        recorded_at, observation_id, decision_id)
    VALUES (v_version, p_implementation_id, v_program, p_organization_id, p_profile_id,
        p_study_form, COALESCE(p_study_form_status,'not_stated'), p_language,
        COALESCE(p_language_status,'not_stated'), p_delivery_mode, p_duration_months,
        p_duration_text, p_admission_year, COALESCE(p_campus_state,'unknown'), p_standard_id,
        COALESCE(p_standard_state,'unknown'), p_joint_agreement_id, COALESCE(p_status,'active'),
        p_valid_from, p_valid_to, COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        p_supersedes_version_id, v_recorded, p_observation_id, p_decision_id);
    IF p_joint_agreement_id IS NOT NULL THEN
        PERFORM prg._copy_joint_participants(p_implementation_id, p_joint_agreement_id, p_organization_id,
            p_observation_id, p_decision_id, v_recorded);
    END IF;
    v_result := jsonb_build_object('entity_id', p_implementation_id, 'version_id', v_version);
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;

CREATE OR REPLACE FUNCTION prg.add_program_unit(
    p_token text, p_organization_id uuid, p_program_id uuid, p_org_unit_id uuid,
    p_relation_type text DEFAULT 'delivery',
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'prg.add_program_unit:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_id uuid;
    v_orgs uuid[];
    v_unit_org uuid;
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'program_unit', p_program_id::text, 'not_applicable', 'canonical');
    v_orgs := prv.canonical_owner_orgs('program', p_program_id);
    IF v_orgs IS NULL OR cardinality(v_orgs) = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'program_not_found', ERRCODE = '23503';
    END IF;
    IF NOT (p_organization_id = ANY(v_orgs)) THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'program_organization_not_owner', ERRCODE = '42501';
    END IF;
    SELECT organization_id INTO v_unit_org FROM core.org_unit WHERE id = p_org_unit_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'unit_not_found', ERRCODE = '23503';
    END IF;
    SELECT array_agg(DISTINCT x ORDER BY x) INTO v_orgs
      FROM unnest(v_orgs || ARRAY[v_unit_org, p_organization_id]) x WHERE x IS NOT NULL;
    PERFORM gov.authorize_joint(p_token, 'edit', v_orgs, 'academic',
        'program_unit', p_program_id::text, 'not_applicable', 'canonical');
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'program', p_program_id,
            'unit', p_org_unit_id, 'type', p_relation_type, 'vf', p_valid_from, 'vt', p_valid_to,
            'vfo', p_valid_from_open, 'vto', p_valid_to_open, 'obs', p_observation_id,
            'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN (v_stored ->> 'id')::uuid; END IF;
    END IF;
    v_id := CASE WHEN p_idempotency_key IS NOT NULL
        THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':program_unit') ELSE gen_random_uuid() END;
    INSERT INTO prg.program_unit(id, program_id, org_unit_id, provenance_organization_id, relation_type,
        valid_from, valid_to, valid_from_open, valid_to_open, observation_id, decision_id, recorded_at)
    VALUES (v_id, p_program_id, p_org_unit_id, p_organization_id, COALESCE(p_relation_type,'delivery'),
        p_valid_from, p_valid_to, COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        p_observation_id, p_decision_id, COALESCE(p_recorded_at, clock_timestamp()));
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, jsonb_build_object('id', v_id));
    END IF;
    RETURN v_id;
END $$;

CREATE OR REPLACE FUNCTION prg.add_implementation_unit(
    p_token text, p_organization_id uuid, p_implementation_id uuid, p_org_unit_id uuid,
    p_relation_type text DEFAULT 'delivery',
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'prg.add_implementation_unit:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_id uuid;
    v_orgs uuid[];
    v_unit_org uuid;
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'implementation_unit', p_implementation_id::text, 'not_applicable', 'canonical');
    v_orgs := prv.canonical_owner_orgs('implementation', p_implementation_id);
    IF v_orgs IS NULL OR cardinality(v_orgs) = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'implementation_not_found', ERRCODE = '23503';
    END IF;
    IF NOT (p_organization_id = ANY(v_orgs)) THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'implementation_organization_not_owner', ERRCODE = '42501';
    END IF;
    SELECT organization_id INTO v_unit_org FROM core.org_unit WHERE id = p_org_unit_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'unit_not_found', ERRCODE = '23503';
    END IF;
    SELECT array_agg(DISTINCT x ORDER BY x) INTO v_orgs
      FROM unnest(v_orgs || ARRAY[v_unit_org, p_organization_id]) x WHERE x IS NOT NULL;
    PERFORM gov.authorize_joint(p_token, 'edit', v_orgs, 'academic',
        'implementation_unit', p_implementation_id::text, 'not_applicable', 'canonical');
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'impl', p_implementation_id,
            'unit', p_org_unit_id, 'type', p_relation_type, 'vf', p_valid_from, 'vt', p_valid_to,
            'vfo', p_valid_from_open, 'vto', p_valid_to_open, 'obs', p_observation_id,
            'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN (v_stored ->> 'id')::uuid; END IF;
    END IF;
    v_id := CASE WHEN p_idempotency_key IS NOT NULL
        THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':implementation_unit') ELSE gen_random_uuid() END;
    INSERT INTO prg.implementation_unit(id, implementation_id, org_unit_id, provenance_organization_id,
        relation_type, valid_from, valid_to, valid_from_open, valid_to_open,
        observation_id, decision_id, recorded_at)
    VALUES (v_id, p_implementation_id, p_org_unit_id, p_organization_id, COALESCE(p_relation_type,'delivery'),
        p_valid_from, p_valid_to, COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        p_observation_id, p_decision_id, COALESCE(p_recorded_at, clock_timestamp()));
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, jsonb_build_object('id', v_id));
    END IF;
    RETURN v_id;
END $$;

CREATE OR REPLACE FUNCTION prg.add_implementation_campus(
    p_token text, p_organization_id uuid, p_implementation_id uuid, p_campus_id uuid,
    p_relation_role text DEFAULT 'delivery',
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'prg.add_implementation_campus:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_id uuid;
    v_orgs uuid[];
    v_campus_orgs uuid[];
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'implementation_campus', p_implementation_id::text, 'not_applicable', 'canonical');
    v_orgs := prv.canonical_owner_orgs('implementation', p_implementation_id);
    IF v_orgs IS NULL OR cardinality(v_orgs) = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'implementation_not_found', ERRCODE = '23503';
    END IF;
    IF NOT (p_organization_id = ANY(v_orgs)) THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'implementation_organization_not_owner', ERRCODE = '42501';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM core.campus WHERE id = p_campus_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'campus_not_found', ERRCODE = '23503';
    END IF;
    v_campus_orgs := prv.canonical_owner_orgs('campus', p_campus_id);
    IF v_campus_orgs IS NULL OR cardinality(v_campus_orgs) = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'campus_not_found', ERRCODE = '23503';
    END IF;
    SELECT array_agg(DISTINCT x ORDER BY x) INTO v_orgs
      FROM unnest(v_orgs || v_campus_orgs || ARRAY[p_organization_id]) x WHERE x IS NOT NULL;
    PERFORM gov.authorize_joint(p_token, 'edit', v_orgs, 'academic',
        'implementation_campus', p_implementation_id::text, 'not_applicable', 'canonical');
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'impl', p_implementation_id,
            'campus', p_campus_id, 'role', p_relation_role, 'vf', p_valid_from, 'vt', p_valid_to,
            'vfo', p_valid_from_open, 'vto', p_valid_to_open, 'obs', p_observation_id,
            'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN (v_stored ->> 'id')::uuid; END IF;
    END IF;
    v_id := CASE WHEN p_idempotency_key IS NOT NULL
        THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':implementation_campus') ELSE gen_random_uuid() END;
    INSERT INTO prg.implementation_campus(id, implementation_id, campus_id, provenance_organization_id,
        relation_role, valid_from, valid_to, valid_from_open, valid_to_open,
        observation_id, decision_id, recorded_at)
    VALUES (v_id, p_implementation_id, p_campus_id, p_organization_id, COALESCE(p_relation_role,'delivery'),
        p_valid_from, p_valid_to, COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        p_observation_id, p_decision_id, COALESCE(p_recorded_at, clock_timestamp()));
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, jsonb_build_object('id', v_id));
    END IF;
    RETURN v_id;
END $$;

CREATE OR REPLACE FUNCTION prg.add_implementation_participant(
    p_token text, p_organization_id uuid, p_implementation_id uuid, p_participant_organization_id uuid,
    p_role text DEFAULT 'partner', p_access_scope text DEFAULT NULL,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'prg.add_implementation_participant:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_id uuid;
    v_orgs uuid[];
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'implementation_participant', p_implementation_id::text, 'not_applicable', 'canonical');
    v_orgs := prv.canonical_owner_orgs('implementation', p_implementation_id);
    IF v_orgs IS NULL OR cardinality(v_orgs) = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'implementation_not_found', ERRCODE = '23503';
    END IF;
    IF NOT (p_organization_id = ANY(v_orgs)) THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'implementation_organization_not_owner', ERRCODE = '42501';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM core.organization WHERE id = p_participant_organization_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'organization_not_found', ERRCODE = '23503';
    END IF;
    SELECT array_agg(DISTINCT x ORDER BY x) INTO v_orgs
      FROM unnest(v_orgs || ARRAY[p_participant_organization_id, p_organization_id]) x WHERE x IS NOT NULL;
    PERFORM gov.authorize_joint(p_token, 'edit', v_orgs, 'academic',
        'implementation_participant', p_implementation_id::text, 'not_applicable', 'canonical');
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'impl', p_implementation_id,
            'participant', p_participant_organization_id, 'role', p_role, 'scope', p_access_scope,
            'obs', p_observation_id, 'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN (v_stored ->> 'id')::uuid; END IF;
    END IF;
    v_id := CASE WHEN p_idempotency_key IS NOT NULL
        THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':participant') ELSE gen_random_uuid() END;
    INSERT INTO prg.implementation_participant(id, implementation_id, organization_id, provenance_organization_id,
        role, access_scope, observation_id, decision_id, recorded_at)
    VALUES (v_id, p_implementation_id, p_participant_organization_id, p_organization_id,
        p_role, p_access_scope, p_observation_id, p_decision_id, COALESCE(p_recorded_at, clock_timestamp()));
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, jsonb_build_object('id', v_id));
    END IF;
    RETURN v_id;
END $$;


CREATE OR REPLACE FUNCTION prg.program_relation_guard() RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_span daterange;
    v_cycle boolean;
BEGIN
    IF NEW.source_program_id = NEW.target_program_id THEN
        RAISE EXCEPTION USING MESSAGE = 'self_loop', ERRCODE = '23514';
    END IF;
    IF NEW.relation_type = 'successor' THEN
        PERFORM pg_advisory_xact_lock(hashtextextended('prg:program_relations:global', 0));
        v_span := core._period_span(NEW.valid_from, NEW.valid_to, NEW.valid_from_open, NEW.valid_to_open);
        WITH RECURSIVE edges(from_id, to_id, span) AS (
            SELECT r.source_program_id, r.target_program_id,
                   core._period_span(r.valid_from, r.valid_to, r.valid_from_open, r.valid_to_open)
              FROM prg.program_relation r
             WHERE r.relation_type = 'successor'
        ), walk(current_id, span, visited) AS (
            SELECT NEW.target_program_id, v_span, ARRAY[NEW.target_program_id]
            UNION ALL
            SELECT e.to_id, w.span * e.span, w.visited || e.to_id
              FROM walk w JOIN edges e ON e.from_id = w.current_id
             WHERE NOT isempty(w.span * e.span)
               AND (e.to_id = NEW.source_program_id OR NOT e.to_id = ANY(w.visited))
        )
        SELECT EXISTS (
            SELECT 1 FROM walk WHERE current_id = NEW.source_program_id AND NOT isempty(span)
        ) INTO v_cycle;
        IF v_cycle THEN
            RAISE EXCEPTION USING MESSAGE = 'program_relation_cycle', ERRCODE = '23514';
        END IF;
    END IF;
    RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION prg.create_program_relation(
    p_token text, p_organization_id uuid, p_source_program_id uuid, p_target_program_id uuid,
    p_relation_type text, p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_status text DEFAULT 'active', p_source_ref text DEFAULT NULL,
    p_observation_id uuid DEFAULT NULL, p_decision_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'prg.create_program_relation:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_id uuid;
    v_orgs uuid[];
    v_src_orgs uuid[];
    v_tgt_orgs uuid[];
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'program_relation', p_source_program_id::text, 'not_applicable', 'canonical');
    v_src_orgs := prv.canonical_owner_orgs('program', p_source_program_id);
    v_tgt_orgs := prv.canonical_owner_orgs('program', p_target_program_id);
    IF v_src_orgs IS NULL OR cardinality(v_src_orgs) = 0
       OR v_tgt_orgs IS NULL OR cardinality(v_tgt_orgs) = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'program_not_found', ERRCODE = '23503';
    END IF;
    SELECT array_agg(DISTINCT x ORDER BY x) INTO v_orgs
      FROM unnest(v_src_orgs || v_tgt_orgs || ARRAY[p_organization_id]) x WHERE x IS NOT NULL;
    IF NOT (p_organization_id = ANY(v_src_orgs) OR p_organization_id = ANY(v_tgt_orgs)) THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'relation_organization_not_owner', ERRCODE = '42501';
    END IF;
    PERFORM gov.authorize_joint(p_token, 'edit', v_orgs, 'academic',
        'program_relation', p_source_program_id::text, 'not_applicable', 'canonical');
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'source', p_source_program_id,
            'target', p_target_program_id, 'type', p_relation_type, 'vf', p_valid_from, 'vt', p_valid_to,
            'vfo', p_valid_from_open, 'vto', p_valid_to_open, 'status', p_status,
            'source_ref', p_source_ref, 'obs', p_observation_id, 'dec', p_decision_id, 'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN (v_stored ->> 'id')::uuid; END IF;
    END IF;
    v_id := CASE WHEN p_idempotency_key IS NOT NULL
        THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':relation') ELSE gen_random_uuid() END;
    INSERT INTO prg.program_relation(id, organization_id, source_program_id, target_program_id, relation_type,
        valid_from, valid_to, valid_from_open, valid_to_open, status, source_ref,
        observation_id, decision_id, recorded_at)
    VALUES (v_id, p_organization_id, p_source_program_id, p_target_program_id, p_relation_type,
        p_valid_from, p_valid_to, COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        COALESCE(p_status,'active'), p_source_ref, p_observation_id, p_decision_id,
        COALESCE(p_recorded_at, clock_timestamp()));
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, jsonb_build_object('id', v_id));
    END IF;
    RETURN v_id;
END $$;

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
        observation_id, decision_id, recorded_at)
    VALUES (v_owner_lead, v_program, p_organization_id, p_organization_id, 'lead',
        p_observation_id, p_decision_id, v_recorded);
    FOREACH v_partner IN ARRAY p_partner_organization_ids LOOP
        v_owner_partner := CASE WHEN p_idempotency_key IS NOT NULL
            THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':owner:partner:' || v_partner::text)
            ELSE gen_random_uuid() END;
        INSERT INTO prg.program_owner(id, program_id, organization_id, provenance_organization_id, role,
            observation_id, decision_id, recorded_at)
        VALUES (v_owner_partner, v_program, v_partner, p_organization_id, 'partner',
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
        observation_id, decision_id, recorded_at)
    VALUES (v_part_lead, p_organization_id, p_organization_id, v_agreement, p_organization_id, 'lead', 'lead',
        p_observation_id, p_decision_id, v_recorded);
    FOREACH v_partner IN ARRAY p_partner_organization_ids LOOP
        v_part_partner := CASE WHEN p_idempotency_key IS NOT NULL
            THEN prv.deterministic_uuid(v_scope, p_idempotency_key || ':participant:partner:' || v_partner::text)
            ELSE gen_random_uuid() END;
        INSERT INTO core.joint_agreement_participant(id, organization_id, provenance_organization_id,
            agreement_id, participant_organization_id, role, access_scope,
            observation_id, decision_id, recorded_at)
        VALUES (v_part_partner, p_organization_id, p_organization_id, v_agreement, v_partner, 'partner', 'partner',
            p_observation_id, p_decision_id, v_recorded);
    END LOOP;
    v_result := jsonb_build_object('entity_id', v_program, 'version_id', v_program_version,
        'agreement_id', v_agreement, 'agreement_version_id', v_agreement_version);
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;


-- ============================================================
-- 9. Accepted fact receipts and checked historical/read helpers
-- ============================================================
CREATE OR REPLACE FUNCTION prv.accepted_fact_guard() RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_pred prv.predicate%ROWTYPE;
    v_actual jsonb;
    v_expected char(64);
    v_entity uuid;
    v_decision gov.editorial_decision%ROWTYPE;
    v_owner_orgs uuid[];
BEGIN
    IF TG_OP = 'UPDATE' THEN
        IF (to_jsonb(OLD) - 'status' - 'retracted_at') IS DISTINCT FROM (to_jsonb(NEW) - 'status' - 'retracted_at') THEN
            RAISE EXCEPTION USING MESSAGE = 'immutable_record', ERRCODE = '55000';
        END IF;
        IF NOT (OLD.status IN ('accepted','superseded','stale') AND NEW.status = 'retracted'
                AND OLD.retracted_at IS NULL AND NEW.retracted_at IS NOT NULL) THEN
            RAISE EXCEPTION USING MESSAGE = 'invalid_receipt_transition', ERRCODE = '23514';
        END IF;
        RETURN NEW;
    END IF;
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION USING MESSAGE = 'immutable_record', ERRCODE = '55000';
    END IF;
    IF NEW.recorded_at IS NULL THEN
        NEW.recorded_at := clock_timestamp();
    END IF;
    IF NEW.valid_from_open AND NEW.valid_from IS NOT NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'open_with_value', ERRCODE = '23514';
    END IF;
    IF NEW.valid_to_open AND NEW.valid_to IS NOT NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'open_with_value', ERRCODE = '23514';
    END IF;
    IF NEW.valid_from IS NOT NULL AND NEW.valid_to IS NOT NULL AND NEW.valid_from > NEW.valid_to THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_interval', ERRCODE = '23514';
    END IF;
    SELECT * INTO v_pred FROM prv.predicate WHERE code = NEW.predicate;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'unknown_predicate', ERRCODE = '23503';
    END IF;
    IF NEW.value_type <> v_pred.value_type THEN
        RAISE EXCEPTION USING MESSAGE = 'value_type_mismatch', ERRCODE = '23514';
    END IF;
    IF NOT (NEW.canonical_target_kind = ANY(v_pred.applicable_kinds)) THEN
        RAISE EXCEPTION USING MESSAGE = 'predicate_scope_mismatch', ERRCODE = '23514';
    END IF;
    IF NEW.schema_version <> '1' OR NEW.canonicalization_version <> '1' THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_schema_version', ERRCODE = '23514';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM prv.version_catalog
                   WHERE kind = NEW.canonical_target_kind AND version_id = NEW.canonical_version_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'canonical_version_missing', ERRCODE = '23503';
    END IF;
    IF prv.canonical_entity(NEW.canonical_target_kind, NEW.canonical_version_id) <> NEW.canonical_target_id THEN
        RAISE EXCEPTION USING MESSAGE = 'canonical_target_mismatch', ERRCODE = '23514';
    END IF;
    IF NEW.subject_kind <> NEW.canonical_target_kind OR NEW.subject_id <> NEW.canonical_target_id THEN
        RAISE EXCEPTION USING MESSAGE = 'subject_mismatch', ERRCODE = '23514';
    END IF;
    v_actual := prv.canonical_value(NEW.canonical_target_kind, NEW.canonical_version_id, NEW.predicate);
    v_expected := prv.json_digest(v_actual);
    IF NEW.value_digest IS DISTINCT FROM v_expected THEN
        RAISE EXCEPTION USING MESSAGE = 'value_digest_mismatch', ERRCODE = '23514';
    END IF;
    SELECT * INTO v_decision FROM gov.editorial_decision WHERE id = NEW.decision_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'missing_decision', ERRCODE = '23503';
    END IF;
    IF v_decision.status <> 'effective' OR v_decision.organization_id <> NEW.organization_id
       OR v_decision.decision_kind NOT IN ('accept','correct','other','publish','rename','resolve') THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_decision', ERRCODE = '23514';
    END IF;
    v_owner_orgs := prv.canonical_owner_orgs(NEW.canonical_target_kind, NEW.canonical_target_id);
    IF v_owner_orgs IS NULL OR cardinality(v_owner_orgs) = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_scope', DETAIL = 'missing_canonical_owner', ERRCODE = '23514';
    END IF;
    IF NOT (NEW.organization_id = ANY(v_owner_orgs)) THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_scope', DETAIL = 'receipt_organization_not_canonical_owner', ERRCODE = '23514';
    END IF;
    IF NEW.recorded_at < v_decision.decided_at THEN
        RAISE EXCEPTION USING MESSAGE = 'temporal_order_violation', ERRCODE = '23514';
    END IF;
    IF NEW.supersedes_id IS NOT NULL THEN
        IF NOT EXISTS (
            SELECT 1 FROM prv.accepted_fact prev_fact
             WHERE prev_fact.id = NEW.supersedes_id
               AND prev_fact.organization_id = NEW.organization_id
               AND prev_fact.canonical_target_kind = NEW.canonical_target_kind
               AND prev_fact.canonical_target_id = NEW.canonical_target_id
               AND prev_fact.predicate = NEW.predicate
               AND prev_fact.recorded_at <= NEW.recorded_at
        ) THEN
            RAISE EXCEPTION USING MESSAGE = 'invalid_supersedes', ERRCODE = '23514';
        END IF;
    END IF;
    RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION prv.assert_receipt(p_receipt_id uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_fact prv.accepted_fact%ROWTYPE;
    v_claim prv.claim%ROWTYPE;
    v_obs prv.observation%ROWTYPE;
    v_claim_count int;
    v_scope_count int;
    v_owner_orgs uuid[];
    v_org uuid;
    v_actual jsonb;
    v_expected char(64);
BEGIN
    SELECT * INTO v_fact FROM prv.accepted_fact WHERE id = p_receipt_id;
    IF NOT FOUND THEN
        RETURN;
    END IF;
    v_owner_orgs := prv.canonical_owner_orgs(v_fact.canonical_target_kind, v_fact.canonical_target_id);
    IF v_owner_orgs IS NULL OR cardinality(v_owner_orgs) = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_scope', DETAIL = 'missing_canonical_owner', ERRCODE = '23514';
    END IF;
    IF NOT (v_fact.organization_id = ANY(v_owner_orgs)) THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_scope', DETAIL = 'receipt_organization_not_canonical_owner', ERRCODE = '23514';
    END IF;
    SELECT count(*) INTO v_claim_count FROM prv.accepted_fact_claim WHERE accepted_fact_id = p_receipt_id;
    IF v_claim_count < 1 THEN
        RAISE EXCEPTION USING MESSAGE = 'missing_basis', DETAIL = 'receipt requires at least one claim', ERRCODE = '23514';
    END IF;
    SELECT count(*) INTO v_scope_count FROM prv.accepted_fact_scope WHERE accepted_fact_id = p_receipt_id;
    IF v_scope_count < 1 THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_scope', ERRCODE = '23514';
    END IF;
    FOREACH v_org IN ARRAY v_owner_orgs LOOP
        IF NOT EXISTS (SELECT 1 FROM prv.accepted_fact_scope s
                       WHERE s.accepted_fact_id = p_receipt_id
                         AND s.scope_kind = 'organization' AND s.scope_id = v_org) THEN
            RAISE EXCEPTION USING MESSAGE = 'invalid_scope', DETAIL = 'scope does not include canonical owner organization', ERRCODE = '23514';
        END IF;
    END LOOP;
    v_actual := prv.canonical_value(v_fact.canonical_target_kind, v_fact.canonical_version_id, v_fact.predicate);
    v_expected := prv.json_digest(v_actual);
    IF v_fact.value_digest IS DISTINCT FROM v_expected THEN
        RAISE EXCEPTION USING MESSAGE = 'value_digest_mismatch', ERRCODE = '23514';
    END IF;
    FOR v_claim IN
        SELECT c.* FROM prv.claim c JOIN prv.accepted_fact_claim ac ON ac.claim_id = c.id
         WHERE ac.accepted_fact_id = p_receipt_id
         ORDER BY c.id
    LOOP
        IF v_claim.subject_kind <> v_fact.subject_kind OR v_claim.subject_id <> v_fact.subject_id
           OR v_claim.predicate <> v_fact.predicate THEN
            RAISE EXCEPTION USING MESSAGE = 'claim_mismatch', ERRCODE = '23514';
        END IF;
        IF v_claim.claim_status NOT IN ('candidate','accepted') THEN
            RAISE EXCEPTION USING MESSAGE = 'claim_not_acceptable', ERRCODE = '23514';
        END IF;
        IF v_claim.organization_id IS DISTINCT FROM v_fact.organization_id THEN
            RAISE EXCEPTION USING MESSAGE = 'claim_scope_mismatch', ERRCODE = '23514';
        END IF;
        IF prv.claim_value_json(v_claim.id) IS DISTINCT FROM v_actual THEN
            RAISE EXCEPTION USING MESSAGE = 'claim_value_mismatch', ERRCODE = '23514';
        END IF;
        IF v_claim.observation_id IS NULL THEN
            RAISE EXCEPTION USING MESSAGE = 'missing_evidence', DETAIL = 'claim observation is required', ERRCODE = '23514';
        END IF;
        SELECT * INTO v_obs FROM prv.observation WHERE id = v_claim.observation_id;
        IF NOT FOUND OR v_obs.extraction_status <> 'ok' THEN
            RAISE EXCEPTION USING MESSAGE = 'observation_not_accepted', ERRCODE = '23514';
        END IF;
        IF v_obs.organization_id IS DISTINCT FROM v_fact.organization_id THEN
            RAISE EXCEPTION USING MESSAGE = 'scope_mismatch', DETAIL = 'claim observation organization mismatch', ERRCODE = '23514';
        END IF;
        IF NOT EXISTS (
            SELECT 1 FROM prv.evidence_link el
             WHERE el.claim_id = v_claim.id
               AND el.observation_id = v_claim.observation_id
               AND el.organization_id = v_fact.organization_id
               AND el.availability_status = 'available'
        ) THEN
            RAISE EXCEPTION USING MESSAGE = 'missing_evidence', DETAIL = 'claim requires linked evidence', ERRCODE = '23514';
        END IF;
    END LOOP;
END $$;

CREATE OR REPLACE FUNCTION prv.accept_fact(
    p_token text, p_organization_id uuid, p_canonical_target_kind text,
    p_canonical_target_id uuid, p_canonical_version_id uuid, p_predicate text,
    p_claim_ids uuid[], p_scope_kind text, p_scope_id uuid, p_decision_id uuid,
    p_policy_ref text DEFAULT NULL,
    p_valid_from date DEFAULT NULL, p_valid_to date DEFAULT NULL,
    p_valid_from_open boolean DEFAULT false, p_valid_to_open boolean DEFAULT false,
    p_supersedes_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL, p_recorded_at timestamptz DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'prv.accept_fact:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_pred prv.predicate%ROWTYPE;
    v_actual jsonb;
    v_value_digest char(64);
    v_receipt uuid;
    v_claim uuid;
    v_entity uuid;
    v_result jsonb;
    v_recorded timestamptz := COALESCE(p_recorded_at, clock_timestamp());
    v_owner_orgs uuid[];
    v_orgs uuid[];
    v_decision gov.editorial_decision%ROWTYPE;
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'accepted_fact', p_canonical_target_id::text, 'not_applicable', 'canonical');
    SELECT * INTO v_decision FROM gov.editorial_decision WHERE id = p_decision_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'missing_decision', ERRCODE = '23503';
    END IF;
    IF v_decision.status <> 'effective' OR v_decision.organization_id <> p_organization_id
       OR v_decision.decision_kind NOT IN ('accept','correct','other','publish','rename','resolve') THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_decision', ERRCODE = '23514';
    END IF;
    IF p_claim_ids IS NULL OR cardinality(p_claim_ids) = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'missing_basis', ERRCODE = '23514';
    END IF;
    SELECT * INTO v_pred FROM prv.predicate WHERE code = p_predicate;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'unknown_predicate', ERRCODE = '23503';
    END IF;
    IF NOT p_canonical_target_kind = ANY(v_pred.applicable_kinds) THEN
        RAISE EXCEPTION USING MESSAGE = 'predicate_scope_mismatch', ERRCODE = '23514';
    END IF;
    v_owner_orgs := prv.canonical_owner_orgs(p_canonical_target_kind, p_canonical_target_id);
    IF v_owner_orgs IS NULL OR cardinality(v_owner_orgs) = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_scope', DETAIL = 'missing_canonical_owner', ERRCODE = '23514';
    END IF;
    IF NOT (p_organization_id = ANY(v_owner_orgs)) THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'receipt_organization_not_canonical_owner', ERRCODE = '42501';
    END IF;
    SELECT array_agg(DISTINCT x ORDER BY x) INTO v_orgs
      FROM unnest(v_owner_orgs || ARRAY[p_organization_id]) x WHERE x IS NOT NULL;
    PERFORM gov.authorize_joint(p_token, 'edit', v_orgs, 'academic',
        'accepted_fact', p_canonical_target_id::text, 'not_applicable', 'canonical');
    IF p_scope_kind IS NULL OR p_scope_id IS NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_scope', ERRCODE = '23514';
    END IF;
    IF p_scope_kind <> 'organization' OR NOT (p_scope_id = ANY(v_owner_orgs)) THEN
        IF p_scope_kind IN ('organization','program','campus') THEN
            RAISE EXCEPTION USING MESSAGE = 'invalid_scope', DETAIL = 'scope does not include canonical owner organization', ERRCODE = '23514';
        END IF;
    END IF;
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id,
            'tk', p_canonical_target_kind, 'tid', p_canonical_target_id, 'ver', p_canonical_version_id,
            'pred', p_predicate, 'claims', p_claim_ids, 'sk', p_scope_kind, 'sid', p_scope_id,
            'dec', p_decision_id, 'policy', p_policy_ref, 'vf', p_valid_from, 'vt', p_valid_to,
            'vfo', p_valid_from_open, 'vto', p_valid_to_open, 'sup', p_supersedes_id,
            'rec', p_recorded_at));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    v_actual := prv.canonical_value(p_canonical_target_kind, p_canonical_version_id, p_predicate);
    v_value_digest := prv.json_digest(v_actual);
    v_entity := prv.canonical_entity(p_canonical_target_kind, p_canonical_version_id);
    IF v_entity IS DISTINCT FROM p_canonical_target_id THEN
        RAISE EXCEPTION USING MESSAGE = 'canonical_target_mismatch', ERRCODE = '23514';
    END IF;
    INSERT INTO prv.accepted_fact(organization_id, subject_kind, subject_id,
        canonical_target_kind, canonical_target_id, canonical_version_id, predicate,
        value_type, value_digest, schema_version, canonicalization_version, decision_id,
        policy_ref, status, valid_from, valid_to, valid_from_open, valid_to_open,
        recorded_at, supersedes_id)
    VALUES (p_organization_id, p_canonical_target_kind, p_canonical_target_id,
        p_canonical_target_kind, p_canonical_target_id, p_canonical_version_id, p_predicate,
        v_pred.value_type, v_value_digest, '1', '1', p_decision_id,
        p_policy_ref, 'accepted', p_valid_from, p_valid_to,
        COALESCE(p_valid_from_open,false), COALESCE(p_valid_to_open,false),
        v_recorded, p_supersedes_id)
    RETURNING id INTO v_receipt;
    FOR v_claim IN SELECT DISTINCT x FROM unnest(p_claim_ids) x LOOP
        INSERT INTO prv.accepted_fact_claim(accepted_fact_id, claim_id)
        VALUES (v_receipt, v_claim);
    END LOOP;
    INSERT INTO prv.accepted_fact_scope(accepted_fact_id, scope_kind, scope_id)
    VALUES (v_receipt, p_scope_kind, p_scope_id)
    ON CONFLICT DO NOTHING;
    INSERT INTO prv.accepted_fact_scope(accepted_fact_id, scope_kind, scope_id)
    SELECT v_receipt, 'organization', x
      FROM unnest(v_owner_orgs) x
    ON CONFLICT DO NOTHING;
    PERFORM prv.assert_receipt(v_receipt);
    v_result := jsonb_build_object('id', v_receipt, 'value_digest', v_value_digest,
        'canonical_version_id', p_canonical_version_id);
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;

CREATE OR REPLACE FUNCTION prv.retract_fact(
    p_token text, p_organization_id uuid, p_receipt_id uuid, p_decision_id uuid
) RETURNS timestamptz
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_ts timestamptz;
    v_fact prv.accepted_fact%ROWTYPE;
    v_orgs uuid[];
BEGIN
    PERFORM gov.require_permission(p_token, 'edit', p_organization_id, 'academic',
        'accepted_fact', p_receipt_id::text, 'not_applicable', 'canonical');
    SELECT * INTO v_fact FROM prv.accepted_fact WHERE id = p_receipt_id FOR UPDATE;
    IF NOT FOUND OR v_fact.status <> 'accepted' OR v_fact.retracted_at IS NOT NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'receipt_not_found_or_not_retractable', ERRCODE = '23503';
    END IF;
    IF v_fact.organization_id <> p_organization_id THEN
        RAISE EXCEPTION USING MESSAGE = 'scope_mismatch', ERRCODE = '23514';
    END IF;
    v_orgs := prv.canonical_owner_orgs(v_fact.canonical_target_kind, v_fact.canonical_target_id);
    IF v_orgs IS NULL OR cardinality(v_orgs) = 0 OR NOT (p_organization_id = ANY(v_orgs)) THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'organization_not_canonical_owner', ERRCODE = '42501';
    END IF;
    PERFORM gov.authorize_joint(p_token, 'edit', v_orgs, 'academic',
        'accepted_fact', p_receipt_id::text, 'not_applicable', 'canonical');
    IF NOT EXISTS (SELECT 1 FROM gov.editorial_decision d
                   WHERE d.id = p_decision_id AND d.organization_id = p_organization_id
                     AND d.status = 'effective' AND d.decision_kind IN ('retract','correct','other')) THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_decision', ERRCODE = '23503';
    END IF;
    v_ts := clock_timestamp();
    UPDATE prv.accepted_fact SET status = 'retracted', retracted_at = v_ts
     WHERE id = p_receipt_id AND status = 'accepted';
    RETURN v_ts;
END $$;

CREATE OR REPLACE FUNCTION prv.canonical_version_at_checked(
    p_token text, p_kind text, p_entity_id uuid, p_valid_on date, p_known_at timestamptz
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_orgs uuid[];
BEGIN
    v_orgs := prv.canonical_owner_orgs(p_kind, p_entity_id);
    IF v_orgs IS NULL OR cardinality(v_orgs) = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'missing_organization_scope', ERRCODE = '42501';
    END IF;
    PERFORM gov.authorize_joint(p_token, 'read', v_orgs, 'academic',
        p_kind, p_entity_id::text, 'not_applicable', 'canonical');
    RETURN prv.canonical_version_at(p_kind, p_entity_id, p_valid_on, p_known_at);
END $$;

CREATE OR REPLACE FUNCTION prv.canonical_history_checked(
    p_token text, p_kind text, p_entity_id uuid
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_orgs uuid[];
BEGIN
    v_orgs := prv.canonical_owner_orgs(p_kind, p_entity_id);
    IF v_orgs IS NULL OR cardinality(v_orgs) = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'missing_organization_scope', ERRCODE = '42501';
    END IF;
    PERFORM gov.authorize_joint(p_token, 'read', v_orgs, 'academic',
        p_kind, p_entity_id::text, 'not_applicable', 'canonical');
    RETURN prv.canonical_history(p_kind, p_entity_id);
END $$;

CREATE OR REPLACE FUNCTION prv.accepted_fact_at_checked(
    p_token text, p_predicate text, p_canonical_target_kind text,
    p_canonical_target_id uuid, p_valid_on date, p_known_at timestamptz
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_orgs uuid[];
BEGIN
    v_orgs := prv.canonical_owner_orgs(p_canonical_target_kind, p_canonical_target_id);
    IF v_orgs IS NULL OR cardinality(v_orgs) = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'missing_organization_scope', ERRCODE = '42501';
    END IF;
    PERFORM gov.authorize_joint(p_token, 'read', v_orgs, 'academic',
        p_canonical_target_kind, p_canonical_target_id::text, 'not_applicable', 'canonical');
    RETURN prv.accepted_fact_at(p_predicate, p_canonical_target_kind, p_canonical_target_id, p_valid_on, p_known_at);
END $$;

CREATE OR REPLACE FUNCTION idn.canonical_identity_checked(
    p_token text, p_kind text, p_id uuid
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_orgs uuid[];
    v_result uuid;
BEGIN
    v_orgs := prv.canonical_owner_orgs(p_kind, p_id);
    IF v_orgs IS NULL OR cardinality(v_orgs) = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'missing_organization_scope', ERRCODE = '42501';
    END IF;
    PERFORM gov.authorize_joint(p_token, 'read', v_orgs, 'academic',
        'identity', p_kind || ':' || p_id::text, 'not_applicable', 'canonical');
    v_result := idn.canonical_identity(p_kind, p_id);
    RETURN v_result;
END $$;

CREATE OR REPLACE FUNCTION idn.resolve_identity_at(
    p_kind text, p_id uuid, p_at timestamptz
) RETURNS uuid
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_cur uuid := p_id;
    v_next uuid;
    v_hops int := 0;
BEGIN
    IF p_at IS NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'missing_time', ERRCODE = '22023';
    END IF;
    LOOP
        IF EXISTS (
            SELECT 1 FROM idn.identity_redirect r
             WHERE r.relation_kind = 'split' AND r.from_kind = p_kind AND r.from_id = v_cur
               AND r.valid_from <= p_at AND (r.valid_to IS NULL OR p_at < r.valid_to)
        ) THEN
            RAISE EXCEPTION USING MESSAGE = 'ambiguous_identity_split', ERRCODE = '23514';
        END IF;
        SELECT r.to_id INTO v_next FROM idn.identity_redirect r
         WHERE r.relation_kind = 'merge' AND r.from_kind = p_kind AND r.from_id = v_cur
           AND r.valid_from <= p_at AND (r.valid_to IS NULL OR p_at < r.valid_to)
         ORDER BY r.valid_from DESC, r.id DESC LIMIT 1;
        IF NOT FOUND OR v_next IS NULL THEN
            RETURN v_cur;
        END IF;
        v_cur := v_next;
        v_hops := v_hops + 1;
        IF v_hops > 64 THEN
            RAISE EXCEPTION USING MESSAGE = 'identity_cycle', ERRCODE = '23514';
        END IF;
    END LOOP;
END $$;

CREATE OR REPLACE FUNCTION idn.resolve_identity_targets_at(
    p_kind text, p_id uuid, p_at timestamptz
) RETURNS uuid[]
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_base uuid;
    v_targets uuid[];
    v_cur uuid;
    v_next uuid;
    v_hops int;
BEGIN
    IF p_at IS NULL THEN
        RAISE EXCEPTION USING MESSAGE = 'missing_time', ERRCODE = '22023';
    END IF;
    v_cur := p_id;
    v_hops := 0;
    LOOP
        SELECT r.to_id INTO v_next FROM idn.identity_redirect r
         WHERE r.relation_kind = 'merge' AND r.from_kind = p_kind AND r.from_id = v_cur
           AND r.valid_from <= p_at AND (r.valid_to IS NULL OR p_at < r.valid_to)
         ORDER BY r.valid_from DESC, r.id DESC LIMIT 1;
        IF NOT FOUND OR v_next IS NULL THEN
            EXIT;
        END IF;
        v_cur := v_next;
        v_hops := v_hops + 1;
        IF v_hops > 64 THEN
            RAISE EXCEPTION USING MESSAGE = 'identity_cycle', ERRCODE = '23514';
        END IF;
    END LOOP;
    v_base := v_cur;
    SELECT array_agg(DISTINCT r.to_id ORDER BY r.to_id) INTO v_targets
      FROM idn.identity_redirect r
     WHERE r.relation_kind = 'split' AND r.from_kind = p_kind AND r.from_id = v_base
       AND r.valid_from <= p_at AND (r.valid_to IS NULL OR p_at < r.valid_to);
    IF v_targets IS NULL OR cardinality(v_targets) = 0 THEN
        RETURN ARRAY[v_base];
    END IF;
    RETURN v_targets;
END $$;

CREATE OR REPLACE FUNCTION idn.resolve_identity_at_checked(
    p_token text, p_kind text, p_id uuid, p_at timestamptz
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_orgs uuid[];
BEGIN
    v_orgs := prv.canonical_owner_orgs(p_kind, p_id);
    IF v_orgs IS NULL OR cardinality(v_orgs) = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'missing_organization_scope', ERRCODE = '42501';
    END IF;
    PERFORM gov.authorize_joint(p_token, 'read', v_orgs, 'academic',
        'identity', p_kind || ':' || p_id::text, 'not_applicable', 'canonical');
    RETURN idn.resolve_identity_at(p_kind, p_id, p_at);
END $$;

CREATE OR REPLACE FUNCTION idn.resolve_identity_targets_at_checked(
    p_token text, p_kind text, p_id uuid, p_at timestamptz
) RETURNS uuid[]
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_orgs uuid[];
BEGIN
    v_orgs := prv.canonical_owner_orgs(p_kind, p_id);
    IF v_orgs IS NULL OR cardinality(v_orgs) = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'missing_organization_scope', ERRCODE = '42501';
    END IF;
    PERFORM gov.authorize_joint(p_token, 'read', v_orgs, 'academic',
        'identity', p_kind || ':' || p_id::text, 'not_applicable', 'canonical');
    RETURN idn.resolve_identity_targets_at(p_kind, p_id, p_at);
END $$;

REVOKE EXECUTE ON FUNCTION idn.canonical_identity(text, uuid) FROM PUBLIC, andromeda_db2_importer, andromeda_db2_editor, andromeda_db2_reviewer, andromeda_db2_reader, andromeda_db2_service;
REVOKE EXECUTE ON FUNCTION idn.resolve_identity_at(text, uuid, timestamptz) FROM PUBLIC, andromeda_db2_importer, andromeda_db2_editor, andromeda_db2_reviewer, andromeda_db2_reader, andromeda_db2_service;
REVOKE EXECUTE ON FUNCTION prv.canonical_version_at(text, uuid, date, timestamptz) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION prv.canonical_history(text, uuid) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION prv.accepted_fact_at(text, text, uuid, date, timestamptz) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION prv.assert_receipt(uuid) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION prv.canonical_version_at_checked(text, text, uuid, date, timestamptz) TO andromeda_db2_reader, andromeda_db2_editor, andromeda_db2_reviewer, andromeda_db2_service;
GRANT EXECUTE ON FUNCTION prv.canonical_history_checked(text, text, uuid) TO andromeda_db2_reader, andromeda_db2_editor, andromeda_db2_reviewer, andromeda_db2_service;
GRANT EXECUTE ON FUNCTION prv.accepted_fact_at_checked(text, text, text, uuid, date, timestamptz) TO andromeda_db2_reader, andromeda_db2_editor, andromeda_db2_reviewer, andromeda_db2_service;
GRANT EXECUTE ON FUNCTION idn.canonical_identity_checked(text, text, uuid) TO andromeda_db2_reader, andromeda_db2_editor, andromeda_db2_reviewer, andromeda_db2_service;
GRANT EXECUTE ON FUNCTION idn.resolve_identity_at_checked(text, text, uuid, timestamptz) TO andromeda_db2_reader, andromeda_db2_editor, andromeda_db2_reviewer, andromeda_db2_service;
GRANT EXECUTE ON FUNCTION idn.resolve_identity_targets_at_checked(text, text, uuid, timestamptz) TO andromeda_db2_reader, andromeda_db2_editor, andromeda_db2_reviewer, andromeda_db2_service;


-- ============================================================
-- 10. Publication: coverage contract, reference sets, scope, provenance, concurrency
-- ============================================================
CREATE OR REPLACE FUNCTION pub.release_mutation_guard() RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION USING MESSAGE = 'release_immutable_delete', ERRCODE = '55000';
    END IF;
    IF (to_jsonb(OLD) - 'status' - 'manifest_digest' - 'validated_at'
        - 'coverage_kind' - 'coverage_criteria' - 'coverage_declared_at')
       IS DISTINCT FROM
       (to_jsonb(NEW) - 'status' - 'manifest_digest' - 'validated_at'
        - 'coverage_kind' - 'coverage_criteria' - 'coverage_declared_at') THEN
        RAISE EXCEPTION USING MESSAGE = 'release_immutable', ERRCODE = '55000';
    END IF;
    IF OLD.status = 'draft' AND NEW.status = 'draft' THEN
        IF OLD.coverage_kind IS DISTINCT FROM NEW.coverage_kind
           OR OLD.coverage_criteria IS DISTINCT FROM NEW.coverage_criteria
           OR OLD.coverage_declared_at IS DISTINCT FROM NEW.coverage_declared_at THEN
            IF NEW.coverage_kind NOT IN ('full','bounded') THEN
                RAISE EXCEPTION USING MESSAGE = 'invalid_coverage_kind', ERRCODE = '23514';
            END IF;
            RETURN NEW;
        END IF;
        RETURN NEW;
    END IF;
    IF OLD.coverage_kind IS DISTINCT FROM NEW.coverage_kind
       OR OLD.coverage_criteria IS DISTINCT FROM NEW.coverage_criteria
       OR OLD.coverage_declared_at IS DISTINCT FROM NEW.coverage_declared_at THEN
        RAISE EXCEPTION USING MESSAGE = 'release_immutable', ERRCODE = '55000';
    END IF;
    IF OLD.status = 'draft' AND NEW.status = 'validated' THEN
        IF NEW.manifest_digest IS NULL OR NEW.validated_at IS NULL THEN
            RAISE EXCEPTION USING MESSAGE = 'invalid_release_transition', ERRCODE = '23514';
        END IF;
        IF NEW.coverage_kind = 'legacy_undeclared' THEN
            RAISE EXCEPTION USING MESSAGE = 'coverage_undeclared', ERRCODE = '23514';
        END IF;
        RETURN NEW;
    END IF;
    IF OLD.status = 'validated' AND NEW.status IN ('archived','retracted') THEN
        IF NEW.manifest_digest IS DISTINCT FROM OLD.manifest_digest OR NEW.validated_at IS DISTINCT FROM OLD.validated_at THEN
            RAISE EXCEPTION USING MESSAGE = 'release_immutable', ERRCODE = '55000';
        END IF;
        RETURN NEW;
    END IF;
    RAISE EXCEPTION USING MESSAGE = 'invalid_release_transition', ERRCODE = '23514';
END $$;

CREATE OR REPLACE FUNCTION pub.manifest_content(p_kind text, p_ref uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_json jsonb;
    v_fields jsonb;
    v_participants jsonb;
BEGIN
    v_json := pub.canonical_entry(p_kind, p_ref);
    v_json := v_json - 'recorded_at';
    IF v_json ? 'fields' AND jsonb_typeof(v_json -> 'fields') = 'object' THEN
        v_fields := (v_json -> 'fields') - 'recorded_at';
        IF p_kind = 'joint_agreement' THEN
            SELECT COALESCE(jsonb_agg(jsonb_build_object(
                       'organization_id', p.participant_organization_id,
                       'role', p.role, 'access_scope', p.access_scope)
                       ORDER BY p.participant_organization_id, p.role), '[]'::jsonb)
              INTO v_participants
              FROM core.joint_agreement_participant p
              JOIN core.joint_agreement_version jv ON jv.entity_id = p.agreement_id
             WHERE jv.version_id = p_ref AND p.recorded_at <= jv.recorded_at;
            v_fields := jsonb_set(v_fields, '{participants}', v_participants);
        END IF;
        v_json := jsonb_set(v_json, '{fields}', v_fields);
    END IF;
    RETURN v_json;
END $$;

CREATE OR REPLACE FUNCTION pub.entry_provenance(p_kind text, p_ref uuid)
RETURNS TABLE(observation_id uuid, decision_id uuid)
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT vc.observation_id, vc.decision_id
      FROM prv.version_catalog vc
     WHERE p_kind IN ('organization','external_organization','org_unit','campus','direction',
                      'education_standard','program','profile','implementation','taxonomy_version',
                      'taxonomy_category')
       AND vc.kind = p_kind AND vc.version_id = p_ref
    UNION ALL
    SELECT d.observation_id, d.decision_id FROM core.entity_designation d
     WHERE p_kind = 'designation' AND d.id = p_ref
    UNION ALL
    SELECT r.observation_id, r.decision_id FROM core.org_relation r
     WHERE p_kind = 'org_relation' AND r.id = p_ref
    UNION ALL
    SELECT v.observation_id, v.decision_id FROM core.joint_agreement_version v
     WHERE p_kind = 'joint_agreement' AND v.version_id = p_ref
    UNION ALL
    SELECT c.observation_id, c.decision_id FROM prg.classifier_entry c
     WHERE p_kind = 'classifier_entry' AND c.id = p_ref
    UNION ALL
    SELECT o.observation_id, o.decision_id FROM prg.program_owner o
     WHERE p_kind = 'program_owner' AND o.id = p_ref
    UNION ALL
    SELECT u.observation_id, u.decision_id FROM prg.program_unit u
     WHERE p_kind = 'program_unit' AND u.id = p_ref
    UNION ALL
    SELECT u.observation_id, u.decision_id FROM prg.implementation_unit u
     WHERE p_kind = 'implementation_unit' AND u.id = p_ref
    UNION ALL
    SELECT c.observation_id, c.decision_id FROM prg.implementation_campus c
     WHERE p_kind = 'implementation_campus' AND c.id = p_ref
    UNION ALL
    SELECT p.observation_id, p.decision_id FROM prg.implementation_participant p
     WHERE p_kind = 'implementation_participant' AND p.id = p_ref
    UNION ALL
    SELECT r.observation_id, r.decision_id FROM prg.program_relation r
     WHERE p_kind = 'program_relation' AND r.id = p_ref
$$;

CREATE OR REPLACE FUNCTION pub.entry_references(p_kind text, p_ref uuid)
RETURNS TABLE(ref_kind text, ref_id uuid)
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_entity uuid;
    v_row record;
    v_subject_kind text;
    v_subject_id uuid;
    v_agreement uuid;
BEGIN
    IF p_kind IN ('organization','external_organization','taxonomy_version','education_standard') THEN
        RETURN;
    ELSIF p_kind = 'campus' THEN
        SELECT organization_id INTO v_entity FROM prv.version_catalog WHERE kind='campus' AND version_id=p_ref;
        RETURN QUERY SELECT 'organization'::text, v_entity;
    ELSIF p_kind = 'org_unit' THEN
        SELECT organization_id INTO v_entity FROM prv.version_catalog WHERE kind='org_unit' AND version_id=p_ref;
        RETURN QUERY SELECT 'organization'::text, v_entity;
    ELSIF p_kind = 'direction' THEN
        SELECT organization_id, (canonical_json -> 'fields' ->> 'classifier_entry_id')::uuid AS classifier_entry_id
          INTO v_row FROM prv.version_catalog WHERE kind='direction' AND version_id=p_ref;
        RETURN QUERY SELECT 'organization'::text, v_row.organization_id;
        IF v_row.classifier_entry_id IS NOT NULL THEN
            RETURN QUERY SELECT 'classifier_entry'::text, v_row.classifier_entry_id;
        END IF;
    ELSIF p_kind = 'program' THEN
        SELECT d.direction_id INTO v_entity FROM prv.version_catalog vc
          JOIN prg.program d ON d.id = vc.entity_id
         WHERE vc.kind='program' AND vc.version_id=p_ref;
        RETURN QUERY SELECT 'direction'::text, v_entity;
    ELSIF p_kind = 'profile' THEN
        SELECT pr.program_id INTO v_entity FROM prv.version_catalog vc
          JOIN prg.profile pr ON pr.id = vc.entity_id
         WHERE vc.kind='profile' AND vc.version_id=p_ref;
        RETURN QUERY SELECT 'program'::text, v_entity;
    ELSIF p_kind = 'implementation' THEN
        SELECT canonical_json -> 'fields' AS fields INTO v_row FROM prv.version_catalog
         WHERE kind='implementation' AND version_id=p_ref;
        RETURN QUERY SELECT 'program'::text, (v_row.fields ->> 'program_id')::uuid;
        IF v_row.fields ->> 'profile_id' IS NOT NULL THEN
            RETURN QUERY SELECT 'profile'::text, (v_row.fields ->> 'profile_id')::uuid;
        END IF;
        IF v_row.fields ->> 'standard_id' IS NOT NULL THEN
            RETURN QUERY SELECT 'education_standard'::text, (v_row.fields ->> 'standard_id')::uuid;
        END IF;
        IF v_row.fields ->> 'joint_agreement_id' IS NOT NULL THEN
            RETURN QUERY SELECT 'joint_agreement'::text, (v_row.fields ->> 'joint_agreement_id')::uuid;
        END IF;
    ELSIF p_kind = 'taxonomy_category' THEN
        SELECT canonical_json -> 'fields' AS fields INTO v_row FROM prv.version_catalog
         WHERE kind='taxonomy_category' AND version_id=p_ref;
        RETURN QUERY SELECT 'taxonomy_version'::text, (v_row.fields ->> 'taxonomy_version_id')::uuid;
        IF v_row.fields ->> 'parent_category_id' IS NOT NULL THEN
            RETURN QUERY SELECT 'taxonomy_category'::text, (v_row.fields ->> 'parent_category_id')::uuid;
        END IF;
    ELSIF p_kind = 'designation' THEN
        SELECT subject_kind, subject_id INTO v_subject_kind, v_subject_id FROM core.entity_designation WHERE id=p_ref;
        IF v_subject_kind IN ('organization','org_unit','direction','program','profile','implementation','campus','external_organization') THEN
            RETURN QUERY SELECT v_subject_kind, v_subject_id;
        END IF;
    ELSIF p_kind = 'org_relation' THEN
        SELECT from_kind, from_id, to_kind, to_id INTO v_row FROM core.org_relation WHERE id=p_ref;
        RETURN QUERY SELECT v_row.from_kind, v_row.from_id;
        IF v_row.to_id IS NOT NULL THEN
            RETURN QUERY SELECT v_row.to_kind, v_row.to_id;
        END IF;
    ELSIF p_kind = 'program_owner' THEN
        SELECT program_id, organization_id INTO v_row FROM prg.program_owner WHERE id=p_ref;
        RETURN QUERY SELECT 'program'::text, v_row.program_id;
        RETURN QUERY SELECT 'organization'::text, v_row.organization_id;
    ELSIF p_kind = 'program_unit' THEN
        SELECT program_id, org_unit_id INTO v_row FROM prg.program_unit WHERE id=p_ref;
        RETURN QUERY SELECT 'program'::text, v_row.program_id;
        RETURN QUERY SELECT 'org_unit'::text, v_row.org_unit_id;
    ELSIF p_kind = 'implementation_unit' THEN
        SELECT implementation_id, org_unit_id INTO v_row FROM prg.implementation_unit WHERE id=p_ref;
        RETURN QUERY SELECT 'implementation'::text, v_row.implementation_id;
        RETURN QUERY SELECT 'org_unit'::text, v_row.org_unit_id;
    ELSIF p_kind = 'implementation_campus' THEN
        SELECT implementation_id, campus_id INTO v_row FROM prg.implementation_campus WHERE id=p_ref;
        RETURN QUERY SELECT 'implementation'::text, v_row.implementation_id;
        RETURN QUERY SELECT 'campus'::text, v_row.campus_id;
    ELSIF p_kind = 'implementation_participant' THEN
        SELECT implementation_id, organization_id INTO v_row FROM prg.implementation_participant WHERE id=p_ref;
        RETURN QUERY SELECT 'implementation'::text, v_row.implementation_id;
        RETURN QUERY SELECT 'organization'::text, v_row.organization_id;
    ELSIF p_kind = 'program_relation' THEN
        SELECT source_program_id, target_program_id INTO v_row FROM prg.program_relation WHERE id=p_ref;
        RETURN QUERY SELECT 'program'::text, v_row.source_program_id;
        RETURN QUERY SELECT 'program'::text, v_row.target_program_id;
    ELSIF p_kind = 'joint_agreement' THEN
        SELECT v.entity_id INTO v_agreement FROM core.joint_agreement_version v WHERE v.version_id=p_ref;
        IF v_agreement IS NULL THEN
            RAISE EXCEPTION USING MESSAGE = 'canonical_entry_missing', ERRCODE = '23503';
        END IF;
        RETURN QUERY
            SELECT 'program'::text, ja.program_id
              FROM core.joint_agreement ja WHERE ja.id = v_agreement
            UNION
            SELECT 'organization'::text, ja.organization_id
              FROM core.joint_agreement ja WHERE ja.id = v_agreement
            UNION
            SELECT 'organization'::text, jp.participant_organization_id
              FROM core.joint_agreement_participant jp
              JOIN core.joint_agreement_version jv ON jv.entity_id = jp.agreement_id
             WHERE jp.agreement_id = v_agreement AND jv.version_id = p_ref
               AND jp.recorded_at <= jv.recorded_at;
    ELSIF p_kind = 'classifier_entry' THEN
        SELECT standard_id INTO v_entity FROM prg.classifier_entry WHERE id=p_ref;
        IF v_entity IS NOT NULL THEN
            RETURN QUERY SELECT 'education_standard'::text, v_entity;
        END IF;
    ELSE
        RAISE EXCEPTION USING MESSAGE = 'manifest_unknown_component', ERRCODE = '22023';
    END IF;
END $$;

CREATE OR REPLACE FUNCTION pub.compute_manifest_digest(p_release_id uuid) RETURNS char(64)
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT prv.json_digest(jsonb_build_object('entries', COALESCE(jsonb_agg(
        jsonb_build_object(
            'kind', e.component_kind, 'ref', e.row_version_ref, 'scope', e.scope_org_id,
            'digest', e.content_digest, 'schema', e.entry_schema_version, 'required', e.required,
            'references', COALESCE(r.refs, '[]'::jsonb))
        ORDER BY e.component_kind, e.row_version_ref), '[]'::jsonb)))
      FROM pub.release_manifest_entry e
      LEFT JOIN (
          SELECT m.entry_id,
                 jsonb_agg(jsonb_build_object('kind', m.referenced_kind, 'ref', m.referenced_ref)
                           ORDER BY m.referenced_kind, m.referenced_ref) AS refs
            FROM pub.release_manifest_reference m
            JOIN pub.release_manifest_entry me ON me.id = m.entry_id
           WHERE me.release_id = p_release_id
           GROUP BY m.entry_id
      ) r ON r.entry_id = e.id
     WHERE e.release_id = p_release_id
$$;

CREATE OR REPLACE FUNCTION pub.release_required_orgs(p_release_id uuid) RETURNS uuid[]
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_orgs uuid[];
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pub.release WHERE id = p_release_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'release_not_found', ERRCODE = '23503';
    END IF;
    SELECT array_agg(DISTINCT x ORDER BY x) INTO v_orgs
      FROM (
        SELECT r.scope_org_id AS x FROM pub.release r WHERE r.id = p_release_id
        UNION ALL
        SELECT unnest(pub.entry_owner_orgs(e.component_kind, e.row_version_ref)) AS x
          FROM pub.release_manifest_entry e WHERE e.release_id = p_release_id
      ) s
     WHERE x IS NOT NULL;
    RETURN COALESCE(v_orgs, ARRAY[]::uuid[]);
END $$;


CREATE OR REPLACE FUNCTION pub._required_full_snapshot(p_scope_org uuid, p_eval_at timestamptz)
RETURNS TABLE(component_kind text, row_version_ref uuid)
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
    WITH
    eligible_programs AS (
        SELECT p.id
          FROM prg.program p
          JOIN prg.direction d ON d.id = p.direction_id
         WHERE d.organization_id = p_scope_org
            OR EXISTS (SELECT 1 FROM prg.program_owner po
                        WHERE po.program_id = p.id AND po.organization_id = p_scope_org)
    ),
    eligible_profiles AS (
        SELECT pr.id FROM prg.profile pr WHERE pr.program_id IN (SELECT id FROM eligible_programs)
    ),
    eligible_implementations AS (
        SELECT i.id FROM prg.implementation i WHERE i.program_id IN (SELECT id FROM eligible_programs)
        UNION
        SELECT ip.implementation_id FROM prg.implementation_participant ip WHERE ip.organization_id = p_scope_org
        UNION
        SELECT iv.entity_id FROM prg.implementation_version iv
          JOIN core.joint_agreement_participant jp ON jp.agreement_id = iv.joint_agreement_id
         WHERE jp.participant_organization_id = p_scope_org
        UNION
        SELECT iv.entity_id FROM prg.implementation_version iv
          JOIN core.joint_agreement ja ON ja.id = iv.joint_agreement_id
         WHERE ja.organization_id = p_scope_org
    ),
    eligible_agreements AS (
        SELECT ja.id FROM core.joint_agreement ja
         WHERE ja.organization_id = p_scope_org
            OR ja.program_id IN (SELECT id FROM eligible_programs)
        UNION
        SELECT jp.agreement_id FROM core.joint_agreement_participant jp
         WHERE jp.participant_organization_id = p_scope_org
    ),
    eligible_campuses AS (
        SELECT cv.entity_id AS id FROM core.campus_version cv WHERE cv.organization_id = p_scope_org
        UNION
        SELECT co.campus_id FROM core.campus_organization co
         WHERE co.organization_id = p_scope_org OR co.target_organization_id = p_scope_org
    ),
    eligible_units AS (
        SELECT id FROM core.org_unit WHERE organization_id = p_scope_org
    ),
    eligible_directions AS (
        SELECT id FROM prg.direction WHERE organization_id = p_scope_org
    ),
    eligible_standards AS (
        SELECT id FROM prg.education_standard WHERE organization_id = p_scope_org
    ),
    eligible_external_orgs AS (
        SELECT id FROM core.external_organization WHERE organization_id = p_scope_org
    ),
    eligible_taxonomy_versions AS (
        SELECT v.id FROM cls.taxonomy_version v
          LEFT JOIN cls.taxonomy t ON t.id = v.taxonomy_id
         WHERE v.organization_id = p_scope_org OR t.organization_id = p_scope_org
    ),
    eligible_classifiers AS (
        SELECT ce.id FROM prg.classifier_entry ce
         WHERE ce.organization_id = p_scope_org
            OR ce.standard_id IN (SELECT id FROM eligible_standards)
    ),
    eligible_relations AS (
        SELECT r.id FROM core.org_relation r
         WHERE r.recorded_at <= p_eval_at
           AND (r.retracted_at IS NULL OR r.retracted_at > p_eval_at)
           AND p_scope_org = ANY(prv.canonical_owner_orgs('org_relation', r.id))
    ),
    eligible_designations AS (
        SELECT d.id FROM core.entity_designation d
         WHERE d.recorded_at <= p_eval_at
           AND d.status <> 'historical'
           AND NOT EXISTS (SELECT 1 FROM core.entity_designation s
                            WHERE s.supersedes_id = d.id AND s.recorded_at <= p_eval_at)
           AND p_scope_org = ANY(prv.canonical_owner_orgs('designation', d.id))
    ),
    dep_orgs AS (
        SELECT p_scope_org AS org_id
        UNION SELECT c.organization_id FROM core.campus_version c
               WHERE c.entity_id IN (SELECT id FROM eligible_campuses)
        UNION SELECT co.target_organization_id FROM core.campus_organization co
               WHERE co.campus_id IN (SELECT id FROM eligible_campuses)
        UNION SELECT po.organization_id FROM prg.program_owner po
               WHERE po.program_id IN (SELECT id FROM eligible_programs)
        UNION SELECT ip.organization_id FROM prg.implementation_participant ip
               WHERE ip.implementation_id IN (SELECT id FROM eligible_implementations)
        UNION SELECT jp.participant_organization_id FROM core.joint_agreement_participant jp
               WHERE jp.agreement_id IN (SELECT id FROM eligible_agreements)
        UNION SELECT ja.organization_id FROM core.joint_agreement ja
               WHERE ja.id IN (SELECT id FROM eligible_agreements)
        UNION SELECT r.to_id FROM core.org_relation r
               WHERE r.id IN (SELECT id FROM eligible_relations)
                 AND r.to_kind = 'organization' AND r.to_id IS NOT NULL
        UNION SELECT r.from_id FROM core.org_relation r
               WHERE r.id IN (SELECT id FROM eligible_relations)
                 AND r.from_kind = 'organization' AND r.from_id IS NOT NULL
    ),
    current_versions AS (
        SELECT 'organization'::text AS kind, v.version_id, v.entity_id
          FROM dep_orgs d JOIN core.organization_version v ON v.entity_id = d.org_id
         WHERE v.recorded_at <= p_eval_at
           AND NOT EXISTS (SELECT 1 FROM core.organization_version s
                            WHERE s.entity_id = v.entity_id AND s.supersedes_version_id = v.version_id
                              AND s.recorded_at <= p_eval_at)
        UNION ALL
        SELECT 'external_organization', v.version_id, v.entity_id
          FROM eligible_external_orgs e JOIN core.external_organization_version v ON v.entity_id = e.id
         WHERE v.recorded_at <= p_eval_at
           AND NOT EXISTS (SELECT 1 FROM core.external_organization_version s
                            WHERE s.entity_id = v.entity_id AND s.supersedes_version_id = v.version_id
                              AND s.recorded_at <= p_eval_at)
        UNION ALL
        SELECT 'org_unit', v.version_id, v.entity_id
          FROM eligible_units e JOIN core.org_unit_version v ON v.entity_id = e.id
         WHERE v.recorded_at <= p_eval_at
           AND NOT EXISTS (SELECT 1 FROM core.org_unit_version s
                            WHERE s.entity_id = v.entity_id AND s.supersedes_version_id = v.version_id
                              AND s.recorded_at <= p_eval_at)
        UNION ALL
        SELECT 'campus', v.version_id, v.entity_id
          FROM eligible_campuses e JOIN core.campus_version v ON v.entity_id = e.id
         WHERE v.recorded_at <= p_eval_at
           AND NOT EXISTS (SELECT 1 FROM core.campus_version s
                            WHERE s.entity_id = v.entity_id AND s.supersedes_version_id = v.version_id
                              AND s.recorded_at <= p_eval_at)
        UNION ALL
        SELECT 'direction', v.version_id, v.entity_id
          FROM eligible_directions e JOIN prg.direction_version v ON v.entity_id = e.id
         WHERE v.recorded_at <= p_eval_at
           AND NOT EXISTS (SELECT 1 FROM prg.direction_version s
                            WHERE s.entity_id = v.entity_id AND s.supersedes_version_id = v.version_id
                              AND s.recorded_at <= p_eval_at)
        UNION ALL
        SELECT 'education_standard', v.version_id, v.entity_id
          FROM eligible_standards e JOIN prg.education_standard_version v ON v.entity_id = e.id
         WHERE v.recorded_at <= p_eval_at
           AND NOT EXISTS (SELECT 1 FROM prg.education_standard_version s
                            WHERE s.entity_id = v.entity_id AND s.supersedes_version_id = v.version_id
                              AND s.recorded_at <= p_eval_at)
        UNION ALL
        SELECT 'program', v.version_id, v.entity_id
          FROM eligible_programs e JOIN prg.program_version v ON v.entity_id = e.id
         WHERE v.recorded_at <= p_eval_at
           AND NOT EXISTS (SELECT 1 FROM prg.program_version s
                            WHERE s.entity_id = v.entity_id AND s.supersedes_version_id = v.version_id
                              AND s.recorded_at <= p_eval_at)
        UNION ALL
        SELECT 'profile', v.version_id, v.entity_id
          FROM eligible_profiles e JOIN prg.profile_version v ON v.entity_id = e.id
         WHERE v.recorded_at <= p_eval_at
           AND NOT EXISTS (SELECT 1 FROM prg.profile_version s
                            WHERE s.entity_id = v.entity_id AND s.supersedes_version_id = v.version_id
                              AND s.recorded_at <= p_eval_at)
        UNION ALL
        SELECT 'implementation', v.version_id, v.entity_id
          FROM eligible_implementations e JOIN prg.implementation_version v ON v.entity_id = e.id
         WHERE v.recorded_at <= p_eval_at
           AND NOT EXISTS (SELECT 1 FROM prg.implementation_version s
                            WHERE s.entity_id = v.entity_id AND s.supersedes_version_id = v.version_id
                              AND s.recorded_at <= p_eval_at)
        UNION ALL
        SELECT 'taxonomy_version', v.id, v.id
          FROM cls.taxonomy_version v
         WHERE v.id IN (SELECT id FROM eligible_taxonomy_versions)
           AND v.recorded_at <= p_eval_at
           AND NOT EXISTS (SELECT 1 FROM cls.taxonomy_version s
                            WHERE s.taxonomy_id = v.taxonomy_id AND s.supersedes_id = v.id
                              AND s.recorded_at <= p_eval_at)
        UNION ALL
        SELECT 'taxonomy_category', c.id, c.id
          FROM cls.taxonomy_category c
         WHERE c.taxonomy_version_id IN (SELECT id FROM eligible_taxonomy_versions)
           AND c.recorded_at <= p_eval_at
        UNION ALL
        SELECT 'joint_agreement', v.version_id, v.entity_id
          FROM eligible_agreements e JOIN core.joint_agreement_version v ON v.entity_id = e.id
         WHERE v.recorded_at <= p_eval_at
           AND NOT EXISTS (SELECT 1 FROM core.joint_agreement_version s
                            WHERE s.entity_id = v.entity_id AND s.supersedes_version_id = v.version_id
                              AND s.recorded_at <= p_eval_at)
        UNION ALL
        SELECT 'designation', d.id, d.id
          FROM core.entity_designation d WHERE d.id IN (SELECT id FROM eligible_designations)
        UNION ALL
        SELECT 'org_relation', r.id, r.id
          FROM core.org_relation r WHERE r.id IN (SELECT id FROM eligible_relations)
        UNION ALL
        SELECT 'program_owner', o.id, o.id
          FROM prg.program_owner o
         WHERE o.program_id IN (SELECT id FROM eligible_programs) AND o.recorded_at <= p_eval_at
        UNION ALL
        SELECT 'program_unit', u.id, u.id
          FROM prg.program_unit u
         WHERE u.program_id IN (SELECT id FROM eligible_programs) AND u.recorded_at <= p_eval_at
        UNION ALL
        SELECT 'implementation_unit', u.id, u.id
          FROM prg.implementation_unit u
         WHERE u.implementation_id IN (SELECT id FROM eligible_implementations) AND u.recorded_at <= p_eval_at
        UNION ALL
        SELECT 'implementation_campus', c.id, c.id
          FROM prg.implementation_campus c
         WHERE c.implementation_id IN (SELECT id FROM eligible_implementations) AND c.recorded_at <= p_eval_at
        UNION ALL
        SELECT 'implementation_participant', p.id, p.id
          FROM prg.implementation_participant p
         WHERE p.implementation_id IN (SELECT id FROM eligible_implementations) AND p.recorded_at <= p_eval_at
        UNION ALL
        SELECT 'program_relation', r.id, r.id
          FROM prg.program_relation r
         WHERE r.recorded_at <= p_eval_at
           AND (r.organization_id = p_scope_org
                OR r.source_program_id IN (SELECT id FROM eligible_programs)
                OR r.target_program_id IN (SELECT id FROM eligible_programs))
        UNION ALL
        SELECT 'classifier_entry', c.id, c.id
          FROM prg.classifier_entry c
         WHERE c.id IN (SELECT id FROM eligible_classifiers) AND c.recorded_at <= p_eval_at
    )
    SELECT cv.kind, cv.version_id
      FROM current_versions cv
$$;

CREATE OR REPLACE FUNCTION pub._manifest_temporal_errors(p_release_id uuid, p_eval_at timestamptz)
RETURNS text[]
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_errors text[] := '{}';
    v_part text[];
BEGIN
    -- Program version vs its current direction version.
    SELECT array_agg(DISTINCT 'manifest_temporal_incompatibility:program:' || e.row_version_ref::text)
      INTO v_part
      FROM pub.release_manifest_entry e
      JOIN prg.program_version pv ON pv.version_id = e.row_version_ref
      JOIN prg.program p ON p.id = pv.entity_id
      JOIN pub.release_manifest_entry de
        ON de.release_id = p_release_id AND de.component_kind = 'direction'
      JOIN prv.version_catalog dvc
        ON dvc.kind = 'direction' AND dvc.version_id = de.row_version_ref AND dvc.entity_id = p.direction_id
      JOIN prg.direction_version dd ON dd.version_id = de.row_version_ref
     WHERE e.release_id = p_release_id AND e.component_kind = 'program'
       AND (
         (pv.first_admission_year IS NOT NULL AND dd.valid_to IS NOT NULL
          AND dd.valid_to <= make_date(pv.first_admission_year, 1, 1))
         OR (dd.status = 'closed' AND pv.status = 'active')
         OR (pv.valid_from IS NOT NULL AND pv.valid_to IS NOT NULL
             AND dd.valid_from IS NOT NULL AND dd.valid_to IS NOT NULL
             AND NOT (daterange(pv.valid_from, pv.valid_to, '[)')
                      && daterange(dd.valid_from, dd.valid_to, '[)')))
       );
    v_errors := v_errors || COALESCE(v_part, '{}');

    -- Implementation version vs program/direction/profile selected in the manifest.
    SELECT array_agg(DISTINCT 'manifest_temporal_incompatibility:implementation:' || e.row_version_ref::text)
      INTO v_part
      FROM pub.release_manifest_entry e
      JOIN prg.implementation_version iv ON iv.version_id = e.row_version_ref
      JOIN pub.release_manifest_entry pe
        ON pe.release_id = p_release_id AND pe.component_kind = 'program'
      JOIN prv.version_catalog pvc
        ON pvc.kind = 'program' AND pvc.version_id = pe.row_version_ref AND pvc.entity_id = iv.program_id
      JOIN prg.program_version pv ON pv.version_id = pe.row_version_ref
      JOIN prg.program p ON p.id = iv.program_id
      LEFT JOIN pub.release_manifest_entry de
        ON de.release_id = p_release_id AND de.component_kind = 'direction'
      LEFT JOIN prv.version_catalog dvc
        ON dvc.kind = 'direction' AND dvc.version_id = de.row_version_ref AND dvc.entity_id = p.direction_id
      LEFT JOIN prg.direction_version dd ON dd.version_id = de.row_version_ref
      LEFT JOIN pub.release_manifest_entry pfe
        ON pfe.release_id = p_release_id AND pfe.component_kind = 'profile' AND iv.profile_id IS NOT NULL
      LEFT JOIN prv.version_catalog pfvc
        ON pfvc.kind = 'profile' AND pfvc.version_id = pfe.row_version_ref AND pfvc.entity_id = iv.profile_id
      LEFT JOIN prg.profile_version pfv ON pfv.version_id = pfe.row_version_ref
     WHERE e.release_id = p_release_id AND e.component_kind = 'implementation'
       AND (
         (dd.version_id IS NOT NULL AND dd.valid_to IS NOT NULL
          AND dd.valid_to <= make_date(iv.admission_year, 1, 1))
         OR (pv.version_id IS NOT NULL AND pv.valid_to IS NOT NULL
             AND pv.valid_to <= make_date(iv.admission_year, 1, 1))
         OR (iv.status = 'active' AND pv.status = 'closed')
         OR (pv.version_id IS NOT NULL AND iv.valid_from IS NOT NULL AND iv.valid_to IS NOT NULL
             AND pv.valid_from IS NOT NULL AND pv.valid_to IS NOT NULL
             AND NOT (daterange(iv.valid_from, iv.valid_to, '[)')
                      && daterange(pv.valid_from, pv.valid_to, '[)')))
         OR (pfv.version_id IS NOT NULL AND iv.valid_from IS NOT NULL AND iv.valid_to IS NOT NULL
             AND pfv.valid_from IS NOT NULL AND pfv.valid_to IS NOT NULL
             AND NOT (daterange(iv.valid_from, iv.valid_to, '[)')
                      && daterange(pfv.valid_from, pfv.valid_to, '[)')))
       );
    v_errors := v_errors || COALESCE(v_part, '{}');

    -- Joint implementation requires an active, documented agreement entry in the manifest.
    SELECT array_agg(DISTINCT 'manifest_joint_agreement_unready:' || e.row_version_ref::text)
      INTO v_part
      FROM pub.release_manifest_entry e
      JOIN prg.implementation_version iv ON iv.version_id = e.row_version_ref
     WHERE e.release_id = p_release_id AND e.component_kind = 'implementation'
       AND iv.joint_agreement_id IS NOT NULL
       AND NOT EXISTS (
           SELECT 1 FROM pub.release_manifest_entry je
           JOIN core.joint_agreement_version jav ON jav.version_id = je.row_version_ref
           WHERE je.release_id = p_release_id AND je.component_kind = 'joint_agreement'
             AND jav.entity_id = iv.joint_agreement_id
             AND jav.status = 'active' AND jav.document_edition_id IS NOT NULL
       );
    v_errors := v_errors || COALESCE(v_part, '{}');

    -- Version entry must not be recorded after the declared evaluation point.
    SELECT array_agg(DISTINCT 'manifest_version_not_visible:' || e.component_kind || ':' || e.row_version_ref::text)
      INTO v_part
      FROM pub.release_manifest_entry e
      JOIN prv.version_catalog vc ON vc.kind = e.component_kind AND vc.version_id = e.row_version_ref
     WHERE e.release_id = p_release_id
       AND vc.recorded_at > p_eval_at;
    v_errors := v_errors || COALESCE(v_part, '{}');
    RETURN v_errors;
END $$;


CREATE OR REPLACE FUNCTION pub._collect_manifest_errors(
    p_release_id uuid, p_policy_key text, p_policy_version text, p_val_release_org uuid
) RETURNS text[]
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_errors text[] := '{}';
    v_policy pub.publication_policy%ROWTYPE;
    v_entry record;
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
    FOR v_entry IN
        SELECT * FROM pub.release_manifest_entry
         WHERE release_id = p_release_id
         ORDER BY component_kind, row_version_ref
    LOOP
        BEGIN
            v_actual := pub.manifest_content(v_entry.component_kind, v_entry.row_version_ref);
            v_digest := prv.json_digest(v_actual);
        EXCEPTION WHEN OTHERS THEN
            v_errors := array_append(v_errors, 'manifest_unknown_or_missing_entry:' ||
                v_entry.component_kind || ':' || v_entry.row_version_ref::text);
            CONTINUE;
        END;
        IF v_digest IS DISTINCT FROM v_entry.content_digest THEN
            v_errors := array_append(v_errors, 'entry_digest_mismatch:' ||
                v_entry.component_kind || ':' || v_entry.row_version_ref::text);
        END IF;
        SELECT COALESCE(jsonb_agg(jsonb_build_object('kind', r.referenced_kind, 'ref', r.referenced_ref)
                ORDER BY r.referenced_kind, r.referenced_ref), '[]'::jsonb)
          INTO v_refs
          FROM pub.release_manifest_reference r WHERE r.entry_id = v_entry.id;
        SELECT COALESCE(jsonb_agg(jsonb_build_object('kind', x.ref_kind, 'ref', x.ref_id)
                ORDER BY x.ref_kind, x.ref_id), '[]'::jsonb)
          INTO v_computed
          FROM pub.entry_references(v_entry.component_kind, v_entry.row_version_ref) x;
        IF v_refs IS DISTINCT FROM v_computed THEN
            v_errors := array_append(v_errors, 'manifest_reference_mismatch:' ||
                v_entry.component_kind || ':' || v_entry.row_version_ref::text);
        END IF;
    END LOOP;

    -- Reference closure, set-based against manifest entity ids.
    WITH entries AS MATERIALIZED (
        SELECT e.component_kind, e.row_version_ref,
               pub.entry_entity_id(e.component_kind, e.row_version_ref) AS entity_id
          FROM pub.release_manifest_entry e
         WHERE e.release_id = p_release_id
    ),
    refs AS (
        SELECT e.component_kind, e.row_version_ref, x.ref_kind, x.ref_id
          FROM entries e
          CROSS JOIN LATERAL pub.entry_references(e.component_kind, e.row_version_ref) x
    )
    SELECT COALESCE(array_agg(DISTINCT 'manifest_reference_not_closed:' || r.component_kind || ':' ||
                              r.row_version_ref::text || '->' || r.ref_kind || ':' || r.ref_id::text), '{}')
      INTO v_part
      FROM refs r
      LEFT JOIN entries m ON m.component_kind = r.ref_kind AND m.entity_id = r.ref_id
     WHERE m.entity_id IS NULL;
    v_errors := v_errors || v_part;

    WITH entries AS MATERIALIZED (
        SELECT e.component_kind, e.row_version_ref,
               pub.entry_entity_id(e.component_kind, e.row_version_ref) AS entity_id
          FROM pub.release_manifest_entry e
         WHERE e.release_id = p_release_id
    ),
    refs AS (
        SELECT e.component_kind, e.row_version_ref, x.ref_kind, x.ref_id
          FROM entries e
          CROSS JOIN LATERAL pub.entry_references(e.component_kind, e.row_version_ref) x
    )
    SELECT COALESCE(array_agg(DISTINCT 'manifest_ambiguous_reference:' || r.component_kind || ':' ||
                              r.row_version_ref::text || '->' || r.ref_kind || ':' || r.ref_id::text), '{}')
      INTO v_part
      FROM (
        SELECT r.component_kind, r.row_version_ref, r.ref_kind, r.ref_id, count(*) AS cnt
          FROM refs r
          JOIN entries m ON m.component_kind = r.ref_kind AND m.entity_id = r.ref_id
         GROUP BY r.component_kind, r.row_version_ref, r.ref_kind, r.ref_id
        HAVING count(*) > 1
      ) r;
    v_errors := v_errors || v_part;

    -- Global duplicate-version rule for versioned canonical entities.
    SELECT COALESCE(array_agg('manifest_duplicate_entity_version:' || d.component_kind || ':' || d.entity_id::text), '{}')
      INTO v_part
      FROM (
        SELECT e.component_kind,
               pub.entry_entity_id(e.component_kind, e.row_version_ref) AS entity_id,
               count(DISTINCT e.row_version_ref) AS cnt
          FROM pub.release_manifest_entry e
         WHERE e.release_id = p_release_id
           AND e.component_kind IN ('organization','external_organization','org_unit','campus','direction',
               'education_standard','program','profile','implementation','taxonomy_version','taxonomy_category')
         GROUP BY e.component_kind, pub.entry_entity_id(e.component_kind, e.row_version_ref)
        HAVING count(DISTINCT e.row_version_ref) > 1
      ) d;
    v_errors := v_errors || v_part;

    SELECT COALESCE(array_agg('manifest_incomplete:' || x), '{}')
      INTO v_missing
      FROM unnest(v_policy.required_components) x
     WHERE NOT EXISTS (SELECT 1 FROM pub.release_manifest_entry e
                        WHERE e.release_id = p_release_id AND e.component_kind = x);
    v_errors := v_errors || v_missing;
    RETURN v_errors;
END $$;

CREATE OR REPLACE FUNCTION pub._collect_coverage_errors(
    p_release_id uuid, p_policy_key text, p_policy_version text, p_eval_at timestamptz
) RETURNS text[]
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_errors text[] := '{}';
    v_release pub.release%ROWTYPE;
    v_part text[];
    v_eval timestamptz := COALESCE(p_eval_at, clock_timestamp());
    v_declared text;
    v_declared_arr uuid[];
    v_required_orgs uuid[];
    v_criteria jsonb;
    v_kind text;
BEGIN
    SELECT * INTO v_release FROM pub.release WHERE id = p_release_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'release_not_found', ERRCODE = '23503';
    END IF;
    v_kind := v_release.coverage_kind;
    IF v_kind IS NULL OR v_kind = 'legacy_undeclared' THEN
        RETURN ARRAY['coverage_undeclared'];
    END IF;
    IF v_kind = 'full' THEN
        IF v_release.coverage_criteria IS NOT NULL AND v_release.coverage_criteria <> '{}'::jsonb THEN
            v_errors := array_append(v_errors, 'full_coverage_criteria_must_be_empty');
        END IF;
        SELECT COALESCE(array_agg('full_coverage_missing:' || r.component_kind || ':' || r.row_version_ref::text), '{}')
          INTO v_part
          FROM (SELECT * FROM pub._required_full_snapshot(v_release.scope_org_id, v_eval)) r
          LEFT JOIN pub.release_manifest_entry e
            ON e.release_id = p_release_id AND e.component_kind = r.component_kind
           AND e.row_version_ref = r.row_version_ref
         WHERE e.id IS NULL;
        v_errors := v_errors || v_part;
        SELECT COALESCE(array_agg('full_coverage_unexpected:' || e.component_kind || ':' || e.row_version_ref::text), '{}')
          INTO v_part
          FROM pub.release_manifest_entry e
          LEFT JOIN (SELECT * FROM pub._required_full_snapshot(v_release.scope_org_id, v_eval)) r
            ON r.component_kind = e.component_kind AND r.row_version_ref = e.row_version_ref
         WHERE e.release_id = p_release_id AND r.row_version_ref IS NULL;
        v_errors := v_errors || v_part;
        v_errors := v_errors || pub._manifest_temporal_errors(p_release_id, v_eval);
        RETURN v_errors;
    ELSIF v_kind = 'bounded' THEN
        v_criteria := COALESCE(v_release.coverage_criteria, '{}'::jsonb);
        IF jsonb_typeof(v_criteria) <> 'object'
           OR NOT (v_criteria ? 'criteria')
           OR NOT (v_criteria ? 'scope_org_ids')
           OR jsonb_typeof(v_criteria -> 'scope_org_ids') <> 'array' THEN
            RETURN ARRAY['bounded_coverage_criteria_missing'];
        END IF;
        IF jsonb_typeof(v_criteria -> 'criteria') NOT IN ('string','array','object') THEN
            RETURN ARRAY['bounded_coverage_criteria_missing'];
        END IF;
        IF jsonb_typeof(v_criteria -> 'criteria') = 'string' AND btrim(COALESCE(v_criteria ->> 'criteria','')) = '' THEN
            RETURN ARRAY['bounded_coverage_criteria_missing'];
        END IF;
        IF jsonb_typeof(v_criteria -> 'criteria') = 'array' AND jsonb_array_length(v_criteria -> 'criteria') = 0 THEN
            RETURN ARRAY['bounded_coverage_criteria_missing'];
        END IF;
        IF jsonb_array_length(v_criteria -> 'scope_org_ids') = 0 THEN
            RETURN ARRAY['bounded_coverage_criteria_missing'];
        END IF;
        BEGIN
            IF v_criteria ? 'as_of' AND v_criteria ->> 'as_of' IS NOT NULL THEN
                v_eval := (v_criteria ->> 'as_of')::timestamptz;
                IF v_eval > COALESCE(p_eval_at, clock_timestamp()) THEN
                    v_errors := array_append(v_errors, 'bounded_coverage_as_of_future');
                END IF;
            END IF;
        EXCEPTION WHEN OTHERS THEN
            v_errors := array_append(v_errors, 'bounded_coverage_as_of_invalid');
        END;
        BEGIN
            SELECT array_agg(DISTINCT (x)::uuid ORDER BY (x)::uuid) INTO v_declared_arr
              FROM jsonb_array_elements_text(v_criteria -> 'scope_org_ids') x;
        EXCEPTION WHEN OTHERS THEN
            RETURN array_append(v_errors, 'bounded_coverage_scope_invalid');
        END;
        IF v_declared_arr IS NULL OR cardinality(v_declared_arr) = 0 THEN
            RETURN array_append(v_errors, 'bounded_coverage_scope_invalid');
        END IF;
        IF EXISTS (SELECT 1 FROM unnest(v_declared_arr) x WHERE NOT EXISTS (SELECT 1 FROM core.organization o WHERE o.id = x)) THEN
            v_errors := array_append(v_errors, 'bounded_coverage_scope_unknown_org');
        END IF;
        v_required_orgs := pub.release_required_orgs(p_release_id);
        IF (SELECT array_agg(DISTINCT x ORDER BY x) FROM unnest(v_declared_arr) x)
           IS DISTINCT FROM
           (SELECT array_agg(DISTINCT x ORDER BY x) FROM unnest(v_required_orgs) x) THEN
            v_errors := array_append(v_errors, 'bounded_coverage_scope_mismatch');
        END IF;
        -- Bounded slice entries must be current/visible at its declared evaluation point.
        SELECT COALESCE(array_agg(DISTINCT 'manifest_stale_version:' || e.component_kind || ':' || e.row_version_ref::text), '{}')
          INTO v_part
          FROM pub.release_manifest_entry e
          JOIN prv.version_catalog vc
            ON vc.kind = e.component_kind AND vc.version_id = e.row_version_ref
         WHERE e.release_id = p_release_id
           AND EXISTS (SELECT 1 FROM prv.version_catalog s
                        WHERE s.kind = vc.kind AND s.entity_id = vc.entity_id
                          AND s.supersedes_version_id = vc.version_id
                          AND s.recorded_at <= v_eval);
        v_errors := v_errors || v_part;
        v_errors := v_errors || pub._manifest_temporal_errors(p_release_id, v_eval);
        RETURN v_errors;
    ELSE
        RETURN ARRAY['coverage_kind_invalid'];
    END IF;
END $$;

CREATE OR REPLACE FUNCTION pub._collect_provenance_errors(p_release_id uuid) RETURNS text[]
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
    WITH entries AS MATERIALIZED (
        SELECT e.component_kind, e.row_version_ref,
               p.observation_id, p.decision_id,
               (vc.canonical_json -> 'fields') AS fields_json
          FROM pub.release_manifest_entry e
          CROSS JOIN LATERAL pub.entry_provenance(e.component_kind, e.row_version_ref) p
          LEFT JOIN prv.version_catalog vc
            ON e.component_kind IN ('organization','external_organization','org_unit','campus','direction',
                   'education_standard','program','profile','implementation','taxonomy_version',
                   'taxonomy_category')
           AND vc.kind = e.component_kind AND vc.version_id = e.row_version_ref
         WHERE e.release_id = p_release_id
    ),
    expected AS MATERIALIZED (
        SELECT en.component_kind, en.row_version_ref, p.code, p.value_type,
               (en.fields_json -> p.field_key) AS value_json
          FROM entries en
          JOIN prv.predicate p
            ON en.component_kind = ANY(p.applicable_kinds) AND p.field_key IS NOT NULL
         WHERE en.fields_json IS NOT NULL
           AND (en.fields_json -> p.field_key) IS NOT NULL
           AND (en.fields_json -> p.field_key) <> 'null'::jsonb
    ),
    receipts AS MATERIALIZED (
        SELECT x.component_kind, x.row_version_ref, x.code, x.value_type, x.value_json,
               af.id, af.organization_id, af.canonical_target_id
          FROM expected x
          JOIN prv.accepted_fact af
            ON af.canonical_target_kind = x.component_kind
           AND af.canonical_version_id = x.row_version_ref
           AND af.predicate = x.code
           AND af.status = 'accepted'
         WHERE af.value_digest = prv.json_digest(x.value_json)
    ),
    bad_receipts AS MATERIALIZED (
        SELECT DISTINCT rr.component_kind, rr.row_version_ref, rr.code
          FROM receipts rr
         WHERE NOT EXISTS (SELECT 1 FROM prv.accepted_fact_claim ac WHERE ac.accepted_fact_id = rr.id)
            OR EXISTS (
                SELECT 1
                  FROM prv.accepted_fact_claim ac
                  JOIN prv.claim c ON c.id = ac.claim_id
                  LEFT JOIN prv.observation o ON o.id = c.observation_id
                 WHERE ac.accepted_fact_id = rr.id
                   AND (
                     c.subject_kind <> rr.component_kind
                     OR c.subject_id <> rr.canonical_target_id
                     OR c.predicate <> rr.code
                     OR c.organization_id IS DISTINCT FROM rr.organization_id
                     OR c.claim_status NOT IN ('candidate','accepted')
                     OR o.id IS NULL
                     OR o.extraction_status <> 'ok'
                     OR o.organization_id IS DISTINCT FROM rr.organization_id
                     OR NOT EXISTS (
                         SELECT 1 FROM prv.evidence_link el
                          WHERE el.claim_id = c.id AND el.observation_id = c.observation_id
                            AND el.organization_id = rr.organization_id
                            AND el.availability_status = 'available')
                     OR (CASE WHEN c.epistemic_status = 'known' THEN
                         CASE rr.value_type
                             WHEN 'text' THEN to_jsonb(c.value_text)
                             WHEN 'number' THEN to_jsonb(c.value_number)
                             WHEN 'boolean' THEN to_jsonb(c.value_boolean)
                             WHEN 'date' THEN to_jsonb(c.value_date)
                             WHEN 'json' THEN c.value_json
                         END
                       ELSE NULL END) IS DISTINCT FROM rr.value_json
                   )
            )
    ),
    all_errors AS (
        SELECT DISTINCT 'entry_missing_provenance:' || en.component_kind || ':' ||
                        en.row_version_ref::text AS err
          FROM entries en
          LEFT JOIN prv.observation o ON o.id = en.observation_id
          LEFT JOIN gov.editorial_decision d ON d.id = en.decision_id
         WHERE en.observation_id IS NULL OR en.decision_id IS NULL OR o.id IS NULL OR d.id IS NULL
        UNION
        SELECT DISTINCT 'entry_provenance_chain_broken:' || en.component_kind || ':' ||
                        en.row_version_ref::text
          FROM entries en
          LEFT JOIN prv.observation o ON o.id = en.observation_id
          LEFT JOIN prv.source_artifact a ON a.id = o.artifact_id
          LEFT JOIN prv.source s ON s.id = a.source_id
          LEFT JOIN gov.editorial_decision d ON d.id = en.decision_id
         WHERE en.observation_id IS NOT NULL AND en.decision_id IS NOT NULL
           AND (o.id IS NULL OR a.id IS NULL OR s.id IS NULL OR d.id IS NULL
                OR o.extraction_status <> 'ok'
                OR o.organization_id IS NULL
                OR a.organization_id IS DISTINCT FROM o.organization_id
                OR s.organization_id IS DISTINCT FROM o.organization_id
                OR d.status <> 'effective'
                OR d.organization_id IS DISTINCT FROM o.organization_id
                OR d.decision_kind NOT IN ('accept','correct','other','publish','rename','recode','resolve'))
        UNION
        SELECT DISTINCT 'entry_missing_receipt:' || x.component_kind || ':' ||
                        x.row_version_ref::text || ':' || x.code
          FROM expected x
         WHERE NOT EXISTS (
             SELECT 1 FROM prv.accepted_fact af
              WHERE af.canonical_target_kind = x.component_kind
                AND af.canonical_version_id = x.row_version_ref
                AND af.predicate = x.code
                AND af.status = 'accepted'
                AND af.value_digest = prv.json_digest(x.value_json)
         )
        UNION
        SELECT DISTINCT 'entry_receipt_invalid:' || b.component_kind || ':' ||
                        b.row_version_ref::text || ':' || b.code
          FROM bad_receipts b
    )
    SELECT COALESCE(array_agg(err ORDER BY err), '{}'::text[])
      FROM all_errors
$$;


CREATE OR REPLACE FUNCTION pub.create_release(
    p_token text, p_organization_id uuid, p_channel text, p_release_key text,
    p_source_bundle_digest text DEFAULT NULL, p_supersedes_release_id uuid DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text := 'pub.create_release:' || p_organization_id::text;
    v_digest char(64);
    v_stored jsonb;
    v_actor uuid;
    v_id uuid;
BEGIN
    v_actor := gov.require_permission(p_token, 'edit', p_organization_id, 'publication',
        'release', p_release_key, 'not_applicable', 'canonical');
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('org', p_organization_id, 'channel', p_channel,
            'key', p_release_key, 'bundle', p_source_bundle_digest, 'sup', p_supersedes_release_id));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN (v_stored ->> 'id')::uuid; END IF;
    END IF;
    IF p_supersedes_release_id IS NOT NULL THEN
        IF NOT EXISTS (SELECT 1 FROM pub.release s
                        WHERE s.id = p_supersedes_release_id
                          AND s.scope_org_id = p_organization_id AND s.channel = p_channel) THEN
            RAISE EXCEPTION USING MESSAGE = 'invalid_supersedes_release', ERRCODE = '23503';
        END IF;
    END IF;
    INSERT INTO pub.release(scope_org_id, channel, release_key, source_bundle_digest,
        supersedes_release_id, created_by, coverage_kind, coverage_criteria, coverage_declared_at)
    VALUES (p_organization_id, p_channel, p_release_key, p_source_bundle_digest,
        p_supersedes_release_id, v_actor, 'full', '{}'::jsonb, clock_timestamp())
    RETURNING id INTO v_id;
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, jsonb_build_object('id', v_id));
    END IF;
    RETURN v_id;
END $$;

CREATE OR REPLACE FUNCTION pub.set_release_coverage(
    p_token text, p_release_id uuid, p_coverage_kind text, p_coverage_criteria jsonb DEFAULT '{}'
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_release pub.release%ROWTYPE;
    v_actor uuid;
    v_criteria jsonb := COALESCE(p_coverage_criteria, '{}'::jsonb);
BEGIN
    PERFORM pg_advisory_xact_lock(hashtextextended('pub:release:' || p_release_id::text, 0));
    SELECT * INTO v_release FROM pub.release WHERE id = p_release_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'release_not_found', ERRCODE = '23503';
    END IF;
    v_actor := gov.require_permission(p_token, 'edit', v_release.scope_org_id, 'publication',
        'release', p_release_id::text, v_release.release_key, 'canonical');
    IF v_release.status <> 'draft' THEN
        RAISE EXCEPTION USING MESSAGE = 'release_immutable', ERRCODE = '55000';
    END IF;
    IF p_coverage_kind NOT IN ('full','bounded') THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_coverage_kind', ERRCODE = '23514';
    END IF;
    IF p_coverage_kind = 'full' THEN
        IF v_criteria <> '{}'::jsonb THEN
            RAISE EXCEPTION USING MESSAGE = 'full_coverage_criteria_must_be_empty', ERRCODE = '23514';
        END IF;
    ELSE
        IF jsonb_typeof(v_criteria) <> 'object'
           OR NOT (v_criteria ? 'criteria')
           OR NOT (v_criteria ? 'scope_org_ids')
           OR jsonb_typeof(v_criteria -> 'scope_org_ids') <> 'array'
           OR jsonb_array_length(v_criteria -> 'scope_org_ids') = 0
           OR (jsonb_typeof(v_criteria -> 'criteria') = 'string' AND btrim(COALESCE(v_criteria ->> 'criteria', '')) = '')
           OR (jsonb_typeof(v_criteria -> 'criteria') = 'array' AND jsonb_array_length(v_criteria -> 'criteria') = 0) THEN
            RAISE EXCEPTION USING MESSAGE = 'bounded_coverage_criteria_missing', ERRCODE = '23514';
        END IF;
    END IF;
    UPDATE pub.release
       SET coverage_kind = p_coverage_kind,
           coverage_criteria = v_criteria,
           coverage_declared_at = clock_timestamp()
     WHERE id = p_release_id;
    RETURN jsonb_build_object('release_id', p_release_id, 'coverage_kind', p_coverage_kind,
        'coverage_criteria', v_criteria);
END $$;

CREATE OR REPLACE FUNCTION pub.add_release_entry(
    p_token text, p_release_id uuid, p_component_kind text, p_row_version_ref uuid
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_release pub.release%ROWTYPE;
    v_entry uuid;
    v_digest char(64);
    v_existing char(64);
    v_owners uuid[];
    v_orgs uuid[];
    v_entity uuid;
BEGIN
    PERFORM pg_advisory_xact_lock(hashtextextended('pub:release:' || p_release_id::text, 0));
    SELECT * INTO v_release FROM pub.release WHERE id = p_release_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'release_not_found', ERRCODE = '23503';
    END IF;
    PERFORM gov.require_permission(p_token, 'edit', v_release.scope_org_id, 'publication',
        'release', p_release_id::text, v_release.release_key, 'canonical');
    IF v_release.status <> 'draft' THEN
        RAISE EXCEPTION USING MESSAGE = 'release_immutable', ERRCODE = '55000';
    END IF;
    v_digest := prv.json_digest(pub.manifest_content(p_component_kind, p_row_version_ref));
    v_owners := pub.entry_owner_orgs(p_component_kind, p_row_version_ref);
    IF v_owners IS NULL OR cardinality(v_owners) = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'missing_organization_scope', ERRCODE = '42501';
    END IF;
    SELECT array_agg(DISTINCT x ORDER BY x) INTO v_orgs
      FROM unnest(v_owners || ARRAY[v_release.scope_org_id]) x WHERE x IS NOT NULL;
    PERFORM gov.authorize_joint(p_token, 'edit', v_orgs, 'publication',
        'release_entry', p_component_kind || ':' || p_row_version_ref::text, v_release.release_key, 'canonical');
    SELECT id, content_digest INTO v_entry, v_existing FROM pub.release_manifest_entry
     WHERE release_id = p_release_id AND component_kind = p_component_kind
       AND row_version_ref = p_row_version_ref;
    IF FOUND THEN
        IF v_existing <> v_digest THEN
            RAISE EXCEPTION USING MESSAGE = 'entry_digest_mismatch', ERRCODE = '23514';
        END IF;
        RETURN v_entry;
    END IF;
    IF p_component_kind IN ('organization','external_organization','org_unit','campus','direction',
            'education_standard','program','profile','implementation','taxonomy_version','taxonomy_category') THEN
        v_entity := pub.entry_entity_id(p_component_kind, p_row_version_ref);
        IF EXISTS (
            SELECT 1
              FROM prv.version_catalog vc
              JOIN pub.release_manifest_entry e
                ON e.release_id = p_release_id AND e.component_kind = vc.kind
               AND e.row_version_ref = vc.version_id
             WHERE vc.kind = p_component_kind
               AND vc.entity_id = v_entity
               AND vc.version_id <> p_row_version_ref
             LIMIT 1
        ) THEN
            RAISE EXCEPTION USING MESSAGE = 'manifest_duplicate_entity_version', ERRCODE = '23514';
        END IF;
    END IF;
    INSERT INTO pub.release_manifest_entry(release_id, component_kind, row_version_ref,
        scope_org_id, content_digest, entry_schema_version, required)
    VALUES (p_release_id, p_component_kind, p_row_version_ref, v_release.scope_org_id,
        v_digest, '1', true)
    RETURNING id INTO v_entry;
    INSERT INTO pub.release_manifest_reference(entry_id, referenced_kind, referenced_ref)
    SELECT v_entry, x.ref_kind, x.ref_id
      FROM pub.entry_references(p_component_kind, p_row_version_ref) x
    ON CONFLICT DO NOTHING;
    RETURN v_entry;
END $$;

CREATE OR REPLACE FUNCTION pub.validate_release(
    p_token text, p_release_id uuid, p_policy_key text, p_policy_version text,
    p_decision_id uuid, p_idempotency_key text DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_scope text;
    v_digest char(64);
    v_stored jsonb;
    v_release pub.release%ROWTYPE;
    v_policy pub.publication_policy%ROWTYPE;
    v_actor uuid;
    v_decision gov.editorial_decision%ROWTYPE;
    v_orgs uuid[];
    v_errors text[] := '{}';
    v_manifest_digest char(64);
    v_entry_count int;
    v_required_count int;
    v_validation uuid;
    v_checks jsonb;
    v_result jsonb;
    v_eval_at timestamptz;
    v_coverage_errors text[];
    v_coverage_report jsonb;
BEGIN
    PERFORM pg_advisory_xact_lock(hashtextextended('pub:release:' || p_release_id::text, 0));
    SELECT * INTO v_release FROM pub.release WHERE id = p_release_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'release_not_found', ERRCODE = '23503';
    END IF;
    v_orgs := pub.release_required_orgs(p_release_id);
    IF v_orgs IS NULL OR cardinality(v_orgs) = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'missing_organization_scope', ERRCODE = '42501';
    END IF;
    v_actor := gov.authorize_joint(p_token, 'decide', v_orgs, 'publication',
        'release', p_release_id::text, v_release.release_key, 'canonical');
    SELECT * INTO v_decision FROM gov.editorial_decision WHERE id = p_decision_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'missing_decision', ERRCODE = '23503';
    END IF;
    IF v_decision.status <> 'effective' OR NOT (v_decision.organization_id = ANY(v_orgs))
       OR v_decision.decision_kind NOT IN ('accept','publish','correct','other') THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_decision', ERRCODE = '23503';
    END IF;
    IF v_release.status <> 'draft' THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_release_transition', ERRCODE = '23514';
    END IF;
    v_eval_at := clock_timestamp();
    v_manifest_digest := pub.compute_manifest_digest(p_release_id);
    SELECT count(*), count(*) FILTER (WHERE required) INTO v_entry_count, v_required_count
      FROM pub.release_manifest_entry WHERE release_id = p_release_id;
    v_scope := 'pub.validate_release:' || v_release.scope_org_id::text;
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('release', p_release_id,
            'policy', p_policy_key, 'pv', p_policy_version, 'dec', p_decision_id,
            'manifest', v_manifest_digest, 'entries', v_entry_count,
            'coverage', v_release.coverage_kind));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    SELECT * INTO v_policy FROM pub.publication_policy
     WHERE policy_key = p_policy_key AND policy_version = p_policy_version;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'policy_missing_or_inactive', ERRCODE = '23503';
    END IF;
    v_errors := pub._collect_manifest_errors(p_release_id, p_policy_key, p_policy_version, v_release.scope_org_id);
    v_coverage_errors := pub._collect_coverage_errors(p_release_id, p_policy_key, p_policy_version, v_eval_at);
    v_errors := v_errors || v_coverage_errors;
    v_errors := v_errors || pub._collect_provenance_errors(p_release_id);
    v_coverage_report := jsonb_build_object(
        'status', CASE WHEN cardinality(v_coverage_errors) = 0 THEN 'passed' ELSE 'failed' END,
        'coverage_kind', v_release.coverage_kind,
        'criteria', v_release.coverage_criteria,
        'evaluated_at', v_eval_at,
        'required_orgs', to_jsonb(v_orgs),
        'errors', to_jsonb(v_coverage_errors));
    v_checks := jsonb_build_array(
        jsonb_build_object('check','policy_digest','ok', NOT ('policy_integrity_mismatch' = ANY(v_errors))),
        jsonb_build_object('check','manifest_digest','digest',v_manifest_digest),
        jsonb_build_object('check','entries','count',v_entry_count),
        jsonb_build_object('check','required_components','count',v_required_count,
            'policy_required', v_policy.required_components),
        jsonb_build_object('check','reference_closure','ok', NOT EXISTS (
            SELECT 1 FROM unnest(v_errors) e WHERE e LIKE 'manifest_reference%' OR e LIKE 'manifest_ambiguous%')),
        jsonb_build_object('check','coverage','ok', cardinality(v_coverage_errors) = 0,
            'mode', v_release.coverage_kind),
        jsonb_build_object('check','provenance','ok', NOT EXISTS (
            SELECT 1 FROM unnest(v_errors) e WHERE e LIKE 'entry_%')),
        jsonb_build_object('check','entry_digests','ok', NOT EXISTS (
            SELECT 1 FROM unnest(v_errors) e WHERE e LIKE 'entry_digest_mismatch:%')));
    IF cardinality(v_errors) = 0 THEN
        UPDATE pub.release SET status = 'validated', manifest_digest = v_manifest_digest,
            validated_at = clock_timestamp()
         WHERE id = p_release_id;
        INSERT INTO pub.release_validation(release_id, manifest_digest, validation_status,
            validator_version, policy_key, policy_version, manifest_entry_count,
            required_component_count, checks, errors, actor_id, decision_id,
            coverage_kind, coverage_criteria, coverage_report, required_orgs, evaluated_at)
        VALUES (p_release_id, v_manifest_digest, 'passed', v_policy.validator_version,
            p_policy_key, p_policy_version, v_entry_count, v_required_count, v_checks, '{}',
            v_actor, p_decision_id, v_release.coverage_kind, v_release.coverage_criteria,
            v_coverage_report, v_orgs, v_eval_at)
        RETURNING id INTO v_validation;
        v_result := jsonb_build_object('status','passed','validation_id',v_validation,
            'manifest_digest',v_manifest_digest,'entry_count',v_entry_count,'errors','[]'::jsonb,
            'coverage_kind', v_release.coverage_kind, 'coverage_status','passed');
    ELSE
        INSERT INTO pub.release_validation(release_id, manifest_digest, validation_status,
            validator_version, policy_key, policy_version, manifest_entry_count,
            required_component_count, checks, errors, actor_id, decision_id,
            coverage_kind, coverage_criteria, coverage_report, required_orgs, evaluated_at)
        VALUES (p_release_id, v_manifest_digest, 'failed', v_policy.validator_version,
            p_policy_key, p_policy_version, v_entry_count, v_required_count, v_checks, v_errors,
            v_actor, p_decision_id, v_release.coverage_kind, v_release.coverage_criteria,
            v_coverage_report, v_orgs, v_eval_at)
        RETURNING id INTO v_validation;
        v_result := jsonb_build_object('status','failed','validation_id',v_validation,
            'manifest_digest',v_manifest_digest,'entry_count',v_entry_count,
            'errors',to_jsonb(v_errors), 'coverage_kind', v_release.coverage_kind,
            'coverage_status', CASE WHEN cardinality(v_coverage_errors) = 0 THEN 'passed' ELSE 'failed' END);
    END IF;
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;


CREATE OR REPLACE FUNCTION pub.activate_release(
    p_token text, p_release_id uuid, p_reason text DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_release pub.release%ROWTYPE;
    v_validation pub.release_validation%ROWTYPE;
    v_actor uuid;
    v_orgs uuid[];
    v_org uuid;
    v_scope text;
    v_digest char(64);
    v_stored jsonb;
    v_prev record;
    v_activation uuid;
    v_event uuid;
    v_errors text[];
    v_digest_check char(64);
    v_result jsonb;
    v_now timestamptz;
BEGIN
    SELECT * INTO v_release FROM pub.release WHERE id = p_release_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'release_not_found', ERRCODE = '23503';
    END IF;
    v_orgs := pub.release_required_orgs(p_release_id);
    v_actor := gov.authorize_joint(p_token, 'publish', v_orgs, 'publication',
        'release', p_release_id::text, v_release.release_key, 'published');
    v_scope := 'pub.activate_release:' || p_release_id::text;
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('release', p_release_id, 'reason', p_reason,
            'manifest', v_release.manifest_digest, 'coverage', v_release.coverage_kind));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    PERFORM pg_advisory_xact_lock(hashtextextended('pub:activate:' || v_release.channel || ':' || v_release.scope_org_id::text, 0));
    SELECT * INTO v_release FROM pub.release WHERE id = p_release_id FOR UPDATE;
    IF v_release.status <> 'validated' THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_release_state', ERRCODE = '23514';
    END IF;
    v_orgs := pub.release_required_orgs(p_release_id);
    -- Hold shared access locks for global + every required organization before checking
    -- current grants/epoch; revocation either commits before the check or waits for us.
    PERFORM pg_advisory_xact_lock_shared(hashtextextended('gov:access:global', 0));
    FOREACH v_org IN ARRAY v_orgs LOOP
        PERFORM pg_advisory_xact_lock_shared(hashtextextended('gov:access:org:' || v_org::text, 0));
    END LOOP;
    v_actor := gov.authorize_joint(p_token, 'publish', v_orgs, 'publication',
        'release', p_release_id::text, v_release.release_key, 'published');
    SELECT * INTO v_validation FROM pub.release_validation
     WHERE release_id = p_release_id AND validation_status = 'passed' AND revoked_at IS NULL
       AND manifest_digest = v_release.manifest_digest
     ORDER BY validated_at DESC, id DESC LIMIT 1;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'validation_missing', ERRCODE = '23514';
    END IF;
    v_digest_check := pub.compute_manifest_digest(p_release_id);
    IF v_digest_check <> v_release.manifest_digest OR v_validation.manifest_digest <> v_release.manifest_digest THEN
        RAISE EXCEPTION USING MESSAGE = 'digest_mismatch', ERRCODE = '23514';
    END IF;
    v_errors := pub._collect_manifest_errors(p_release_id, v_validation.policy_key,
        v_validation.policy_version, v_release.scope_org_id);
    v_errors := v_errors || pub._collect_provenance_errors(p_release_id);
    IF v_validation.coverage_report IS NULL
       OR COALESCE(v_validation.coverage_report ->> 'status', '') <> 'passed'
       OR v_validation.coverage_kind IS DISTINCT FROM v_release.coverage_kind
       OR v_validation.coverage_criteria IS DISTINCT FROM v_release.coverage_criteria THEN
        v_errors := array_append(v_errors, 'coverage_validation_mismatch');
    END IF;
    IF cardinality(v_errors) > 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'validation_superseded', DETAIL = array_to_string(v_errors, '; '), ERRCODE = '23514';
    END IF;
    v_now := clock_timestamp();
    SELECT * INTO v_prev FROM pub.release_activation
     WHERE channel = v_release.channel AND scope_org_id = v_release.scope_org_id AND status = 'active'
     FOR UPDATE;
    IF FOUND THEN
        IF v_now <= v_prev.activated_at THEN
            v_now := v_prev.activated_at + interval '1 microsecond';
        END IF;
        UPDATE pub.release_activation
           SET status = 'completed', deactivated_at = v_now
         WHERE id = v_prev.id;
    END IF;
    INSERT INTO pub.release_activation(release_id, validation_id, channel, scope_org_id,
        activated_at, actor_id, reason, status, manifest_digest, previous_activation_id)
    VALUES (p_release_id, v_validation.id, v_release.channel, v_release.scope_org_id,
        v_now, v_actor, p_reason, 'active', v_release.manifest_digest,
        CASE WHEN v_prev.id IS NOT NULL THEN v_prev.id ELSE NULL END)
    RETURNING id INTO v_activation;
    INSERT INTO pub.publication_event(release_id, activation_id, channel, scope_org_id,
        event_type, actor_id, decision_id, reason, manifest_digest, occurred_at)
    VALUES (p_release_id, v_activation, v_release.channel, v_release.scope_org_id,
        'published', v_actor, v_validation.decision_id, p_reason, v_release.manifest_digest, v_now)
    RETURNING id INTO v_event;
    INSERT INTO pub.outbox_event(publication_event_id, topic, payload)
    VALUES (v_event, 'academic.release.activated',
        jsonb_build_object('release_id', p_release_id, 'activation_id', v_activation,
            'channel', v_release.channel, 'scope_org_id', v_release.scope_org_id,
            'manifest_digest', v_release.manifest_digest, 'release_key', v_release.release_key,
            'coverage_kind', v_release.coverage_kind));
    v_result := jsonb_build_object('activation_id', v_activation, 'release_id', p_release_id,
        'manifest_digest', v_release.manifest_digest, 'validation_id', v_validation.id,
        'release_key', v_release.release_key, 'previous_activation_id', v_prev.id,
        'activated_at', v_now);
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;

CREATE OR REPLACE FUNCTION pub.retract_release(
    p_token text, p_release_id uuid, p_reason text, p_decision_id uuid,
    p_idempotency_key text DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_release pub.release%ROWTYPE;
    v_actor uuid;
    v_orgs uuid[];
    v_org uuid;
    v_scope text;
    v_digest char(64);
    v_stored jsonb;
    v_act record;
    v_event uuid;
    v_now timestamptz;
    v_result jsonb;
BEGIN
    SELECT * INTO v_release FROM pub.release WHERE id = p_release_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'release_not_found', ERRCODE = '23503';
    END IF;
    v_orgs := pub.release_required_orgs(p_release_id);
    v_actor := gov.authorize_joint(p_token, 'publish', v_orgs, 'publication',
        'release', p_release_id::text, v_release.release_key, 'published');
    IF p_reason IS NULL OR btrim(p_reason) = '' THEN
        RAISE EXCEPTION USING MESSAGE = 'missing_reason', ERRCODE = '23514';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM gov.editorial_decision d
                   WHERE d.id = p_decision_id AND d.organization_id = v_release.scope_org_id
                     AND d.status = 'effective' AND d.decision_kind = 'retract') THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_decision', ERRCODE = '23503';
    END IF;
    v_scope := 'pub.retract_release:' || p_release_id::text;
    IF p_idempotency_key IS NOT NULL THEN
        v_digest := prv.json_digest(jsonb_build_object('release', p_release_id,
            'reason', p_reason, 'dec', p_decision_id, 'manifest', v_release.manifest_digest));
        v_stored := ing.idempotent_lookup(v_scope, p_idempotency_key, v_digest);
        IF v_stored IS NOT NULL THEN RETURN v_stored; END IF;
    END IF;
    PERFORM pg_advisory_xact_lock(hashtextextended('pub:activate:' || v_release.channel || ':' || v_release.scope_org_id::text, 0));
    SELECT * INTO v_release FROM pub.release WHERE id = p_release_id FOR UPDATE;
    v_orgs := pub.release_required_orgs(p_release_id);
    PERFORM pg_advisory_xact_lock_shared(hashtextextended('gov:access:global', 0));
    FOREACH v_org IN ARRAY v_orgs LOOP
        PERFORM pg_advisory_xact_lock_shared(hashtextextended('gov:access:org:' || v_org::text, 0));
    END LOOP;
    v_actor := gov.authorize_joint(p_token, 'publish', v_orgs, 'publication',
        'release', p_release_id::text, v_release.release_key, 'published');
    IF NOT EXISTS (SELECT 1 FROM gov.editorial_decision d
                   WHERE d.id = p_decision_id AND d.organization_id = v_release.scope_org_id
                     AND d.status = 'effective' AND d.decision_kind = 'retract') THEN
        RAISE EXCEPTION USING MESSAGE = 'invalid_decision', ERRCODE = '23503';
    END IF;
    SELECT * INTO v_act FROM pub.release_activation
     WHERE release_id = p_release_id AND status = 'active' AND channel = v_release.channel
       AND scope_org_id = v_release.scope_org_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'release_not_active', ERRCODE = '23514';
    END IF;
    v_now := clock_timestamp();
    IF v_now <= v_act.activated_at THEN
        v_now := v_act.activated_at + interval '1 microsecond';
    END IF;
    UPDATE pub.release_activation SET status = 'cancelled', deactivated_at = v_now WHERE id = v_act.id;
    UPDATE pub.release SET status = 'retracted' WHERE id = p_release_id;
    INSERT INTO pub.publication_event(release_id, activation_id, channel, scope_org_id,
        event_type, actor_id, decision_id, reason, manifest_digest, occurred_at)
    VALUES (p_release_id, v_act.id, v_release.channel, v_release.scope_org_id,
        'retracted', v_actor, p_decision_id, p_reason, v_release.manifest_digest, v_now)
    RETURNING id INTO v_event;
    INSERT INTO pub.outbox_event(publication_event_id, topic, payload)
    VALUES (v_event, 'academic.release.retracted',
        jsonb_build_object('release_id', p_release_id, 'activation_id', v_act.id,
            'channel', v_release.channel, 'scope_org_id', v_release.scope_org_id,
            'manifest_digest', v_release.manifest_digest, 'reason', p_reason));
    v_result := jsonb_build_object('release_id', p_release_id, 'activation_id', v_act.id,
        'status', 'retracted', 'retracted_at', v_now);
    IF p_idempotency_key IS NOT NULL THEN
        PERFORM ing.idempotent_finish(v_scope, p_idempotency_key, v_result);
    END IF;
    RETURN v_result;
END $$;

CREATE OR REPLACE FUNCTION pub._release_payload(p_release_id uuid) RETURNS jsonb
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT jsonb_build_object(
        'id', r.id, 'scope_org_id', r.scope_org_id, 'channel', r.channel,
        'release_key', r.release_key, 'status', r.status,
        'manifest_digest', r.manifest_digest,
        'source_bundle_digest', r.source_bundle_digest,
        'created_at', r.created_at, 'validated_at', r.validated_at,
        'coverage_kind', r.coverage_kind,
        'coverage_criteria', r.coverage_criteria,
        'coverage', jsonb_build_object(
            'kind', r.coverage_kind,
            'criteria', r.coverage_criteria,
            'declared', r.coverage_kind IN ('full','bounded')),
        'coverage_report', (SELECT v.coverage_report FROM pub.release_validation v
                             WHERE v.release_id = r.id AND v.validation_status = 'passed'
                             ORDER BY v.validated_at DESC, v.id DESC LIMIT 1),
        'entries', COALESCE((
            SELECT jsonb_agg(jsonb_build_object(
                'component_kind', e.component_kind, 'row_version_ref', e.row_version_ref,
                'entity_id', (c.canonical ->> 'entity_id')::uuid,
                'content_digest', e.content_digest,
                'canonical', c.canonical)
                ORDER BY e.component_kind, e.row_version_ref)
            FROM pub.release_manifest_entry e
            CROSS JOIN LATERAL (SELECT pub.canonical_entry(e.component_kind, e.row_version_ref) AS canonical) c
            WHERE e.release_id = r.id), '[]'::jsonb))
      FROM pub.release r WHERE r.id = p_release_id
$$;

CREATE OR REPLACE FUNCTION pub.verify_release(p_token text, p_release_id uuid) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_release pub.release%ROWTYPE;
    v_validation pub.release_validation%ROWTYPE;
    v_errors text[];
    v_digest char(64);
    v_count int;
BEGIN
    SELECT * INTO v_release FROM pub.release WHERE id = p_release_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING MESSAGE = 'release_not_found', ERRCODE = '23503';
    END IF;
    PERFORM gov.authorize_joint(p_token, 'read', pub.release_required_orgs(p_release_id), 'publication',
        'release', p_release_id::text, v_release.release_key, 'published');
    SELECT * INTO v_validation FROM pub.release_validation
     WHERE release_id = p_release_id AND validation_status = 'passed'
     ORDER BY validated_at DESC, id DESC LIMIT 1;
    IF NOT FOUND THEN
        RETURN jsonb_build_object('valid', false, 'errors', jsonb_build_array('validation_missing'));
    END IF;
    v_errors := '{}';
    IF v_validation.revoked_at IS NOT NULL THEN
        v_errors := array_append(v_errors, 'validation_revoked');
    END IF;
    v_digest := pub.compute_manifest_digest(p_release_id);
    v_errors := v_errors || pub._collect_manifest_errors(p_release_id, v_validation.policy_key,
        v_validation.policy_version, v_release.scope_org_id);
    v_errors := v_errors || pub._collect_provenance_errors(p_release_id);
    IF v_release.manifest_digest <> v_digest THEN
        v_errors := array_append(v_errors, 'manifest_digest_mismatch');
    END IF;
    IF v_validation.manifest_digest <> v_digest THEN
        v_errors := array_append(v_errors, 'validation_manifest_mismatch');
    END IF;
    IF v_validation.coverage_report IS NULL
       OR COALESCE(v_validation.coverage_report ->> 'status', '') <> 'passed' THEN
        v_errors := array_append(v_errors, 'coverage_unverified');
    END IF;
    IF v_validation.coverage_kind IS DISTINCT FROM v_release.coverage_kind
       OR v_validation.coverage_criteria IS DISTINCT FROM v_release.coverage_criteria THEN
        v_errors := array_append(v_errors, 'coverage_kind_mismatch');
    END IF;
    SELECT count(*) INTO v_count FROM pub.release_manifest_entry WHERE release_id = p_release_id;
    RETURN jsonb_build_object('valid', cardinality(v_errors) = 0,
        'manifest_digest', v_digest, 'entries_checked', v_count,
        'errors', to_jsonb(v_errors), 'status', v_release.status,
        'entry_count', v_count, 'coverage_kind', v_release.coverage_kind,
        'coverage_verified', COALESCE(v_validation.coverage_report ->> 'status', '') = 'passed');
END $$;

CREATE OR REPLACE FUNCTION prg.read_joint_implementation(
    p_token text, p_implementation_id uuid
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_orgs uuid[];
    v_payload jsonb;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM prg.implementation WHERE id = p_implementation_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'implementation_not_found', ERRCODE = '23503';
    END IF;
    v_orgs := prv.canonical_owner_orgs('implementation', p_implementation_id);
    IF v_orgs IS NULL OR cardinality(v_orgs) = 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'permission_denied', DETAIL = 'missing_organization_scope', ERRCODE = '42501';
    END IF;
    PERFORM gov.authorize_joint(p_token, 'read', v_orgs, 'academic',
        'implementation', p_implementation_id::text, 'not_applicable', 'canonical');
    SELECT jsonb_build_object(
        'implementation_id', i.id, 'program_id', i.program_id,
        'organizations', to_jsonb(v_orgs),
        'versions', COALESCE((SELECT jsonb_agg(jsonb_build_object(
            'version_id', v.version_id, 'admission_year', v.admission_year,
            'study_form', v.study_form, 'study_form_status', v.study_form_status,
            'language', v.language, 'language_status', v.language_status,
            'campus_state', v.campus_state, 'standard_state', v.standard_state,
            'joint_agreement_id', v.joint_agreement_id)
            ORDER BY v.recorded_at DESC)
            FROM prg.implementation_version v WHERE v.entity_id = i.id), '[]'::jsonb),
        'participants', COALESCE((SELECT jsonb_agg(jsonb_build_object(
            'organization_id', p.organization_id, 'role', p.role, 'access_scope', p.access_scope)
            ORDER BY p.organization_id, p.role)
            FROM prg.implementation_participant p WHERE p.implementation_id = i.id), '[]'::jsonb))
      INTO v_payload
      FROM prg.implementation i WHERE i.id = p_implementation_id;
    RETURN v_payload;
END $$;

GRANT EXECUTE ON FUNCTION pub.set_release_coverage(text, uuid, text, jsonb) TO andromeda_db2_editor;

-- Security posture for all functions introduced/replaced in this remediation migration.
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA gov, ing, idn, prv, core, cls, prg, pub FROM PUBLIC;
REVOKE ALL ON ALL TABLES IN SCHEMA gov, ing, idn, prv, core, cls, prg, pub FROM PUBLIC, andromeda_db2_importer, andromeda_db2_editor, andromeda_db2_reviewer, andromeda_db2_reader, andromeda_db2_service;
REVOKE ALL ON ALL SEQUENCES IN SCHEMA gov, ing, idn, prv, core, cls, prg, pub FROM PUBLIC, andromeda_db2_importer, andromeda_db2_editor, andromeda_db2_reviewer, andromeda_db2_reader, andromeda_db2_service;
