"""SQLAlchemy models for core organizational tables."""
from __future__ import annotations

from typing import ClassVar

from sqlalchemy import Boolean, Column, Date, ForeignKey, Text, UniqueConstraint, text
from sqlalchemy.dialects.postgresql import ARRAY, TIMESTAMP, UUID

from .base import Base

TS = TIMESTAMP(timezone=True)


class OrgUnitType(Base):
    __tablename__ = "org_unit_type"
    __table_args__: ClassVar[dict] = {"schema": "core"}
    code = Column(Text, primary_key=True)
    name = Column(Text, nullable=False)
    allowed_parent_types = Column(ARRAY(Text), nullable=False, server_default=text("'{}'"))
    description = Column(Text, nullable=False, server_default=text("''"))


class Organization(Base):
    __tablename__ = "organization"
    __table_args__: ClassVar[dict] = {"schema": "core"}
    id = Column(UUID(as_uuid=True), primary_key=True, server_default=text("gen_random_uuid()"))
    created_at = Column(TS, nullable=False, server_default=text("clock_timestamp()"))


class OrganizationVersion(Base):
    __tablename__ = "organization_version"
    __table_args__: ClassVar[dict] = {"schema": "core"}
    version_id = Column(UUID(as_uuid=True), primary_key=True, server_default=text("gen_random_uuid()"))
    entity_id = Column(UUID(as_uuid=True), ForeignKey("core.organization.id"), nullable=False)
    organization_id = Column(UUID(as_uuid=True), nullable=False)
    official_name = Column(Text, nullable=False)
    organization_kind = Column(Text, nullable=False)
    legal_form = Column(Text)
    official_site = Column(Text)
    status = Column(Text, nullable=False)
    valid_from = Column(Date)
    valid_to = Column(Date)
    valid_from_open = Column(Boolean, nullable=False, server_default=text("false"))
    valid_to_open = Column(Boolean, nullable=False, server_default=text("false"))
    recorded_at = Column(TS, nullable=False, server_default=text("clock_timestamp()"))
    supersedes_version_id = Column(UUID(as_uuid=True), ForeignKey("core.organization_version.version_id"))
    observation_id = Column(UUID(as_uuid=True), ForeignKey("prv.observation.id"), nullable=False)
    decision_id = Column(UUID(as_uuid=True), ForeignKey("gov.editorial_decision.id"), nullable=False)


class ExternalOrganization(Base):
    __tablename__ = "external_organization"
    __table_args__ = (UniqueConstraint("id", "organization_id"), {"schema": "core"})
    id = Column(UUID(as_uuid=True), primary_key=True, server_default=text("gen_random_uuid()"))
    organization_id = Column(UUID(as_uuid=True), ForeignKey("core.organization.id"), nullable=False)
    created_at = Column(TS, nullable=False, server_default=text("clock_timestamp()"))


class ExternalOrganizationVersion(Base):
    __tablename__ = "external_organization_version"
    __table_args__: ClassVar[dict] = {"schema": "core"}
    version_id = Column(UUID(as_uuid=True), primary_key=True, server_default=text("gen_random_uuid()"))
    entity_id = Column(UUID(as_uuid=True), nullable=False)
    organization_id = Column(UUID(as_uuid=True), nullable=False)
    legal_name = Column(Text, nullable=False)
    inn = Column(Text)
    kpp = Column(Text)
    ogrn = Column(Text)
    organization_role = Column(ARRAY(Text), nullable=False)
    status = Column(Text, nullable=False)
    valid_from = Column(Date)
    valid_to = Column(Date)
    valid_from_open = Column(Boolean, nullable=False, server_default=text("false"))
    valid_to_open = Column(Boolean, nullable=False, server_default=text("false"))
    recorded_at = Column(TS, nullable=False, server_default=text("clock_timestamp()"))
    supersedes_version_id = Column(UUID(as_uuid=True), ForeignKey("core.external_organization_version.version_id"))
    observation_id = Column(UUID(as_uuid=True), ForeignKey("prv.observation.id"), nullable=False)
    decision_id = Column(UUID(as_uuid=True), ForeignKey("gov.editorial_decision.id"), nullable=False)


class OrgUnit(Base):
    __tablename__ = "org_unit"
    __table_args__ = (UniqueConstraint("id", "organization_id"), {"schema": "core"})
    id = Column(UUID(as_uuid=True), primary_key=True, server_default=text("gen_random_uuid()"))
    organization_id = Column(UUID(as_uuid=True), ForeignKey("core.organization.id"), nullable=False)
    created_at = Column(TS, nullable=False, server_default=text("clock_timestamp()"))


class OrgUnitVersion(Base):
    __tablename__ = "org_unit_version"
    __table_args__: ClassVar[dict] = {"schema": "core"}
    version_id = Column(UUID(as_uuid=True), primary_key=True, server_default=text("gen_random_uuid()"))
    entity_id = Column(UUID(as_uuid=True), nullable=False)
    organization_id = Column(UUID(as_uuid=True), nullable=False)
    unit_type_code = Column(Text, ForeignKey("core.org_unit_type.code"), nullable=False)
    name = Column(Text, nullable=False)
    official_code = Column(Text)
    official_code_status = Column(Text, nullable=False)
    status = Column(Text, nullable=False)
    branch_status = Column(Text, nullable=False, server_default=text("'unknown'"))
    description = Column(Text)
    valid_from = Column(Date)
    valid_to = Column(Date)
    valid_from_open = Column(Boolean, nullable=False, server_default=text("false"))
    valid_to_open = Column(Boolean, nullable=False, server_default=text("false"))
    recorded_at = Column(TS, nullable=False, server_default=text("clock_timestamp()"))
    supersedes_version_id = Column(UUID(as_uuid=True), ForeignKey("core.org_unit_version.version_id"))
    observation_id = Column(UUID(as_uuid=True), ForeignKey("prv.observation.id"), nullable=False)
    decision_id = Column(UUID(as_uuid=True), ForeignKey("gov.editorial_decision.id"), nullable=False)


class Campus(Base):
    __tablename__ = "campus"
    __table_args__: ClassVar[dict] = {"schema": "core"}
    id = Column(UUID(as_uuid=True), primary_key=True, server_default=text("gen_random_uuid()"))
    created_at = Column(TS, nullable=False, server_default=text("clock_timestamp()"))


class CampusVersion(Base):
    __tablename__ = "campus_version"
    __table_args__: ClassVar[dict] = {"schema": "core"}
    version_id = Column(UUID(as_uuid=True), primary_key=True, server_default=text("gen_random_uuid()"))
    entity_id = Column(UUID(as_uuid=True), ForeignKey("core.campus.id"), nullable=False)
    organization_id = Column(UUID(as_uuid=True), ForeignKey("core.organization.id"), nullable=False)
    name = Column(Text)
    name_status = Column(Text, nullable=False)
    address = Column(Text)
    city = Column(Text)
    region = Column(Text)
    coordinates = Column(Text)
    status = Column(Text, nullable=False)
    valid_from = Column(Date)
    valid_to = Column(Date)
    valid_from_open = Column(Boolean, nullable=False, server_default=text("false"))
    valid_to_open = Column(Boolean, nullable=False, server_default=text("false"))
    recorded_at = Column(TS, nullable=False, server_default=text("clock_timestamp()"))
    supersedes_version_id = Column(UUID(as_uuid=True), ForeignKey("core.campus_version.version_id"))
    observation_id = Column(UUID(as_uuid=True), ForeignKey("prv.observation.id"), nullable=False)
    decision_id = Column(UUID(as_uuid=True), ForeignKey("gov.editorial_decision.id"), nullable=False)


class CampusOrganization(Base):
    __tablename__ = "campus_organization"
    __table_args__: ClassVar[dict] = {"schema": "core"}
    id = Column(UUID(as_uuid=True), primary_key=True, server_default=text("gen_random_uuid()"))
    organization_id = Column(UUID(as_uuid=True), ForeignKey("core.organization.id"), nullable=False)
    provenance_organization_id = Column(UUID(as_uuid=True), ForeignKey("core.organization.id"), nullable=False)
    campus_id = Column(UUID(as_uuid=True), ForeignKey("core.campus.id"), nullable=False)
    target_organization_id = Column(UUID(as_uuid=True), ForeignKey("core.organization.id"), nullable=False)
    role = Column(Text, nullable=False)
    valid_from = Column(Date)
    valid_to = Column(Date)
    valid_from_open = Column(Boolean, nullable=False, server_default=text("false"))
    valid_to_open = Column(Boolean, nullable=False, server_default=text("false"))
    observation_id = Column(UUID(as_uuid=True), ForeignKey("prv.observation.id"), nullable=False)
    decision_id = Column(UUID(as_uuid=True), ForeignKey("gov.editorial_decision.id"), nullable=False)
    recorded_at = Column(TS, nullable=False, server_default=text("clock_timestamp()"))


class EntityDesignation(Base):
    __tablename__ = "entity_designation"
    __table_args__: ClassVar[dict] = {"schema": "core"}
    id = Column(UUID(as_uuid=True), primary_key=True, server_default=text("gen_random_uuid()"))
    organization_id = Column(UUID(as_uuid=True), ForeignKey("core.organization.id"), nullable=False)
    subject_kind = Column(Text, nullable=False)
    subject_id = Column(UUID(as_uuid=True), nullable=False)
    designation_value = Column(Text, nullable=False)
    designation_kind = Column(Text, nullable=False)
    language = Column(Text)
    valid_from = Column(Date)
    valid_to = Column(Date)
    valid_from_open = Column(Boolean, nullable=False, server_default=text("false"))
    valid_to_open = Column(Boolean, nullable=False, server_default=text("false"))
    status = Column(Text, nullable=False)
    supersedes_id = Column(UUID(as_uuid=True), ForeignKey("core.entity_designation.id"))
    observation_id = Column(UUID(as_uuid=True), ForeignKey("prv.observation.id"), nullable=False)
    decision_id = Column(UUID(as_uuid=True), ForeignKey("gov.editorial_decision.id"), nullable=False)
    recorded_at = Column(TS, nullable=False, server_default=text("clock_timestamp()"))


class OrgRelation(Base):
    __tablename__ = "org_relation"
    __table_args__: ClassVar[dict] = {"schema": "core"}
    id = Column(UUID(as_uuid=True), primary_key=True, server_default=text("gen_random_uuid()"))
    organization_id = Column(UUID(as_uuid=True), ForeignKey("core.organization.id"), nullable=False)
    relation_kind = Column(Text, nullable=False)
    from_kind = Column(Text, nullable=False)
    from_id = Column(UUID(as_uuid=True), nullable=False)
    to_kind = Column(Text)
    to_id = Column(UUID(as_uuid=True))
    target_unknown = Column(Boolean, nullable=False, server_default=text("false"))
    verification_status = Column(Text, nullable=False)
    valid_from = Column(Date)
    valid_to = Column(Date)
    valid_from_open = Column(Boolean, nullable=False, server_default=text("false"))
    valid_to_open = Column(Boolean, nullable=False, server_default=text("false"))
    note = Column(Text)
    supersedes_id = Column(UUID(as_uuid=True), ForeignKey("core.org_relation.id"))
    retracted_at = Column(TS)
    observation_id = Column(UUID(as_uuid=True), ForeignKey("prv.observation.id"), nullable=False)
    decision_id = Column(UUID(as_uuid=True), ForeignKey("gov.editorial_decision.id"), nullable=False)
    recorded_at = Column(TS, nullable=False, server_default=text("clock_timestamp()"))


class JointAgreement(Base):
    __tablename__ = "joint_agreement"
    __table_args__: ClassVar[dict] = {"schema": "core"}
    id = Column(UUID(as_uuid=True), primary_key=True, server_default=text("gen_random_uuid()"))
    organization_id = Column(UUID(as_uuid=True), ForeignKey("core.organization.id"), nullable=False)
    program_id = Column(UUID(as_uuid=True), nullable=False)
    created_at = Column(TS, nullable=False, server_default=text("clock_timestamp()"))


class JointAgreementVersion(Base):
    __tablename__ = "joint_agreement_version"
    __table_args__: ClassVar[dict] = {"schema": "core"}
    version_id = Column(UUID(as_uuid=True), primary_key=True, server_default=text("gen_random_uuid()"))
    entity_id = Column(UUID(as_uuid=True), ForeignKey("core.joint_agreement.id"), nullable=False)
    organization_id = Column(UUID(as_uuid=True), ForeignKey("core.organization.id"), nullable=False)
    title = Column(Text, nullable=False)
    document_edition_id = Column(UUID(as_uuid=True), ForeignKey("prv.document_edition.id"))
    status = Column(Text, nullable=False)
    valid_from = Column(Date)
    valid_to = Column(Date)
    valid_from_open = Column(Boolean, nullable=False, server_default=text("false"))
    valid_to_open = Column(Boolean, nullable=False, server_default=text("false"))
    recorded_at = Column(TS, nullable=False, server_default=text("clock_timestamp()"))
    supersedes_version_id = Column(UUID(as_uuid=True), ForeignKey("core.joint_agreement_version.version_id"))
    observation_id = Column(UUID(as_uuid=True), ForeignKey("prv.observation.id"), nullable=False)
    decision_id = Column(UUID(as_uuid=True), ForeignKey("gov.editorial_decision.id"), nullable=False)


class JointAgreementParticipant(Base):
    __tablename__ = "joint_agreement_participant"
    __table_args__: ClassVar[dict] = {"schema": "core"}
    id = Column(UUID(as_uuid=True), primary_key=True, server_default=text("gen_random_uuid()"))
    organization_id = Column(UUID(as_uuid=True), ForeignKey("core.organization.id"), nullable=False)
    provenance_organization_id = Column(UUID(as_uuid=True), ForeignKey("core.organization.id"), nullable=False)
    agreement_id = Column(UUID(as_uuid=True), ForeignKey("core.joint_agreement.id"), nullable=False)
    participant_organization_id = Column(UUID(as_uuid=True), ForeignKey("core.organization.id"), nullable=False)
    role = Column(Text, nullable=False)
    access_scope = Column(Text)
    valid_from = Column(Date)
    valid_to = Column(Date)
    valid_from_open = Column(Boolean, nullable=False, server_default=text("false"))
    valid_to_open = Column(Boolean, nullable=False, server_default=text("false"))
    observation_id = Column(UUID(as_uuid=True), ForeignKey("prv.observation.id"), nullable=False)
    decision_id = Column(UUID(as_uuid=True), ForeignKey("gov.editorial_decision.id"), nullable=False)
    recorded_at = Column(TS, nullable=False, server_default=text("clock_timestamp()"))
