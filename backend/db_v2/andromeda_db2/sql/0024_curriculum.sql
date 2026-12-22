CREATE SCHEMA cur;
REVOKE ALL ON SCHEMA cur FROM PUBLIC;

CREATE TABLE cur.head (
    organization_id uuid PRIMARY KEY REFERENCES core.organization(id),
    revision bigint NOT NULL CHECK (revision >= 0),
    active_release uuid
);

CREATE TABLE cur.document (
    organization_id uuid NOT NULL REFERENCES core.organization(id),
    id uuid NOT NULL DEFAULT gen_random_uuid(),
    publisher text NOT NULL CHECK (btrim(publisher) <> ''),
    source_key text NOT NULL CHECK (btrim(source_key) <> ''),
    edition text NOT NULL CHECK (btrim(edition) <> ''),
    media_type text NOT NULL CHECK (btrim(media_type) <> ''),
    origin text NOT NULL CHECK (origin ~ '^https?://[^[:space:]]+$'),
    observed_at timestamptz NOT NULL CHECK (isfinite(observed_at)),
    sha256 text NOT NULL CHECK (sha256 ~ '^[0-9a-f]{64}$'),
    payload bytea NOT NULL CHECK (octet_length(payload) > 0),
    at_revision bigint NOT NULL CHECK (at_revision > 0),
    supersedes_id uuid,
    scope_plan text CHECK (btrim(scope_plan)<>''),
    scope_cohort integer CHECK (scope_cohort BETWEEN 1900 AND 2300),
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (organization_id, id),
    UNIQUE (organization_id, source_key, edition),
    UNIQUE (organization_id, supersedes_id),
    FOREIGN KEY (organization_id, supersedes_id) REFERENCES cur.document(organization_id,id),
    CHECK ((scope_plan IS NULL) = (scope_cohort IS NULL)),
    CHECK (encode(pg_catalog.sha256(payload), 'hex') = sha256)
);

CREATE TABLE cur.delivery (
    organization_id uuid NOT NULL REFERENCES core.organization(id),
    delivery_key text NOT NULL CHECK (btrim(delivery_key) <> ''),
    fingerprint text NOT NULL,
    document_id uuid,
    status text NOT NULL CHECK (status IN ('accepted', 'quarantined')),
    issue text,
    edition_refs jsonb NOT NULL CHECK (jsonb_typeof(edition_refs)='array'),
    observed_sha256 text NOT NULL CHECK (observed_sha256 ~ '^[0-9a-f]{64}$'),
    received_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (organization_id, delivery_key, fingerprint),
    FOREIGN KEY (organization_id, document_id) REFERENCES cur.document(organization_id, id),
    CHECK ((status = 'accepted') = (issue IS NULL)),
    CHECK (status <> 'accepted' OR document_id IS NOT NULL)
);

CREATE TABLE cur.plan (
    organization_id uuid NOT NULL REFERENCES core.organization(id),
    plan_key text NOT NULL CHECK (btrim(plan_key) <> ''),
    program_id uuid NOT NULL REFERENCES prg.program(id),
    PRIMARY KEY (organization_id, plan_key)
);

CREATE TABLE cur.edition (
    organization_id uuid NOT NULL,
    id uuid NOT NULL DEFAULT gen_random_uuid(),
    plan_key text NOT NULL,
    document_id uuid NOT NULL,
    implementation_version_id uuid NOT NULL REFERENCES prg.implementation_version(version_id),
    cohort integer NOT NULL CHECK (cohort BETWEEN 1900 AND 2300),
    coverage text NOT NULL CHECK (coverage IN ('parsed', 'outline')),
    adapter text NOT NULL CHECK (btrim(adapter) <> ''),
    normalized_sha256 text NOT NULL,
    at_revision bigint NOT NULL CHECK (at_revision > 0),
    valid_from date,
    valid_to date,
    supersedes_id uuid,
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (organization_id, id),
    UNIQUE (organization_id, plan_key, cohort, document_id),
    UNIQUE (organization_id, plan_key, cohort, at_revision),
    FOREIGN KEY (organization_id, plan_key) REFERENCES cur.plan(organization_id, plan_key),
    FOREIGN KEY (organization_id, document_id) REFERENCES cur.document(organization_id, id),
    FOREIGN KEY (organization_id, supersedes_id) REFERENCES cur.edition(organization_id, id),
    CHECK (valid_to IS NULL OR valid_from IS NULL OR valid_from < valid_to)
);

CREATE FUNCTION cur.check_edition() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE predecessor uuid;
BEGIN
    SELECT id INTO predecessor FROM cur.edition
      WHERE (organization_id,plan_key,cohort)=(NEW.organization_id,NEW.plan_key,NEW.cohort)
      ORDER BY at_revision DESC LIMIT 1;
    IF EXISTS (SELECT FROM cur.document WHERE organization_id=NEW.organization_id AND supersedes_id=NEW.document_id) THEN
        RAISE EXCEPTION 'edition_requires_current_document' USING ERRCODE = '23514';
    END IF;
    IF predecessor IS DISTINCT FROM NEW.supersedes_id THEN
        RAISE EXCEPTION 'edition_predecessor_mismatch' USING ERRCODE = '23514';
    END IF;
    IF NOT EXISTS (
        SELECT FROM prg.implementation_version v JOIN cur.plan p
          ON (p.organization_id, p.program_id) = (v.organization_id, v.program_id)
        WHERE (p.organization_id, p.plan_key, v.version_id, v.admission_year) =
              (NEW.organization_id, NEW.plan_key, NEW.implementation_version_id, NEW.cohort)
          AND (v.valid_from IS NULL OR NEW.valid_from >= v.valid_from)
          AND (v.valid_to IS NULL OR NEW.valid_to <= v.valid_to)
    ) THEN
        RAISE EXCEPTION 'edition_outside_academic_scope' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER edition_scope BEFORE INSERT ON cur.edition
FOR EACH ROW EXECUTE FUNCTION cur.check_edition();

CREATE TABLE cur.block (
    organization_id uuid NOT NULL,
    edition_id uuid NOT NULL,
    block_key text NOT NULL CHECK (btrim(block_key) <> ''),
    PRIMARY KEY (organization_id, edition_id, block_key),
    FOREIGN KEY (organization_id, edition_id) REFERENCES cur.edition(organization_id, id)
);

CREATE TABLE cur.choice_group (
    organization_id uuid NOT NULL,
    edition_id uuid NOT NULL,
    group_key text NOT NULL CHECK (btrim(group_key) <> ''),
    locator text,
    minimum integer,
    maximum integer,
    PRIMARY KEY (organization_id, edition_id, group_key),
    FOREIGN KEY (organization_id, edition_id) REFERENCES cur.edition(organization_id, id),
    CHECK ((minimum IS NULL) = (maximum IS NULL)),
    CHECK (minimum >= 0 AND maximum >= minimum)
);

CREATE TABLE cur.discipline (
    organization_id uuid NOT NULL,
    edition_id uuid NOT NULL,
    locator text NOT NULL CHECK (btrim(locator) <> ''),
    code text,
    PRIMARY KEY (organization_id, edition_id, locator),
    FOREIGN KEY (organization_id, edition_id) REFERENCES cur.edition(organization_id, id)
);

CREATE TABLE cur.content_version (
    organization_id uuid NOT NULL,
    edition_id uuid NOT NULL,
    locator text NOT NULL,
    title text NOT NULL CHECK (length(btrim(title)) > 0),
    source_document_id uuid NOT NULL,
    source_locator text NOT NULL CHECK (length(btrim(source_locator)) > 0),
    PRIMARY KEY (organization_id, edition_id, locator),
    FOREIGN KEY (organization_id, edition_id, locator) REFERENCES cur.discipline(organization_id, edition_id, locator),
    FOREIGN KEY (organization_id, source_document_id) REFERENCES cur.document(organization_id, id)
);

CREATE TABLE cur.element (
    organization_id uuid NOT NULL,
    edition_id uuid NOT NULL,
    locator text NOT NULL CHECK (btrim(locator) <> ''),
    block_key text NOT NULL,
    group_key text,
    parent_locator text,
    discipline_locator text,
    kind text NOT NULL CHECK (kind IN ('item', 'bundle')),
    scope text NOT NULL CHECK (scope IN ('mandatory', 'plan_required', 'choice', 'optional', 'unknown')),
    title text NOT NULL CHECK (btrim(title) <> ''),
    observation jsonb NOT NULL CHECK (jsonb_typeof(observation) = 'object'),
    PRIMARY KEY (organization_id, edition_id, locator),
    UNIQUE (organization_id, edition_id, group_key, locator),
    FOREIGN KEY (organization_id, edition_id, block_key) REFERENCES cur.block(organization_id, edition_id, block_key),
    FOREIGN KEY (organization_id, edition_id, group_key) REFERENCES cur.choice_group(organization_id, edition_id, group_key),
    FOREIGN KEY (organization_id, edition_id, group_key, parent_locator)
      REFERENCES cur.element(organization_id, edition_id, group_key, locator) DEFERRABLE INITIALLY DEFERRED,
    FOREIGN KEY (organization_id, edition_id, discipline_locator)
      REFERENCES cur.content_version(organization_id, edition_id, locator),
    CHECK ((kind = 'item') = (discipline_locator IS NOT NULL)),
    CHECK (discipline_locator IS NULL OR discipline_locator = locator),
    CHECK ((scope = 'choice') = (group_key IS NOT NULL)),
    CHECK (kind <> 'bundle' OR group_key IS NOT NULL),
    CHECK (parent_locator IS NULL OR group_key IS NOT NULL AND parent_locator <> locator)
);

CREATE TABLE cur.occurrence (
    organization_id uuid NOT NULL,
    edition_id uuid NOT NULL,
    locator text NOT NULL,
    ordinal integer NOT NULL CHECK (ordinal > 0),
    semester integer NOT NULL CHECK (semester > 0),
    control_state text NOT NULL CHECK (control_state IN ('observed', 'unknown', 'not_applicable', 'unavailable')),
    PRIMARY KEY (organization_id, edition_id, locator, ordinal),
    FOREIGN KEY (organization_id, edition_id, locator) REFERENCES cur.content_version(organization_id, edition_id, locator)
);

CREATE TABLE cur.quantity (
    organization_id uuid NOT NULL,
    edition_id uuid NOT NULL,
    locator text NOT NULL,
    ordinal integer NOT NULL,
    measure text NOT NULL CHECK (btrim(measure) <> ''),
    unit text NOT NULL CHECK (btrim(unit) <> ''),
    state text NOT NULL CHECK (state IN ('known', 'unknown', 'not_applicable', 'unavailable')),
    value numeric,
    PRIMARY KEY (organization_id, edition_id, locator, ordinal, measure, unit),
    FOREIGN KEY (organization_id, edition_id, locator, ordinal)
      REFERENCES cur.occurrence(organization_id, edition_id, locator, ordinal),
    CHECK ((state = 'known') = (value IS NOT NULL)),
    CHECK (value >= 0 AND value < 'Infinity'::numeric)
);

CREATE TABLE cur.control (
    organization_id uuid NOT NULL,
    edition_id uuid NOT NULL,
    locator text NOT NULL,
    ordinal integer NOT NULL,
    position integer NOT NULL CHECK (position > 0),
    kind text NOT NULL CHECK (btrim(kind) <> ''),
    source_locator text,
    PRIMARY KEY (organization_id, edition_id, locator, ordinal, position),
    FOREIGN KEY (organization_id, edition_id, locator, ordinal)
      REFERENCES cur.occurrence(organization_id, edition_id, locator, ordinal)
);

CREATE FUNCTION cur.authorize(t text, operation text, o uuid, object_kind text, object_key text) RETURNS uuid
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE lease bigint;
BEGIN
    lease := gov.capture_lease(t, o);
    PERFORM gov.emit_gate(t, lease, operation, o, 'curriculum', object_kind, object_key, 'curriculum', 'canonical');
    RETURN gov.require_permission(t, operation, o, 'curriculum', object_kind, object_key, 'curriculum', 'canonical');
END $$;

CREATE FUNCTION cur.hash(body jsonb) RETURNS text
LANGUAGE sql IMMUTABLE STRICT SET search_path = pg_catalog, pg_temp AS $$
    SELECT encode(sha256(convert_to(body::text, 'UTF8')), 'hex')
$$;

CREATE FUNCTION cur.check(ok boolean, why text) RETURNS void
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF ok IS NOT TRUE THEN RAISE EXCEPTION USING MESSAGE = why, ERRCODE = '22023'; END IF;
END $$;
