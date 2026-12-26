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

-- Shared anonymous HTTP budgets per isolated database, including invalid
-- request bodies. One last-use timestamp per reusable slot, no client IDs.
-- Checking before parsing also means a rejected body consumes a slot.
CREATE TABLE compat.result_window (
    endpoint text NOT NULL CHECK (endpoint IN ('save','resolve')),
    slot integer NOT NULL CHECK (slot BETWEEN 1 AND CASE WHEN endpoint='save' THEN 60 ELSE 180 END),
    used_at timestamptz,
    PRIMARY KEY (endpoint,slot)
);
INSERT INTO compat.result_window(endpoint,slot)
    SELECT 'save',n FROM generate_series(1,60) n UNION ALL
    SELECT 'resolve',n FROM generate_series(1,180) n;
ALTER TABLE compat.result_window ENABLE ROW LEVEL SECURITY;

CREATE FUNCTION compat.take_result_slot(route text) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE candidate integer; checked_at timestamptz:=clock_timestamp();
BEGIN
    PERFORM cur.check(route IN ('save','resolve'),'unknown_result_route');
    SELECT slot INTO candidate FROM compat.result_window
       WHERE endpoint=route AND (used_at IS NULL OR used_at<=checked_at-interval '60 seconds')
       ORDER BY used_at NULLS FIRST,slot LIMIT 1 FOR UPDATE SKIP LOCKED;
    IF NOT FOUND THEN RETURN false; END IF;
    UPDATE compat.result_window SET used_at=checked_at WHERE endpoint=route AND slot=candidate;
    RETURN true;
END $$;

-- The v1 client submits a snapshot, not an attestation of the score. This
-- immutable registry identifies the implementation compatible with that wire
-- schema. The one hour bound is only a disposable lab setting.
CREATE TABLE compat.result_policy (
    policy_version text PRIMARY KEY,
    algorithm_version text NOT NULL,
    ranking_blob text NOT NULL CHECK (ranking_blob ~ '^[0-9a-f]{40}$'),
    verifier_sha256 text NOT NULL CHECK (verifier_sha256 ~ '^[0-9a-f]{64}$'),
    schema_version integer NOT NULL CHECK (schema_version = 1),
    profile_schema integer NOT NULL CHECK (profile_schema > 0),
    profile_method text NOT NULL,
    mapper_version text NOT NULL,
    retention_seconds integer NOT NULL CHECK (retention_seconds BETWEEN 1 AND 3600),
    UNIQUE (policy_version,algorithm_version,schema_version,retention_seconds)
);
INSERT INTO compat.result_policy VALUES
    ('lab-opt-in-v1','title-rules-v1+rankPrograms-v1','8dfc5c4fd4a5114b09d759ec4df411eff64ab5c7',
     '749712e38c0c66ba0e13b6dffc3e59746d7886548699a71e26545933f653d4ad',
     1,2,'title-rules-v1','bmstu-2026-bundle-v5+db2-profile-1',3600);

CREATE TABLE compat.result (
    token_sha256 text PRIMARY KEY CHECK (token_sha256 ~ '^[0-9a-f]{64}$'),
    result_id uuid NOT NULL UNIQUE DEFAULT gen_random_uuid(),
    release_key text NOT NULL REFERENCES compat.publication(release_key),
    policy_version text NOT NULL,
    algorithm_version text NOT NULL,
    schema_version integer NOT NULL,
    retention_seconds integer NOT NULL,
    FOREIGN KEY (policy_version,algorithm_version,schema_version,retention_seconds)
        REFERENCES compat.result_policy(policy_version,algorithm_version,schema_version,retention_seconds),
    saved_at timestamptz NOT NULL,
    expires_at timestamptz NOT NULL,
    CHECK (isfinite(saved_at) AND expires_at=saved_at+make_interval(secs=>retention_seconds)),
    status text NOT NULL DEFAULT 'active' CHECK (status IN ('active','revoked','expired','deleted')),
    revoked_at timestamptz,
    payload jsonb,
    payload_sha256 text,
    CHECK ((status IN ('revoked','deleted') OR revoked_at IS NULL)
        AND (status<>'revoked' OR revoked_at IS NOT NULL)),
    CHECK (CASE WHEN status='active' THEN
        (jsonb_typeof(payload)='object' AND payload->>'releaseKey'=release_key
         AND payload->'schemaVersion'=to_jsonb(schema_version)
         AND payload_sha256=encode(sha256(convert_to(payload::text,'UTF8')),'hex')) IS TRUE
        ELSE payload IS NULL AND payload_sha256 IS NULL END)
);
CREATE INDEX result_due ON compat.result(expires_at) WHERE status='active';

CREATE TABLE compat.result_event (
    event_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    result_id uuid REFERENCES compat.result(result_id),
    action text NOT NULL CHECK (action IN
        ('created','resolved','access_denied','revoked','expired','deleted')),
    occurred_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    CHECK (result_id IS NOT NULL OR action='access_denied')
);

-- No payload edits, deadline extensions or token reuse, including after erasure.
CREATE FUNCTION compat.result_transition() RETURNS trigger
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    IF TG_OP='UPDATE' THEN
        PERFORM cur.check(
            (OLD.status='active' AND NEW.status IN ('revoked','expired','deleted')
             OR OLD.status IN ('revoked','expired') AND NEW.status='deleted')
            AND (to_jsonb(OLD)-ARRAY['status','payload','payload_sha256','revoked_at']) =
                (to_jsonb(NEW)-ARRAY['status','payload','payload_sha256','revoked_at'])
            AND (NEW.status='revoked' OR OLD.revoked_at IS NOT DISTINCT FROM NEW.revoked_at),
            'invalid result transition');
    ELSE
        PERFORM cur.check(NEW.status='active','invalid initial status');
    END IF;
    INSERT INTO compat.result_event(result_id,action)
        VALUES(NEW.result_id,CASE WHEN TG_OP='INSERT' THEN 'created' ELSE NEW.status END);
    RETURN NULL;
END $$;
CREATE TRIGGER result_transition AFTER INSERT OR UPDATE ON compat.result
    FOR EACH ROW EXECUTE FUNCTION compat.result_transition();
CREATE TRIGGER immutable BEFORE DELETE ON compat.result
    FOR EACH ROW EXECUTE FUNCTION prv.immutable_row();
ALTER TABLE compat.result ENABLE ROW LEVEL SECURITY;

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
            AND body->>'method'='title-rules-v1' AND body->'schema_version'='2'::jsonb)=1,'incomplete compatibility projection');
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
    RETURN result||jsonb_build_object('schema_revision',
        (SELECT version_num FROM db2_meta.alembic_version_db2),
        'reconciliation_status','passed_with_gaps');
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
              AND (kind_arg<>'items' OR exact_key IS NOT NULL OR body->>'study_plan_key'=criteria->>'study_plan_key')
              AND body @> criteria
        ), selected AS (
            SELECT * FROM filtered WHERE after_key IS NULL OR external_key>after_key
            ORDER BY external_key LIMIT page_size+1
        )
        SELECT jsonb_build_object('total',(SELECT count(*) FROM filtered),
            'items',coalesce(jsonb_agg(body ORDER BY external_key),'[]'::jsonb)) FROM selected
    );
END $$;

CREATE FUNCTION compat.active_result_policy(k text) RETURNS SETOF compat.result_policy
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
    SELECT p.* FROM compat.result_policy p
    JOIN compat.publication s ON s.mapper_version=p.mapper_version
    JOIN compat.record r ON r.release_key=s.release_key AND r.kind='profiles' AND r.external_key='current'
    WHERE s.release_key=k AND p.policy_version='lab-opt-in-v1'
      AND r.body->>'method'=p.profile_method AND r.body->'schema_version'=to_jsonb(p.profile_schema)
$$;

-- The reader gets only the six sets of already public inputs, pinned to
-- the publication and the precise code allowed to replay a recommendation.
CREATE FUNCTION compat.replay_inputs() RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE k text := compat.current_release()->>'release_key';
BEGIN
    RETURN (
        SELECT jsonb_build_object('release', k, 'verifier', p.verifier_sha256, 'records',
            (SELECT jsonb_object_agg(kind,bodies) FROM (
                SELECT kind,jsonb_agg(body ORDER BY external_key) bodies
                FROM compat.record WHERE release_key=k AND kind IN
                    ('profiles','taxonomy','plans','departments','programs','directions')
                GROUP BY kind
            ) r))
        FROM compat.active_result_policy(k) p
    );
END $$;

CREATE FUNCTION compat.save_result(token_hash text, canonical text, checksum text)
RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    k text := compat.current_release()->>'release_key';
    doc jsonb;
    policy compat.result_policy;
    prior compat.result;
    ts timestamptz;
BEGIN
    PERFORM cur.check(octet_length(canonical)<=49152,'invalid profile size');
    doc := canonical::jsonb;
    SELECT * INTO policy FROM compat.active_result_policy(k);
    IF NOT FOUND OR doc->'schemaVersion' IS DISTINCT FROM to_jsonb(policy.schema_version) THEN
        RETURN 'stale';
    END IF;
    PERFORM cur.check(jsonb_typeof(doc)='object' AND
        encode(sha256(convert_to(canonical,'UTF8')),'hex')=checksum AND
        jsonb_typeof(doc->'answers')='object' AND jsonb_typeof(doc->'preferences')='object' AND
        (doc->'answers') - ARRAY['interests','activity','avoid','comparisons']='{}'::jsonb AND
        (doc->'preferences') - ARRAY['interests','activity','avoid']='{}'::jsonb AND
        jsonb_array_length(doc#>'{answers,interests}')<=5 AND
        jsonb_array_length(doc#>'{answers,avoid}')<=3 AND
        jsonb_array_length(doc#>'{answers,comparisons}')<=4 AND
        jsonb_typeof(doc#>'{answers,activity}')='string' AND
        jsonb_array_length(doc#>'{preferences,interests}')<=5 AND
        jsonb_array_length(doc#>'{preferences,avoid}')<=3 AND
        jsonb_typeof(doc#>'{preferences,activity}') IN ('null','object') AND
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
    ts := clock_timestamp();
    INSERT INTO compat.result(token_sha256, release_key, policy_version, algorithm_version,
                              schema_version, retention_seconds, saved_at, expires_at, payload, payload_sha256)
        VALUES(token_hash,k,policy.policy_version,policy.algorithm_version,policy.schema_version,
               policy.retention_seconds,ts,ts+make_interval(secs=>policy.retention_seconds),doc,
               encode(sha256(convert_to(doc::text,'UTF8')),'hex'))
        ON CONFLICT(token_sha256) DO NOTHING;
    IF FOUND THEN RETURN 'created'; END IF;
    SELECT * INTO prior FROM compat.result WHERE token_sha256=token_hash FOR SHARE;
    IF prior.status='active' AND prior.expires_at>clock_timestamp() AND prior.payload=doc
        AND prior.release_key=k AND prior.policy_version=policy.policy_version THEN
        RETURN 'existing';
    END IF;
    RETURN 'conflict';
END $$;

CREATE FUNCTION compat.resolve_result(token_hash text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    k text := compat.current_release()->>'release_key';
    saved compat.result;
    answer jsonb;
BEGIN
    SELECT * INTO saved FROM compat.result WHERE token_sha256=token_hash FOR SHARE;
    IF saved.status='active' AND saved.release_key=k AND saved.expires_at>clock_timestamp()
       AND EXISTS (SELECT FROM compat.active_result_policy(k) p
                   WHERE p.policy_version=saved.policy_version
                     AND p.algorithm_version=saved.algorithm_version) THEN
        answer := saved.payload;
    END IF;
    INSERT INTO compat.result_event(result_id,action)
        VALUES(saved.result_id,CASE WHEN answer IS NULL THEN 'access_denied' ELSE 'resolved' END);
    RETURN answer;
END $$;

-- On a replay mismatch the SDK rolls back the optimistic 'resolved' event.
-- Record only the denial. Never retain the digest, snapshot or reason here.
CREATE FUNCTION compat.deny_result(token_hash text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    INSERT INTO compat.result_event(result_id,action)
        VALUES ((SELECT result_id FROM compat.result WHERE token_sha256=token_hash),'access_denied');
END $$;

-- Editor operations remain available after withdrawal. Only the scheduled
-- expiry job may clear more than one row and it cannot choose the clock.
CREATE FUNCTION compat.erase_result(token_hash text, target text) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    PERFORM cur.check(target IN ('revoked','deleted') AND token_hash ~ '^[0-9a-f]{64}$',
                      'invalid result command');
    UPDATE compat.result SET status=target,payload=NULL,payload_sha256=NULL,
        revoked_at=CASE WHEN target='revoked' THEN clock_timestamp() ELSE revoked_at END
    WHERE token_sha256=token_hash AND (status='active' OR target='deleted' AND status<>'deleted');
    RETURN FOUND;
END $$;

CREATE FUNCTION compat.expire_results(batch_size integer) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    deadline timestamptz := clock_timestamp();
    n integer;
BEGIN
    PERFORM cur.check(batch_size BETWEEN 1 AND 100,'invalid expiry batch size');
    WITH due AS (
        SELECT result_id FROM compat.result WHERE status='active' AND expires_at<=deadline
        ORDER BY expires_at,result_id LIMIT batch_size FOR UPDATE SKIP LOCKED
    )
    UPDATE compat.result r SET status='expired',payload=NULL,payload_sha256=NULL
    FROM due WHERE r.result_id=due.result_id;
    GET DIAGNOSTICS n = ROW_COUNT;
    RETURN n;
END $$;

DO $$
DECLARE t text;
BEGIN
    FOREACH t IN ARRAY ARRAY['publication','record','withdrawal','result_policy','result_event'] LOOP
        EXECUTE format('ALTER TABLE compat.%I ENABLE ROW LEVEL SECURITY', t);
        EXECUTE format('CREATE TRIGGER immutable BEFORE UPDATE OR DELETE ON compat.%I
                       FOR EACH ROW EXECUTE FUNCTION prv.immutable_row()',t);
    END LOOP;
END $$;
REVOKE ALL ON ALL TABLES IN SCHEMA compat FROM PUBLIC;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA compat FROM PUBLIC;
GRANT USAGE ON SCHEMA compat TO andromeda_db2_reader,andromeda_db2_importer,andromeda_db2_editor;
GRANT EXECUTE ON FUNCTION compat.install(text,text) TO andromeda_db2_importer;
GRANT EXECUTE ON FUNCTION compat.withdraw(text), compat.erase_result(text,text),
    compat.expire_results(integer) TO andromeda_db2_editor;
GRANT EXECUTE ON FUNCTION compat.current_release(), compat.read_records(text,jsonb,text,text,integer),
    compat.save_result(text,text,text), compat.resolve_result(text),
    compat.replay_inputs(), compat.deny_result(text), compat.take_result_slot(text) TO andromeda_db2_reader;
