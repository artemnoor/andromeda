-- Stage 05.1.3. Never rewrite a predecessor or infer an earlier MVCC snapshot.
-- Identifiers retain their original semantics. Only newly linked records
-- must agree on the order in which the codes became known.
CREATE FUNCTION idn._ordered_recode() RETURNS trigger
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    IF EXISTS (SELECT FROM idn.external_identifier p WHERE p.id=NEW.supersedes_id
                 AND p.recorded_at > NEW.recorded_at) THEN
        RAISE EXCEPTION 'temporal_order_violation' USING ERRCODE='23514';
    END IF;
    RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION idn._ordered_recode() FROM PUBLIC;
CREATE TRIGGER ordered_recode BEFORE INSERT ON idn.external_identifier
 FOR EACH ROW WHEN (NEW.supersedes_id IS NOT NULL) EXECUTE FUNCTION idn._ordered_recode();

DO $$
BEGIN
    IF EXISTS (SELECT FROM idn.external_identifier n JOIN idn.external_identifier p
               ON p.id=n.supersedes_id WHERE n.recorded_at<p.recorded_at) THEN
        RAISE WARNING 'review_preexisting_external_identifier_order';
    END IF;
    IF EXISTS (SELECT FROM core.org_relation n JOIN core.org_relation p
               ON p.id=n.supersedes_id WHERE n.recorded_at<p.recorded_at) THEN
        RAISE WARNING 'review_preexisting_organization_relation_order';
    END IF;
END $$;

-- An assertion withdrawn at or before its recording time has no observable
-- knowledge interval. Reject new inversions. Preserve earlier evidence and
-- mark the corresponding constraint NOT VALID if review is still required.
ALTER TABLE core.org_relation ADD CONSTRAINT org_relation_retraction_order
 CHECK (retracted_at IS NULL OR recorded_at < retracted_at) NOT VALID;
ALTER TABLE prv.accepted_fact ADD CONSTRAINT accepted_fact_retraction_order
 CHECK (retracted_at IS NULL OR recorded_at < retracted_at) NOT VALID;
DO $$
BEGIN
    ALTER TABLE core.org_relation VALIDATE CONSTRAINT org_relation_retraction_order;
EXCEPTION WHEN check_violation THEN
    RAISE WARNING 'org_relation_retraction_order remains NOT VALID: review legacy intervals';
END $$;
DO $$
BEGIN
    ALTER TABLE prv.accepted_fact VALIDATE CONSTRAINT accepted_fact_retraction_order;
EXCEPTION WHEN check_violation THEN
    RAISE WARNING 'accepted_fact_retraction_order remains NOT VALID: review legacy intervals';
END $$;

-- Existing relation IDs are public version references. Keep them intact.
-- Only explicit successors share a lineage. Each displaces its ancestors for
-- its own business window, including through an intervening shorter window.
-- A withdrawal ends the new assertion. It does not assert the old one again.
-- Null bounds here delimit possible conflicts, never a proof of activity.
CREATE INDEX org_relation_predecessor_idx ON core.org_relation(supersedes_id)
 WHERE supersedes_id IS NOT NULL;
CREATE FUNCTION core._relation_history(k timestamptz)
RETURNS TABLE(id uuid, origin uuid, displaced datemultirange)
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
 WITH RECURSIVE links AS MATERIALIZED (
    SELECT r.id,r.supersedes_id AS parent,
           (r.retracted_at IS NULL OR r.recorded_at < r.retracted_at) AS has_interval,
           core._period_span(r.valid_from,r.valid_to,r.valid_from_open,r.valid_to_open) AS span
      FROM core.org_relation r
     WHERE r.supersedes_id IS NOT NULL AND r.recorded_at<=k
 ), roots(id,origin) AS (
    SELECT DISTINCT l.parent,l.parent FROM links l
     WHERE NOT EXISTS (SELECT FROM links p WHERE p.id=l.parent)
    UNION ALL
    SELECT l.id,r.origin FROM roots r JOIN links l ON l.parent=r.id
 ), exclusions(id,span) AS (
    SELECT l.parent,l.span FROM links l WHERE l.has_interval
    UNION
    SELECT l.parent,x.span FROM exclusions x JOIN links l ON l.id=x.id
 ), spans AS (
    SELECT x.id,range_agg(x.span) AS displaced FROM exclusions x GROUP BY x.id
 )
 SELECT r.id,r.origin,coalesce(s.displaced,'{}'::datemultirange)
   FROM roots r LEFT JOIN spans s ON r.id=s.id
$$;
REVOKE ALL ON FUNCTION core._relation_history(timestamptz) FROM PUBLIC;

-- The advisory lock orders concurrent writers. A physical update rejects
-- stale repeatable-read snapshots even for cycles with disjoint endpoints.
INSERT INTO gov.mutation_epoch(scope,epoch) VALUES ('administrative_relations',0);

-- Search possible paths on both axes. Displacement can only grow after the
-- first instant all the path edges are known. Check that instant once per
-- closing path, subtracting only periods actually covered by replacements.
CREATE FUNCTION core._check_admin_path(proposed core.org_relation) RETURNS void
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp SET jit=off AS $$
DECLARE cycle boolean;
BEGIN
    IF proposed.to_id IS NULL THEN RETURN; END IF;
    IF (proposed.from_kind,proposed.from_id)=(proposed.to_kind,proposed.to_id) THEN
        RAISE EXCEPTION 'self_loop' USING ERRCODE='23514';
    END IF;
    WITH RECURSIVE walk(kind,subject,span,since,until,path) AS (
        SELECT proposed.to_kind,proposed.to_id,
               core._period_span(proposed.valid_from,proposed.valid_to,
                                 proposed.valid_from_open,proposed.valid_to_open),
               proposed.recorded_at,'infinity'::timestamptz,ARRAY[]::uuid[]
        UNION ALL
        SELECT r.to_kind,r.to_id,
               w.span * core._period_span(r.valid_from,r.valid_to,r.valid_from_open,r.valid_to_open),
               greatest(w.since,r.recorded_at),least(w.until,r.retracted_at),w.path||r.id
          FROM walk w JOIN core.org_relation r ON (r.from_kind,r.from_id)=(w.kind,w.subject)
         WHERE r.relation_kind='administrative_subordination' AND r.to_id IS NOT NULL
           AND (w.kind,w.subject)<>(proposed.from_kind,proposed.from_id)
           AND greatest(w.since,r.recorded_at)<least(w.until,r.retracted_at)
           AND w.span && core._period_span(r.valid_from,r.valid_to,r.valid_from_open,r.valid_to_open)
           AND NOT r.id=ANY(w.path)
    )
    SELECT EXISTS (
        SELECT FROM walk w WHERE (w.kind,w.subject)=(proposed.from_kind,proposed.from_id)
          AND NOT isempty(datemultirange(w.span)-coalesce((
               SELECT range_agg(h.displaced) FROM core._relation_history(w.since) h
                WHERE h.id=ANY(w.path)
          ),'{}'::datemultirange))
    ) INTO cycle;
    IF cycle THEN RAISE EXCEPTION 'administrative_cycle' USING ERRCODE='23514'; END IF;
END $$;
REVOKE ALL ON FUNCTION core._check_admin_path(core.org_relation) FROM PUBLIC;

CREATE OR REPLACE FUNCTION core.org_relation_insert_guard() RETURNS trigger
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
DECLARE prior core.org_relation;
BEGIN
    IF NEW.relation_kind='administrative_subordination' THEN
        PERFORM pg_advisory_xact_lock(hashtextextended('core:org_relations:global',0));
        PERFORM gov._advance_epoch('administrative_relations');
    END IF;
    IF NEW.supersedes_id IS NOT NULL THEN
        SELECT * INTO prior FROM core.org_relation WHERE id=NEW.supersedes_id;
        IF NOT FOUND OR (prior.relation_kind,prior.from_kind,prior.from_id,prior.organization_id)
                    IS DISTINCT FROM (NEW.relation_kind,NEW.from_kind,NEW.from_id,NEW.organization_id) THEN
            RAISE EXCEPTION 'invalid_supersedes' USING ERRCODE='23514';
        END IF;
        IF prior.recorded_at>NEW.recorded_at THEN
            RAISE EXCEPTION 'temporal_order_violation' USING ERRCODE='23514';
        END IF;
    END IF;
    IF NEW.relation_kind='administrative_subordination' THEN
        PERFORM core._check_admin_path(NEW);
    END IF;
    RETURN NEW;
END $$;

-- The old private helper used only UUIDs and a single time axis. Its sole
-- caller above now passes the complete, typed proposed relation.
DROP FUNCTION core._assert_no_admin_cycle(uuid,uuid,uuid,date,date,boolean,boolean);

-- Keep independent relationships distinct. Overlapping competing branches
-- under the same explicit ancestor must remain visible as an ambiguity.
CREATE FUNCTION pub._relation_states(v date,k timestamptz)
RETURNS TABLE(id uuid,state text)
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
 WITH history AS MATERIALIZED (
    SELECT h.id,h.origin,h.displaced @> v AS hidden FROM core._relation_history(k) h
 ), live AS (
    SELECT r.id,count(*) OVER (PARTITION BY h.origin) AS branches
      FROM history h JOIN core.org_relation r ON r.id=h.id
     WHERE NOT h.hidden AND r.recorded_at<=k AND (r.retracted_at IS NULL OR r.retracted_at>k)
       AND pub._period_state(r.valid_from,r.valid_to,r.valid_from_open,r.valid_to_open,v)<>'outside'
 )
 SELECT r.id,'outside'::text FROM core.org_relation r WHERE r.retracted_at<=k
 UNION
 SELECT h.id,'outside' FROM history h WHERE h.hidden
 UNION
 SELECT l.id,'ambiguous' FROM live l WHERE l.branches>1
$$;
REVOKE ALL ON FUNCTION pub._relation_states(date,timestamptz) FROM PUBLIC;
