-- INV-TMP-003. The decision must already have been possible when it was
-- taken. Compare instants (timestamptz), never cohort years or business
-- validity dates. A historical fact may legitimately take effect earlier.
-- Foreign keys, scope, status and provenance are checked separately.

CREATE FUNCTION prv._check_evidence_order() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    obs uuid;
    decision uuid;
    recorded timestamptz;
BEGIN
    IF TG_RELID='prv.accepted_fact_claim'::regclass THEN
        -- A single fact may have several independent supporting claims.
        SELECT c.observation_id, f.decision_id, f.recorded_at
          INTO obs, decision, recorded
          FROM prv.claim c, prv.accepted_fact f
         WHERE c.id=NEW.claim_id AND f.id=NEW.accepted_fact_id;
    ELSIF TG_RELID='idn.external_identifier'::regclass THEN
        obs := NEW.observation_id;
        decision := NEW.resolution_decision_id;
        -- A conflict may be resolved after the identifier was first seen.
    ELSIF TG_RELID='portal.card'::regclass THEN
        obs := NEW.observation_id;
        decision := NEW.academic_decision_id;
        IF EXISTS (SELECT FROM portal.source s, portal.delivery d
                    WHERE s.id=NEW.source_id AND d.id=NEW.delivery_id
                      AND d.received_at<s.observed_at) THEN
            RAISE EXCEPTION 'temporal_order_violation' USING ERRCODE='23514', DETAIL='delivery_before_source';
        END IF;
    ELSE
        obs := NEW.observation_id;
        decision := NEW.decision_id;
        recorded := NEW.recorded_at;
    END IF;
    IF EXISTS (
        SELECT FROM prv.observation o, gov.editorial_decision d
         WHERE o.id=obs AND d.id=decision
           AND (d.decided_at<o.observed_at OR recorded<d.decided_at)
    ) THEN
        RAISE EXCEPTION 'temporal_order_violation' USING ERRCODE='23514', DETAIL=TG_TABLE_SCHEMA||'.'||TG_TABLE_NAME;
    END IF;
    RETURN NULL;
END $$;
REVOKE ALL ON FUNCTION prv._check_evidence_order() FROM PUBLIC;

CREATE FUNCTION prv._check_event_order() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    event_time timestamptz;
BEGIN
    IF TG_RELID='cur.document'::regclass THEN
        IF NEW.observed_at>NEW.created_at THEN
            RAISE EXCEPTION 'temporal_order_violation' USING ERRCODE='23514', DETAIL='document_before_observation';
        END IF;
        RETURN NULL;
    ELSIF TG_RELID='pub.publication_event'::regclass THEN
        event_time := NEW.occurred_at;
    ELSE
        event_time := NEW.recorded_at;
    END IF;
    IF EXISTS (SELECT FROM gov.editorial_decision d
                WHERE d.id=NEW.decision_id AND event_time<d.decided_at) THEN
        RAISE EXCEPTION 'temporal_order_violation' USING ERRCODE='23514', DETAIL='publication_before_decision';
    END IF;
    RETURN NULL;
END $$;
REVOKE ALL ON FUNCTION prv._check_event_order() FROM PUBLIC;

-- The relations are fixed by this revision. Do not select additional
-- application tables from the catalogue. Acquire write barriers before
-- checking existing rows so a concurrent import cannot slip past the scan.
DO $$
DECLARE
    relation regclass;
    violation boolean;
BEGIN
    FOREACH relation IN ARRAY ARRAY[
        'adm.detail_revision','cls.taxonomy','cls.taxonomy_category','cls.taxonomy_version',
        'core.campus_organization','core.campus_version','core.entity_designation',
        'core.external_organization_version','core.joint_agreement_participant',
        'core.joint_agreement_version','core.org_relation','core.org_unit_version',
        'core.organization_version','ext.revision','prg.classifier_entry',
        'prg.direction_version','prg.education_standard_version','prg.implementation_campus',
        'prg.implementation_participant','prg.implementation_unit','prg.implementation_version',
        'prg.profile_version','prg.program_owner','prg.program_relation','prg.program_unit',
        'prg.program_version'
    ]::regclass[] LOOP
        EXECUTE format('CREATE TRIGGER evidence_order AFTER INSERT OR UPDATE OF
            observation_id,decision_id,recorded_at ON %s
            FOR EACH ROW EXECUTE FUNCTION prv._check_evidence_order()', relation);
        EXECUTE format('SELECT EXISTS(
             SELECT FROM %s v
               JOIN prv.observation o ON o.id=v.observation_id
               JOIN gov.editorial_decision d ON d.id=v.decision_id
              WHERE d.decided_at<o.observed_at OR v.recorded_at<d.decided_at)', relation)
             INTO violation;
        IF violation THEN
            RAISE EXCEPTION 'temporal_order_violation' USING ERRCODE='23514', DETAIL=relation::text,
                HINT='Keep the source database unchanged and review its evidence before upgrading.';
        END IF;
    END LOOP;
END $$;

CREATE TRIGGER evidence_order AFTER INSERT OR UPDATE OF claim_id,accepted_fact_id
    ON prv.accepted_fact_claim FOR EACH ROW EXECUTE FUNCTION prv._check_evidence_order();
CREATE TRIGGER evidence_order AFTER INSERT OR UPDATE OF resolution_decision_id,observation_id
    ON idn.external_identifier FOR EACH ROW EXECUTE FUNCTION prv._check_evidence_order();
CREATE TRIGGER evidence_order AFTER INSERT OR UPDATE OF observation_id,academic_decision_id,source_id,delivery_id
    ON portal.card FOR EACH ROW EXECUTE FUNCTION prv._check_evidence_order();
CREATE TRIGGER event_order AFTER INSERT OR UPDATE OF decision_id,occurred_at
    ON pub.publication_event FOR EACH ROW EXECUTE FUNCTION prv._check_event_order();
CREATE TRIGGER event_order AFTER INSERT OR UPDATE OF decision_id,recorded_at
    ON portal.release FOR EACH ROW EXECUTE FUNCTION prv._check_event_order();
CREATE TRIGGER event_order AFTER INSERT OR UPDATE OF observed_at,created_at
    ON cur.document FOR EACH ROW EXECUTE FUNCTION prv._check_event_order();

-- Never backdate a decision, invent a date or rewrite a signed receipt.
DO $$
BEGIN
    IF EXISTS (
        SELECT FROM prv.accepted_fact_claim b
          JOIN prv.accepted_fact f ON f.id=b.accepted_fact_id
          JOIN prv.claim c ON c.id=b.claim_id
          JOIN prv.observation o ON o.id=c.observation_id
          JOIN gov.editorial_decision d ON d.id=f.decision_id
         WHERE d.decided_at<o.observed_at OR f.recorded_at<d.decided_at
    ) THEN
        RAISE EXCEPTION 'temporal_order_violation' USING ERRCODE='23514', DETAIL='prv.accepted_fact_claim';
    END IF;
    IF EXISTS (
        SELECT FROM idn.external_identifier i
          JOIN prv.observation o ON o.id=i.observation_id
          JOIN gov.editorial_decision d ON d.id=i.resolution_decision_id
         WHERE d.decided_at<o.observed_at
    ) THEN
        RAISE EXCEPTION 'temporal_order_violation' USING ERRCODE='23514', DETAIL='idn.external_identifier';
    END IF;
    IF EXISTS (
        SELECT FROM portal.card c
          JOIN prv.observation o ON o.id=c.observation_id
          JOIN gov.editorial_decision d ON d.id=c.academic_decision_id
          JOIN portal.source s ON s.id=c.source_id
          JOIN portal.delivery b ON b.id=c.delivery_id
         WHERE d.decided_at<o.observed_at OR b.received_at<s.observed_at
    ) THEN
        RAISE EXCEPTION 'temporal_order_violation' USING ERRCODE='23514', DETAIL='portal.card';
    END IF;
    IF EXISTS (SELECT FROM pub.publication_event e JOIN gov.editorial_decision d ON d.id=e.decision_id
                WHERE e.occurred_at<d.decided_at)
       OR EXISTS (SELECT FROM portal.release e JOIN gov.editorial_decision d ON d.id=e.decision_id
                WHERE e.recorded_at<d.decided_at) THEN
        RAISE EXCEPTION 'temporal_order_violation' USING ERRCODE='23514', DETAIL='publication_before_decision';
    END IF;
    IF EXISTS (SELECT FROM cur.document WHERE observed_at>created_at) THEN
        RAISE EXCEPTION 'temporal_order_violation' USING ERRCODE='23514', DETAIL='cur.document';
    END IF;
END $$;

-- A second observation of an existing document may reuse the immutable
-- document row. Validate the incoming clock independently of that INSERT.
-- An exact replay returns the prior receipt without writing evidence or
-- interpreting historical input again in a potentially different time zone.
CREATE OR REPLACE FUNCTION cur.receive(t text, o uuid, key text, metadata jsonb, content bytea, body jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    document_ref uuid;
    predecessor uuid;
    document_added boolean := false;
    revision_now bigint;
    accepted text := 'accepted';
    issue_code text;
    checksum text := encode(sha256(content), 'hex');
    input_fingerprint text := cur.hash(jsonb_build_array(metadata, checksum, body));
    edi jsonb;
    prior cur.delivery%ROWTYPE;
    delivered jsonb := '[]';
    document_row cur.document%ROWTYPE;
    observation_time timestamptz;
BEGIN
    PERFORM cur.check(key IS NOT NULL AND btrim(key)<>'' AND octet_length(content)>0
      AND length(metadata->>'source_key')>0 AND length(metadata->>'edition')>0
      AND jsonb_typeof(body->'editions')='array', 'invalid_delivery');
    PERFORM cur.authorize(t, 'ingest', o, 'delivery', key);
    INSERT INTO cur.head (organization_id, revision) VALUES (o, 0) ON CONFLICT DO NOTHING;
    SELECT revision INTO STRICT revision_now FROM cur.head WHERE organization_id=o FOR UPDATE;
    SELECT * INTO prior FROM cur.delivery
      WHERE (organization_id,delivery_key,cur.delivery.fingerprint)=(o,key,input_fingerprint);
    IF FOUND THEN
        RETURN jsonb_build_object('status',prior.status,'replayed',true,'issue',prior.issue,
                                  'document',prior.document_id,'sha256',checksum,
                                  'editions',prior.edition_refs);
    END IF;
    IF EXISTS(SELECT FROM cur.delivery WHERE organization_id=o AND delivery_key=key) THEN
        issue_code := 'delivery_key_conflict';
    ELSIF checksum IS DISTINCT FROM metadata->>'sha256' THEN
        issue_code := 'hash_mismatch';
    ELSE
        issue_code := body->>'issue';
    END IF;
    IF issue_code IS NULL THEN
        PERFORM cur.check(
            jsonb_typeof(metadata->'observed_at')='string' AND metadata->>'observed_at'
                ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}[T ][0-9]{2}:[0-9]{2}:[0-9]{2}([.][0-9]{1,6})?([Zz]| UTC|[+-][0-9]{2}(:[0-9]{2}(:[0-9]{2})?|[0-9]{2})?)$',
            'invalid_observation_time');
        observation_time := (metadata->>'observed_at')::timestamptz;
        IF observation_time>clock_timestamp() THEN
            RAISE EXCEPTION 'temporal_order_violation' USING ERRCODE='23514', DETAIL='delivery_before_observation';
        END IF;
    END IF;
    IF issue_code IS NULL THEN
        SELECT * INTO document_row FROM cur.document WHERE organization_id=o
          AND source_key=metadata->>'source_key' AND edition=metadata->>'edition';
        IF FOUND AND (document_row.sha256,document_row.origin,document_row.media_type,document_row.publisher,
                      document_row.scope_plan,document_row.scope_cohort)
                     IS DISTINCT FROM (checksum,metadata->>'origin',metadata->>'media_type',metadata->>'publisher',
                                       metadata->>'scope_plan',(metadata->>'scope_cohort')::integer) THEN
            issue_code := 'document_version_conflict';
        ELSE
            document_ref := document_row.id;
            IF document_ref IS NULL THEN
                SELECT id INTO predecessor FROM cur.document WHERE organization_id=o AND source_key=metadata->>'source_key'
                  ORDER BY at_revision DESC LIMIT 1;
                IF predecessor IS DISTINCT FROM (metadata->>'supersedes')::uuid THEN
                    issue_code := 'document_predecessor_mismatch';
                ELSE
                    INSERT INTO cur.document(organization_id,publisher,source_key,edition,media_type,origin,observed_at,
                                             sha256,payload,at_revision,supersedes_id,scope_plan,scope_cohort)
                      VALUES (o, metadata->>'publisher',metadata->>'source_key',metadata->>'edition',metadata->>'media_type',
                              metadata->>'origin',observation_time,checksum,content,revision_now+1,predecessor,
                              metadata->>'scope_plan',(metadata->>'scope_cohort')::integer)
                      RETURNING id INTO document_ref;
                    document_added := true;
                END IF;
            END IF;
            IF issue_code IS NULL THEN
                FOR edi IN SELECT value FROM jsonb_array_elements(body->'editions') LOOP
                    delivered := delivered || jsonb_build_array(jsonb_build_object(
                        'id',cur.load_edition(o, document_ref, revision_now+1, body->>'adapter', edi),
                        'plan',edi->>'plan','cohort',(edi->>'cohort')::integer));
                END LOOP;
                IF document_added OR EXISTS (SELECT FROM cur.edition WHERE organization_id=o AND at_revision=revision_now+1) THEN
                    UPDATE cur.head SET revision=revision_now+1 WHERE organization_id=o;
                END IF;
            END IF;
        END IF;
    END IF;
    IF issue_code IS NOT NULL THEN
        accepted := 'quarantined';
    END IF;
    PERFORM cur.authorize(t, 'ingest', o, 'delivery', key);
    INSERT INTO cur.delivery(organization_id,delivery_key,fingerprint,document_id,status,issue,edition_refs,observed_sha256)
      VALUES (o,key,input_fingerprint,document_ref,accepted,issue_code,delivered,checksum);
    RETURN jsonb_build_object('status',accepted,'replayed',false,'issue',issue_code,
                              'document',document_ref,'sha256',checksum,'editions',delivered);
END $$;
