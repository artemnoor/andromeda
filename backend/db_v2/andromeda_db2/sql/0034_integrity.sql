-- Reject visually empty rationales, including compatibility spaces, BOM,
-- zero-width formatting marks and line separators. Preserve the original.
CREATE OR REPLACE FUNCTION gov._review_text(v text) RETURNS boolean
LANGUAGE sql IMMUTABLE PARALLEL SAFE SET search_path=pg_catalog AS $$
    SELECT coalesce(translate(normalize(regexp_replace(v COLLATE "C",
        U&'[\00AD\034F\061C\115F-\1160\17B4\17B5\180B-\180F\200B-\200F\202A-\202E\2060-\206F\3164\FE00-\FE0F\FEFF\FFA0\FFF0-\FFF8\+01BCA0-\+01BCA3\+01D173-\+01D17A\+0E0000-\+0E0FFF]',
        '', 'g'),NFKC),
        U&'\0085\00A0\1680\200B\200C\200D\200E\200F\2028\2029\2060\FEFF','') ~ '[^[:space:]]',false)
$$;

-- Match the existing editorial text rule, including Unicode format marks.
-- Validate the prior population too. Never reinterpret an empty historical
-- assertion as a verified value, a zero, or a particular kind of unknown.
ALTER TABLE core.organization_version ADD CONSTRAINT organization_name_present
    CHECK (gov._review_text(official_name));
ALTER TABLE core.external_organization_version ADD CONSTRAINT external_name_present
    CHECK (gov._review_text(legal_name));
ALTER TABLE core.org_unit_version ADD CONSTRAINT unit_name_code_present
    CHECK (gov._review_text(name) AND (official_code IS NULL OR gov._review_text(official_code)));
ALTER TABLE core.campus_version ADD CONSTRAINT campus_name_present
    CHECK (name IS NULL OR gov._review_text(name));
ALTER TABLE core.entity_designation ADD CONSTRAINT designation_present
    CHECK (gov._review_text(designation_value));
ALTER TABLE prg.classifier_entry ADD CONSTRAINT classifier_identity_present
    CHECK (gov._review_text(classifier_key) AND gov._review_text(classifier_version)
           AND gov._review_text(code) AND gov._review_text(name));
ALTER TABLE prg.education_standard ADD CONSTRAINT standard_identity_present
    CHECK (gov._review_text(standard_code) AND gov._review_text(version_label));
ALTER TABLE prg.education_standard_version ADD CONSTRAINT standard_description_present
    CHECK (gov._review_text(standard_code) AND gov._review_text(version_label)
           AND gov._review_text(standard_name));
ALTER TABLE prg.direction_version ADD CONSTRAINT direction_identity_present
    CHECK (gov._review_text(official_code) AND gov._review_text(name));
ALTER TABLE prg.program_version ADD CONSTRAINT program_name_present
    CHECK (gov._review_text(name));
ALTER TABLE prg.profile_version ADD CONSTRAINT profile_name_code_present
    CHECK (gov._review_text(name) AND (profile_code IS NULL OR gov._review_text(profile_code)));
ALTER TABLE prg.implementation_version ADD CONSTRAINT implementation_terms_present
    CHECK ((language IS NULL OR gov._review_text(language))
           AND (duration_text IS NULL OR gov._review_text(duration_text)));
ALTER TABLE idn.external_identifier ADD CONSTRAINT external_identifier_present
    CHECK (gov._review_text(scheme) AND gov._review_text(issuer)
           AND gov._review_text(entity_type) AND gov._review_text(value));
ALTER TABLE cls.taxonomy ADD CONSTRAINT taxonomy_description_present
    CHECK (gov._review_text(taxonomy_key) AND gov._review_text(name) AND gov._review_text(purpose));
ALTER TABLE cls.taxonomy_version ADD CONSTRAINT taxonomy_label_present
    CHECK (gov._review_text(version_label));
ALTER TABLE cls.taxonomy_category ADD CONSTRAINT taxonomy_category_present
    CHECK (gov._review_text(code) AND gov._review_text(name) AND gov._review_text(definition));

-- A published or archived hierarchy is assembled in one transaction. Use
-- a temporary *row* in a private regular table, not a session setting or a
-- durable transaction id. No marker survives commit, rollback or restore.
CREATE TABLE cls.taxonomy_build (
    version_id uuid PRIMARY KEY REFERENCES cls.taxonomy_version(id)
);
REVOKE ALL ON cls.taxonomy_build FROM PUBLIC;

CREATE FUNCTION cls._open_build() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    INSERT INTO cls.taxonomy_build(version_id) VALUES (NEW.id);
    RETURN NULL;
END $$;
CREATE FUNCTION cls._close_build() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    DELETE FROM cls.taxonomy_build WHERE version_id=NEW.version_id;
    RETURN NULL;
END $$;
CREATE FUNCTION cls._require_build() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    IF EXISTS (SELECT FROM cls.taxonomy_version WHERE id=NEW.taxonomy_version_id AND status<>'draft')
       AND NOT EXISTS (SELECT FROM cls.taxonomy_build WHERE version_id=NEW.taxonomy_version_id)
    THEN
        RAISE EXCEPTION 'taxonomy_membership_closed' USING ERRCODE='23514';
    END IF;
    RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION cls._open_build(),cls._close_build(),cls._require_build() FROM PUBLIC;
CREATE TRIGGER taxonomy_build_open AFTER INSERT ON cls.taxonomy_version
    FOR EACH ROW WHEN (NEW.status<>'draft') EXECUTE FUNCTION cls._open_build();
CREATE CONSTRAINT TRIGGER taxonomy_build_close AFTER INSERT ON cls.taxonomy_build
    DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION cls._close_build();
CREATE TRIGGER taxonomy_category_membership BEFORE INSERT ON cls.taxonomy_category
    FOR EACH ROW EXECUTE FUNCTION cls._require_build();

-- Issuer references are typed. A missing series is not the empty string
-- and cannot make every document with the same number a single identity.
ALTER TABLE prv.document ADD CONSTRAINT document_key_present CHECK (
    gov._review_text(title) AND gov._review_text(document_type)
    AND (series IS NULL OR gov._review_text(series))
    AND (document_number IS NULL OR (gov._review_text(document_number) AND issuer_id IS NOT NULL))
    AND (issuer_kind='unknown')=(issuer_id IS NULL)
);
DROP INDEX prv.document_number_scoped;
CREATE UNIQUE INDEX document_number_scoped
    ON prv.document(issuer_kind,issuer_id,series,document_number)
    WHERE document_number IS NOT NULL AND series IS NOT NULL;

CREATE FUNCTION prv._issuer_matches(d prv.document) RETURNS boolean
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
    SELECT CASE d.issuer_kind
      WHEN 'source' THEN EXISTS (SELECT FROM prv.source s
          WHERE s.id=d.issuer_id AND s.organization_id=d.organization_id)
      -- The artifact and its scoped ingest grant precede core.create_organization.
      -- The organization's own founding evidence uses that exact scope key.
      WHEN 'organization' THEN d.issuer_id IS NOT NULL AND d.issuer_id=d.organization_id
      WHEN 'external_organization' THEN EXISTS (SELECT FROM core.external_organization o
          WHERE o.id=d.issuer_id AND o.organization_id=d.organization_id)
      ELSE d.issuer_kind='unknown' AND d.issuer_id IS NULL AND d.document_number IS NULL END
$$;
CREATE FUNCTION prv._issuer_guard() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    IF NOT prv._issuer_matches(NEW) THEN
        RAISE EXCEPTION 'invalid_document_issuer' USING ERRCODE='23514';
    END IF;
    RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION prv._issuer_matches(prv.document),prv._issuer_guard() FROM PUBLIC;
DO $$
BEGIN
    IF EXISTS (SELECT FROM prv.document d WHERE NOT prv._issuer_matches(d)) THEN
        RAISE EXCEPTION 'unresolved_document_issuer_before_upgrade' USING ERRCODE='23514';
    END IF;
END $$;
CREATE TRIGGER document_issuer BEFORE INSERT ON prv.document
    FOR EACH ROW EXECUTE FUNCTION prv._issuer_guard();

CREATE OR REPLACE FUNCTION prv.register_document_edition(
    p_token text,p_organization_id uuid,p_artifact_id uuid,p_issuer_kind text,p_issuer_id uuid,
    p_title text,p_document_type text,p_document_number text,p_series text,p_language text,
    p_edition_label text,p_publication_date date DEFAULT NULL
) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE eid uuid;
BEGIN
    -- Legacy source issuers omitted the UUID. Resolve only from the
    -- authorized artifact. Never infer an organization from a number.
    PERFORM gov.require_permission(p_token,'ingest',p_organization_id,'ingestion',
        'document_edition',p_artifact_id::text,'not_applicable','raw');
    IF p_issuer_kind='source' AND p_issuer_id IS NULL THEN
        SELECT source_id INTO p_issuer_id FROM prv.source_artifact
            WHERE id=p_artifact_id AND organization_id=p_organization_id;
    END IF;
    PERFORM pg_advisory_xact_lock(hashtextextended('prv:editions:'||p_organization_id,0));
    eid:=prv._edition_unbound(p_token,p_organization_id,p_artifact_id,p_issuer_kind,p_issuer_id,
        p_title,p_document_type,p_document_number,p_series,p_language,p_edition_label,p_publication_date);
    IF EXISTS (SELECT FROM ing.run_command WHERE transaction_id=ing._transaction_key()) THEN
        IF NOT EXISTS (SELECT FROM prv.edition_artifact
                       WHERE edition_id=eid AND artifact_id=p_artifact_id AND role='source_copy') THEN
            RAISE EXCEPTION 'effect_artifact_mismatch' USING ERRCODE='23514';
        END IF;
        PERFORM ing._reuse_returned('prv.edition_artifact',jsonb_build_object(
            'edition_id',eid,'artifact_id',p_artifact_id,'role','source_copy'));
        PERFORM ing._reuse_returned('prv.document_edition',jsonb_build_object('id',eid));
        PERFORM ing._reuse_returned('prv.document',jsonb_build_object('id',e.document_id))
            FROM prv.document_edition e WHERE e.id=eid;
    END IF;
    RETURN eid;
END $$;
