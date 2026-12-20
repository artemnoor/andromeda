"""SQLAlchemy models for idn tables and provenance receipts."""
from __future__ import annotations

from typing import ClassVar

from sqlalchemy import (
    CHAR,
    BigInteger,
    Boolean,
    Column,
    Date,
    ForeignKey,
    Numeric,
    Text,
    text,
)
from sqlalchemy.dialects.postgresql import JSONB, TIMESTAMP, UUID

from .base import Base

TS = TIMESTAMP(timezone=True)


class IdentityChange(Base):
    __tablename__ = "identity_change"
    __table_args__: ClassVar[dict] = {"schema": "idn"}
    id = Column(UUID(as_uuid=True), primary_key=True, server_default=text("gen_random_uuid()"))
    organization_id = Column(UUID(as_uuid=True), ForeignKey("core.organization.id"), nullable=False)
    change_kind = Column(Text, nullable=False)
    effective_at = Column(TS, nullable=False)
    decision_id = Column(UUID(as_uuid=True), ForeignKey("gov.editorial_decision.id"), nullable=False)
    before_snapshot = Column(JSONB, nullable=False)
    after_snapshot = Column(JSONB, nullable=False)
    before_digest = Column(CHAR(64), nullable=False)
    after_digest = Column(CHAR(64), nullable=False)
    status = Column(Text, nullable=False, server_default=text("'applied'"))
    actor_id = Column(UUID(as_uuid=True), ForeignKey("gov.actor.id"), nullable=False)
    recorded_at = Column(TS, nullable=False, server_default=text("clock_timestamp()"))
    reverts_change_id = Column(UUID(as_uuid=True), ForeignKey("idn.identity_change.id"))
    reverted_by_change_id = Column(UUID(as_uuid=True), ForeignKey("idn.identity_change.id"))


class IdentityChangeSource(Base):
    __tablename__ = "identity_change_source"
    __table_args__: ClassVar[dict] = {"schema": "idn"}
    change_id = Column(UUID(as_uuid=True), ForeignKey("idn.identity_change.id"), primary_key=True)
    entity_kind = Column(Text, primary_key=True)
    entity_id = Column(UUID(as_uuid=True), primary_key=True)


class IdentityChangeTarget(Base):
    __tablename__ = "identity_change_target"
    __table_args__: ClassVar[dict] = {"schema": "idn"}
    change_id = Column(UUID(as_uuid=True), ForeignKey("idn.identity_change.id"), primary_key=True)
    entity_kind = Column(Text, primary_key=True)
    entity_id = Column(UUID(as_uuid=True), primary_key=True)


class IdentityRedirect(Base):
    __tablename__ = "identity_redirect"
    __table_args__: ClassVar[dict] = {"schema": "idn"}
    id = Column(BigInteger, primary_key=True, autoincrement=True)
    from_kind = Column(Text, nullable=False)
    from_id = Column(UUID(as_uuid=True), nullable=False)
    to_kind = Column(Text, nullable=False)
    to_id = Column(UUID(as_uuid=True), nullable=False)
    relation_kind = Column(Text, nullable=False)
    change_id = Column(UUID(as_uuid=True), ForeignKey("idn.identity_change.id"), nullable=False)
    valid_from = Column(TS, nullable=False)
    valid_to = Column(TS)
    active = Column(Boolean, nullable=False, server_default=text("true"))


class ExternalIdentifier(Base):
    __tablename__ = "external_identifier"
    __table_args__: ClassVar[dict] = {"schema": "idn"}
    id = Column(UUID(as_uuid=True), primary_key=True, server_default=text("gen_random_uuid()"))
    organization_id = Column(UUID(as_uuid=True), ForeignKey("core.organization.id"), nullable=False)
    scheme = Column(Text, nullable=False)
    issuer = Column(Text, nullable=False)
    publisher_kind = Column(Text, nullable=False)
    publisher_id = Column(UUID(as_uuid=True))
    organization_scope_id = Column(UUID(as_uuid=True), ForeignKey("core.organization.id"), nullable=False)
    entity_type = Column(Text, nullable=False)
    value = Column(Text, nullable=False)
    subject_kind = Column(Text, nullable=False)
    subject_id = Column(UUID(as_uuid=True), nullable=False)
    valid_from = Column(Date)
    valid_to = Column(Date)
    valid_from_open = Column(Boolean, nullable=False, server_default=text("false"))
    valid_to_open = Column(Boolean, nullable=False, server_default=text("false"))
    verification_status = Column(Text, nullable=False)
    resolution_kind = Column(Text, nullable=False)
    resolution_decision_id = Column(UUID(as_uuid=True), ForeignKey("gov.editorial_decision.id"))
    supersedes_id = Column(UUID(as_uuid=True), ForeignKey("idn.external_identifier.id"))
    retracted_at = Column(TS)
    observation_id = Column(UUID(as_uuid=True), ForeignKey("prv.observation.id"), nullable=False)
    recorded_at = Column(TS, nullable=False, server_default=text("clock_timestamp()"))


class IdentityMatch(Base):
    __tablename__ = "identity_match"
    __table_args__: ClassVar[dict] = {"schema": "idn"}
    id = Column(UUID(as_uuid=True), primary_key=True, server_default=text("gen_random_uuid()"))
    organization_id = Column(UUID(as_uuid=True), ForeignKey("core.organization.id"), nullable=False)
    target_kind = Column(Text, nullable=False)
    target_id = Column(UUID(as_uuid=True), nullable=False)
    candidate_kind = Column(Text, nullable=False)
    candidate_id = Column(UUID(as_uuid=True), nullable=False)
    match_status = Column(Text, nullable=False)
    confidence = Column(Numeric)
    method = Column(Text, nullable=False)
    decision_id = Column(UUID(as_uuid=True), ForeignKey("gov.editorial_decision.id"))
    created_at = Column(TS, nullable=False, server_default=text("clock_timestamp()"))
    recorded_at = Column(TS, nullable=False, server_default=text("clock_timestamp()"))
    supersedes_id = Column(UUID(as_uuid=True), ForeignKey("idn.identity_match.id"))
    retracted_at = Column(TS)


class IdentityMatchEvidence(Base):
    __tablename__ = "identity_match_evidence"
    __table_args__: ClassVar[dict] = {"schema": "idn"}
    match_id = Column(UUID(as_uuid=True), ForeignKey("idn.identity_match.id"), primary_key=True)
    evidence_kind = Column(Text, primary_key=True)
    evidence_id = Column(UUID(as_uuid=True), primary_key=True)


class AcceptedFact(Base):
    __tablename__ = "accepted_fact"
    __table_args__: ClassVar[dict] = {"schema": "prv"}
    id = Column(UUID(as_uuid=True), primary_key=True, server_default=text("gen_random_uuid()"))
    organization_id = Column(UUID(as_uuid=True), ForeignKey("core.organization.id"), nullable=False)
    subject_kind = Column(Text, nullable=False)
    subject_id = Column(UUID(as_uuid=True), nullable=False)
    canonical_target_kind = Column(Text, nullable=False)
    canonical_target_id = Column(UUID(as_uuid=True), nullable=False)
    canonical_version_id = Column(UUID(as_uuid=True), nullable=False)
    predicate = Column(Text, ForeignKey("prv.predicate.code"), nullable=False)
    value_type = Column(Text, nullable=False)
    value_digest = Column(CHAR(64), nullable=False)
    schema_version = Column(Text, nullable=False, server_default=text("'1'"))
    canonicalization_version = Column(Text, nullable=False, server_default=text("'1'"))
    decision_id = Column(UUID(as_uuid=True), ForeignKey("gov.editorial_decision.id"), nullable=False)
    policy_ref = Column(Text)
    status = Column(Text, nullable=False, server_default=text("'accepted'"))
    valid_from = Column(Date)
    valid_to = Column(Date)
    valid_from_open = Column(Boolean, nullable=False, server_default=text("false"))
    valid_to_open = Column(Boolean, nullable=False, server_default=text("false"))
    recorded_at = Column(TS, nullable=False, server_default=text("clock_timestamp()"))
    supersedes_id = Column(UUID(as_uuid=True), ForeignKey("prv.accepted_fact.id"))
    retracted_at = Column(TS)


class AcceptedFactClaim(Base):
    __tablename__ = "accepted_fact_claim"
    __table_args__: ClassVar[dict] = {"schema": "prv"}
    accepted_fact_id = Column(UUID(as_uuid=True), ForeignKey("prv.accepted_fact.id"), primary_key=True)
    claim_id = Column(UUID(as_uuid=True), ForeignKey("prv.claim.id"), primary_key=True)


class AcceptedFactScope(Base):
    __tablename__ = "accepted_fact_scope"
    __table_args__: ClassVar[dict] = {"schema": "prv"}
    id = Column(BigInteger, primary_key=True, autoincrement=True)
    accepted_fact_id = Column(UUID(as_uuid=True), ForeignKey("prv.accepted_fact.id"), nullable=False)
    scope_kind = Column(Text, nullable=False)
    scope_id = Column(UUID(as_uuid=True))
