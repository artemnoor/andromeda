-- On a newly populated table the release+kind prefix can lead PostgreSQL 16
-- to scan a whole kind for each row, for either subject or version probes.
-- Keep the same unique triple, but give each lookup a distinct leading key.
-- Build the replacement first. The migration is one offline DDL transaction.
CREATE UNIQUE INDEX manifest_by_subject_idx
    ON pub.release_manifest_entry(subject_ref, release_id, component_kind);
DROP INDEX pub.manifest_subject_idx;
ALTER INDEX pub.manifest_by_subject_idx RENAME TO manifest_subject_idx;

-- The second branch of _manifest_subject resolves pre-0012 rows on demand.
-- Keep this set small without assigning inferred IDs to historical entries.
CREATE INDEX manifest_legacy_subject_idx
    ON pub.release_manifest_entry(release_id, component_kind)
    WHERE subject_ref IS NULL;

-- Only these table-free invoker helpers use definition-time SQL binding.
-- No session, permission, scope or transaction result is cached. Preserve
-- the original volatility, null handling, parameter names and privileges.
CREATE OR REPLACE FUNCTION gov._scope_matches(kind text, value text, request text)
RETURNS boolean LANGUAGE sql IMMUTABLE
RETURN CASE kind
    WHEN 'explicit' THEN value IS NOT DISTINCT FROM request
    WHEN 'unrestricted' THEN request IS NOT NULL AND pg_catalog.btrim(request) <> ''
    WHEN 'not_applicable' THEN request = 'not_applicable'
    ELSE false
END;

CREATE OR REPLACE FUNCTION gov._request_invalid(value text)
RETURNS boolean LANGUAGE sql IMMUTABLE
RETURN value IS NULL OR pg_catalog.btrim(value) = ''
       OR pg_catalog.lower(value) IN ('unknown','omitted');

CREATE OR REPLACE FUNCTION ing._transaction_key() RETURNS text LANGUAGE sql STABLE
RETURN pg_catalog.pg_current_xact_id_if_assigned()::text || '/' ||
       (extract(epoch FROM pg_catalog.transaction_timestamp()) * 1000000)::bigint::text;
