"""SQLAlchemy models for cls and prg academic tables."""
from __future__ import annotations

from typing import ClassVar

from sqlalchemy import (
    CHAR,
    Boolean,
    Column,
    Date,
    ForeignKey,
    Integer,
    Text,
    UniqueConstraint,
    text,
)
from sqlalchemy.dialects.postgresql import TIMESTAMP, UUID

from .base import Base

TS = TIMESTAMP(timezone=True)


class EducationLevel(Base):
    __tablename__ = "education_level"
    __table_args__: ClassVar[dict] = {"schema": "prg"}
    code = Column(Text, primary_key=True)
    name = Column(Text, nullable=False)
    description = Column(Text, nullable=False, server_default=text("''"))


class StudyForm(Base):
    __tablename__ = "study_form"
    __table_args__: ClassVar[dict] = {"schema": "prg"}
    code = Column(Text, primary_key=True)
    name = Column(Text, nullable=False)


class Taxonomy(Base):
    __tablename__ = "taxonomy"
    __table_args__: ClassVar[dict] = {"schema": "cls"}
    id = Column(UUID(as_uuid=True), primary_key=True, server_default=text("gen_random_uuid()"))
    organization_id = Column(UUID(as_uuid=True), ForeignKey("core.organization.id"), nullable=False)
    taxonomy_key = Column(Text, nullable=False, unique=True)
    name = Column(Text, nullable=False)
    purpose = Column(Text, nullable=False)
    publisher_ref = Column(Text)
    status = Column(Text, nullable=False)
    valid_from = Column(Date)
    valid_to = Column(Date)
    valid_from_open = Column(Boolean, nullable=False, server_default=text("false"))
    valid_to_open = Column(Boolean, nullable=False, server_default=text("false"))
    observation_id = Column(UUID(as_uuid=True), ForeignKey("prv.observation.id"), nullable=False)
    decision_id = Column(UUID(as_uuid=True), ForeignKey("gov.editorial_decision.id"), nullable=False)
    recorded_at = Column(TS, nullable=False, server_default=text("clock_timestamp()"))


class TaxonomyVersion(Base):
    __tablename__ = "taxonomy_version"
    __table_args__: ClassVar[dict] = {"schema": "cls"}
    id = Column(UUID(as_uuid=True), primary_key=True, server_default=text("gen_random_uuid()"))
    taxonomy_id = Column(UUID(as_uuid=True), ForeignKey("cls.taxonomy.id"), nullable=False)
    organization_id = Column(UUID(as_uuid=True), ForeignKey("core.organization.id"), nullable=False)
    version_label = Column(Text, nullable=False)
    definition_digest = Column(CHAR(64), nullable=False)
    published_at = Column(TS)
    status = Column(Text, nullable=False)
    valid_from = Column(Date)
    valid_to = Column(Date)
    valid_from_open = Column(Boolean, nullable=False, server_default=text("false"))
    valid_to_open = Column(Boolean, nullable=False, server_default=text("false"))
    recorded_at = Column(TS, nullable=False, server_default=text("clock_timestamp()"))
    supersedes_id = Column(UUID(as_uuid=True), ForeignKey("cls.taxonomy_version.id"))
    observation_id = Column(UUID(as_uuid=True), ForeignKey("prv.observation.id"), nullable=False)
    decision_id = Column(UUID(as_uuid=True), ForeignKey("gov.editorial_decision.id"), nullable=False)


class TaxonomyBuild(Base):
    """Transaction-local membership marker cleared by the deferred trigger."""

    __tablename__ = "taxonomy_build"
    __table_args__: ClassVar[dict] = {"schema": "cls"}
    version_id = Column(UUID(as_uuid=True), ForeignKey("cls.taxonomy_version.id"), primary_key=True)


class TaxonomyCategory(Base):
    __tablename__ = "taxonomy_category"
    __table_args__: ClassVar[dict] = {"schema": "cls"}
    id = Column(UUID(as_uuid=True), primary_key=True, server_default=text("gen_random_uuid()"))
    taxonomy_version_id = Column(UUID(as_uuid=True), ForeignKey("cls.taxonomy_version.id"), nullable=False)
    organization_id = Column(UUID(as_uuid=True), ForeignKey("core.organization.id"), nullable=False)
    code = Column(Text, nullable=False)
    name = Column(Text, nullable=False)
    definition = Column(Text, nullable=False)
    ordinal = Column(Integer, nullable=False)
    parent_category_id = Column(UUID(as_uuid=True))
    valid_from = Column(Date)
    valid_to = Column(Date)
    valid_from_open = Column(Boolean, nullable=False, server_default=text("false"))
    valid_to_open = Column(Boolean, nullable=False, server_default=text("false"))
    observation_id = Column(UUID(as_uuid=True), ForeignKey("prv.observation.id"), nullable=False)
    decision_id = Column(UUID(as_uuid=True), ForeignKey("gov.editorial_decision.id"), nullable=False)
    recorded_at = Column(TS, nullable=False, server_default=text("clock_timestamp()"))


class ClassifierEntry(Base):
    __tablename__ = "classifier_entry"
    __table_args__: ClassVar[dict] = {"schema": "prg"}
    id = Column(UUID(as_uuid=True), primary_key=True, server_default=text("gen_random_uuid()"))
    organization_id = Column(UUID(as_uuid=True), ForeignKey("core.organization.id"), nullable=False)
    classifier_key = Column(Text, nullable=False)
    classifier_version = Column(Text, nullable=False)
    code = Column(Text, nullable=False)
    name = Column(Text, nullable=False)
    level_code = Column(Text, ForeignKey("prg.education_level.code"), nullable=False)
    standard_id = Column(UUID(as_uuid=True))
    valid_from = Column(Date)
    valid_to = Column(Date)
    valid_from_open = Column(Boolean, nullable=False, server_default=text("false"))
    valid_to_open = Column(Boolean, nullable=False, server_default=text("false"))
    observation_id = Column(UUID(as_uuid=True), ForeignKey("prv.observation.id"), nullable=False)
    decision_id = Column(UUID(as_uuid=True), ForeignKey("gov.editorial_decision.id"), nullable=False)
    recorded_at = Column(TS, nullable=False, server_default=text("clock_timestamp()"))


class EducationStandard(Base):
    __tablename__ = "education_standard"
    __table_args__ = (UniqueConstraint("standard_code", "version_label"), {"schema": "prg"})
    id = Column(UUID(as_uuid=True), primary_key=True, server_default=text("gen_random_uuid()"))
    standard_code = Column(Text, nullable=False)
    version_label = Column(Text, nullable=False)
    organization_id = Column(UUID(as_uuid=True), ForeignKey("core.organization.id"), nullable=False)
    created_at = Column(TS, nullable=False, server_default=text("clock_timestamp()"))


class EducationStandardVersion(Base):
    __tablename__ = "education_standard_version"
    __table_args__: ClassVar[dict] = {"schema": "prg"}
    version_id = Column(UUID(as_uuid=True), primary_key=True, server_default=text("gen_random_uuid()"))
    entity_id = Column(UUID(as_uuid=True), ForeignKey("prg.education_standard.id"), nullable=False)
    organization_id = Column(UUID(as_uuid=True), ForeignKey("core.organization.id"), nullable=False)
    standard_code = Column(Text, nullable=False)
    version_label = Column(Text, nullable=False)
    standard_name = Column(Text, nullable=False)
    document_edition_id = Column(UUID(as_uuid=True), ForeignKey("prv.document_edition.id"))
    level_code = Column(Text, ForeignKey("prg.education_level.code"), nullable=False)
    status = Column(Text, nullable=False)
    valid_from = Column(Date)
    valid_to = Column(Date)
    valid_from_open = Column(Boolean, nullable=False, server_default=text("false"))
    valid_to_open = Column(Boolean, nullable=False, server_default=text("false"))
    recorded_at = Column(TS, nullable=False, server_default=text("clock_timestamp()"))
    supersedes_version_id = Column(UUID(as_uuid=True), ForeignKey("prg.education_standard_version.version_id"))
    observation_id = Column(UUID(as_uuid=True), ForeignKey("prv.observation.id"), nullable=False)
    decision_id = Column(UUID(as_uuid=True), ForeignKey("gov.editorial_decision.id"), nullable=False)


class Direction(Base):
    __tablename__ = "direction"
    __table_args__: ClassVar[dict] = {"schema": "prg"}
    id = Column(UUID(as_uuid=True), primary_key=True, server_default=text("gen_random_uuid()"))
    organization_id = Column(UUID(as_uuid=True), ForeignKey("core.organization.id"), nullable=False)
    created_at = Column(TS, nullable=False, server_default=text("clock_timestamp()"))


class DirectionVersion(Base):
    __tablename__ = "direction_version"
    __table_args__: ClassVar[dict] = {"schema": "prg"}
    version_id = Column(UUID(as_uuid=True), primary_key=True, server_default=text("gen_random_uuid()"))
    entity_id = Column(UUID(as_uuid=True), nullable=False)
    organization_id = Column(UUID(as_uuid=True), nullable=False)
    level_code = Column(Text, ForeignKey("prg.education_level.code"), nullable=False)
    official_code = Column(Text, nullable=False)
    name = Column(Text, nullable=False)
    classifier_entry_id = Column(UUID(as_uuid=True), ForeignKey("prg.classifier_entry.id"))
    qualification_label_observed = Column(Text)
    status = Column(Text, nullable=False)
    valid_from = Column(Date)
    valid_to = Column(Date)
    valid_from_open = Column(Boolean, nullable=False, server_default=text("false"))
    valid_to_open = Column(Boolean, nullable=False, server_default=text("false"))
    recorded_at = Column(TS, nullable=False, server_default=text("clock_timestamp()"))
    supersedes_version_id = Column(UUID(as_uuid=True), ForeignKey("prg.direction_version.version_id"))
    observation_id = Column(UUID(as_uuid=True), ForeignKey("prv.observation.id"), nullable=False)
    decision_id = Column(UUID(as_uuid=True), ForeignKey("gov.editorial_decision.id"), nullable=False)


class Program(Base):
    __tablename__ = "program"
    __table_args__: ClassVar[dict] = {"schema": "prg"}
    id = Column(UUID(as_uuid=True), primary_key=True, server_default=text("gen_random_uuid()"))
    direction_id = Column(UUID(as_uuid=True), ForeignKey("prg.direction.id"), nullable=False)
    created_at = Column(TS, nullable=False, server_default=text("clock_timestamp()"))


class ProgramVersion(Base):
    __tablename__ = "program_version"
    __table_args__: ClassVar[dict] = {"schema": "prg"}
    version_id = Column(UUID(as_uuid=True), primary_key=True, server_default=text("gen_random_uuid()"))
    entity_id = Column(UUID(as_uuid=True), ForeignKey("prg.program.id"), nullable=False)
    organization_id = Column(UUID(as_uuid=True), ForeignKey("core.organization.id"), nullable=False)
    name = Column(Text, nullable=False)
    program_kind = Column(Text, nullable=False)
    status = Column(Text, nullable=False)
    first_admission_year = Column(Integer)
    description = Column(Text)
    valid_from = Column(Date)
    valid_to = Column(Date)
    valid_from_open = Column(Boolean, nullable=False, server_default=text("false"))
    valid_to_open = Column(Boolean, nullable=False, server_default=text("false"))
    recorded_at = Column(TS, nullable=False, server_default=text("clock_timestamp()"))
    supersedes_version_id = Column(UUID(as_uuid=True), ForeignKey("prg.program_version.version_id"))
    observation_id = Column(UUID(as_uuid=True), ForeignKey("prv.observation.id"), nullable=False)
    decision_id = Column(UUID(as_uuid=True), ForeignKey("gov.editorial_decision.id"), nullable=False)


class ProgramOwner(Base):
    __tablename__ = "program_owner"
    __table_args__: ClassVar[dict] = {"schema": "prg"}
    id = Column(UUID(as_uuid=True), primary_key=True, server_default=text("gen_random_uuid()"))
    program_id = Column(UUID(as_uuid=True), ForeignKey("prg.program.id"), nullable=False)
    organization_id = Column(UUID(as_uuid=True), ForeignKey("core.organization.id"), nullable=False)
    provenance_organization_id = Column(UUID(as_uuid=True), ForeignKey("core.organization.id"), nullable=False)
    role = Column(Text, nullable=False)
    valid_from = Column(Date)
    valid_to = Column(Date)
    valid_from_open = Column(Boolean, nullable=False, server_default=text("false"))
    valid_to_open = Column(Boolean, nullable=False, server_default=text("false"))
    observation_id = Column(UUID(as_uuid=True), ForeignKey("prv.observation.id"), nullable=False)
    decision_id = Column(UUID(as_uuid=True), ForeignKey("gov.editorial_decision.id"), nullable=False)
    recorded_at = Column(TS, nullable=False, server_default=text("clock_timestamp()"))


class Profile(Base):
    __tablename__ = "profile"
    __table_args__: ClassVar[dict] = {"schema": "prg"}
    id = Column(UUID(as_uuid=True), primary_key=True, server_default=text("gen_random_uuid()"))
    program_id = Column(UUID(as_uuid=True), ForeignKey("prg.program.id"), nullable=False)
    created_at = Column(TS, nullable=False, server_default=text("clock_timestamp()"))


class ProfileVersion(Base):
    __tablename__ = "profile_version"
    __table_args__: ClassVar[dict] = {"schema": "prg"}
    version_id = Column(UUID(as_uuid=True), primary_key=True, server_default=text("gen_random_uuid()"))
    entity_id = Column(UUID(as_uuid=True), nullable=False)
    program_id = Column(UUID(as_uuid=True), nullable=False)
    organization_id = Column(UUID(as_uuid=True), ForeignKey("core.organization.id"), nullable=False)
    name = Column(Text, nullable=False)
    profile_code = Column(Text)
    profile_code_status = Column(Text, nullable=False)
    profile_kind = Column(Text, nullable=False)
    status = Column(Text, nullable=False)
    valid_from = Column(Date)
    valid_to = Column(Date)
    valid_from_open = Column(Boolean, nullable=False, server_default=text("false"))
    valid_to_open = Column(Boolean, nullable=False, server_default=text("false"))
    recorded_at = Column(TS, nullable=False, server_default=text("clock_timestamp()"))
    supersedes_version_id = Column(UUID(as_uuid=True), ForeignKey("prg.profile_version.version_id"))
    observation_id = Column(UUID(as_uuid=True), ForeignKey("prv.observation.id"), nullable=False)
    decision_id = Column(UUID(as_uuid=True), ForeignKey("gov.editorial_decision.id"), nullable=False)


class Implementation(Base):
    __tablename__ = "implementation"
    __table_args__: ClassVar[dict] = {"schema": "prg"}
    id = Column(UUID(as_uuid=True), primary_key=True, server_default=text("gen_random_uuid()"))
    program_id = Column(UUID(as_uuid=True), ForeignKey("prg.program.id"), nullable=False)
    created_at = Column(TS, nullable=False, server_default=text("clock_timestamp()"))


class ImplementationVersion(Base):
    __tablename__ = "implementation_version"
    __table_args__: ClassVar[dict] = {"schema": "prg"}
    version_id = Column(UUID(as_uuid=True), primary_key=True, server_default=text("gen_random_uuid()"))
    entity_id = Column(UUID(as_uuid=True), nullable=False)
    program_id = Column(UUID(as_uuid=True), nullable=False)
    organization_id = Column(UUID(as_uuid=True), ForeignKey("core.organization.id"), nullable=False)
    profile_id = Column(UUID(as_uuid=True), ForeignKey("prg.profile.id"))
    study_form = Column(Text, ForeignKey("prg.study_form.code"))
    study_form_status = Column(Text, nullable=False)
    language = Column(Text)
    language_status = Column(Text, nullable=False)
    delivery_mode = Column(Text)
    duration_months = Column(Integer)
    duration_text = Column(Text)
    admission_year = Column(Integer, nullable=False)
    campus_state = Column(Text, nullable=False, server_default=text("'unknown'"))
    standard_id = Column(UUID(as_uuid=True), ForeignKey("prg.education_standard.id"))
    standard_state = Column(Text, nullable=False)
    joint_agreement_id = Column(UUID(as_uuid=True), ForeignKey("core.joint_agreement.id"))
    status = Column(Text, nullable=False)
    valid_from = Column(Date)
    valid_to = Column(Date)
    valid_from_open = Column(Boolean, nullable=False, server_default=text("false"))
    valid_to_open = Column(Boolean, nullable=False, server_default=text("false"))
    recorded_at = Column(TS, nullable=False, server_default=text("clock_timestamp()"))
    supersedes_version_id = Column(UUID(as_uuid=True), ForeignKey("prg.implementation_version.version_id"))
    observation_id = Column(UUID(as_uuid=True), ForeignKey("prv.observation.id"), nullable=False)
    decision_id = Column(UUID(as_uuid=True), ForeignKey("gov.editorial_decision.id"), nullable=False)


class ProgramUnit(Base):
    __tablename__ = "program_unit"
    __table_args__: ClassVar[dict] = {"schema": "prg"}
    id = Column(UUID(as_uuid=True), primary_key=True, server_default=text("gen_random_uuid()"))
    program_id = Column(UUID(as_uuid=True), ForeignKey("prg.program.id"), nullable=False)
    org_unit_id = Column(UUID(as_uuid=True), ForeignKey("core.org_unit.id"), nullable=False)
    provenance_organization_id = Column(UUID(as_uuid=True), ForeignKey("core.organization.id"), nullable=False)
    relation_type = Column(Text, nullable=False)
    valid_from = Column(Date)
    valid_to = Column(Date)
    valid_from_open = Column(Boolean, nullable=False, server_default=text("false"))
    valid_to_open = Column(Boolean, nullable=False, server_default=text("false"))
    observation_id = Column(UUID(as_uuid=True), ForeignKey("prv.observation.id"), nullable=False)
    decision_id = Column(UUID(as_uuid=True), ForeignKey("gov.editorial_decision.id"), nullable=False)
    recorded_at = Column(TS, nullable=False, server_default=text("clock_timestamp()"))


class ImplementationUnit(Base):
    __tablename__ = "implementation_unit"
    __table_args__: ClassVar[dict] = {"schema": "prg"}
    id = Column(UUID(as_uuid=True), primary_key=True, server_default=text("gen_random_uuid()"))
    implementation_id = Column(UUID(as_uuid=True), ForeignKey("prg.implementation.id"), nullable=False)
    org_unit_id = Column(UUID(as_uuid=True), ForeignKey("core.org_unit.id"), nullable=False)
    provenance_organization_id = Column(UUID(as_uuid=True), ForeignKey("core.organization.id"), nullable=False)
    relation_type = Column(Text, nullable=False, server_default=text("'delivery'"))
    valid_from = Column(Date)
    valid_to = Column(Date)
    valid_from_open = Column(Boolean, nullable=False, server_default=text("false"))
    valid_to_open = Column(Boolean, nullable=False, server_default=text("false"))
    observation_id = Column(UUID(as_uuid=True), ForeignKey("prv.observation.id"), nullable=False)
    decision_id = Column(UUID(as_uuid=True), ForeignKey("gov.editorial_decision.id"), nullable=False)
    recorded_at = Column(TS, nullable=False, server_default=text("clock_timestamp()"))


class ImplementationCampus(Base):
    __tablename__ = "implementation_campus"
    __table_args__: ClassVar[dict] = {"schema": "prg"}
    id = Column(UUID(as_uuid=True), primary_key=True, server_default=text("gen_random_uuid()"))
    implementation_id = Column(UUID(as_uuid=True), ForeignKey("prg.implementation.id"), nullable=False)
    campus_id = Column(UUID(as_uuid=True), ForeignKey("core.campus.id"), nullable=False)
    provenance_organization_id = Column(UUID(as_uuid=True), ForeignKey("core.organization.id"), nullable=False)
    relation_role = Column(Text, nullable=False, server_default=text("'delivery'"))
    valid_from = Column(Date)
    valid_to = Column(Date)
    valid_from_open = Column(Boolean, nullable=False, server_default=text("false"))
    valid_to_open = Column(Boolean, nullable=False, server_default=text("false"))
    observation_id = Column(UUID(as_uuid=True), ForeignKey("prv.observation.id"), nullable=False)
    decision_id = Column(UUID(as_uuid=True), ForeignKey("gov.editorial_decision.id"), nullable=False)
    recorded_at = Column(TS, nullable=False, server_default=text("clock_timestamp()"))


class ImplementationParticipant(Base):
    __tablename__ = "implementation_participant"
    __table_args__: ClassVar[dict] = {"schema": "prg"}
    agreement_participant_id = Column(UUID(as_uuid=True), ForeignKey("core.joint_agreement_participant.id"))
    id = Column(UUID(as_uuid=True), primary_key=True, server_default=text("gen_random_uuid()"))
    implementation_id = Column(UUID(as_uuid=True), ForeignKey("prg.implementation.id"), nullable=False)
    organization_id = Column(UUID(as_uuid=True), ForeignKey("core.organization.id"), nullable=False)
    provenance_organization_id = Column(UUID(as_uuid=True), ForeignKey("core.organization.id"), nullable=False)
    role = Column(Text, nullable=False)
    access_scope = Column(Text)
    valid_from = Column(Date)
    valid_to = Column(Date)
    valid_from_open = Column(Boolean, nullable=False, server_default=text("false"))
    valid_to_open = Column(Boolean, nullable=False, server_default=text("false"))
    observation_id = Column(UUID(as_uuid=True), ForeignKey("prv.observation.id"), nullable=False)
    decision_id = Column(UUID(as_uuid=True), ForeignKey("gov.editorial_decision.id"), nullable=False)
    recorded_at = Column(TS, nullable=False, server_default=text("clock_timestamp()"))


class ProgramRelation(Base):
    __tablename__ = "program_relation"
    __table_args__: ClassVar[dict] = {"schema": "prg"}
    id = Column(UUID(as_uuid=True), primary_key=True, server_default=text("gen_random_uuid()"))
    organization_id = Column(UUID(as_uuid=True), ForeignKey("core.organization.id"), nullable=False)
    source_program_id = Column(UUID(as_uuid=True), ForeignKey("prg.program.id"), nullable=False)
    target_program_id = Column(UUID(as_uuid=True), ForeignKey("prg.program.id"), nullable=False)
    relation_type = Column(Text, nullable=False)
    valid_from = Column(Date)
    valid_to = Column(Date)
    valid_from_open = Column(Boolean, nullable=False, server_default=text("false"))
    valid_to_open = Column(Boolean, nullable=False, server_default=text("false"))
    status = Column(Text, nullable=False)
    source_ref = Column(Text)
    recorded_at = Column(TS, nullable=False, server_default=text("clock_timestamp()"))
    observation_id = Column(UUID(as_uuid=True), ForeignKey("prv.observation.id"), nullable=False)
    decision_id = Column(UUID(as_uuid=True), ForeignKey("gov.editorial_decision.id"), nullable=False)
