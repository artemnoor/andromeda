-- One owner, one closed allocation group per campaign. Versions never overwrite facts.
CREATE SCHEMA adm;
REVOKE ALL ON SCHEMA adm FROM PUBLIC;
CREATE TABLE adm.campaign (
 id uuid PRIMARY KEY, org uuid NOT NULL REFERENCES core.organization(id),
 admission_year integer NOT NULL CHECK(admission_year BETWEEN 1900 AND 2300),
 level_code text NOT NULL REFERENCES prg.education_level(code),
 title text NOT NULL CHECK(btrim(title)<>''),
 intake text NOT NULL CHECK(intake IN ('main','additional')),
 policy text NOT NULL CHECK(policy='fill-score-preference-v1'),
 observation uuid NOT NULL REFERENCES prv.observation(id),
 decision uuid NOT NULL REFERENCES gov.editorial_decision(id),
 basis_release uuid NOT NULL REFERENCES pub.release(id),
 basis_digest text NOT NULL CHECK(basis_digest ~ '^[0-9a-f]{64}$'),
 academic_release uuid REFERENCES pub.release(id),
 created_by uuid NOT NULL REFERENCES gov.actor(id),
 created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 rev bigint NOT NULL DEFAULT 0, last_commit uuid, blocked boolean NOT NULL DEFAULT false
);
CREATE INDEX adm_campaign_owner ON adm.campaign(org,admission_year);
CREATE TABLE adm.campaign_stage (
 c uuid REFERENCES adm.campaign, id uuid, action text NOT NULL, zone text NOT NULL,
 local_day date NOT NULL, local_time time, inclusive boolean, cutoff timestamptz,
 PRIMARY KEY(c,id), UNIQUE(c,action),
 CHECK((cutoff IS NOT NULL)=(local_time IS NOT NULL AND inclusive IS NOT NULL))
);
CREATE TABLE adm.completeness_proof (
 c uuid REFERENCES adm.campaign, task text CHECK(task IN ('scope','eligibility','rank','seats','deadline')),
 corpus text NOT NULL CHECK(corpus ~ '^[a-f0-9]{64}$'),
 reviewed_at timestamptz NOT NULL, expires timestamptz NOT NULL, PRIMARY KEY(c,task),
 CHECK(isfinite(expires) AND isfinite(reviewed_at) AND reviewed_at<expires)
);
CREATE TABLE adm.resource (
 c uuid REFERENCES adm.campaign, id uuid, kind text NOT NULL CHECK(kind IN ('seat','right')),
 holder uuid, reusable boolean NOT NULL, capacity integer NOT NULL CHECK(capacity>=0),
 used integer NOT NULL DEFAULT 0, epoch bigint NOT NULL DEFAULT 0,
 PRIMARY KEY(c,id), UNIQUE(id), CHECK(used BETWEEN 0 AND capacity),
 CHECK((kind='seat' AND holder IS NULL AND reusable) OR (kind='right' AND holder IS NOT NULL AND capacity=1))
);
CREATE TABLE adm.competition_pool (
 c uuid, id uuid, fund uuid NOT NULL, label text NOT NULL, funding text NOT NULL,
 scope_id uuid NOT NULL, cap integer NOT NULL CHECK(cap>=0),
 PRIMARY KEY(c,id), FOREIGN KEY(c,fund) REFERENCES adm.resource
);
CREATE TABLE adm.offering (
 c uuid REFERENCES adm.campaign, id uuid, scope_id uuid NOT NULL,
 implementation uuid NOT NULL REFERENCES prg.implementation_version(version_id),
 direction uuid NOT NULL REFERENCES prg.direction_version(version_id),
 study_form text NOT NULL REFERENCES prg.study_form(code), PRIMARY KEY(c,id)
);
CREATE TABLE adm.offering_pool_participation (
 c uuid, offering uuid, pool uuid, PRIMARY KEY(c,offering,pool),
 FOREIGN KEY(c,offering) REFERENCES adm.offering, FOREIGN KEY(c,pool) REFERENCES adm.competition_pool
);
CREATE TABLE adm.seat_allocation (
 c uuid, id uuid, fund uuid NOT NULL, quantity integer CHECK(quantity>=0),
 state text NOT NULL CHECK(state IN ('known','unknown','not_stated','not_applicable','withheld')),
 semantics text NOT NULL CHECK(semantics IN ('pool_capacity','dedicated_allocation','quota_component',
     'observed_enrollment','aggregate_total','unknown')),
 locator text NOT NULL CHECK(btrim(locator)<>''), PRIMARY KEY(c,id),
 FOREIGN KEY(c,fund) REFERENCES adm.resource, CHECK((state='known')=(quantity IS NOT NULL))
);
CREATE TABLE adm.allocation_relation (
 c uuid, a uuid, b uuid, kind text NOT NULL CHECK(kind IN ('disjoint','partial','subset','equal','unknown')),
 PRIMARY KEY(c,a,b), CHECK(a<>b), FOREIGN KEY(c,a) REFERENCES adm.seat_allocation, FOREIGN KEY(c,b) REFERENCES adm.seat_allocation
);
CREATE TABLE adm.entrance_exam (
 c uuid REFERENCES adm.campaign, id uuid, subject text NOT NULL, channel text NOT NULL,
 PRIMARY KEY(c,id), UNIQUE(c,subject,channel)
);
CREATE TABLE adm.requirement_rule_set (
 c uuid, pool uuid, route uuid NOT NULL, PRIMARY KEY(c,pool),
 FOREIGN KEY(c,pool) REFERENCES adm.competition_pool
);
CREATE TABLE adm.requirement_node (
 c uuid, pool uuid, slot integer CHECK(slot>0), exam uuid,
 minimum integer NOT NULL CHECK(minimum BETWEEN 0 AND 100), priority integer NOT NULL CHECK(priority>0),
 PRIMARY KEY(c,pool,slot,exam), UNIQUE(c,pool,exam),
 FOREIGN KEY(c,pool) REFERENCES adm.requirement_rule_set, FOREIGN KEY(c,exam) REFERENCES adm.entrance_exam
);
CREATE TABLE adm.achievement_rule (
 c uuid, pool uuid, cap integer NOT NULL CHECK(cap BETWEEN 0 AND 100),
 PRIMARY KEY(c,pool), FOREIGN KEY(c,pool) REFERENCES adm.competition_pool
);
CREATE TABLE adm.rule_exception (
 c uuid, pool uuid, basis uuid, effect text NOT NULL CHECK(effect IN ('standard','quota')),
 cap integer NOT NULL CHECK(cap>=0), PRIMARY KEY(c,pool,basis),
 FOREIGN KEY(c,pool) REFERENCES adm.competition_pool
);
CREATE TABLE adm.tuition_statement (
 c uuid, pool uuid, period text, amount numeric CHECK(amount>=0 AND amount<'Infinity'::numeric),
 currency text NOT NULL CHECK(currency ~ '^[A-Z]{3}$'), state text NOT NULL,
 PRIMARY KEY(c,pool,period), FOREIGN KEY(c,pool) REFERENCES adm.competition_pool,
 CHECK(state IN ('known','unknown','not_stated','not_applicable','withheld') AND (state='known')=(amount IS NOT NULL))
);
CREATE TABLE adm.admission_statistic (
 c uuid, pool uuid, year integer, kind text, as_of date, score numeric, admitted integer CHECK(admitted>=0),
 PRIMARY KEY(c,pool,year,kind,as_of), FOREIGN KEY(c,pool) REFERENCES adm.competition_pool
);
CREATE TABLE adm.quota (
 c uuid REFERENCES adm.campaign, id uuid, lo integer NOT NULL, hi integer NOT NULL,
 PRIMARY KEY(c,id), CHECK(0<=lo AND lo<=hi)
);
CREATE TABLE adm.quota_member (
 c uuid, quota uuid, pool uuid, basis uuid, PRIMARY KEY(c,quota,pool,basis),
 FOREIGN KEY(c,quota) REFERENCES adm.quota, FOREIGN KEY(c,pool,basis) REFERENCES adm.rule_exception
);
CREATE TABLE adm.channel (
 c uuid REFERENCES adm.campaign, id uuid, sender uuid NOT NULL REFERENCES gov.actor(id),
 epoch uuid NOT NULL, PRIMARY KEY(c,id)
);
CREATE TABLE adm.packet (
 c uuid, channel uuid, seq integer CHECK(seq>0), event uuid NOT NULL, person uuid NOT NULL,
 occurred_at timestamptz NOT NULL, received_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 parents uuid[] NOT NULL, digest text NOT NULL, observation uuid NOT NULL REFERENCES prv.observation(id),
 PRIMARY KEY(c,channel,seq), FOREIGN KEY(c,channel) REFERENCES adm.channel
);
CREATE INDEX adm_packet_event ON adm.packet(c,event);
CREATE TABLE adm.seal (
 c uuid, channel uuid, last_seq integer NOT NULL CHECK(last_seq>=0),
 decision uuid NOT NULL REFERENCES gov.editorial_decision(id),
 PRIMARY KEY(c,channel), FOREIGN KEY(c,channel) REFERENCES adm.channel
);
CREATE TABLE adm.application (
 c uuid REFERENCES adm.campaign, event uuid, person uuid NOT NULL, consent boolean NOT NULL,
 merged boolean NOT NULL, PRIMARY KEY(c,event)
);
CREATE TABLE adm.preference (
 c uuid, event uuid, pool uuid, basis uuid, priority integer NOT NULL CHECK(priority BETWEEN 1 AND 10000),
 bonus integer NOT NULL CHECK(bonus>=0), right_id uuid, PRIMARY KEY(c,event,pool,basis),
 FOREIGN KEY(c,event) REFERENCES adm.application, FOREIGN KEY(c,pool,basis) REFERENCES adm.rule_exception,
 FOREIGN KEY(c,right_id) REFERENCES adm.resource
);
CREATE TABLE adm.requirement_fact (
 c uuid, event uuid, exam uuid, score integer NOT NULL CHECK(score BETWEEN 0 AND 100),
 PRIMARY KEY(c,event,exam), FOREIGN KEY(c,event) REFERENCES adm.application, FOREIGN KEY(c,exam) REFERENCES adm.entrance_exam
);
CREATE TABLE adm.review (
 c uuid REFERENCES adm.campaign, id uuid, base_rev bigint NOT NULL, state text NOT NULL
 CHECK(state IN ('prepared','applied','rejected','superseded','blocked')),
 decision uuid NOT NULL REFERENCES gov.editorial_decision(id), PRIMARY KEY(c,id)
);
CREATE UNIQUE INDEX adm_pending ON adm.review(c) WHERE state='prepared';
CREATE TABLE adm.certificate (
 c uuid REFERENCES adm.campaign, id uuid, input_rev bigint NOT NULL, actor uuid NOT NULL REFERENCES gov.actor(id),
 snapshot jsonb NOT NULL, plan jsonb NOT NULL, objective bigint[] NOT NULL, algorithm text NOT NULL,
 review uuid, issued_at timestamptz NOT NULL DEFAULT clock_timestamp(), PRIMARY KEY(c,id), UNIQUE(c,input_rev),
 FOREIGN KEY(c,review) REFERENCES adm.review
);
CREATE TABLE adm.assignment (
 c uuid, cert uuid, person uuid, pool uuid NOT NULL, basis uuid NOT NULL,
 fund uuid NOT NULL, right_id uuid, PRIMARY KEY(c,cert,person),
 FOREIGN KEY(c,cert) REFERENCES adm.certificate, FOREIGN KEY(c,pool,basis) REFERENCES adm.rule_exception,
 FOREIGN KEY(c,fund) REFERENCES adm.resource, FOREIGN KEY(c,right_id) REFERENCES adm.resource
);
CREATE TABLE adm.refund (
 c uuid, cert uuid, person uuid, reason text NOT NULL, decision uuid NOT NULL REFERENCES gov.editorial_decision(id),
 PRIMARY KEY(c,cert,person), FOREIGN KEY(c,cert,person) REFERENCES adm.assignment
);
CREATE TABLE adm.withdrawal (
 c uuid, person uuid, cert uuid NOT NULL, PRIMARY KEY(c,person),
 FOREIGN KEY(c,cert,person) REFERENCES adm.refund
);
CREATE TABLE adm.movement (
 c uuid, resource uuid, epoch bigint, delta integer NOT NULL, capacity_delta integer NOT NULL,
 command_key text NOT NULL, person uuid, PRIMARY KEY(c,resource,epoch),
 FOREIGN KEY(c,resource) REFERENCES adm.resource, CHECK((delta=0)<>(capacity_delta=0))
);
CREATE TABLE adm.notice (
 c uuid, pool uuid, rev bigint, code text NOT NULL UNIQUE, parent text,
 operation text NOT NULL CHECK(operation IN ('initial','withdrawal','application','event')),
 seats integer NOT NULL CHECK(seats>=0), PRIMARY KEY(c,pool,rev),
 UNIQUE(c,pool,code), FOREIGN KEY(c,pool) REFERENCES adm.competition_pool,
 FOREIGN KEY(c,pool,parent) REFERENCES adm.notice(c,pool,code)
);
CREATE TABLE adm.ack (
 code text REFERENCES adm.notice(code), recipient uuid, digest text NOT NULL, release uuid NOT NULL REFERENCES pub.release(id),
 PRIMARY KEY(code,recipient)
);
CREATE TABLE adm.receipt (
 org uuid REFERENCES core.organization(id), actor uuid REFERENCES gov.actor(id), op text, command_key text,
 c uuid NOT NULL REFERENCES adm.campaign, digest text NOT NULL, result jsonb NOT NULL,
 recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(), PRIMARY KEY(org,actor,op,command_key)
);
CREATE VIEW adm.active WITH (security_invoker=true) AS
 SELECT a.* FROM adm.assignment a LEFT JOIN adm.refund f USING(c,cert,person) WHERE f.person IS NULL;
CREATE VIEW adm.seat_aggregate WITH (security_invoker=true) AS
 SELECT c,id,capacity,used,capacity-used AS remaining,epoch FROM adm.resource WHERE kind='seat';
CREATE VIEW adm.gap WITH (security_invoker=true) AS
 SELECT q.c,q.id,greatest(0,q.lo-count(a.person)) deficit FROM adm.quota q
 LEFT JOIN adm.quota_member m ON (m.c,m.quota)=(q.c,q.id)
 LEFT JOIN adm.active a ON (a.c,a.pool,a.basis)=(m.c,m.pool,m.basis)
 GROUP BY q.c,q.id,q.lo;
