"""SQLAlchemy models for publication tables."""
from __future__ import annotations

from typing import ClassVar

from sqlalchemy import (
    CHAR,
    Boolean,
    Column,
    ForeignKey,
    Integer,
    SmallInteger,
    Text,
    text,
)
from sqlalchemy.dialects.postgresql import ARRAY, JSONB, TIMESTAMP, UUID

from .base import Base

TS = TIMESTAMP(timezone=True)


class PublicationPolicy(Base):
    __tablename__ = "publication_policy"
    __table_args__: ClassVar[dict] = {"schema": "pub"}
    policy_key = Column(Text, primary_key=True)
    policy_version = Column(Text, primary_key=True)
    channel = Column(Text, nullable=False)
    validator_version = Column(Text, nullable=False)
    required_components = Column(ARRAY(Text), nullable=False)
    sealed_digest = Column(CHAR(64), nullable=False)
    status = Column(Text, nullable=False, server_default=text("'active'"))
    created_at = Column(TS, nullable=False, server_default=text("clock_timestamp()"))


class Release(Base):
    __tablename__ = "release"
    __table_args__: ClassVar[dict] = {"schema": "pub"}
    id = Column(UUID(as_uuid=True), primary_key=True, server_default=text("gen_random_uuid()"))
    scope_org_id = Column(UUID(as_uuid=True), ForeignKey("core.organization.id"), nullable=False)
    channel = Column(Text, nullable=False)
    release_key = Column(Text, nullable=False)
    manifest_digest = Column(CHAR(64))
    source_bundle_digest = Column(CHAR(64))
    supersedes_release_id = Column(UUID(as_uuid=True), ForeignKey("pub.release.id"))
    status = Column(Text, nullable=False, server_default=text("'draft'"))
    created_at = Column(TS, nullable=False, server_default=text("clock_timestamp()"))
    validated_at = Column(TS)
    created_by = Column(UUID(as_uuid=True), ForeignKey("gov.actor.id"), nullable=False)
    coverage_kind = Column(Text, nullable=False, server_default=text("'legacy_undeclared'"))
    coverage_criteria = Column(JSONB, nullable=False, server_default=text("'{}'::jsonb"))
    coverage_declared_at = Column(TS)


class ReleaseManifestEntry(Base):
    __tablename__ = "release_manifest_entry"
    __table_args__: ClassVar[dict] = {"schema": "pub"}
    id = Column(UUID(as_uuid=True), primary_key=True, server_default=text("gen_random_uuid()"))
    release_id = Column(UUID(as_uuid=True), ForeignKey("pub.release.id"), nullable=False)
    component_kind = Column(Text, nullable=False)
    row_version_ref = Column(UUID(as_uuid=True), nullable=False)
    subject_ref = Column(UUID(as_uuid=True))
    scope_org_id = Column(UUID(as_uuid=True), ForeignKey("core.organization.id"), nullable=False)
    content_digest = Column(CHAR(64), nullable=False)
    canonicalization_version = Column(SmallInteger, nullable=False, server_default=text("2"))
    frozen_content = Column(JSONB)
    writer_zone = Column(Text, server_default=text("'UTC'"))
    entry_schema_version = Column(Text, nullable=False, server_default=text("'1'"))
    required = Column(Boolean, nullable=False, server_default=text("true"))
    recorded_at = Column(TS, nullable=False, server_default=text("clock_timestamp()"))


class ReleaseManifestReference(Base):
    __tablename__ = "release_manifest_reference"
    __table_args__: ClassVar[dict] = {"schema": "pub"}
    entry_id = Column(UUID(as_uuid=True), ForeignKey("pub.release_manifest_entry.id"), primary_key=True)
    referenced_kind = Column(Text, primary_key=True)
    referenced_ref = Column(UUID(as_uuid=True), primary_key=True)


class ReleaseValidation(Base):
    __tablename__ = "release_validation"
    __table_args__: ClassVar[dict] = {"schema": "pub"}
    id = Column(UUID(as_uuid=True), primary_key=True, server_default=text("gen_random_uuid()"))
    release_id = Column(UUID(as_uuid=True), ForeignKey("pub.release.id"), nullable=False)
    manifest_digest = Column(CHAR(64), nullable=False)
    validation_status = Column(Text, nullable=False)
    validator_version = Column(Text, nullable=False)
    policy_key = Column(Text, nullable=False)
    policy_version = Column(Text, nullable=False)
    manifest_entry_count = Column(Integer, nullable=False)
    required_component_count = Column(Integer, nullable=False)
    checks = Column(JSONB, nullable=False, server_default=text("'[]'"))
    errors = Column(ARRAY(Text), nullable=False, server_default=text("'{}'"))
    validated_at = Column(TS, nullable=False, server_default=text("clock_timestamp()"))
    actor_id = Column(UUID(as_uuid=True), ForeignKey("gov.actor.id"), nullable=False)
    decision_id = Column(UUID(as_uuid=True), ForeignKey("gov.editorial_decision.id"), nullable=False)
    revoked_at = Column(TS)
    supersedes_id = Column(UUID(as_uuid=True), ForeignKey("pub.release_validation.id"))
    coverage_kind = Column(Text)
    coverage_criteria = Column(JSONB)
    coverage_report = Column(JSONB)
    required_orgs = Column(ARRAY(UUID(as_uuid=True)))
    evaluated_at = Column(TS)
    receipt_ids = Column(ARRAY(UUID(as_uuid=True)))


class ReleaseActivation(Base):
    __tablename__ = "release_activation"
    __table_args__: ClassVar[dict] = {"schema": "pub"}
    id = Column(UUID(as_uuid=True), primary_key=True, server_default=text("gen_random_uuid()"))
    release_id = Column(UUID(as_uuid=True), ForeignKey("pub.release.id"), nullable=False)
    validation_id = Column(UUID(as_uuid=True), ForeignKey("pub.release_validation.id"), nullable=False)
    channel = Column(Text, nullable=False)
    scope_org_id = Column(UUID(as_uuid=True), ForeignKey("core.organization.id"), nullable=False)
    activated_at = Column(TS, nullable=False, server_default=text("clock_timestamp()"))
    deactivated_at = Column(TS)
    actor_id = Column(UUID(as_uuid=True), ForeignKey("gov.actor.id"), nullable=False)
    reason = Column(Text)
    status = Column(Text, nullable=False, server_default=text("'active'"))
    manifest_digest = Column(CHAR(64), nullable=False)
    previous_activation_id = Column(UUID(as_uuid=True), ForeignKey("pub.release_activation.id"))
    recorded_at = Column(TS, nullable=False, server_default=text("clock_timestamp()"))


class PublicationEvent(Base):
    __tablename__ = "publication_event"
    __table_args__: ClassVar[dict] = {"schema": "pub"}
    id = Column(UUID(as_uuid=True), primary_key=True, server_default=text("gen_random_uuid()"))
    release_id = Column(UUID(as_uuid=True), ForeignKey("pub.release.id"))
    activation_id = Column(UUID(as_uuid=True), ForeignKey("pub.release_activation.id"))
    channel = Column(Text, nullable=False)
    scope_org_id = Column(UUID(as_uuid=True), ForeignKey("core.organization.id"), nullable=False)
    event_type = Column(Text, nullable=False)
    actor_id = Column(UUID(as_uuid=True), ForeignKey("gov.actor.id"), nullable=False)
    decision_id = Column(UUID(as_uuid=True), ForeignKey("gov.editorial_decision.id"))
    reason = Column(Text)
    manifest_digest = Column(CHAR(64), nullable=False)
    occurred_at = Column(TS, nullable=False, server_default=text("clock_timestamp()"))
    recorded_at = Column(TS, nullable=False, server_default=text("clock_timestamp()"))


class OutboxEvent(Base):
    __tablename__ = "outbox_event"
    __table_args__: ClassVar[dict] = {"schema": "pub"}
    id = Column(UUID(as_uuid=True), primary_key=True, server_default=text("gen_random_uuid()"))
    publication_event_id = Column(UUID(as_uuid=True), ForeignKey("pub.publication_event.id"), nullable=False)
    topic = Column(Text, nullable=False)
    payload = Column(JSONB, nullable=False)
    created_at = Column(TS, nullable=False, server_default=text("clock_timestamp()"))
    processed_at = Column(TS)


class ReleaseContributor(Base):
    __tablename__ = "release_contributor"
    __table_args__: ClassVar[dict] = {"schema": "pub"}
    release_id = Column(UUID(as_uuid=True), ForeignKey("pub.release.id"), primary_key=True)
    organization_id = Column(UUID(as_uuid=True), ForeignKey("core.organization.id"), primary_key=True)
