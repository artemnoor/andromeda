"""Shared domain headers. Payload mappings are generated from each installed contract."""

from typing import ClassVar

from sqlalchemy import (
    BigInteger,
    Boolean,
    Column,
    Date,
    DateTime,
    ForeignKey,
    ForeignKeyConstraint,
    Index,
    Integer,
    Text,
    UniqueConstraint,
)
from sqlalchemy.dialects.postgresql import ARRAY, JSONB, UUID

from .base import Base


class DomainType(Base):
    __tablename__ = "domain_type"
    __table_args__: ClassVar[dict] = {"schema": "ext"}
    kind = Column(Text, primary_key=True)
    channel = Column(Text, nullable=False)
    current_version = Column(Integer, nullable=False)


class Contract(Base):
    __tablename__ = "contract"
    __table_args__: ClassVar[dict] = {"schema": "ext"}
    kind = Column(Text, ForeignKey("ext.domain_type.kind"), primary_key=True)
    schema_version = Column(Integer, primary_key=True)
    fields = Column(JSONB, nullable=False)
    schema_digest = Column(Text, nullable=False)


class PreRegistryUsage(Base):
    __tablename__ = "pre_registry_usage"
    __table_args__ = (
        ForeignKeyConstraint(
            ["version_id", "kind", "schema_version"],
            ["ext.revision.version_id", "ext.revision.kind", "ext.revision.schema_version"],
        ),
        {"schema": "ext"},
    )
    kind = Column(Text, primary_key=True)
    schema_version = Column(Integer, primary_key=True)
    version_id = Column(UUID(as_uuid=True), primary_key=True)


class StructuralField(Base):
    __tablename__ = "structural_field"
    __table_args__: ClassVar[dict] = {"schema": "ext"}
    kind = Column(Text, primary_key=True)
    field_key = Column(Text, primary_key=True)


class Subject(Base):
    __tablename__ = "subject"
    __table_args__ = (
        ForeignKeyConstraint(
            ["kind", "id"], ["idn.identity.entity_kind", "idn.identity.entity_id"]
        ),
        UniqueConstraint("kind", "id", "organization_id"),
        Index("ext_subject_org_idx", "organization_id", "kind", "id"),
        {"schema": "ext"},
    )
    kind = Column(Text, ForeignKey("ext.domain_type.kind"), primary_key=True)
    id = Column(UUID(as_uuid=True), primary_key=True)
    organization_id = Column(
        UUID(as_uuid=True), ForeignKey("core.organization.id"), nullable=False
    )


class Revision(Base):
    __tablename__ = "revision"
    __table_args__ = (
        UniqueConstraint("kind", "entity_id", "ordinal"),
        UniqueConstraint("kind", "entity_id", "version_id"),
        UniqueConstraint("version_id", "kind", "schema_version"),
        ForeignKeyConstraint(
            ["kind", "schema_version"],
            ["ext.contract.kind", "ext.contract.schema_version"],
        ),
        ForeignKeyConstraint(
            ["kind", "entity_id", "organization_id"],
            ["ext.subject.kind", "ext.subject.id", "ext.subject.organization_id"],
        ),
        ForeignKeyConstraint(
            ["kind", "entity_id", "supersedes_version_id"],
            ["ext.revision.kind", "ext.revision.entity_id", "ext.revision.version_id"],
        ),
        Index("ext_predecessor_idx", "supersedes_version_id"),
        Index("ext_revision_scope_idx", "organization_id", "kind", "recorded_at"),
        {"schema": "ext"},
    )
    version_id = Column(UUID(as_uuid=True), primary_key=True)
    kind = Column(Text, nullable=False)
    schema_version = Column(Integer, nullable=False)
    entity_id = Column(UUID(as_uuid=True), nullable=False)
    organization_id = Column(UUID(as_uuid=True), nullable=False)
    ordinal = Column(BigInteger, nullable=False)
    owners = Column(ARRAY(UUID(as_uuid=True)), nullable=False)
    observation_id = Column(
        UUID(as_uuid=True), ForeignKey("prv.observation.id"), nullable=False
    )
    decision_id = Column(
        UUID(as_uuid=True), ForeignKey("gov.editorial_decision.id"), nullable=False
    )
    valid_from = Column(Date)
    valid_to = Column(Date)
    valid_from_open = Column(Boolean, nullable=False)
    valid_to_open = Column(Boolean, nullable=False)
    recorded_at = Column(DateTime(timezone=True), nullable=False)
    supersedes_version_id = Column(UUID(as_uuid=True))


class Edge(Base):
    __tablename__ = "edge"
    __table_args__ = (
        ForeignKeyConstraint(
            ["ref_kind", "ref_id"],
            ["idn.identity.entity_kind", "idn.identity.entity_id"],
        ),
        Index("ext_edge_target_idx", "ref_kind", "ref_id"),
        {"schema": "ext"},
    )
    version_id = Column(
        UUID(as_uuid=True), ForeignKey("ext.revision.version_id"), primary_key=True
    )
    ref_kind = Column(Text, primary_key=True)
    ref_id = Column(UUID(as_uuid=True), primary_key=True)
