"""Mirror the Curriculum SQL tables for Alembic drift checks."""

from sqlalchemy import (
    BigInteger,
    Boolean,
    Column,
    Date,
    DateTime,
    ForeignKeyConstraint,
    Index,
    Integer,
    Numeric,
    PrimaryKeyConstraint,
    Text,
    UniqueConstraint,
    text,
)
from sqlalchemy.dialects.postgresql import ARRAY, BYTEA, JSONB, UUID

from .base import Base


class Head(Base):
    __tablename__ = "head"
    __table_args__ = (
        PrimaryKeyConstraint(*["organization_id"], name="head_pkey"),
        ForeignKeyConstraint(
            ["organization_id", "active_release"],
            ["cur.release.organization_id", "cur.release.id"],
            name="head_organization_id_active_release_fkey",
        ),
        ForeignKeyConstraint(
            ["organization_id"],
            ["core.organization.id"],
            name="head_organization_id_fkey",
        ),
        {"schema": "cur"},
    )
    organization_id = Column(UUID, nullable=False)
    revision = Column(BigInteger, nullable=False)
    active_release = Column(UUID, nullable=True)


class Document(Base):
    __tablename__ = "document"
    __table_args__ = (
        PrimaryKeyConstraint(*["organization_id", "id"], name="document_pkey"),
        ForeignKeyConstraint(
            ["organization_id"],
            ["core.organization.id"],
            name="document_organization_id_fkey",
        ),
        ForeignKeyConstraint(
            ["organization_id", "supersedes_id"],
            ["cur.document.organization_id", "cur.document.id"],
            name="document_organization_id_supersedes_id_fkey",
        ),
        UniqueConstraint(
            *["organization_id", "source_key", "edition"],
            name="document_organization_id_source_key_edition_key",
        ),
        UniqueConstraint(
            *["organization_id", "supersedes_id"],
            name="document_organization_id_supersedes_id_key",
        ),
        {"schema": "cur"},
    )
    organization_id = Column(UUID, nullable=False)
    id = Column(UUID, nullable=False)
    publisher = Column(Text, nullable=False)
    source_key = Column(Text, nullable=False)
    edition = Column(Text, nullable=False)
    media_type = Column(Text, nullable=False)
    origin = Column(Text, nullable=False)
    observed_at = Column(DateTime(timezone=True), nullable=False)
    sha256 = Column(Text, nullable=False)
    payload = Column(BYTEA, nullable=False)
    at_revision = Column(BigInteger, nullable=False)
    supersedes_id = Column(UUID, nullable=True)
    scope_plan = Column(Text, nullable=True)
    scope_cohort = Column(Integer, nullable=True)
    created_at = Column(DateTime(timezone=True), nullable=False)


class Delivery(Base):
    __tablename__ = "delivery"
    __table_args__ = (
        PrimaryKeyConstraint(
            *["organization_id", "delivery_key", "fingerprint"], name="delivery_pkey"
        ),
        ForeignKeyConstraint(
            ["organization_id", "document_id"],
            ["cur.document.organization_id", "cur.document.id"],
            name="delivery_organization_id_document_id_fkey",
        ),
        ForeignKeyConstraint(
            ["organization_id"],
            ["core.organization.id"],
            name="delivery_organization_id_fkey",
        ),
        {"schema": "cur"},
    )
    organization_id = Column(UUID, nullable=False)
    delivery_key = Column(Text, nullable=False)
    fingerprint = Column(Text, nullable=False)
    document_id = Column(UUID, nullable=True)
    status = Column(Text, nullable=False)
    issue = Column(Text, nullable=True)
    edition_refs = Column(JSONB, nullable=False)
    observed_sha256 = Column(Text, nullable=False)
    received_at = Column(DateTime(timezone=True), nullable=False)


class Plan(Base):
    __tablename__ = "plan"
    __table_args__ = (
        PrimaryKeyConstraint(*["organization_id", "plan_key"], name="plan_pkey"),
        ForeignKeyConstraint(
            ["organization_id"],
            ["core.organization.id"],
            name="plan_organization_id_fkey",
        ),
        ForeignKeyConstraint(
            ["program_id"], ["prg.program.id"], name="plan_program_id_fkey"
        ),
        {"schema": "cur"},
    )
    organization_id = Column(UUID, nullable=False)
    plan_key = Column(Text, nullable=False)
    program_id = Column(UUID, nullable=False)


class Edition(Base):
    __tablename__ = "edition"
    __table_args__ = (
        PrimaryKeyConstraint(*["organization_id", "id"], name="edition_pkey"),
        ForeignKeyConstraint(
            ["implementation_version_id"],
            ["prg.implementation_version.version_id"],
            name="edition_implementation_version_id_fkey",
        ),
        ForeignKeyConstraint(
            ["organization_id", "document_id"],
            ["cur.document.organization_id", "cur.document.id"],
            name="edition_organization_id_document_id_fkey",
        ),
        ForeignKeyConstraint(
            ["organization_id", "plan_key"],
            ["cur.plan.organization_id", "cur.plan.plan_key"],
            name="edition_organization_id_plan_key_fkey",
        ),
        ForeignKeyConstraint(
            ["organization_id", "supersedes_id"],
            ["cur.edition.organization_id", "cur.edition.id"],
            name="edition_organization_id_supersedes_id_fkey",
        ),
        UniqueConstraint(
            *["organization_id", "plan_key", "cohort", "at_revision"],
            name="edition_organization_id_plan_key_cohort_at_revision_key",
        ),
        UniqueConstraint(
            *["organization_id", "plan_key", "cohort", "document_id"],
            name="edition_organization_id_plan_key_cohort_document_id_key",
        ),
        {"schema": "cur"},
    )
    organization_id = Column(UUID, nullable=False)
    id = Column(UUID, nullable=False)
    plan_key = Column(Text, nullable=False)
    document_id = Column(UUID, nullable=False)
    implementation_version_id = Column(UUID, nullable=False)
    cohort = Column(Integer, nullable=False)
    coverage = Column(Text, nullable=False)
    adapter = Column(Text, nullable=False)
    normalized_sha256 = Column(Text, nullable=False)
    at_revision = Column(BigInteger, nullable=False)
    valid_from = Column(Date, nullable=True)
    valid_to = Column(Date, nullable=True)
    supersedes_id = Column(UUID, nullable=True)
    recorded_at = Column(DateTime(timezone=True), nullable=False)


class Block(Base):
    __tablename__ = "block"
    __table_args__ = (
        PrimaryKeyConstraint(
            *["organization_id", "edition_id", "block_key"], name="block_pkey"
        ),
        ForeignKeyConstraint(
            ["organization_id", "edition_id"],
            ["cur.edition.organization_id", "cur.edition.id"],
            name="block_organization_id_edition_id_fkey",
        ),
        {"schema": "cur"},
    )
    organization_id = Column(UUID, nullable=False)
    edition_id = Column(UUID, nullable=False)
    block_key = Column(Text, nullable=False)


class ChoiceGroup(Base):
    __tablename__ = "choice_group"
    __table_args__ = (
        PrimaryKeyConstraint(
            *["organization_id", "edition_id", "group_key"], name="choice_group_pkey"
        ),
        ForeignKeyConstraint(
            ["organization_id", "edition_id"],
            ["cur.edition.organization_id", "cur.edition.id"],
            name="choice_group_organization_id_edition_id_fkey",
        ),
        {"schema": "cur"},
    )
    organization_id = Column(UUID, nullable=False)
    edition_id = Column(UUID, nullable=False)
    group_key = Column(Text, nullable=False)
    locator = Column(Text, nullable=True)
    minimum = Column(Integer, nullable=True)
    maximum = Column(Integer, nullable=True)


class Discipline(Base):
    __tablename__ = "discipline"
    __table_args__ = (
        PrimaryKeyConstraint(
            *["organization_id", "edition_id", "locator"], name="discipline_pkey"
        ),
        ForeignKeyConstraint(
            ["organization_id", "edition_id"],
            ["cur.edition.organization_id", "cur.edition.id"],
            name="discipline_organization_id_edition_id_fkey",
        ),
        {"schema": "cur"},
    )
    organization_id = Column(UUID, nullable=False)
    edition_id = Column(UUID, nullable=False)
    locator = Column(Text, nullable=False)
    code = Column(Text, nullable=True)


class ContentVersion(Base):
    __tablename__ = "content_version"
    __table_args__ = (
        PrimaryKeyConstraint(
            *["organization_id", "edition_id", "locator"], name="content_version_pkey"
        ),
        ForeignKeyConstraint(
            ["organization_id", "edition_id", "locator"],
            [
                "cur.discipline.organization_id",
                "cur.discipline.edition_id",
                "cur.discipline.locator",
            ],
            name="content_version_organization_id_edition_id_locator_fkey",
        ),
        ForeignKeyConstraint(
            ["organization_id", "source_document_id"],
            ["cur.document.organization_id", "cur.document.id"],
            name="content_version_organization_id_source_document_id_fkey",
        ),
        {"schema": "cur"},
    )
    organization_id = Column(UUID, nullable=False)
    edition_id = Column(UUID, nullable=False)
    locator = Column(Text, nullable=False)
    title = Column(Text, nullable=False)
    source_document_id = Column(UUID, nullable=False)
    source_locator = Column(Text, nullable=False)


class Occurrence(Base):
    __tablename__ = "occurrence"
    __table_args__ = (
        PrimaryKeyConstraint(
            *["organization_id", "edition_id", "locator", "ordinal"],
            name="occurrence_pkey",
        ),
        ForeignKeyConstraint(
            ["organization_id", "edition_id", "locator"],
            [
                "cur.content_version.organization_id",
                "cur.content_version.edition_id",
                "cur.content_version.locator",
            ],
            name="occurrence_organization_id_edition_id_locator_fkey",
        ),
        {"schema": "cur"},
    )
    organization_id = Column(UUID, nullable=False)
    edition_id = Column(UUID, nullable=False)
    locator = Column(Text, nullable=False)
    ordinal = Column(Integer, nullable=False)
    semester = Column(Integer, nullable=False)
    control_state = Column(Text, nullable=False)


class Quantity(Base):
    __tablename__ = "quantity"
    __table_args__ = (
        PrimaryKeyConstraint(
            *["organization_id", "edition_id", "locator", "ordinal", "measure", "unit"],
            name="quantity_pkey",
        ),
        ForeignKeyConstraint(
            ["organization_id", "edition_id", "locator", "ordinal"],
            [
                "cur.occurrence.organization_id",
                "cur.occurrence.edition_id",
                "cur.occurrence.locator",
                "cur.occurrence.ordinal",
            ],
            name="quantity_organization_id_edition_id_locator_ordinal_fkey",
        ),
        {"schema": "cur"},
    )
    organization_id = Column(UUID, nullable=False)
    edition_id = Column(UUID, nullable=False)
    locator = Column(Text, nullable=False)
    ordinal = Column(Integer, nullable=False)
    measure = Column(Text, nullable=False)
    unit = Column(Text, nullable=False)
    state = Column(Text, nullable=False)
    value = Column(Numeric, nullable=True)


class Control(Base):
    __tablename__ = "control"
    __table_args__ = (
        PrimaryKeyConstraint(
            *["organization_id", "edition_id", "locator", "ordinal", "position"],
            name="control_pkey",
        ),
        ForeignKeyConstraint(
            ["organization_id", "edition_id", "locator", "ordinal"],
            [
                "cur.occurrence.organization_id",
                "cur.occurrence.edition_id",
                "cur.occurrence.locator",
                "cur.occurrence.ordinal",
            ],
            name="control_organization_id_edition_id_locator_ordinal_fkey",
        ),
        {"schema": "cur"},
    )
    organization_id = Column(UUID, nullable=False)
    edition_id = Column(UUID, nullable=False)
    locator = Column(Text, nullable=False)
    ordinal = Column(Integer, nullable=False)
    position = Column(Integer, nullable=False)
    kind = Column(Text, nullable=False)
    source_locator = Column(Text, nullable=True)


class Element(Base):
    __tablename__ = "element"
    __table_args__ = (
        PrimaryKeyConstraint(
            *["organization_id", "edition_id", "locator"], name="element_pkey"
        ),
        ForeignKeyConstraint(
            ["organization_id", "edition_id", "block_key"],
            [
                "cur.block.organization_id",
                "cur.block.edition_id",
                "cur.block.block_key",
            ],
            name="element_organization_id_edition_id_block_key_fkey",
        ),
        ForeignKeyConstraint(
            ["organization_id", "edition_id", "discipline_locator"],
            [
                "cur.content_version.organization_id",
                "cur.content_version.edition_id",
                "cur.content_version.locator",
            ],
            name="element_organization_id_edition_id_discipline_locator_fkey",
        ),
        ForeignKeyConstraint(
            ["organization_id", "edition_id", "group_key"],
            [
                "cur.choice_group.organization_id",
                "cur.choice_group.edition_id",
                "cur.choice_group.group_key",
            ],
            name="element_organization_id_edition_id_group_key_fkey",
        ),
        ForeignKeyConstraint(
            ["organization_id", "edition_id", "group_key", "parent_locator"],
            [
                "cur.element.organization_id",
                "cur.element.edition_id",
                "cur.element.group_key",
                "cur.element.locator",
            ],
            name="element_organization_id_edition_id_group_key_parent_locato_fkey",
            initially="DEFERRED",
            deferrable=True,
        ),
        UniqueConstraint(
            *["organization_id", "edition_id", "group_key", "locator"],
            name="element_organization_id_edition_id_group_key_locator_key",
        ),
        {"schema": "cur"},
    )
    organization_id = Column(UUID, nullable=False)
    edition_id = Column(UUID, nullable=False)
    locator = Column(Text, nullable=False)
    block_key = Column(Text, nullable=False)
    group_key = Column(Text, nullable=True)
    parent_locator = Column(Text, nullable=True)
    discipline_locator = Column(Text, nullable=True)
    kind = Column(Text, nullable=False)
    scope = Column(Text, nullable=False)
    title = Column(Text, nullable=False)
    observation = Column(JSONB, nullable=False)
    selectable = Column(Boolean, nullable=False)


class EditorialEvent(Base):
    __tablename__ = "editorial_event"
    __table_args__ = (
        PrimaryKeyConstraint(
            *["organization_id", "sequence"], name="editorial_event_pkey"
        ),
        ForeignKeyConstraint(
            ["actor_id"], ["gov.actor.id"], name="editorial_event_actor_id_fkey"
        ),
        ForeignKeyConstraint(
            ["organization_id"],
            ["core.organization.id"],
            name="editorial_event_organization_id_fkey",
        ),
        Index(
            "curriculum_subject_history",
            "organization_id",
            "kind",
            "subject_key",
            text("sequence DESC"),
        ),
        {"schema": "cur"},
    )
    organization_id = Column(UUID, nullable=False)
    sequence = Column(BigInteger, nullable=False)
    at_revision = Column(BigInteger, nullable=False)
    kind = Column(Text, nullable=False)
    subject_key = Column(Text, nullable=False)
    action = Column(Text, nullable=False)
    actor_id = Column(UUID, nullable=False)
    review = Column(Text, nullable=False)
    body = Column(JSONB, nullable=False)
    recorded_at = Column(DateTime(timezone=True), nullable=False)


class Requirement(Base):
    __tablename__ = "requirement"
    __table_args__ = (
        PrimaryKeyConstraint(*["organization_id", "sequence"], name="requirement_pkey"),
        ForeignKeyConstraint(
            ["organization_id", "document_id"],
            ["cur.document.organization_id", "cur.document.id"],
            name="requirement_organization_id_document_id_fkey",
        ),
        ForeignKeyConstraint(
            ["organization_id", "sequence"],
            ["cur.editorial_event.organization_id", "cur.editorial_event.sequence"],
            name="requirement_organization_id_sequence_fkey",
        ),
        {"schema": "cur"},
    )
    organization_id = Column(UUID, nullable=False)
    sequence = Column(BigInteger, nullable=False)
    role_key = Column(Text, nullable=False)
    function_code = Column(Text, nullable=False)
    statement = Column(Text, nullable=False)
    document_id = Column(UUID, nullable=False)
    locator = Column(Text, nullable=False)


class Claim(Base):
    __tablename__ = "claim"
    __table_args__ = (
        PrimaryKeyConstraint(*["organization_id", "sequence"], name="claim_pkey"),
        ForeignKeyConstraint(
            ["organization_id", "corroboration_document_id"],
            ["cur.document.organization_id", "cur.document.id"],
            name="claim_organization_id_corroboration_document_id_fkey",
        ),
        ForeignKeyConstraint(
            ["organization_id", "edition_id", "plan_locator"],
            [
                "cur.content_version.organization_id",
                "cur.content_version.edition_id",
                "cur.content_version.locator",
            ],
            name="claim_organization_id_edition_id_plan_locator_fkey",
        ),
        ForeignKeyConstraint(
            ["organization_id", "evidence_document_id"],
            ["cur.document.organization_id", "cur.document.id"],
            name="claim_organization_id_evidence_document_id_fkey",
        ),
        ForeignKeyConstraint(
            ["organization_id", "requirement_sequence"],
            ["cur.requirement.organization_id", "cur.requirement.sequence"],
            name="claim_organization_id_requirement_sequence_fkey",
        ),
        ForeignKeyConstraint(
            ["organization_id", "sequence"],
            ["cur.editorial_event.organization_id", "cur.editorial_event.sequence"],
            name="claim_organization_id_sequence_fkey",
        ),
        {"schema": "cur"},
    )
    organization_id = Column(UUID, nullable=False)
    sequence = Column(BigInteger, nullable=False)
    requirement_sequence = Column(BigInteger, nullable=False)
    edition_id = Column(UUID, nullable=False)
    plan_locator = Column(Text, nullable=False)
    evidence_document_id = Column(UUID, nullable=False)
    evidence_locator = Column(Text, nullable=False)
    corroboration_document_id = Column(UUID, nullable=True)
    corroboration_locator = Column(Text, nullable=True)
    extent = Column(Text, nullable=False)
    outcome = Column(Text, nullable=False)


class Compatibility(Base):
    __tablename__ = "compatibility"
    __table_args__ = (
        PrimaryKeyConstraint(
            *["organization_id", "sequence"], name="compatibility_pkey"
        ),
        ForeignKeyConstraint(
            ["organization_id", "document_id"],
            ["cur.document.organization_id", "cur.document.id"],
            name="compatibility_organization_id_document_id_fkey",
        ),
        ForeignKeyConstraint(
            ["organization_id", "edition_id", "left_group", "left_option"],
            [
                "cur.element.organization_id",
                "cur.element.edition_id",
                "cur.element.group_key",
                "cur.element.locator",
            ],
            name="compatibility_organization_id_edition_id_left_group_left_o_fkey",
        ),
        ForeignKeyConstraint(
            ["organization_id", "edition_id", "right_group", "right_option"],
            [
                "cur.element.organization_id",
                "cur.element.edition_id",
                "cur.element.group_key",
                "cur.element.locator",
            ],
            name="compatibility_organization_id_edition_id_right_group_right_fkey",
        ),
        ForeignKeyConstraint(
            ["organization_id", "sequence"],
            ["cur.editorial_event.organization_id", "cur.editorial_event.sequence"],
            name="compatibility_organization_id_sequence_fkey",
        ),
        {"schema": "cur"},
    )
    organization_id = Column(UUID, nullable=False)
    sequence = Column(BigInteger, nullable=False)
    edition_id = Column(UUID, nullable=False)
    left_group = Column(Text, nullable=False)
    left_option = Column(Text, nullable=False)
    right_group = Column(Text, nullable=False)
    right_option = Column(Text, nullable=False)
    verdict = Column(Text, nullable=False)
    document_id = Column(UUID, nullable=False)
    locator = Column(Text, nullable=False)
    synthetic = Column(Boolean, nullable=False)


class Classification(Base):
    __tablename__ = "classification"
    __table_args__ = (
        PrimaryKeyConstraint(
            *["organization_id", "sequence"], name="classification_pkey"
        ),
        ForeignKeyConstraint(
            ["organization_id", "document_id"],
            ["cur.document.organization_id", "cur.document.id"],
            name="classification_organization_id_document_id_fkey",
        ),
        ForeignKeyConstraint(
            ["organization_id", "edition_id", "plan_locator"],
            [
                "cur.content_version.organization_id",
                "cur.content_version.edition_id",
                "cur.content_version.locator",
            ],
            name="classification_organization_id_edition_id_plan_locator_fkey",
        ),
        ForeignKeyConstraint(
            ["organization_id", "sequence"],
            ["cur.editorial_event.organization_id", "cur.editorial_event.sequence"],
            name="classification_organization_id_sequence_fkey",
        ),
        ForeignKeyConstraint(
            ["taxonomy_version_id", "category_id"],
            ["cls.taxonomy_category.taxonomy_version_id", "cls.taxonomy_category.id"],
            name="classification_taxonomy_version_id_category_id_fkey",
        ),
        {"schema": "cur"},
    )
    organization_id = Column(UUID, nullable=False)
    sequence = Column(BigInteger, nullable=False)
    edition_id = Column(UUID, nullable=False)
    plan_locator = Column(Text, nullable=False)
    taxonomy_version_id = Column(UUID, nullable=False)
    category_id = Column(UUID, nullable=False)
    algorithm = Column(Text, nullable=False)
    input_sha256 = Column(Text, nullable=False)
    review_status = Column(Text, nullable=False)
    document_id = Column(UUID, nullable=False)
    locator = Column(Text, nullable=False)


class Release(Base):
    __tablename__ = "release"
    __table_args__ = (
        PrimaryKeyConstraint(*["organization_id", "id"], name="release_pkey"),
        ForeignKeyConstraint(
            ["organization_id"],
            ["core.organization.id"],
            name="release_organization_id_fkey",
        ),
        UniqueConstraint(
            *["organization_id", "revision", "algorithm"],
            name="release_organization_id_revision_algorithm_key",
        ),
        {"schema": "cur"},
    )
    organization_id = Column(UUID, nullable=False)
    id = Column(UUID, nullable=False)
    revision = Column(BigInteger, nullable=False)
    algorithm = Column(Text, nullable=False)
    created_at = Column(DateTime(timezone=True), nullable=False)


class ProjectionPair(Base):
    __tablename__ = "projection_pair"
    __table_args__ = (
        PrimaryKeyConstraint(
            *["organization_id", "release_id", "edition_id", "requirement_sequence"],
            name="projection_pair_pkey",
        ),
        ForeignKeyConstraint(
            ["organization_id", "edition_id"],
            ["cur.edition.organization_id", "cur.edition.id"],
            name="projection_pair_organization_id_edition_id_fkey",
        ),
        ForeignKeyConstraint(
            ["organization_id", "release_id"],
            ["cur.release.organization_id", "cur.release.id"],
            name="projection_pair_organization_id_release_id_fkey",
        ),
        ForeignKeyConstraint(
            ["organization_id", "requirement_sequence"],
            ["cur.requirement.organization_id", "cur.requirement.sequence"],
            name="projection_pair_organization_id_requirement_sequence_fkey",
        ),
        Index(
            "curriculum_projection_requirement",
            "organization_id",
            "release_id",
            "requirement_sequence",
        ),
        {"schema": "cur"},
    )
    organization_id = Column(UUID, nullable=False)
    release_id = Column(UUID, nullable=False)
    edition_id = Column(UUID, nullable=False)
    requirement_sequence = Column(BigInteger, nullable=False)
    claim_sequences = Column(ARRAY(BigInteger), nullable=False)
    recomputed = Column(Boolean, nullable=False)
