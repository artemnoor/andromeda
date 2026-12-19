"""Run attribution. SQL migrations own triggers, checks and access grants."""

from sqlalchemy import Column, ForeignKey, Index, Integer, Text, text
from sqlalchemy.dialects.postgresql import JSONB, UUID

from .base import Base
from .foundation import IngestionRun

IngestionRun.effect_contract = Column(Text, server_default=text("'effects-v1'"))
IngestionRun.effect_worker = Column(Text)
IngestionRun.effect_backend = Column(Integer)


class RunCommand(Base):
    __tablename__ = "run_command"
    __table_args__ = (Index("run_command_run_idx", "run_id"), {"schema": "ing"})
    transaction_id = Column(Text, primary_key=True)
    run_id = Column(
        UUID(as_uuid=True), ForeignKey("ing.ingestion_run.id"), nullable=False
    )
    actor_id = Column(UUID(as_uuid=True), ForeignKey("gov.actor.id"), nullable=False)
    operation = Column(Text, nullable=False)


class RunEffect(Base):
    __tablename__ = "run_effect"
    __table_args__ = (
        Index("run_effect_command_idx", "transaction_id"),
        {"schema": "ing"},
    )
    id = Column(
        UUID(as_uuid=True), primary_key=True, server_default=text("gen_random_uuid()")
    )
    transaction_id = Column(
        Text, ForeignKey("ing.run_command.transaction_id"), nullable=False
    )
    relation_name = Column(Text, nullable=False)
    action = Column(Text, nullable=False)
    row_key = Column(JSONB, nullable=False)
    row_digest = Column(Text, nullable=False)
    observation_id = Column(UUID(as_uuid=True), ForeignKey("prv.observation.id"))
    artifact_id = Column(UUID(as_uuid=True), ForeignKey("prv.source_artifact.id"))
