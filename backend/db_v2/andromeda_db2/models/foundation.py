"""SQLAlchemy models for the Stage 05.1 foundation schemas."""
from __future__ import annotations

from typing import ClassVar

from sqlalchemy import (
    CHAR,
    BigInteger,
    Boolean,
    Column,
    Computed,
    Date,
    ForeignKey,
    ForeignKeyConstraint,
    Integer,
    LargeBinary,
    Numeric,
    String,
    Text,
    text,
)
from sqlalchemy.dialects.postgresql import ARRAY, JSONB, TIMESTAMP, UUID

from .base import Base

TS = TIMESTAMP(timezone=True)


class Actor(Base):
    __tablename__ = "actor"
    __table_args__: ClassVar[dict] = {"schema": "gov"}
    id = Column(UUID(as_uuid=True), primary_key=True, server_default=text("gen_random_uuid()"))
    actor_kind = Column(Text, nullable=False)
    external_subject_ref = Column(Text)
    display_name = Column(Text)
    status = Column(Text, nullable=False, server_default=text("'active'"))
    created_at = Column(TS, nullable=False, server_default=text("clock_timestamp()"))


class Role(Base):
    __tablename__ = "role"
    __table_args__: ClassVar[dict] = {"schema": "gov"}
    code = Column(Text, primary_key=True)
    name = Column(Text, nullable=False)
    description = Column(Text, nullable=False, server_default=text("''"))
    scope_kind = Column(Text, nullable=False, server_default=text("'organization'"))


class Permission(Base):
    __tablename__ = "permission"
    __table_args__: ClassVar[dict] = {"schema": "gov"}
    code = Column(Text, primary_key=True)
    operation = Column(Text, nullable=False)
    object_scope = Column(Text, nullable=False)
    description = Column(Text, nullable=False, server_default=text("''"))


class RolePermission(Base):
    __tablename__ = "role_permission"
    __table_args__: ClassVar[dict] = {"schema": "gov"}
    role_code = Column(Text, ForeignKey("gov.role.code"), primary_key=True)
    permission_code = Column(Text, ForeignKey("gov.permission.code"), primary_key=True)


class MutationEpoch(Base):
    __tablename__ = "mutation_epoch"
    __table_args__: ClassVar[dict] = {"schema": "gov"}
    scope = Column(Text, primary_key=True)
    epoch = Column(BigInteger, nullable=False)


class EditorialDecision(Base):
    release_proof = Column(Text)
    __tablename__ = "editorial_decision"
    __table_args__: ClassVar[dict] = {"schema": "gov"}
    id = Column(UUID(as_uuid=True), primary_key=True, server_default=text("gen_random_uuid()"))
    organization_id = Column(UUID(as_uuid=True), nullable=False)
    decision_kind = Column(Text, nullable=False)
    actor_id = Column(UUID(as_uuid=True), ForeignKey("gov.actor.id"), nullable=False)
    decided_at = Column(TS, nullable=False, server_default=text("clock_timestamp()"))
    rationale = Column(Text, nullable=False)
    target_refs = Column(ARRAY(Text), nullable=False, server_default=text("'{}'"))
    evidence_refs = Column(ARRAY(Text), nullable=False, server_default=text("'{}'"))
    before_value = Column(Text)
    after_value = Column(Text)
    status = Column(Text, nullable=False, server_default=text("'effective'"))
    idempotency_key = Column(Text)
    recorded_at = Column(TS, nullable=False, server_default=text("clock_timestamp()"))


class ServerSession(Base):
    __tablename__ = "server_session"
    __table_args__: ClassVar[dict] = {"schema": "gov"}
    id = Column(UUID(as_uuid=True), primary_key=True, server_default=text("gen_random_uuid()"))
    token_hash = Column(LargeBinary, nullable=False, unique=True)
    principal_role = Column(String(63), nullable=False)
    actor_id = Column(UUID(as_uuid=True), ForeignKey("gov.actor.id"), nullable=False)
    roles = Column(ARRAY(Text), nullable=False, server_default=text("'{}'"))
    authorization_version = Column(BigInteger, nullable=False)
    issued_at = Column(TS, nullable=False, server_default=text("clock_timestamp()"))
    expires_at = Column(TS, nullable=False)
    revoked_at = Column(TS)


class AccessEpoch(Base):
    __tablename__ = "access_epoch"
    __table_args__: ClassVar[dict] = {"schema": "gov"}
    scope_key = Column(Text, primary_key=True)
    epoch = Column(BigInteger, nullable=False, server_default=text("0"))
    updated_at = Column(TS, nullable=False, server_default=text("clock_timestamp()"))


class PermissionGrant(Base):
    __tablename__ = "permission_grant"
    __table_args__: ClassVar[dict] = {"schema": "gov"}
    id = Column(UUID(as_uuid=True), primary_key=True, server_default=text("gen_random_uuid()"))
    actor_id = Column(UUID(as_uuid=True), ForeignKey("gov.actor.id"))
    role_code = Column(Text, ForeignKey("gov.role.code"))
    permission_code = Column(Text, ForeignKey("gov.permission.code"), nullable=False)
    organization_scope_kind = Column(Text, nullable=False)
    organization_scope_value = Column(Text)
    module_scope_kind = Column(Text, nullable=False)
    module_scope_value = Column(Text)
    object_scope_kind = Column(Text, nullable=False)
    object_scope_value = Column(Text)
    operation_scope_kind = Column(Text, nullable=False)
    operation_scope_value = Column(Text)
    release_scope_kind = Column(Text, nullable=False)
    release_scope_value = Column(Text)
    data_status_scope_kind = Column(Text, nullable=False)
    data_status_scope_value = Column(Text)
    valid_from = Column(Date)
    valid_to = Column(Date)
    valid_from_open = Column(Boolean, nullable=False, server_default=text("false"))
    valid_to_open = Column(Boolean, nullable=False, server_default=text("false"))
    status = Column(Text, nullable=False, server_default=text("'active'"))
    authorization_version = Column(BigInteger, nullable=False, server_default=text("1"))
    granted_by = Column(UUID(as_uuid=True), ForeignKey("gov.actor.id"), nullable=False)
    decision_id = Column(UUID(as_uuid=True), ForeignKey("gov.editorial_decision.id"), nullable=False)
    revoked_at = Column(TS)
    revoked_by = Column(UUID(as_uuid=True), ForeignKey("gov.actor.id"))
    revoke_reason = Column(Text)
    recorded_at = Column(TS, nullable=False, server_default=text("clock_timestamp()"))


class AccessAudit(Base):
    __tablename__ = "access_audit"
    __table_args__: ClassVar[dict] = {"schema": "gov"}
    id = Column(BigInteger, primary_key=True, autoincrement=True)
    actor_id = Column(UUID(as_uuid=True))
    operation = Column(Text)
    organization_id = Column(UUID(as_uuid=True))
    module = Column(Text)
    object_ref = Column(Text)
    allowed = Column(Boolean, nullable=False)
    reason = Column(Text)
    at = Column(TS, nullable=False, server_default=text("clock_timestamp()"))


class Identity(Base):
    __tablename__ = "identity"
    __table_args__: ClassVar[dict] = {"schema": "idn"}
    entity_kind = Column(Text, primary_key=True)
    entity_id = Column(UUID(as_uuid=True), primary_key=True)
    status = Column(Text, nullable=False, server_default=text("'active'"))
    merged_into_kind = Column(Text)
    merged_into_id = Column(UUID(as_uuid=True))
    created_at = Column(TS, nullable=False, server_default=text("clock_timestamp()"))


class IdempotencyRecord(Base):
    __tablename__ = "idempotency_record"
    __table_args__: ClassVar[dict] = {"schema": "ing"}
    scope = Column(Text, primary_key=True)
    idempotency_key = Column(Text, primary_key=True)
    capture_tx = Column(Text)
    effect_refs = Column(JSONB)
    payload_digest = Column(CHAR(64), nullable=False)
    state = Column(Text, nullable=False)
    result_ref = Column(Text)
    result_json = Column(JSONB)
    created_at = Column(TS, nullable=False, server_default=text("clock_timestamp()"))
    completed_at = Column(TS)


class Source(Base):
    __tablename__ = "source"
    __table_args__: ClassVar[dict] = {"schema": "prv"}
    id = Column(UUID(as_uuid=True), primary_key=True, server_default=text("gen_random_uuid()"))
    source_key = Column(Text, nullable=False, unique=True)
    name = Column(Text, nullable=False)
    source_type = Column(Text, nullable=False)
    publisher_kind = Column(Text, nullable=False, server_default=text("'unknown'"))
    publisher_id = Column(UUID(as_uuid=True))
    authority_level = Column(Text, nullable=False)
    status = Column(Text, nullable=False, server_default=text("'active'"))
    organization_id = Column(UUID(as_uuid=True))
    recorded_at = Column(TS, nullable=False, server_default=text("clock_timestamp()"))


class SourceArtifact(Base):
    __tablename__ = "source_artifact"
    __table_args__: ClassVar[dict] = {"schema": "prv"}
    id = Column(UUID(as_uuid=True), primary_key=True, server_default=text("gen_random_uuid()"))
    source_id = Column(UUID(as_uuid=True), ForeignKey("prv.source.id"), nullable=False)
    requested_url = Column(Text)
    final_url = Column(Text)
    fetched_at = Column(TS, nullable=False)
    content_type = Column(Text)
    payload = Column(LargeBinary)
    sha256 = Column(
        CHAR(64),
        Computed("CASE WHEN payload IS NULL THEN NULL::text ELSE encode(sha256(payload), 'hex'::text) END", persisted=True),
    )
    byte_size = Column(
        Integer,
        Computed("CASE WHEN payload IS NULL THEN NULL::integer ELSE octet_length(payload) END", persisted=True),
    )
    http_status = Column(Integer)
    storage_status = Column(Text, nullable=False)
    artifact_kind = Column(Text)
    organization_id = Column(UUID(as_uuid=True))
    recorded_at = Column(TS, nullable=False, server_default=text("clock_timestamp()"))


class Document(Base):
    __tablename__ = "document"
    __table_args__: ClassVar[dict] = {"schema": "prv"}
    id = Column(UUID(as_uuid=True), primary_key=True, server_default=text("gen_random_uuid()"))
    issuer_kind = Column(Text, nullable=False)
    issuer_id = Column(UUID(as_uuid=True))
    title = Column(Text, nullable=False)
    document_number = Column(Text)
    series = Column(Text)
    document_type = Column(Text, nullable=False)
    language = Column(Text)
    status = Column(Text, nullable=False, server_default=text("'active'"))
    valid_from = Column(Date)
    valid_to = Column(Date)
    valid_from_open = Column(Boolean, nullable=False, server_default=text("false"))
    valid_to_open = Column(Boolean, nullable=False, server_default=text("false"))
    organization_id = Column(UUID(as_uuid=True))
    recorded_at = Column(TS, nullable=False, server_default=text("clock_timestamp()"))


class DocumentEdition(Base):
    __tablename__ = "document_edition"
    __table_args__: ClassVar[dict] = {"schema": "prv"}
    id = Column(UUID(as_uuid=True), primary_key=True, server_default=text("gen_random_uuid()"))
    document_id = Column(UUID(as_uuid=True), ForeignKey("prv.document.id"), nullable=False)
    edition_label = Column(Text)
    approval_date = Column(Date)
    publication_date = Column(Date)
    status = Column(Text, nullable=False, server_default=text("'active'"))
    content_digest = Column(CHAR(64))
    supersedes_id = Column(UUID(as_uuid=True), ForeignKey("prv.document_edition.id"))
    replaced_by_id = Column(UUID(as_uuid=True), ForeignKey("prv.document_edition.id"))
    valid_from = Column(Date)
    valid_to = Column(Date)
    valid_from_open = Column(Boolean, nullable=False, server_default=text("false"))
    valid_to_open = Column(Boolean, nullable=False, server_default=text("false"))
    organization_id = Column(UUID(as_uuid=True))
    recorded_at = Column(TS, nullable=False, server_default=text("clock_timestamp()"))


class EditionArtifact(Base):
    __tablename__ = "edition_artifact"
    __table_args__: ClassVar[dict] = {"schema": "prv"}
    edition_id = Column(UUID(as_uuid=True), ForeignKey("prv.document_edition.id"), primary_key=True)
    artifact_id = Column(UUID(as_uuid=True), ForeignKey("prv.source_artifact.id"), primary_key=True)
    role = Column(Text, primary_key=True, server_default=text("'source_copy'"))


class DocumentFragment(Base):
    __tablename__ = "document_fragment"
    __table_args__: ClassVar[dict] = {"schema": "prv"}
    id = Column(UUID(as_uuid=True), primary_key=True, server_default=text("gen_random_uuid()"))
    edition_id = Column(UUID(as_uuid=True), ForeignKey("prv.document_edition.id"), nullable=False)
    artifact_id = Column(UUID(as_uuid=True), ForeignKey("prv.source_artifact.id"))
    locator_type = Column(Text, nullable=False)
    locator_value = Column(Text, nullable=False)
    quoted_text = Column(Text)
    fragment_digest = Column(CHAR(64))
    availability_status = Column(Text, nullable=False)
    organization_id = Column(UUID(as_uuid=True))
    recorded_at = Column(TS, nullable=False, server_default=text("clock_timestamp()"))


class Predicate(Base):
    __tablename__ = "predicate"
    __table_args__: ClassVar[dict] = {"schema": "prv"}
    code = Column(Text, primary_key=True)
    value_type = Column(Text, nullable=False)
    applicable_kinds = Column(ARRAY(Text), nullable=False)
    field_key = Column(Text)
    description = Column(Text, nullable=False, server_default=text("''"))


class Observation(Base):
    __tablename__ = "observation"
    __table_args__: ClassVar[dict] = {"schema": "prv"}
    id = Column(UUID(as_uuid=True), primary_key=True, server_default=text("gen_random_uuid()"))
    artifact_id = Column(UUID(as_uuid=True), ForeignKey("prv.source_artifact.id"), nullable=False)
    fragment_id = Column(UUID(as_uuid=True), ForeignKey("prv.document_fragment.id"))
    dataset_name = Column(Text, nullable=False)
    extraction_method = Column(Text, nullable=False)
    observed_at = Column(TS, nullable=False)
    raw_value = Column(Text)
    raw_value_digest = Column(CHAR(64))
    extraction_status = Column(Text, nullable=False)
    epistemic_status = Column(Text, nullable=False, server_default=text("'known'"))
    adapter_version = Column(Text)
    organization_id = Column(UUID(as_uuid=True))
    recorded_at = Column(TS, nullable=False, server_default=text("clock_timestamp()"))


class Claim(Base):
    __tablename__ = "claim"
    __table_args__ = (
        ForeignKeyConstraint(["subject_kind", "subject_id"], ["idn.identity.entity_kind", "idn.identity.entity_id"]),
        {"schema": "prv"},
    )
    id = Column(UUID(as_uuid=True), primary_key=True, server_default=text("gen_random_uuid()"))
    subject_kind = Column(Text, nullable=False)
    subject_id = Column(UUID(as_uuid=True), nullable=False)
    predicate = Column(Text, ForeignKey("prv.predicate.code"), nullable=False)
    value_text = Column(Text)
    value_number = Column(Numeric)
    value_boolean = Column(Boolean)
    value_date = Column(Date)
    value_json = Column(JSONB)
    epistemic_status = Column(Text, nullable=False, server_default=text("'known'"))
    claim_status = Column(Text, nullable=False, server_default=text("'candidate'"))
    observation_id = Column(UUID(as_uuid=True), ForeignKey("prv.observation.id"))
    version = Column(Text, nullable=False)
    valid_from = Column(Date)
    valid_to = Column(Date)
    valid_from_open = Column(Boolean, nullable=False, server_default=text("false"))
    valid_to_open = Column(Boolean, nullable=False, server_default=text("false"))
    asserted_at = Column(TS)
    organization_id = Column(UUID(as_uuid=True))
    recorded_at = Column(TS, nullable=False, server_default=text("clock_timestamp()"))
    supersedes_id = Column(UUID(as_uuid=True), ForeignKey("prv.claim.id"))
    retracted_at = Column(TS)


class ClaimScope(Base):
    __tablename__ = "claim_scope"
    __table_args__: ClassVar[dict] = {"schema": "prv"}
    id = Column(BigInteger, primary_key=True, autoincrement=True)
    claim_id = Column(UUID(as_uuid=True), ForeignKey("prv.claim.id"), nullable=False)
    scope_kind = Column(Text, nullable=False)
    scope_id = Column(UUID(as_uuid=True))


class EvidenceLink(Base):
    __tablename__ = "evidence_link"
    __table_args__: ClassVar[dict] = {"schema": "prv"}
    id = Column(UUID(as_uuid=True), primary_key=True, server_default=text("gen_random_uuid()"))
    claim_id = Column(UUID(as_uuid=True), ForeignKey("prv.claim.id"), nullable=False)
    observation_id = Column(UUID(as_uuid=True), ForeignKey("prv.observation.id"))
    fragment_id = Column(UUID(as_uuid=True), ForeignKey("prv.document_fragment.id"))
    evidence_role = Column(Text, nullable=False)
    strength = Column(Text)
    quoted_text = Column(Text)
    availability_status = Column(Text, nullable=False)
    organization_id = Column(UUID(as_uuid=True))
    recorded_at = Column(TS, nullable=False, server_default=text("clock_timestamp()"))


class IngestionRun(Base):
    __tablename__ = "ingestion_run"
    __table_args__: ClassVar[dict] = {"schema": "ing"}
    id = Column(UUID(as_uuid=True), primary_key=True, server_default=text("gen_random_uuid()"))
    run_key = Column(Text, nullable=False)
    organization_id = Column(UUID(as_uuid=True), nullable=False)
    source_revision = Column(Text)
    input_artifacts = Column(ARRAY(UUID(as_uuid=True)))
    intake_version = Column(BigInteger)
    payload_digest = Column(CHAR(64), nullable=False)
    status = Column(Text, nullable=False)
    counts = Column(JSONB)
    errors = Column(ARRAY(Text))
    result = Column(JSONB)
    started_at = Column(TS, nullable=False, server_default=text("clock_timestamp()"))
    finished_at = Column(TS)


class QuarantineItem(Base):
    __tablename__ = "quarantine_item"
    __table_args__: ClassVar[dict] = {"schema": "ing"}
    id = Column(UUID(as_uuid=True), primary_key=True, server_default=text("gen_random_uuid()"))
    run_id = Column(UUID(as_uuid=True), ForeignKey("ing.ingestion_run.id"), nullable=False)
    family = Column(Text, nullable=False)
    source_line = Column(Integer, nullable=False)
    external_key = Column(Text)
    reason = Column(Text, nullable=False)
    raw_payload = Column(JSONB, nullable=False)
    observation_id = Column(UUID(as_uuid=True), ForeignKey("prv.observation.id"))
    status = Column(Text, nullable=False, server_default=text("'open'"))
    resolution = Column(Text)
    recorded_at = Column(TS, nullable=False, server_default=text("clock_timestamp()"))
    resolved_at = Column(TS)
