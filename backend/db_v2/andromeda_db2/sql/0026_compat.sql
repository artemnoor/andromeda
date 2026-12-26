-- Public BMSTU v1 compatibility publication. This scope cannot publish other tenants.
CREATE SCHEMA compat;
REVOKE ALL ON SCHEMA compat FROM PUBLIC;

CREATE TABLE compat.publication (
    release_key text PRIMARY KEY,
    source_bundle_sha256 text NOT NULL CHECK (source_bundle_sha256 ~ '^[0-9a-f]{64}$'),
    mapper_version text NOT NULL,
    projection_sha256 text NOT NULL CHECK (projection_sha256 ~ '^[0-9a-f]{64}$'),
    row_count integer NOT NULL CHECK (row_count > 0),
    activated_at timestamptz NOT NULL DEFAULT clock_timestamp()
);

CREATE TABLE compat.record (
    release_key text NOT NULL REFERENCES compat.publication(release_key),
    kind text NOT NULL,
    external_key text NOT NULL CHECK (length(external_key) BETWEEN 1 AND 512),
    body jsonb NOT NULL CHECK (jsonb_typeof(body)='object'),
    PRIMARY KEY (release_key,kind,external_key)
);
CREATE INDEX compat_plan ON compat.record(release_key,(body->>'study_plan_key'),external_key)
    WHERE kind='items';

CREATE TABLE compat.withdrawal (
    release_key text PRIMARY KEY REFERENCES compat.publication(release_key),
    withdrawn_at timestamptz NOT NULL DEFAULT clock_timestamp()
);

CREATE TABLE compat.result (
    token_sha256 text PRIMARY KEY CHECK (token_sha256 ~ '^[0-9a-f]{64}$'),
    release_key text NOT NULL REFERENCES compat.publication(release_key),
    payload jsonb NOT NULL,
    payload_sha256 text NOT NULL CHECK (payload_sha256 ~ '^[0-9a-f]{64}$'),
    saved_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    CHECK ((jsonb_typeof(payload)='object' AND payload->>'releaseKey'=release_key
        AND payload->'schemaVersion'='1'::jsonb) IS TRUE)
);

CREATE FUNCTION compat.install(digest text, projection text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    checksum text := encode(sha256(convert_to(projection,'UTF8')),'hex');
    version text := 'bmstu-2026-bundle-v5+db2-profile-1';
    k text := 'bmstu-2026:'||digest||':'||version;
    existing compat.publication;
    n integer;
BEGIN
    PERFORM cur.check(digest IN (
        '296d966d921e8640f149b21a317000997084e3858e1704c48bd21cfcd0404f2c',
        '09ad35d134f4dd109e38605dc6e7fed3808c31bdb30d28a316d67aea69fc0a41'),
        'unregistered BMSTU snapshot');
    -- Bind the public projection, not just its counters, to the reviewed bytes.
    PERFORM cur.check(checksum='ebc7570133ec00da4f559c562dc185d517c91d5cc8e808419c4f26f719bde0ad',
        'unregistered v1 projection');
    PERFORM pg_advisory_xact_lock(260026, 1);
    SELECT * INTO existing FROM compat.publication;
    IF FOUND THEN
        IF existing.release_key<>k OR existing.projection_sha256 IS DISTINCT FROM checksum THEN
            RAISE EXCEPTION 'incompatible v1 publication' USING ERRCODE='23505';
        END IF;
        RETURN to_jsonb(existing)||'{"replayed":true}'::jsonb;
    END IF;
    n := json_array_length(projection::json);
    INSERT INTO compat.publication(release_key,source_bundle_sha256,mapper_version,projection_sha256,row_count)
        VALUES(k,digest,version,checksum,n) RETURNING * INTO existing;
    INSERT INTO compat.record(release_key,kind,external_key,body)
        SELECT k,kind,external_key,CASE WHEN body ? 'ingested_at'
            THEN jsonb_set(body,'{ingested_at}',to_jsonb(existing.activated_at))
            ELSE body END
        FROM json_to_recordset(projection::json) AS r(kind text, external_key text, body jsonb);
    PERFORM cur.check((SELECT count(*) FROM compat.record WHERE kind='programs')=152 AND
        (SELECT count(*) FROM compat.record WHERE kind='items')=14165 AND
        (SELECT count(*) FROM compat.record WHERE kind='plans')=152 AND
        (SELECT count(*) FROM compat.record WHERE kind='profiles' AND external_key='current'
            AND body->>'method'='title-rules-v1')=1,'incomplete compatibility projection');
    RETURN to_jsonb(existing)||'{"replayed":false}'::jsonb;
END $$;

CREATE FUNCTION compat.withdraw(expected text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    PERFORM pg_advisory_xact_lock(260026,1);
    INSERT INTO compat.withdrawal(release_key) VALUES(expected) ON CONFLICT DO NOTHING;
END $$;

CREATE FUNCTION compat.current_release() RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE result jsonb;
BEGIN
    PERFORM cur.check(current_setting('transaction_isolation')='read committed','requires read committed');
    PERFORM pg_advisory_xact_lock_shared(260026,1);
    SELECT to_jsonb(p)-'projection_sha256'-'row_count' INTO result
        FROM compat.publication p WHERE NOT EXISTS (SELECT FROM compat.withdrawal);
    IF result IS NULL THEN
        RAISE EXCEPTION 'BMSTU release unavailable' USING ERRCODE='55000';
    END IF;
    RETURN result||'{"schema_revision":"0026_compat","reconciliation_status":"passed_with_gaps"}'::jsonb;
END $$;

CREATE FUNCTION compat.read_records(kind_arg text, criteria jsonb, exact_key text, after_key text, page_size integer)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE k text := compat.current_release()->>'release_key';
BEGIN
    PERFORM cur.check(page_size BETWEEN 1 AND 100 AND jsonb_typeof(criteria)='object','invalid page');
    RETURN (
        WITH filtered AS MATERIALIZED (
            SELECT external_key, body FROM compat.record
            WHERE (release_key,kind)=(k,kind_arg)
              AND (exact_key IS NULL OR external_key=exact_key)
              AND (kind_arg<>'items' OR body->>'study_plan_key'=criteria->>'study_plan_key')
              AND body @> criteria
        ), selected AS (
            SELECT * FROM filtered WHERE after_key IS NULL OR external_key>after_key
            ORDER BY external_key LIMIT page_size+1
        )
        SELECT jsonb_build_object('total',(SELECT count(*) FROM filtered),
            'items',coalesce(jsonb_agg(body ORDER BY external_key),'[]'::jsonb)) FROM selected
    );
END $$;

CREATE FUNCTION compat.save_result(token_hash text, canonical text, checksum text)
RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    k text := compat.current_release()->>'release_key';
    doc jsonb := canonical::jsonb;
BEGIN
    PERFORM cur.check(octet_length(canonical)<=49152 AND
        encode(sha256(convert_to(canonical,'UTF8')),'hex')=checksum AND
        jsonb_typeof(doc->'answers')='object' AND jsonb_typeof(doc->'preferences')='object' AND
        jsonb_array_length(doc->'recommendations')<=5 AND jsonb_array_length(doc->'otherPrograms')<=200 AND
        doc - ARRAY['schemaVersion','releaseKey','answers','preferences','recommendations',
                    'otherPrograms','rankedProgramCount','programCount']='{}'::jsonb,
        'invalid profile payload');
    IF doc->>'releaseKey' IS DISTINCT FROM k THEN RETURN 'stale'; END IF;
    -- Results are user-provided snapshots, never authoritative admissions advice.
    -- Scope links to the programs actually scored by this profile version.
    IF NOT EXISTS (
        SELECT FROM compat.record p
        WHERE p.release_key=k AND p.kind='profiles' AND p.external_key='current'
          AND doc->'programCount'=p.body->'program_count'
          AND doc->'rankedProgramCount'=p.body->'selected_plan_count'
          AND NOT EXISTS (
              SELECT FROM jsonb_array_elements((doc->'recommendations')||(doc->'otherPrograms')) entry
              WHERE NOT EXISTS (SELECT FROM jsonb_array_elements(p.body->'profiles') profile
                                WHERE profile->>'program_key'=entry->>'programKey')
          )
    ) THEN RETURN 'stale'; END IF;
    INSERT INTO compat.result(token_sha256, release_key, payload, payload_sha256)
        VALUES(token_hash,k,doc,checksum) ON CONFLICT DO NOTHING;
    IF FOUND THEN RETURN 'created'; END IF;
    IF EXISTS (SELECT FROM compat.result WHERE token_sha256=token_hash AND
            payload_sha256=checksum AND payload=doc AND release_key=k) THEN RETURN 'existing'; END IF;
    RETURN 'conflict';
END $$;

CREATE FUNCTION compat.resolve_result(token_hash text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE k text := compat.current_release()->>'release_key';
BEGIN
    RETURN (SELECT payload FROM compat.result WHERE token_sha256=token_hash AND release_key=k);
END $$;

DO $$
DECLARE t text;
BEGIN
    FOREACH t IN ARRAY ARRAY['publication','record','withdrawal','result'] LOOP
        EXECUTE format('ALTER TABLE compat.%I ENABLE ROW LEVEL SECURITY', t);
        EXECUTE format('CREATE TRIGGER immutable BEFORE UPDATE OR DELETE ON compat.%I
                       FOR EACH ROW EXECUTE FUNCTION prv.immutable_row()',t);
    END LOOP;
END $$;
REVOKE ALL ON ALL TABLES IN SCHEMA compat FROM PUBLIC;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA compat FROM PUBLIC;
GRANT USAGE ON SCHEMA compat TO andromeda_db2_reader,andromeda_db2_importer,andromeda_db2_editor;
GRANT EXECUTE ON FUNCTION compat.install(text,text) TO andromeda_db2_importer;
GRANT EXECUTE ON FUNCTION compat.withdraw(text) TO andromeda_db2_editor;
GRANT EXECUTE ON FUNCTION compat.current_release(), compat.read_records(text,jsonb,text,text,integer),
    compat.save_result(text,text,text), compat.resolve_result(text) TO andromeda_db2_reader;
