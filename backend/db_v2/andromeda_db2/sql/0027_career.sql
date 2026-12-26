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
    ('discover-1','discover','lab-opt-in-v1','rankPrograms',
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
    PRIMARY KEY (result_id,rank)
);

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
    INSERT INTO compat.recommendation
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
