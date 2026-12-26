-- One opt-in snapshot is the lifetime boundary for a replay and its anonymous
-- attempt. No additional cross-request identifier, answer or program copy.
CREATE TABLE compat.career_test (
    test_key text PRIMARY KEY CHECK (gov._review_text(test_key)),
    name text NOT NULL CHECK (gov._review_text(name)),
    purpose text NOT NULL CHECK (gov._review_text(purpose))
);
CREATE TABLE compat.career_version (
    version_label text PRIMARY KEY CHECK (gov._review_text(version_label)),
    test_key text NOT NULL REFERENCES compat.career_test(test_key),
    policy_version text NOT NULL UNIQUE REFERENCES compat.result_policy(policy_version),
    verifier_sha256 text NOT NULL CHECK (verifier_sha256 ~ '^[0-9a-f]{64}$'),
    algorithm_key text NOT NULL CHECK (gov._review_text(algorithm_key)),
    algorithm_description text NOT NULL CHECK (gov._review_text(algorithm_description)),
    status text NOT NULL CHECK (status IN ('active','archived'))
);
CREATE TABLE compat.test_question (
    version_label text NOT NULL REFERENCES compat.career_version(version_label),
    code text NOT NULL CHECK (gov._review_text(code)),
    ordinal integer NOT NULL CHECK (ordinal>0),
    title text NOT NULL CHECK (gov._review_text(title)),
    kind text NOT NULL CHECK (kind IN ('single_choice','multi_choice','scale')),
    taxonomy boolean NOT NULL,
    PRIMARY KEY (version_label,code),
    UNIQUE (version_label,ordinal)
);
CREATE TABLE compat.test_option (
    version_label text NOT NULL,
    question_code text NOT NULL,
    code text NOT NULL CHECK (gov._review_text(code)),
    ordinal integer NOT NULL CHECK (ordinal>0),
    label text NOT NULL CHECK (gov._review_text(label)),
    PRIMARY KEY (version_label,question_code,code),
    UNIQUE (version_label,question_code,ordinal),
    FOREIGN KEY (version_label,question_code) REFERENCES compat.test_question(version_label,code)
);

INSERT INTO compat.career_test VALUES
    ('discover','Проф-тест','Подбор программ по интересам и предпочтениям в учебной работе');
INSERT INTO compat.career_version VALUES
    ('discover-1','discover','lab-opt-in-v1',
    'b207639e1cdac9b97edc4416046c57e4dab26dfe38de8344d34efbf056d76525',
    'rankPrograms',
    'Сопоставление интересов, форм занятий и нежелательных тем с учебными планами','active');
INSERT INTO compat.test_question VALUES
    ('discover-1','interests',1,'Что тебе интересно изучать?','multi_choice',true),
    ('discover-1','activity',2,'Какой формат учебной работы тебе ближе?','single_choice',false),
    ('discover-1','avoid',3,'Какие области хотелось бы изучать меньше?','multi_choice',true),
    ('discover-1','compare',4,'Что из двух хочется изучать чаще?','scale',true);
-- Categories, including the terms in each compared pair, come from the
-- immutable release taxonomy. Only static options belong to the test itself.
INSERT INTO compat.test_option VALUES
    ('discover-1','interests','__unknown__',1,'Пока трудно выбрать'),
    ('discover-1','activity','lecture_hours',1,'Слушать и разбираться'),
    ('discover-1','activity','practice_hours',2,'Решать задачи'),
    ('discover-1','activity','lab_hours',3,'Собирать и проверять'),
    ('discover-1','activity','self_study_hours',4,'Изучать самому'),
    ('discover-1','activity','__no_activity_preference__',5,'Не уверен — пропустить'),
    ('discover-1','avoid','__none__',1,'Готов попробовать всё'),
    ('discover-1','compare','2',1,'Точно первое'),
    ('discover-1','compare','1',2,'Скорее первое'),
    ('discover-1','compare','0',3,'Одинаково'),
    ('discover-1','compare','-1',4,'Скорее второе'),
    ('discover-1','compare','-2',5,'Точно второе');

CREATE TABLE compat.test_attempt (
    result_id uuid PRIMARY KEY REFERENCES compat.result(result_id),
    version_label text NOT NULL REFERENCES compat.career_version(version_label),
    version_source text NOT NULL CHECK (version_source IN ('client_claim','replay_only')),
    start_status text NOT NULL CHECK (start_status IN ('client_claim','unknown','late','invalid')),
    started_at timestamptz CHECK (isfinite(started_at)),
    CHECK ((start_status='client_claim')=(started_at IS NOT NULL)),
    CHECK (version_source='client_claim' OR start_status='unknown')
);
CREATE TABLE compat.test_result (
    result_id uuid PRIMARY KEY REFERENCES compat.test_attempt(result_id),
    recalculated_at timestamptz NOT NULL CHECK (isfinite(recalculated_at)),
    recommendations_at timestamptz NOT NULL CHECK (isfinite(recommendations_at)),
    CHECK (recommendations_at>=recalculated_at)
);
-- The immutable recommendation is payload.recommendations[rank-1]. Its program,
-- explanation and score have already been checked in the API, never copied.
CREATE TABLE compat.recommendation (
    result_id uuid NOT NULL REFERENCES compat.test_result(result_id),
    rank integer NOT NULL CHECK (rank BETWEEN 1 AND 5),
    -- A valid, unexpired link can point at a preliminary program match.
    -- No reviewed mapping to a particular implementation exists in this
    -- bundle. Do not infer one from a campaign, department or similar name.
    status text NOT NULL DEFAULT 'preliminary' CHECK (status='preliminary'),
    release_key text NOT NULL,
    plan_kind text NOT NULL DEFAULT 'plans' CHECK (plan_kind='plans'),
    plan_key text NOT NULL,
    PRIMARY KEY (result_id,rank),
    UNIQUE (result_id,plan_key),
    FOREIGN KEY (release_key,plan_kind,plan_key)
        REFERENCES compat.record(release_key,kind,external_key)
);

CREATE FUNCTION compat._pin_recommendation() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    k text; program text; plan text; cnt integer; unique_plan text;
BEGIN
    SELECT r.release_key,r.payload->'recommendations'->(NEW.rank-1)->>'programKey'
        INTO k,program FROM compat.result r
        WHERE r.result_id=NEW.result_id AND r.status='active';
    PERFORM cur.check(k IS NOT NULL AND gov._review_text(program) AND
        (NEW.release_key IS NULL OR NEW.release_key=k) AND EXISTS (
            SELECT FROM compat.record c WHERE c.release_key=k AND c.kind='programs'
                AND c.external_key=program AND c.body->>'external_key'=program
        ),'invalid recommendation program');
    SELECT count(*),min(f.item->>'plan_key') INTO cnt,plan
        FROM compat.record c
        CROSS JOIN LATERAL jsonb_array_elements(c.body->'profiles') AS f(item)
        WHERE c.release_key=k AND c.kind='profiles' AND c.external_key='current'
            AND f.item->>'program_key'=program;
    PERFORM cur.check(cnt=1 AND gov._review_text(plan)
        AND (NEW.plan_key IS NULL OR NEW.plan_key=plan),'invalid recommendation profile');
    SELECT count(*),min(c.external_key) INTO cnt,unique_plan
        FROM compat.record c
        WHERE c.release_key=k AND c.kind='plans' AND c.body->>'program_key'=program
            AND c.body->>'status'='parsed' AND c.body->>'profile_link_status'='verified'
            AND c.body->>'external_key'=c.external_key;
    PERFORM cur.check(cnt=1 AND plan=unique_plan,'ambiguous or missing recommendation plan');
    NEW.release_key:=k;
    NEW.plan_key:=plan;
    RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION compat._pin_recommendation FROM PUBLIC;
CREATE TRIGGER pin_recommendation BEFORE INSERT ON compat.recommendation
    FOR EACH ROW EXECUTE FUNCTION compat._pin_recommendation();

DO $$
DECLARE t text;
BEGIN
    FOREACH t IN ARRAY ARRAY['career_test','career_version','test_question','test_option',
            'test_attempt','test_result','recommendation'] LOOP
        EXECUTE format('ALTER TABLE compat.%I ENABLE ROW LEVEL SECURITY',t);
        EXECUTE format('REVOKE ALL ON compat.%I FROM PUBLIC',t);
        EXECUTE format('CREATE TRIGGER immutable BEFORE UPDATE %s ON compat.%I
            FOR EACH ROW EXECUTE FUNCTION prv.immutable_row()',
            CASE WHEN t IN ('test_attempt','test_result','recommendation') THEN '' ELSE 'OR DELETE' END,t);
    END LOOP;
END $$;

-- 0026 retains the verifying artifact used by that intermediate release.
-- The scoring algorithm and wire snapshot did not change. At 0027 use the
-- immutable verifier bound to this questionnaire. Replay any surviving
-- legacy snapshot, without backfilling an attempt or browser timestamps.
CREATE OR REPLACE FUNCTION compat.current_release() RETURNS jsonb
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

CREATE OR REPLACE FUNCTION compat.replay_inputs() RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE k text := compat.current_release()->>'release_key';
BEGIN
    RETURN (
        SELECT jsonb_build_object('release', k, 'verifier', v.verifier_sha256, 'records',
            (SELECT jsonb_object_agg(kind,bodies) FROM (
                SELECT kind,jsonb_agg(body ORDER BY external_key) bodies
                FROM compat.record WHERE release_key=k AND kind IN
                    ('profiles','taxonomy','plans','departments','programs','directions')
                GROUP BY kind
            ) r))
        FROM compat.active_result_policy(k) p JOIN compat.career_version v USING(policy_version)
        WHERE v.status='active'
    );
END $$;

CREATE FUNCTION compat.questionnaire() RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE k text:=compat.current_release()->>'release_key';
BEGIN
    RETURN (
        SELECT jsonb_build_object('version',v.version_label,'questions',(
            SELECT jsonb_agg(jsonb_build_object('code',q.code,'title',q.title,
                'kind',q.kind,'taxonomy',q.taxonomy,'options',(
                    SELECT jsonb_agg(jsonb_build_object('code',a.code,'label',a.label) ORDER BY a.ordinal)
                    FROM compat.test_option a
                    WHERE (a.version_label,a.question_code)=(q.version_label,q.code)
                )) ORDER BY q.ordinal)
            FROM compat.test_question q WHERE q.version_label=v.version_label
        ))
        FROM compat.active_result_policy(k) p JOIN compat.career_version v USING(policy_version)
        WHERE v.status='active'
    );
END $$;

-- Only the service can attest a successful replay. As with v1, a database
-- reader can submit its own claims, never grant permission to skip API replay.
CREATE FUNCTION compat.save_attempt(token_hash text,canonical text,checksum text,
    replay_version text,declared_version text,started timestamptz,
    computed timestamptz,formed timestamptz) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    outcome text; r compat.result; state text;
    k text:=compat.current_release()->>'release_key';
BEGIN
    -- Restore seals the v1 grants until reconciliation with the source.
    -- SECURITY DEFINER must not allow a new write while that gate is closed.
    IF NOT has_function_privilege('andromeda_db2_reader','compat.save_result(text,text,text)','EXECUTE')
       OR NOT has_function_privilege('andromeda_db2_reader','compat.resolve_result(text)','EXECUTE') THEN
        RAISE EXCEPTION 'result_store_sealed' USING ERRCODE='42501';
    END IF;
    IF declared_version IS DISTINCT FROM replay_version AND declared_version IS NOT NULL
       OR NOT EXISTS (
           SELECT FROM compat.active_result_policy(k) p JOIN compat.career_version v USING(policy_version)
           WHERE v.status='active' AND v.version_label=replay_version
       ) THEN RETURN 'stale'; END IF;
    PERFORM cur.check(isfinite(computed) AND isfinite(formed) AND
        computed>=transaction_timestamp()-interval '1 second' AND computed<=formed
        AND formed<=clock_timestamp() AND (started IS NULL OR declared_version IS NOT NULL),
        'invalid replay clock');
    outcome:=compat.save_result(token_hash,canonical,checksum);
    -- A retry cannot re-time a result or attach provenance to a legacy save.
    IF outcome<>'created' THEN RETURN outcome; END IF;
    SELECT * INTO STRICT r FROM compat.result WHERE token_sha256=token_hash;
    PERFORM cur.check(formed<=r.saved_at AND r.release_key=k AND r.status='active',
                      'invalid result binding');
    state:=CASE WHEN started IS NULL THEN 'unknown'
                WHEN NOT isfinite(started) OR started>computed THEN 'invalid'
                WHEN started<computed-make_interval(secs=>r.retention_seconds) THEN 'late'
                ELSE 'client_claim' END;
    INSERT INTO compat.test_attempt VALUES(r.result_id,replay_version,
        CASE WHEN declared_version IS NULL THEN 'replay_only' ELSE 'client_claim' END,
        state,CASE WHEN state='client_claim' THEN started END);
    INSERT INTO compat.test_result VALUES(r.result_id,computed,formed);
    PERFORM cur.check(NOT EXISTS (
        SELECT FROM jsonb_array_elements(r.payload->'recommendations') WITH ORDINALITY AS item(body,n)
        WHERE body->'rank' IS DISTINCT FROM to_jsonb(n)
    ),'invalid recommendation rank');
    INSERT INTO compat.recommendation(result_id,rank)
        SELECT r.result_id,n FROM generate_series(1,jsonb_array_length(r.payload->'recommendations')) n;
    RETURN outcome;
END $$;

CREATE FUNCTION compat._erase_attempt() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    DELETE FROM compat.recommendation WHERE result_id=NEW.result_id;
    DELETE FROM compat.test_result WHERE result_id=NEW.result_id;
    DELETE FROM compat.test_attempt WHERE result_id=NEW.result_id;
    RETURN NULL;
END $$;
CREATE TRIGGER erase_attempt AFTER UPDATE OF status ON compat.result
    FOR EACH ROW WHEN (NEW.status<>'active') EXECUTE FUNCTION compat._erase_attempt();

CREATE FUNCTION compat._withdraw_attempts() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    UPDATE compat.result r SET status='revoked',revoked_at=clock_timestamp(),payload=NULL,payload_sha256=NULL
    WHERE r.release_key=NEW.release_key AND r.status='active'
      AND EXISTS (SELECT FROM compat.test_attempt a WHERE a.result_id=r.result_id);
    RETURN NULL;
END $$;
CREATE TRIGGER withdraw_attempts AFTER INSERT ON compat.withdrawal
    FOR EACH ROW EXECUTE FUNCTION compat._withdraw_attempts();

REVOKE ALL ON FUNCTION compat.questionnaire(),compat.save_attempt(text,text,text,text,text,timestamptz,timestamptz,timestamptz),
    compat._erase_attempt(),compat._withdraw_attempts() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION compat.questionnaire(),compat.save_attempt(text,text,text,text,text,timestamptz,timestamptz,timestamptz)
    TO andromeda_db2_reader;

-- A cleanup command must see a result committed before the withdrawal
-- gate even when the editor opened its transaction earlier. As for current_release,
-- reject transactions whose snapshots cannot advance. Keep the 0026 grants.

CREATE OR REPLACE FUNCTION compat.withdraw(expected text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    PERFORM cur.check(current_setting('transaction_isolation')='read committed','requires read committed');
    PERFORM pg_advisory_xact_lock(260026,1);
    INSERT INTO compat.withdrawal(release_key) VALUES(expected) ON CONFLICT DO NOTHING;
END $$;

CREATE OR REPLACE FUNCTION compat.erase_result(token_hash text, target text) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    PERFORM cur.check(current_setting('transaction_isolation')='read committed','requires read committed');
    PERFORM cur.check(target IN ('revoked','deleted') AND token_hash ~ '^[0-9a-f]{64}$',
                      'invalid result command');
    UPDATE compat.result SET status=target,payload=NULL,payload_sha256=NULL,
        revoked_at=CASE WHEN target='revoked' THEN clock_timestamp() ELSE revoked_at END
    WHERE token_sha256=token_hash AND (status='active' OR target='deleted' AND status<>'deleted');
    RETURN FOUND;
END $$;

CREATE OR REPLACE FUNCTION compat.expire_results(batch_size integer) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    deadline timestamptz := clock_timestamp();
    n integer;
BEGIN
    PERFORM cur.check(current_setting('transaction_isolation')='read committed','requires read committed');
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
