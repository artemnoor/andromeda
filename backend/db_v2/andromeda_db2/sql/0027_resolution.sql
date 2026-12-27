-- Reject visually empty rationales, including compatibility spaces, BOM,
-- zero-width formatting marks and line separators. Preserve the original.
CREATE FUNCTION gov._review_text(v text) RETURNS boolean
LANGUAGE sql IMMUTABLE PARALLEL SAFE SET search_path=pg_catalog AS $$
    SELECT coalesce(translate(normalize(v,NFKC),
        U&'\0085\00A0\1680\200B\200C\200D\200E\200F\2028\2029\2060\FEFF','') ~ '[^[:space:]]',false)
$$;

CREATE FUNCTION prv._check_evidence_fragment() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    IF NEW.observation_id IS NOT NULL AND NEW.fragment_id IS NOT NULL THEN
        IF NOT EXISTS (SELECT FROM prv.observation o
            WHERE o.id=NEW.observation_id AND o.fragment_id=NEW.fragment_id
                AND o.organization_id IS NOT DISTINCT FROM NEW.organization_id)
        THEN RAISE EXCEPTION 'inconsistent_evidence_fragment' USING ERRCODE='23514';
        END IF;
    END IF;
    RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION prv._check_evidence_fragment FROM PUBLIC;
-- Run after capture_run (0012) to preserve the bound import diagnostic
-- effect_fragment_mismatch. Both checks are immediate and atomic.
CREATE TRIGGER check_evidence_fragment AFTER INSERT ON prv.evidence_link
    FOR EACH ROW EXECUTE FUNCTION prv._check_evidence_fragment();

-- Decisions for competing claim evidence. A review is tied to one business day
-- and one canonical version. It never writes application data on its own.
CREATE TABLE prv.source_priority_policy (
    policy_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id uuid NOT NULL,
    subject_kind text NOT NULL,
    predicate text NOT NULL REFERENCES prv.predicate(code),
    version integer NOT NULL CHECK (version > 0),
    valid_from date NOT NULL,
    valid_to date NOT NULL,
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    decision_id uuid NOT NULL UNIQUE REFERENCES gov.editorial_decision(id),
    tie_breaker text NOT NULL DEFAULT 'indeterminate' CHECK (tie_breaker='indeterminate'),
    UNIQUE (organization_id, subject_kind, predicate, version),
    CHECK (isfinite(valid_from) AND isfinite(valid_to) AND valid_to>valid_from)
);
CREATE TABLE prv.source_priority_rank (
    policy_id uuid NOT NULL REFERENCES prv.source_priority_policy(policy_id),
    source_id uuid NOT NULL REFERENCES prv.source(id),
    priority integer NOT NULL CHECK (priority>0),
    PRIMARY KEY (policy_id,source_id)
);
CREATE TABLE prv.resolution_task (
    task_id uuid PRIMARY KEY,
    organization_id uuid NOT NULL,
    subject_kind text NOT NULL,
    subject_id uuid NOT NULL,
    predicate text NOT NULL REFERENCES prv.predicate(code),
    valid_on date NOT NULL CHECK (isfinite(valid_on)),
    priority text NOT NULL CHECK (priority IN ('P1','P2','P3','P4')),
    author_id uuid NOT NULL REFERENCES gov.actor(id),
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    FOREIGN KEY (subject_kind,subject_id) REFERENCES idn.identity(entity_kind,entity_id)
);
CREATE TABLE gov.proposal_revision (
    revision_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    task_id uuid NOT NULL REFERENCES prv.resolution_task(task_id),
    revision_no integer NOT NULL CHECK (revision_no>0),
    proposal_type text NOT NULL CHECK (proposal_type IN ('update','correct')),
    prior_id uuid REFERENCES gov.proposal_revision(revision_id),
    policy_id uuid NOT NULL REFERENCES prv.source_priority_policy(policy_id),
    base_version uuid NOT NULL,
    author_id uuid NOT NULL REFERENCES gov.actor(id),
    note text NOT NULL CHECK (gov._review_text(note) AND length(note)<=2000),
    outcome text NOT NULL CHECK (outcome IN
         ('ready','missing_evidence','indeterminate','unranked','not_canonical','no_candidates')),
    contradiction boolean NOT NULL,
    winning_digest text CHECK (winning_digest ~ '^[0-9a-f]{64}$'),
    basis_digest text NOT NULL CHECK (basis_digest ~ '^[0-9a-f]{64}$'),
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    CHECK ((revision_no=1)=(prior_id IS NULL)),
    CHECK ((outcome='ready')=(winning_digest IS NOT NULL)),
    UNIQUE(task_id,revision_no),
    UNIQUE(task_id,revision_id)
);
CREATE TABLE prv.resolution_candidate (
    revision_id uuid NOT NULL REFERENCES gov.proposal_revision(revision_id),
    claim_id uuid NOT NULL REFERENCES prv.claim(id),
    source_id uuid REFERENCES prv.source(id),
    observation_id uuid REFERENCES prv.observation(id),
    fragment_id uuid REFERENCES prv.document_fragment(id),
    priority integer CHECK (priority>0),
    value_digest text CHECK (value_digest ~ '^[0-9a-f]{64}$'),
    evidence jsonb NOT NULL CHECK (jsonb_typeof(evidence)='array'),
    gap text CHECK (gap IN ('missing_evidence','unranked','unknown_period','unknown_value','contradictory_evidence')),
    PRIMARY KEY (revision_id,claim_id)
);
CREATE TABLE gov.proposal_event (
    task_id uuid NOT NULL,
    event_no integer NOT NULL CHECK (event_no>0),
    revision_id uuid NOT NULL,
    action text NOT NULL CHECK (action IN ('proposed','revised','returned','approved','applied')),
    actor_id uuid NOT NULL REFERENCES gov.actor(id),
    decision_id uuid UNIQUE REFERENCES gov.editorial_decision(id),
    receipt_id uuid UNIQUE REFERENCES prv.accepted_fact(id),
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    FOREIGN KEY (task_id,revision_id) REFERENCES gov.proposal_revision(task_id,revision_id),
    PRIMARY KEY(task_id,event_no),
    review_kind text CHECK (review_kind IN ('factual','editorial')),
    CHECK ((action IN ('approved','returned')) = (review_kind IS NOT NULL)),
    CHECK ((action IN ('approved','returned')) = (decision_id IS NOT NULL)),
    CHECK ((action='applied') = (receipt_id IS NOT NULL))
);

DO $$
DECLARE tbl regclass;
BEGIN
    FOREACH tbl IN ARRAY ARRAY[
        'prv.source_priority_policy'::regclass, 'prv.source_priority_rank'::regclass,
        'prv.resolution_task'::regclass, 'gov.proposal_revision'::regclass,
        'prv.resolution_candidate'::regclass, 'gov.proposal_event'::regclass
    ] LOOP
        EXECUTE format('ALTER TABLE %s ENABLE ROW LEVEL SECURITY',tbl);
        EXECUTE format('REVOKE ALL ON %s FROM PUBLIC, andromeda_db2_reader, andromeda_db2_importer, andromeda_db2_reviewer, andromeda_db2_editor',tbl);
        EXECUTE format('CREATE TRIGGER prohibit_rewrite BEFORE UPDATE OR DELETE ON %s
            FOR EACH ROW EXECUTE FUNCTION gov.editorial_decision_immutable()',tbl);
    END LOOP;
END $$;

-- Authenticate and lock the current lease for every historical owner,
-- including on a replay whose receipt already exists.
CREATE FUNCTION prv._resolution_actor(t text,op text,o uuid,k text,s uuid,p text)
RETURNS uuid LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
DECLARE members uuid[]; m uuid; a uuid; lease bigint;
BEGIN
    PERFORM cur.check(current_setting('transaction_isolation')='read committed','requires read committed');
    a:=gov.require_permission(t,op,o,'academic','resolution',p,'not_applicable','canonical');
    members:=CASE WHEN s IS NULL THEN ARRAY[o] ELSE ext.owner_orgs(k,s) END;
    PERFORM cur.check(o=ANY(members),'resolution_scope');
    FOR m IN SELECT DISTINCT x FROM unnest(members) x ORDER BY x LOOP
        lease:=gov.capture_lease(t,m);
        PERFORM gov.emit_gate(t,lease,op,m,'academic','resolution',p,'not_applicable','canonical');
        PERFORM cur.check(a=gov.require_permission(t,op,m,'academic','resolution',p,
            'not_applicable','canonical'),'resolution_actor');
    END LOOP;
    RETURN a;
END $$;
REVOKE ALL ON FUNCTION prv._resolution_actor FROM PUBLIC;

-- The caller names the actual source IDs. A publisher label never confers
-- authority on an unreviewed new source. Lower rank numbers take precedence.
CREATE FUNCTION prv.approve_source_policy(t text,o uuid,k text,p text,expected integer,
    lo date,hi date,ranks jsonb,reason text,cmd uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path=pg_catalog,pg_temp SET TimeZone='UTC' SET DateStyle='ISO, YMD' AS $$
DECLARE
    a uuid:=prv._resolution_actor(t,'decide',o,k,NULL,p);
    scope_key text:='resolution_policy:'||o::text||':'||a::text;
    answer jsonb; rev integer; pid uuid:=gen_random_uuid(); d uuid;
BEGIN
    PERFORM cur.check(cmd IS NOT NULL AND isfinite(lo) AND isfinite(hi) AND lo<hi
        AND k IN ('organization','program','direction','implementation')
        AND expected>=0 AND gov._review_text(reason) AND length(reason)<=2000 AND jsonb_typeof(ranks)='object' AND ranks<>'{}'::jsonb,
        'invalid_policy');
    answer:=ing.idempotent_lookup(scope_key,cmd::text,
        cur.hash(jsonb_build_array(k,p,expected,lo,hi,ranks,reason)));
    IF answer IS NOT NULL THEN RETURN answer; END IF;
    PERFORM 1 FROM prv.predicate WHERE code=p AND k=ANY(applicable_kinds) FOR NO KEY UPDATE;
    PERFORM cur.check(FOUND,'predicate_scope');
    SELECT coalesce(max(version),0) INTO rev FROM prv.source_priority_policy
      WHERE organization_id=o AND subject_kind=k AND predicate=p;
    PERFORM cur.check(rev=expected,'stale_policy');
    PERFORM gov._advance_epoch('domain_registry');
    PERFORM cur.check(NOT EXISTS (
       SELECT FROM jsonb_each(ranks) x
       LEFT JOIN prv.source src ON src.id::text=x.key AND src.organization_id=o AND src.status='active'
       WHERE src.id IS NULL OR jsonb_typeof(x.value)<>'number' OR x.value::text !~ '^[1-9][0-9]{0,8}$'
    ),'invalid_source_rank');
    d:=gov.create_decision(t,o,'resolve',ARRAY['policy:'||pid::text],reason,
        ARRAY(SELECT key FROM jsonb_each(ranks) ORDER BY key),NULL,
        cur.hash(jsonb_build_array(k,p,lo,hi,ranks)),NULL);
    INSERT INTO prv.source_priority_policy(policy_id,organization_id,subject_kind,predicate,
        version,valid_from,valid_to,decision_id) VALUES(pid,o,k,p,rev+1,lo,hi,d);
    INSERT INTO prv.source_priority_rank(policy_id,source_id,priority)
        SELECT pid,key::uuid,value::integer FROM jsonb_each_text(ranks);
    answer:=jsonb_build_object('policy_id',pid,'version',rev+1,'decision_id',d);
    PERFORM ing.idempotent_finish(scope_key,cmd::text,answer);
    RETURN answer;
END $$;
REVOKE ALL ON FUNCTION prv.approve_source_policy FROM PUBLIC;
GRANT EXECUTE ON FUNCTION prv.approve_source_policy TO andromeda_db2_reviewer;

-- Serialize with new evidence through the same declared foreign keys used by
-- ordinary writers. Lock parents first, then examine a fresh statement snapshot.
CREATE FUNCTION prv._resolution_basis(o uuid,k text,s uuid,p text,v date,base uuid)
RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp
SET TimeZone='UTC' SET DateStyle='ISO, YMD' SET jit=off AS $$
DECLARE
    selected uuid; ids uuid[]; states text[]; candidates jsonb;
    reason text; picked text; differing boolean; amount int; distinct_top int;
    missing boolean; unranked boolean; unknown boolean; members uuid[];
BEGIN
    PERFORM cur.check(isfinite(v) AND base IS NOT NULL AND s IS NOT NULL,'invalid_target');
    PERFORM 1 FROM prv.predicate WHERE code=p AND k=ANY(applicable_kinds) FOR SHARE;
    PERFORM cur.check(FOUND,'predicate_scope');
    SELECT policy_id INTO selected FROM prv.source_priority_policy pol
      WHERE pol.organization_id=o AND pol.subject_kind=k AND pol.predicate=p
        AND pol.valid_from<=v AND v<pol.valid_to ORDER BY pol.version DESC LIMIT 1;
    PERFORM cur.check(selected IS NOT NULL,'missing_priority_policy');
    CASE k
        WHEN 'organization' THEN
            PERFORM FROM core.organization WHERE id=s FOR UPDATE;
            PERFORM FROM core.organization_version WHERE entity_id=s ORDER BY version_id FOR UPDATE;
        WHEN 'direction' THEN
            PERFORM FROM prg.direction WHERE id=s FOR UPDATE;
            PERFORM FROM prg.direction_version WHERE entity_id=s ORDER BY version_id FOR UPDATE;
        WHEN 'program' THEN
            PERFORM FROM prg.program WHERE id=s FOR UPDATE;
            PERFORM FROM prg.program_version WHERE entity_id=s ORDER BY version_id FOR UPDATE;
        WHEN 'implementation' THEN
            PERFORM FROM prg.implementation WHERE id=s FOR UPDATE;
            PERFORM FROM prg.implementation_version WHERE entity_id=s ORDER BY version_id FOR UPDATE;
        ELSE PERFORM cur.check(false,'unsupported_resolution_target');
    END CASE;
    PERFORM FROM idn.identity WHERE entity_kind=k AND entity_id=s FOR UPDATE;
    PERFORM FROM prv.claim WHERE subject_kind=k AND subject_id=s AND predicate=p ORDER BY id FOR UPDATE;
    SELECT array_agg(version_id),array_agg(state) INTO ids,states
        FROM pub._visible_versions(v,clock_timestamp(),false,k,s);
    PERFORM cur.check(ids=ARRAY[base] AND states=ARRAY['active'::text],'stale_canonical_version');
    members:=ext._receipt_orgs(k,s,base);
    PERFORM cur.check(o=ANY(members) AND NOT EXISTS (
        SELECT FROM prv.source_priority_policy pol WHERE pol.organization_id=ANY(members)
          AND pol.organization_id<>o AND pol.subject_kind=k AND pol.predicate=p
          AND pol.valid_from<=v AND v<pol.valid_to
    ),'joint_priority_conflict');
    -- Do not let the proponent select a subset of claims. Unknown values,
    -- uncertain time bounds and unranked sources must remain visible as gaps.
    -- Resolve authorship through the claim's own observation and artifact.
    -- A supersession chain may only shadow earlier editions of the same
    -- source. A cross-source edge leaves both alternatives in the record.
    WITH RECURSIVE pool AS MATERIALIZED (
        SELECT c.*,src.source_id AS origin,
            pub._period_state(c.valid_from,c.valid_to,c.valid_from_open,c.valid_to_open,v) AS period
        FROM prv.claim c
        LEFT JOIN prv.observation co ON co.id=c.observation_id AND co.organization_id=c.organization_id
        LEFT JOIN prv.source_artifact src ON src.id=co.artifact_id AND src.organization_id=co.organization_id
        WHERE c.subject_kind=k AND c.subject_id=s AND c.predicate=p
            AND c.organization_id=ANY(members) AND c.recorded_at<=clock_timestamp()
    ), displaced(id,origin) AS (
        SELECT pred.id,next.origin FROM pool next JOIN pool pred
            ON pred.id=next.supersedes_id AND pred.origin=next.origin
        WHERE next.period<>'outside' AND next.claim_status IN ('accepted','candidate','conflicted')
            AND (next.retracted_at IS NULL OR next.retracted_at>clock_timestamp())
        UNION
        SELECT pred.id,x.origin FROM displaced x JOIN pool q ON q.id=x.id
            JOIN pool pred ON pred.id=q.supersedes_id AND pred.origin=x.origin
    ), basis AS MATERIALIZED (
        SELECT c.id AS claim_id,a.source_id,c.observation_id,obs.fragment_id,r.priority,links.evidence,
            CASE WHEN c.epistemic_status='known' THEN prv.json_digest(prv.claim_value_json(c.id)) END AS value_digest,
            CASE WHEN c.period='unknown' THEN 'unknown_period'
                 WHEN c.epistemic_status<>'known' OR prv.claim_value_json(c.id) IS NULL
                    OR c.value_text IS NOT NULL AND NOT gov._review_text(c.value_text) THEN 'unknown_value'
                 WHEN obs.id IS NULL OR obs.epistemic_status<>'known' OR a.storage_status<>'stored'
                    OR a.byte_size IS NULL OR a.byte_size=0 OR NOT gov._review_text(obs.raw_value)
                    OR NOT gov._review_text(f.locator_value) OR links.inconsistent
                    OR NOT EXISTS (SELECT FROM prv.supporting_evidence e WHERE e.claim_id=c.id
                        AND e.organization_id=c.organization_id AND e.observation_id=c.observation_id)
                     THEN 'missing_evidence'
                 WHEN links.disputed THEN 'contradictory_evidence'
                 WHEN r.priority IS NULL THEN 'unranked' END AS gap
        FROM pool c
        LEFT JOIN prv.observation obs ON obs.id=c.observation_id AND obs.organization_id=c.organization_id
        LEFT JOIN prv.document_fragment f ON f.id=obs.fragment_id
        LEFT JOIN prv.source_artifact a ON a.id=obs.artifact_id AND a.organization_id=c.organization_id
        LEFT JOIN prv.source_priority_rank r ON r.policy_id=selected AND r.source_id=a.source_id
        CROSS JOIN LATERAL (
            SELECT coalesce(jsonb_agg(jsonb_build_object(
                    'id',e.id,'role',e.evidence_role,'strength',e.strength,'availability',e.availability_status,
                    'observation_id',e.observation_id,'fragment_id',ef.id,'edition_id',ef.edition_id,
                    'linked_fragment_id',e.fragment_id,'observation_fragment_id',eo.fragment_id,
                    'source_id',ea.source_id,'artifact_sha256',ea.sha256,
                    'locator_type',ef.locator_type,'locator',ef.locator_value
                ) ORDER BY e.id),'[]'::jsonb) AS evidence,
                bool_or(e.evidence_role='contradicts') AS disputed,
                bool_or(e.observation_id IS NOT NULL AND e.fragment_id IS NOT NULL
                    AND e.fragment_id IS DISTINCT FROM eo.fragment_id) AS inconsistent
            FROM prv.evidence_link e
            LEFT JOIN prv.observation eo ON eo.id=e.observation_id AND eo.organization_id=c.organization_id
            LEFT JOIN prv.document_fragment ef ON ef.id=CASE WHEN e.observation_id IS NULL
                THEN e.fragment_id ELSE eo.fragment_id END
                AND ef.organization_id=c.organization_id
            LEFT JOIN prv.source_artifact ea ON ea.id=ef.artifact_id AND ea.organization_id=c.organization_id
            WHERE e.claim_id=c.id AND e.organization_id=c.organization_id
        ) links
        WHERE c.period<>'outside' AND c.claim_status IN ('accepted','candidate','conflicted')
           AND (c.retracted_at IS NULL OR c.retracted_at>clock_timestamp())
           AND NOT EXISTS (SELECT FROM displaced x WHERE x.id=c.id)
    ), rated AS (
        SELECT b.*,min(priority) OVER () AS best FROM basis b
    )
    SELECT coalesce(jsonb_agg(to_jsonb(rated)-'best' ORDER BY claim_id),'[]'::jsonb),
        count(*),count(DISTINCT value_digest)>1 OR coalesce(bool_or(
            evidence @> '[{"role":"contradicts"}]'::jsonb),false), bool_or(gap='missing_evidence'),
        bool_or(gap='unranked'),bool_or(gap IS NOT NULL),
        count(DISTINCT value_digest) FILTER (WHERE priority=best),
        min(value_digest) FILTER (WHERE priority=best)
    INTO candidates,amount,differing,missing,unranked,unknown,distinct_top,picked FROM rated;
    reason:=CASE WHEN amount=0 THEN 'no_candidates'
        WHEN missing THEN 'missing_evidence'
        WHEN unranked THEN 'unranked'
        WHEN unknown OR distinct_top<>1 THEN 'indeterminate'
        WHEN picked IS DISTINCT FROM prv.json_digest(prv.canonical_value(k,base,p)) THEN 'not_canonical'
        ELSE 'ready' END;
    RETURN jsonb_build_object('policy_id',selected,'candidates',candidates,'outcome',reason,
        'contradiction',differing,'base_version',base,'winning_digest',
        CASE WHEN reason='ready' THEN picked END);
END $$;
REVOKE ALL ON FUNCTION prv._resolution_basis FROM PUBLIC;

CREATE FUNCTION gov.propose_resolution(t text,o uuid,task uuid,k text,s uuid,p text,v date,
    base uuid,expected integer,note_text text,cmd uuid,
    urgency text DEFAULT NULL,proposal text DEFAULT 'correct')
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path=pg_catalog,pg_temp SET TimeZone='UTC' SET DateStyle='ISO, YMD' AS $$
DECLARE
    a uuid:=prv._resolution_actor(t,'edit',o,k,s,p);
    scope_key text:='resolution_proposal:'||o::text||':'||a::text;
    answer jsonb; basis jsonb; r uuid:=gen_random_uuid(); prev uuid;
    existing prv.resolution_task; head gov.proposal_event; rev integer:=1;
BEGIN
    PERFORM cur.check(cmd IS NOT NULL AND task IS NOT NULL AND expected>=0
        AND (urgency IS NULL OR urgency IN ('P1','P2','P3','P4')) AND proposal IN ('correct','update')
        AND gov._review_text(note_text) AND length(note_text)<=2000,'invalid_proposal');
    answer:=ing.idempotent_lookup(scope_key,cmd::text,
        cur.hash(jsonb_build_array(task,k,s,p,v,base,expected,note_text,urgency,proposal)));
    IF answer IS NOT NULL THEN RETURN answer; END IF;
    IF expected=0 THEN
        INSERT INTO prv.resolution_task(task_id,organization_id,subject_kind,subject_id,predicate,valid_on,author_id,priority)
            VALUES(task,o,k,s,p,v,a,coalesce(urgency,'P3'));
    ELSE
        SELECT * INTO existing FROM prv.resolution_task WHERE task_id=task AND organization_id=o FOR UPDATE;
        PERFORM cur.check(FOUND AND (existing.subject_kind,existing.subject_id,existing.predicate,existing.valid_on)
            =(k,s,p,v) AND (urgency IS NULL OR urgency=existing.priority),'changed_resolution_target');
        SELECT * INTO head FROM gov.proposal_event WHERE task_id=task ORDER BY event_no DESC LIMIT 1;
        PERFORM cur.check(head.event_no=expected AND head.action IN ('proposed','revised','returned','approved'),
            'stale_proposal');
        prev:=head.revision_id;
        SELECT revision_no+1 INTO rev FROM gov.proposal_revision WHERE revision_id=prev;
    END IF;
    basis:=prv._resolution_basis(o,k,s,p,v,base);
    PERFORM prv._resolution_actor(t,'edit',o,k,s,p);
    INSERT INTO gov.proposal_revision(revision_id,task_id,revision_no,prior_id,policy_id,base_version,
        author_id,note,outcome,contradiction,winning_digest,basis_digest,proposal_type)
        VALUES(r,task,rev,prev,(basis->>'policy_id')::uuid,base,a,note_text,basis->>'outcome',
            (basis->>'contradiction')::boolean,basis->>'winning_digest',cur.hash(basis),proposal);
    INSERT INTO prv.resolution_candidate(revision_id,claim_id,source_id,observation_id,fragment_id,
        priority,value_digest,evidence,gap)
        SELECT r,* FROM jsonb_to_recordset(basis->'candidates')
            AS x(claim_id uuid,source_id uuid,observation_id uuid,fragment_id uuid,
                priority int,value_digest text,evidence jsonb,gap text);
    INSERT INTO gov.proposal_event(task_id,event_no,revision_id,action,actor_id)
        VALUES(task,expected+1,r,CASE WHEN expected=0 THEN 'proposed' ELSE 'revised' END,a);
    answer:=jsonb_build_object('task_id',task,'revision_id',r,'revision',rev,'event',expected+1,
        'outcome',basis->'outcome','policy_id',basis->'policy_id','contradiction',basis->'contradiction');
    PERFORM ing.idempotent_finish(scope_key,cmd::text,answer);
    RETURN answer;
END $$;
REVOKE ALL ON FUNCTION gov.propose_resolution FROM PUBLIC;
GRANT EXECUTE ON FUNCTION gov.propose_resolution TO andromeda_db2_editor;

CREATE FUNCTION gov._advance_resolution(t text,o uuid,task uuid,expected integer,act text,
    reason text,cmd uuid,category text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp
SET TimeZone='UTC' SET DateStyle='ISO, YMD' AS $$
DECLARE
    op text:=CASE WHEN act='applied' THEN 'edit' ELSE 'decide' END;
    a uuid; scope_key text; answer jsonb; basis jsonb; dec_id uuid; receipt uuid; claims uuid[];
    q prv.resolution_task; head gov.proposal_event; rev gov.proposal_revision;
BEGIN
    PERFORM cur.check(cmd IS NOT NULL AND task IS NOT NULL AND expected>0
        AND (act='applied' OR (act IN ('approved','returned') AND gov._review_text(reason)
             AND length(reason)<=2000 AND category IN ('factual','editorial'))),'invalid_review');
    SELECT * INTO q FROM prv.resolution_task WHERE task_id=task AND organization_id=o;
    IF NOT FOUND THEN RAISE EXCEPTION 'permission_denied' USING ERRCODE='42501'; END IF;
    a:=prv._resolution_actor(t,op,o,q.subject_kind,q.subject_id,q.predicate);
    scope_key:='resolution_review:'||o::text||':'||a::text;
    answer:=ing.idempotent_lookup(scope_key,cmd::text,cur.hash(jsonb_build_array(task,expected,act,reason,category)));
    IF answer IS NOT NULL THEN RETURN answer; END IF;
    PERFORM FROM prv.resolution_task WHERE task_id=task FOR UPDATE;
    SELECT * INTO head FROM gov.proposal_event WHERE task_id=task ORDER BY event_no DESC LIMIT 1;
    PERFORM cur.check(head.event_no=expected AND
        (act='applied' AND head.action='approved' OR
         act<>'applied' AND head.action IN ('proposed','revised')),'stale_proposal');
    SELECT * INTO STRICT rev FROM gov.proposal_revision WHERE revision_id=head.revision_id;
    IF act<>'returned' THEN
        PERFORM cur.check(rev.outcome='ready','unresolved_evidence');
        basis:=prv._resolution_basis(o,q.subject_kind,q.subject_id,q.predicate,q.valid_on,rev.base_version);
        PERFORM cur.check(cur.hash(basis)=rev.basis_digest,'stale_evidence');
        PERFORM prv._resolution_actor(t,op,o,q.subject_kind,q.subject_id,q.predicate);
    END IF;
    IF act='applied' THEN
        SELECT array_agg(claim_id ORDER BY claim_id) INTO claims
            FROM prv.resolution_candidate WHERE revision_id=rev.revision_id
                AND value_digest=rev.winning_digest AND gap IS NULL
                AND priority=(SELECT min(priority) FROM prv.resolution_candidate
                              WHERE revision_id=rev.revision_id);
        PERFORM cur.check(cardinality(claims)>0 AND EXISTS (
            SELECT FROM gov.editorial_decision ed WHERE ed.id=head.decision_id
              AND ed.status='effective' AND ed.actor_id<>a
        ),'reviewer_required');
        -- A one-day determination grants no evidence for a larger interval.
        receipt:=(prv.accept_fact(t,o,q.subject_kind,q.subject_id,rev.base_version,q.predicate,
            claims,'organization',o,head.decision_id,'review:'||rev.policy_id::text,
            q.valid_on,q.valid_on+1)->>'id')::uuid;
    ELSE
        PERFORM cur.check(a<>rev.author_id AND a<>q.author_id,'reviewer_required');
        dec_id:=gov.create_decision(t,o,CASE WHEN act='approved' THEN 'resolve' ELSE 'reject' END,
            ARRAY['revision:'||rev.revision_id::text,'policy:'||rev.policy_id::text],reason,
            ARRAY(SELECT claim_id::text FROM prv.resolution_candidate WHERE revision_id=rev.revision_id
                ORDER BY claim_id),rev.basis_digest,CASE WHEN act='approved' THEN rev.winning_digest END,NULL);
    END IF;
    INSERT INTO gov.proposal_event(task_id,event_no,revision_id,action,actor_id,decision_id,receipt_id,review_kind)
        VALUES(task,expected+1,rev.revision_id,act,a,dec_id,receipt,category);
    answer:=jsonb_build_object('task_id',task,'event',expected+1,'action',act,
        'decision_id',coalesce(dec_id,head.decision_id),'receipt_id',receipt);
    PERFORM ing.idempotent_finish(scope_key,cmd::text,answer);
    RETURN answer;
END $$;
REVOKE ALL ON FUNCTION gov._advance_resolution FROM PUBLIC;

CREATE FUNCTION gov.review_resolution(t text,o uuid,task uuid,expected integer,approve boolean,
    reason text,cmd uuid,category text DEFAULT 'factual')
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    PERFORM cur.check(approve IS NOT NULL,'explicit_review_required');
    RETURN gov._advance_resolution(t,o,task,expected,
        CASE WHEN approve THEN 'approved' ELSE 'returned' END,reason,cmd,category);
END $$;
REVOKE ALL ON FUNCTION gov.review_resolution FROM PUBLIC;
GRANT EXECUTE ON FUNCTION gov.review_resolution TO andromeda_db2_reviewer;

CREATE FUNCTION gov.apply_resolution(t text,o uuid,task uuid,expected integer,cmd uuid)
RETURNS jsonb LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
    SELECT gov._advance_resolution(t,o,task,expected,'applied',NULL,cmd)
$$;
REVOKE ALL ON FUNCTION gov.apply_resolution FROM PUBLIC;
GRANT EXECUTE ON FUNCTION gov.apply_resolution TO andromeda_db2_editor;

-- Reserve the decision and policy reference for this exact receipt. The
-- legacy fact entry point remains available outside explicitly opted-in
-- predicate windows. SET CONSTRAINTS IMMEDIATE fails closed during application.
CREATE FUNCTION prv._resolution_receipt_guard() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    IF current_setting('transaction_isolation')<>'read committed' THEN
        PERFORM FROM gov.mutation_epoch WHERE scope='domain_registry' FOR SHARE;
    END IF;
    PERFORM FROM prv.predicate WHERE code=NEW.predicate FOR SHARE;
    IF NEW.policy_ref LIKE 'review:%' OR EXISTS (
        SELECT FROM prv.source_priority_policy p
        WHERE p.organization_id=ANY(ext._receipt_orgs(NEW.canonical_target_kind,
                NEW.canonical_target_id,NEW.canonical_version_id))
          AND p.subject_kind=NEW.canonical_target_kind
          AND p.predicate=NEW.predicate AND (NEW.valid_to IS NULL OR p.valid_from<NEW.valid_to)
          AND (NEW.valid_from IS NULL OR p.valid_to>NEW.valid_from)
    ) OR EXISTS (
        SELECT FROM gov.proposal_event e WHERE e.decision_id=NEW.decision_id
    ) THEN
        PERFORM cur.check(EXISTS (
            SELECT FROM gov.proposal_event e JOIN gov.proposal_revision r USING(task_id,revision_id)
            JOIN prv.resolution_task q USING(task_id)
            JOIN gov.proposal_event d ON d.task_id=e.task_id AND d.event_no=e.event_no-1
            WHERE e.receipt_id=NEW.id AND e.action='applied'
              AND d.action='approved' AND d.decision_id=NEW.decision_id
              AND q.organization_id=NEW.organization_id AND q.subject_id=NEW.subject_id
              AND q.subject_kind=NEW.subject_kind AND q.predicate=NEW.predicate
              AND q.subject_kind=NEW.canonical_target_kind AND q.subject_id=NEW.canonical_target_id
              AND NOT EXISTS (
                  SELECT FROM prv.source_priority_policy other
                  WHERE other.organization_id=ANY(ext._receipt_orgs(NEW.canonical_target_kind,
                        NEW.canonical_target_id,NEW.canonical_version_id))
                    AND other.organization_id<>q.organization_id AND other.subject_kind=q.subject_kind
                    AND other.predicate=q.predicate AND other.valid_from<=q.valid_on AND q.valid_on<other.valid_to
              )
              AND q.valid_on=NEW.valid_from AND q.valid_on+1=NEW.valid_to
              AND r.base_version=NEW.canonical_version_id AND r.winning_digest=NEW.value_digest
              AND NEW.policy_ref='review:'||r.policy_id::text
        ),'reviewed_receipt_required');
    END IF;
    RETURN NULL;
END $$;
REVOKE ALL ON FUNCTION prv._resolution_receipt_guard FROM PUBLIC;
CREATE CONSTRAINT TRIGGER resolution_receipt AFTER INSERT ON prv.accepted_fact
    DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION prv._resolution_receipt_guard();

-- Reading a prefix of immutable events reconstructs an earlier review. Do
-- not manufacture event membership from a pre-commit wall clock timestamp.
CREATE FUNCTION gov.resolution_history(t text,o uuid,task uuid,op text,through_event integer DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path=pg_catalog,pg_temp SET TimeZone='UTC' SET DateStyle='ISO, YMD' AS $$
DECLARE q prv.resolution_task; last_event integer;
BEGIN
    PERFORM cur.check(op IN ('decide','edit'),'editorial_access_required');
    SELECT * INTO q FROM prv.resolution_task WHERE task_id=task AND organization_id=o;
    IF NOT FOUND THEN RAISE EXCEPTION 'permission_denied' USING ERRCODE='42501'; END IF;
    PERFORM prv._resolution_actor(t,op,o,q.subject_kind,q.subject_id,q.predicate);
    SELECT max(event_no) INTO last_event FROM gov.proposal_event WHERE task_id=task;
    last_event:=coalesce(through_event,last_event);
    PERFORM cur.check(EXISTS (SELECT FROM gov.proposal_event WHERE task_id=task AND event_no=last_event),
        'unknown_proposal_event');
    RETURN jsonb_build_object('target',to_jsonb(q),'through_event',last_event,'events',(
        SELECT jsonb_agg(to_jsonb(e)||jsonb_build_object('reason',d.rationale) ORDER BY e.event_no)
        FROM gov.proposal_event e LEFT JOIN gov.editorial_decision d ON d.id=e.decision_id
        WHERE e.task_id=task AND e.event_no<=last_event
    ),'revisions',(
        SELECT jsonb_agg(to_jsonb(r)||jsonb_build_object(
            'policy',to_jsonb(p)||jsonb_build_object('reason',d.rationale,'ranks',(
                SELECT jsonb_object_agg(source_id::text,priority) FROM prv.source_priority_rank
                WHERE policy_id=p.policy_id)),
            'candidates',coalesce((
                SELECT jsonb_agg(to_jsonb(c)||jsonb_build_object('artifact_sha256',a.sha256,
                    'locator_type',f.locator_type,'locator',f.locator_value,'edition_id',f.edition_id)
                    ORDER BY c.claim_id)
                FROM prv.resolution_candidate c LEFT JOIN prv.document_fragment f ON f.id=c.fragment_id
                LEFT JOIN prv.source_artifact a ON a.id=f.artifact_id
                WHERE c.revision_id=r.revision_id
            ),'[]'::jsonb)) ORDER BY r.revision_no)
        FROM gov.proposal_revision r JOIN prv.source_priority_policy p USING(policy_id)
        JOIN gov.editorial_decision d ON d.id=p.decision_id
        WHERE r.task_id=task AND EXISTS (
            SELECT FROM gov.proposal_event e WHERE e.revision_id=r.revision_id AND e.event_no<=last_event)
    ));
END $$;
REVOKE ALL ON FUNCTION gov.resolution_history FROM PUBLIC;
GRANT EXECUTE ON FUNCTION gov.resolution_history TO andromeda_db2_editor, andromeda_db2_reviewer;
