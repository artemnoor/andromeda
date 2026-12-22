-- Append-only history. Every subject operation is scoped by the campaign PK.
CREATE TABLE adm.mandate (
 c uuid PRIMARY KEY REFERENCES adm.campaign, group_id uuid NOT NULL,
 members uuid[] NOT NULL CHECK(cardinality(members)>0), agreement text NOT NULL,
 threshold integer NOT NULL CHECK(threshold>=2), valid_until timestamptz NOT NULL,
 corpus text NOT NULL CHECK(corpus ~ '^[0-9a-f]{64}$'),
 observation uuid NOT NULL REFERENCES prv.observation(id),
 decision uuid NOT NULL REFERENCES gov.editorial_decision(id)
);
CREATE TABLE adm.binding (
 c uuid, channel uuid, kind text CHECK(kind IN ('application','event')), external_id text CHECK(length(external_id)>0),
 version bigint, target uuid NOT NULL, valid_from timestamptz NOT NULL, valid_to timestamptz NOT NULL,
 predecessor bigint, observation uuid NOT NULL REFERENCES prv.observation(id),
 decision uuid NOT NULL REFERENCES gov.editorial_decision(id),
 recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 PRIMARY KEY(c,channel,kind,external_id,version),
 FOREIGN KEY(c,channel) REFERENCES adm.channel,
 FOREIGN KEY(c,channel,kind,external_id,predecessor) REFERENCES adm.binding,
 CHECK(isfinite(valid_from) AND isfinite(valid_to) AND valid_from<valid_to),
 CHECK(version>0 AND (predecessor IS NULL OR predecessor<version))
);
CREATE TABLE adm.attestation (
 c uuid, channel uuid, last_seq integer NOT NULL CHECK(last_seq>=0),
 manifest text NOT NULL CHECK(manifest ~ '^[0-9a-f]{64}$'),
 observation uuid NOT NULL REFERENCES prv.observation(id), decision uuid NOT NULL REFERENCES gov.editorial_decision(id),
 PRIMARY KEY(c,channel), FOREIGN KEY(c,channel) REFERENCES adm.seal
);
CREATE TABLE adm.delivery (
 c uuid, channel uuid, seq integer, external_application text NOT NULL, external_event text NOT NULL,
 local_version text NOT NULL CHECK(length(local_version)>0), delivered_at timestamptz NOT NULL,
 PRIMARY KEY(c,channel,seq), UNIQUE(c,channel,external_application,local_version),
 FOREIGN KEY(c,channel,seq) REFERENCES adm.packet, FOREIGN KEY(c,channel) REFERENCES adm.attestation
);
CREATE TABLE adm.entitlement (
 c uuid, right_id uuid, pool uuid, basis uuid, effect text NOT NULL,
 slot integer, points integer, valid_from timestamptz NOT NULL, valid_to timestamptz NOT NULL,
 observation uuid NOT NULL REFERENCES prv.observation(id), decision uuid NOT NULL REFERENCES gov.editorial_decision(id),
 PRIMARY KEY(c,right_id,pool,basis), FOREIGN KEY(c,right_id) REFERENCES adm.resource,
 FOREIGN KEY(c,pool,basis) REFERENCES adm.rule_exception,
 CHECK(effect IN ('quota','hundred','bonus','direct','exempt')),
 CHECK((effect IN ('hundred','exempt'))=(slot IS NOT NULL)),
 CHECK((effect='bonus')=(points IS NOT NULL) AND (points IS NULL OR points BETWEEN 0 AND 100)),
 CHECK(isfinite(valid_from) AND isfinite(valid_to) AND valid_from<valid_to)
);
CREATE TABLE adm.order_entry (
 c uuid, cert uuid, person uuid, version bigint, outcome text NOT NULL CHECK(outcome IN ('enrolled','revoked')),
 document uuid NOT NULL REFERENCES prv.observation(id), decision uuid NOT NULL REFERENCES gov.editorial_decision(id),
 PRIMARY KEY(c,cert,person,version), FOREIGN KEY(c,cert,person) REFERENCES adm.assignment
);
CREATE TABLE adm.checked_plan (
 c uuid REFERENCES adm.campaign, stamp text, proposal_digest text,
 verifier text NOT NULL, conclusion jsonb NOT NULL, checked_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 PRIMARY KEY(c,stamp,proposal_digest)
);
CREATE TABLE adm.joint_part (
 c uuid, cert uuid, batch uuid NOT NULL, group_id uuid NOT NULL, parts integer NOT NULL CHECK(parts>=2),
 PRIMARY KEY(c,cert), UNIQUE(batch,c), FOREIGN KEY(c,cert) REFERENCES adm.certificate
);
CREATE TABLE adm.incident (
 c uuid, channel uuid, version bigint, observation uuid NOT NULL REFERENCES prv.observation(id),
 sender uuid NOT NULL REFERENCES gov.actor(id), received_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 PRIMARY KEY(c,version), FOREIGN KEY(c,channel) REFERENCES adm.channel
);
DO $$
DECLARE n text;
BEGIN
 FOREACH n IN ARRAY ARRAY['mandate','binding','attestation','delivery','entitlement',
    'order_entry','checked_plan','joint_part','incident'] LOOP
  EXECUTE format('ALTER TABLE adm.%I ENABLE ROW LEVEL SECURITY',n);
  EXECUTE format('CREATE TRIGGER immutable BEFORE UPDATE OR DELETE ON adm.%I
        FOR EACH ROW EXECUTE FUNCTION prv.immutable_row()',n);
 END LOOP;
END $$;

ALTER FUNCTION adm.command(text,uuid,uuid,text,text,bigint,jsonb) RENAME TO command18;
-- PL/pgSQL implicitly labels the outer block with the current function
-- name. Preserve the 0018 implementation while fixing that single qualifier.
DO $$
DECLARE ddl text:=pg_get_functiondef('adm.command18(text,uuid,uuid,text,text,bigint,jsonb)'::regprocedure);
BEGIN
 PERFORM adm.ensure(strpos(ddl,'receipt.op=command.op')>0,'unexpected_0018_function');
 EXECUTE replace(ddl,'receipt.op=command.op','receipt.op=command18.op');
END $$;
ALTER FUNCTION adm.read(text,uuid,uuid,text,uuid) RENAME TO read18;
REVOKE EXECUTE ON FUNCTION adm.command18 FROM PUBLIC,andromeda_db2_editor,andromeda_db2_reviewer,andromeda_db2_importer;
REVOKE EXECUTE ON FUNCTION adm.read18 FROM PUBLIC,andromeda_db2_reader,andromeda_db2_editor;
ALTER FUNCTION adm.snapshot(uuid) RENAME TO snapshot18;
ALTER FUNCTION adm.readiness(uuid) RENAME TO readiness18;
ALTER FUNCTION adm.prove(uuid,jsonb,jsonb) RENAME TO prove18;
ALTER FUNCTION adm.prove_list(uuid,jsonb,jsonb) RENAME TO single_list;
ALTER FUNCTION adm.commit_group(uuid,uuid,text,jsonb) RENAME TO apply18;
