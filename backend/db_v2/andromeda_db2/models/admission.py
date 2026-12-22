"""Static mirror of the ADM tables for SQLAlchemy and Alembic drift checks."""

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
    Time,
    UniqueConstraint,
    text,
)
from sqlalchemy.dialects.postgresql import ARRAY, JSONB, UUID

from .base import Base


class AchievementRule(Base):
    __tablename__ = "achievement_rule"
    __table_args__ = (
        ForeignKeyConstraint(
            ["c", "pool"],
            ["adm.competition_pool.c", "adm.competition_pool.id"],
            name="achievement_rule_c_pool_fkey",
        ),
        PrimaryKeyConstraint("c", "pool", name="achievement_rule_pkey"),
        {"schema": "adm"},
    )
    c = Column(UUID, nullable=False)
    pool = Column(UUID, nullable=False)
    cap = Column(Integer, nullable=False)


class Ack(Base):
    __tablename__ = "ack"
    __table_args__ = (
        ForeignKeyConstraint(["code"], ["adm.notice.code"], name="ack_code_fkey"),
        PrimaryKeyConstraint("code", "recipient", name="ack_pkey"),
        ForeignKeyConstraint(["release"], ["pub.release.id"], name="ack_release_fkey"),
        {"schema": "adm"},
    )
    code = Column(Text, nullable=False)
    recipient = Column(UUID, nullable=False)
    digest = Column(Text, nullable=False)
    release = Column(UUID, nullable=False)


class AdmissionStatistic(Base):
    __tablename__ = "admission_statistic"
    __table_args__ = (
        ForeignKeyConstraint(
            ["c", "pool"],
            ["adm.competition_pool.c", "adm.competition_pool.id"],
            name="admission_statistic_c_pool_fkey",
        ),
        PrimaryKeyConstraint(
            "c", "pool", "year", "kind", "as_of", name="admission_statistic_pkey"
        ),
        {"schema": "adm"},
    )
    c = Column(UUID, nullable=False)
    pool = Column(UUID, nullable=False)
    year = Column(Integer, nullable=False)
    kind = Column(Text, nullable=False)
    as_of = Column(Date, nullable=False)
    score = Column(Numeric, nullable=True)
    admitted = Column(Integer, nullable=True)


class AllocationRelation(Base):
    __tablename__ = "allocation_relation"
    __table_args__ = (
        ForeignKeyConstraint(
            ["c", "a"],
            ["adm.seat_allocation.c", "adm.seat_allocation.id"],
            name="allocation_relation_c_a_fkey",
        ),
        ForeignKeyConstraint(
            ["c", "b"],
            ["adm.seat_allocation.c", "adm.seat_allocation.id"],
            name="allocation_relation_c_b_fkey",
        ),
        PrimaryKeyConstraint("c", "a", "b", name="allocation_relation_pkey"),
        {"schema": "adm"},
    )
    c = Column(UUID, nullable=False)
    a = Column(UUID, nullable=False)
    b = Column(UUID, nullable=False)
    kind = Column(Text, nullable=False)


class Application(Base):
    __tablename__ = "application"
    __table_args__ = (
        ForeignKeyConstraint(["c"], ["adm.campaign.id"], name="application_c_fkey"),
        PrimaryKeyConstraint("c", "event", name="application_pkey"),
        {"schema": "adm"},
    )
    c = Column(UUID, nullable=False)
    event = Column(UUID, nullable=False)
    person = Column(UUID, nullable=False)
    consent = Column(Boolean, nullable=False)
    merged = Column(Boolean, nullable=False)


class Assignment(Base):
    __tablename__ = "assignment"
    __table_args__ = (
        ForeignKeyConstraint(
            ["c", "cert"],
            ["adm.certificate.c", "adm.certificate.id"],
            name="assignment_c_cert_fkey",
        ),
        ForeignKeyConstraint(
            ["c", "fund"],
            ["adm.resource.c", "adm.resource.id"],
            name="assignment_c_fund_fkey",
        ),
        ForeignKeyConstraint(
            ["c", "pool", "basis"],
            [
                "adm.rule_exception.c",
                "adm.rule_exception.pool",
                "adm.rule_exception.basis",
            ],
            name="assignment_c_pool_basis_fkey",
        ),
        ForeignKeyConstraint(
            ["c", "right_id"],
            ["adm.resource.c", "adm.resource.id"],
            name="assignment_c_right_id_fkey",
        ),
        PrimaryKeyConstraint("c", "cert", "person", name="assignment_pkey"),
        {"schema": "adm"},
    )
    c = Column(UUID, nullable=False)
    cert = Column(UUID, nullable=False)
    person = Column(UUID, nullable=False)
    pool = Column(UUID, nullable=False)
    basis = Column(UUID, nullable=False)
    fund = Column(UUID, nullable=False)
    right_id = Column(UUID, nullable=True)


class Attestation(Base):
    __tablename__ = "attestation"
    __table_args__ = (
        ForeignKeyConstraint(
            ["c", "channel"],
            ["adm.seal.c", "adm.seal.channel"],
            name="attestation_c_channel_fkey",
        ),
        ForeignKeyConstraint(
            ["decision"],
            ["gov.editorial_decision.id"],
            name="attestation_decision_fkey",
        ),
        ForeignKeyConstraint(
            ["observation"], ["prv.observation.id"], name="attestation_observation_fkey"
        ),
        PrimaryKeyConstraint("c", "channel", name="attestation_pkey"),
        {"schema": "adm"},
    )
    c = Column(UUID, nullable=False)
    channel = Column(UUID, nullable=False)
    last_seq = Column(Integer, nullable=False)
    manifest = Column(Text, nullable=False)
    observation = Column(UUID, nullable=False)
    decision = Column(UUID, nullable=False)


class Binding(Base):
    __tablename__ = "binding"
    __table_args__ = (
        ForeignKeyConstraint(
            ["c", "channel"],
            ["adm.channel.c", "adm.channel.id"],
            name="binding_c_channel_fkey",
        ),
        ForeignKeyConstraint(
            ["c", "channel", "kind", "external_id", "predecessor"],
            [
                "adm.binding.c",
                "adm.binding.channel",
                "adm.binding.kind",
                "adm.binding.external_id",
                "adm.binding.version",
            ],
            name="binding_c_channel_kind_external_id_predecessor_fkey",
        ),
        ForeignKeyConstraint(
            ["decision"], ["gov.editorial_decision.id"], name="binding_decision_fkey"
        ),
        ForeignKeyConstraint(
            ["observation"], ["prv.observation.id"], name="binding_observation_fkey"
        ),
        PrimaryKeyConstraint(
            "c", "channel", "kind", "external_id", "version", name="binding_pkey"
        ),
        {"schema": "adm"},
    )
    c = Column(UUID, nullable=False)
    channel = Column(UUID, nullable=False)
    kind = Column(Text, nullable=False)
    external_id = Column(Text, nullable=False)
    version = Column(BigInteger, nullable=False)
    target = Column(UUID, nullable=False)
    valid_from = Column(DateTime(timezone=True), nullable=False)
    valid_to = Column(DateTime(timezone=True), nullable=False)
    predecessor = Column(BigInteger, nullable=True)
    observation = Column(UUID, nullable=False)
    decision = Column(UUID, nullable=False)
    recorded_at = Column(DateTime(timezone=True), nullable=False)


class Campaign(Base):
    __tablename__ = "campaign"
    __table_args__ = (
        ForeignKeyConstraint(
            ["academic_release"],
            ["pub.release.id"],
            name="campaign_academic_release_fkey",
        ),
        ForeignKeyConstraint(
            ["basis_release"], ["pub.release.id"], name="campaign_basis_release_fkey"
        ),
        ForeignKeyConstraint(
            ["created_by"], ["gov.actor.id"], name="campaign_created_by_fkey"
        ),
        ForeignKeyConstraint(
            ["decision"], ["gov.editorial_decision.id"], name="campaign_decision_fkey"
        ),
        ForeignKeyConstraint(
            ["level_code"],
            ["prg.education_level.code"],
            name="campaign_level_code_fkey",
        ),
        ForeignKeyConstraint(
            ["observation"], ["prv.observation.id"], name="campaign_observation_fkey"
        ),
        ForeignKeyConstraint(
            ["org"], ["core.organization.id"], name="campaign_org_fkey"
        ),
        PrimaryKeyConstraint("id", name="campaign_pkey"),
        Index("adm_campaign_owner", "org", "admission_year"),
        {"schema": "adm"},
    )
    id = Column(UUID, nullable=False)
    org = Column(UUID, nullable=False)
    admission_year = Column(Integer, nullable=False)
    level_code = Column(Text, nullable=False)
    title = Column(Text, nullable=False)
    intake = Column(Text, nullable=False)
    policy = Column(Text, nullable=False)
    observation = Column(UUID, nullable=False)
    decision = Column(UUID, nullable=False)
    basis_release = Column(UUID, nullable=False)
    basis_digest = Column(Text, nullable=False)
    academic_release = Column(UUID, nullable=True)
    created_by = Column(UUID, nullable=False)
    created_at = Column(DateTime(timezone=True), nullable=False)
    rev = Column(BigInteger, nullable=False)
    last_commit = Column(UUID, nullable=True)
    blocked = Column(Boolean, nullable=False)


class CampaignStage(Base):
    __tablename__ = "campaign_stage"
    __table_args__ = (
        UniqueConstraint("c", "action", name="campaign_stage_c_action_key"),
        ForeignKeyConstraint(["c"], ["adm.campaign.id"], name="campaign_stage_c_fkey"),
        PrimaryKeyConstraint("c", "id", name="campaign_stage_pkey"),
        {"schema": "adm"},
    )
    c = Column(UUID, nullable=False)
    id = Column(UUID, nullable=False)
    action = Column(Text, nullable=False)
    zone = Column(Text, nullable=False)
    local_day = Column(Date, nullable=False)
    local_time = Column(Time, nullable=True)
    inclusive = Column(Boolean, nullable=True)
    cutoff = Column(DateTime(timezone=True), nullable=True)


class Certificate(Base):
    __tablename__ = "certificate"
    __table_args__ = (
        ForeignKeyConstraint(
            ["actor"], ["gov.actor.id"], name="certificate_actor_fkey"
        ),
        ForeignKeyConstraint(["c"], ["adm.campaign.id"], name="certificate_c_fkey"),
        UniqueConstraint("c", "input_rev", name="certificate_c_input_rev_key"),
        ForeignKeyConstraint(
            ["c", "review"],
            ["adm.review.c", "adm.review.id"],
            name="certificate_c_review_fkey",
        ),
        PrimaryKeyConstraint("c", "id", name="certificate_pkey"),
        {"schema": "adm"},
    )
    c = Column(UUID, nullable=False)
    id = Column(UUID, nullable=False)
    input_rev = Column(BigInteger, nullable=False)
    actor = Column(UUID, nullable=False)
    snapshot = Column(JSONB, nullable=False)
    plan = Column(JSONB, nullable=False)
    objective = Column(ARRAY(BigInteger), nullable=False)
    algorithm = Column(Text, nullable=False)
    review = Column(UUID, nullable=True)
    issued_at = Column(DateTime(timezone=True), nullable=False)


class Channel(Base):
    __tablename__ = "channel"
    __table_args__ = (
        ForeignKeyConstraint(["c"], ["adm.campaign.id"], name="channel_c_fkey"),
        PrimaryKeyConstraint("c", "id", name="channel_pkey"),
        ForeignKeyConstraint(["sender"], ["gov.actor.id"], name="channel_sender_fkey"),
        {"schema": "adm"},
    )
    c = Column(UUID, nullable=False)
    id = Column(UUID, nullable=False)
    sender = Column(UUID, nullable=False)
    epoch = Column(UUID, nullable=False)


class CheckedPlan(Base):
    __tablename__ = "checked_plan"
    __table_args__ = (
        ForeignKeyConstraint(["c"], ["adm.campaign.id"], name="checked_plan_c_fkey"),
        PrimaryKeyConstraint("c", "stamp", "proposal_digest", name="checked_plan_pkey"),
        {"schema": "adm"},
    )
    c = Column(UUID, nullable=False)
    stamp = Column(Text, nullable=False)
    proposal_digest = Column(Text, nullable=False)
    verifier = Column(Text, nullable=False)
    conclusion = Column(JSONB, nullable=False)
    checked_at = Column(DateTime(timezone=True), nullable=False)


class CompetitionPool(Base):
    __tablename__ = "competition_pool"
    __table_args__ = (
        ForeignKeyConstraint(
            ["c", "fund"],
            ["adm.resource.c", "adm.resource.id"],
            name="competition_pool_c_fund_fkey",
        ),
        PrimaryKeyConstraint("c", "id", name="competition_pool_pkey"),
        {"schema": "adm"},
    )
    c = Column(UUID, nullable=False)
    id = Column(UUID, nullable=False)
    fund = Column(UUID, nullable=False)
    label = Column(Text, nullable=False)
    funding = Column(Text, nullable=False)
    scope_id = Column(UUID, nullable=False)
    cap = Column(Integer, nullable=False)


class CompletenessProof(Base):
    __tablename__ = "completeness_proof"
    __table_args__ = (
        ForeignKeyConstraint(
            ["c"], ["adm.campaign.id"], name="completeness_proof_c_fkey"
        ),
        PrimaryKeyConstraint("c", "task", name="completeness_proof_pkey"),
        {"schema": "adm"},
    )
    c = Column(UUID, nullable=False)
    task = Column(Text, nullable=False)
    corpus = Column(Text, nullable=False)
    reviewed_at = Column(DateTime(timezone=True), nullable=False)
    expires = Column(DateTime(timezone=True), nullable=False)


class Delivery(Base):
    __tablename__ = "delivery"
    __table_args__ = (
        UniqueConstraint(
            "c",
            "channel",
            "external_application",
            "local_version",
            name="delivery_c_channel_external_application_local_version_key",
        ),
        ForeignKeyConstraint(
            ["c", "channel"],
            ["adm.attestation.c", "adm.attestation.channel"],
            name="delivery_c_channel_fkey",
        ),
        ForeignKeyConstraint(
            ["c", "channel", "seq"],
            ["adm.packet.c", "adm.packet.channel", "adm.packet.seq"],
            name="delivery_c_channel_seq_fkey",
        ),
        PrimaryKeyConstraint("c", "channel", "seq", name="delivery_pkey"),
        {"schema": "adm"},
    )
    c = Column(UUID, nullable=False)
    channel = Column(UUID, nullable=False)
    seq = Column(Integer, nullable=False)
    external_application = Column(Text, nullable=False)
    external_event = Column(Text, nullable=False)
    local_version = Column(Text, nullable=False)
    delivered_at = Column(DateTime(timezone=True), nullable=False)


class Entitlement(Base):
    __tablename__ = "entitlement"
    __table_args__ = (
        ForeignKeyConstraint(
            ["c", "pool", "basis"],
            [
                "adm.rule_exception.c",
                "adm.rule_exception.pool",
                "adm.rule_exception.basis",
            ],
            name="entitlement_c_pool_basis_fkey",
        ),
        ForeignKeyConstraint(
            ["c", "right_id"],
            ["adm.resource.c", "adm.resource.id"],
            name="entitlement_c_right_id_fkey",
        ),
        ForeignKeyConstraint(
            ["decision"],
            ["gov.editorial_decision.id"],
            name="entitlement_decision_fkey",
        ),
        ForeignKeyConstraint(
            ["observation"], ["prv.observation.id"], name="entitlement_observation_fkey"
        ),
        PrimaryKeyConstraint("c", "right_id", "pool", "basis", name="entitlement_pkey"),
        {"schema": "adm"},
    )
    c = Column(UUID, nullable=False)
    right_id = Column(UUID, nullable=False)
    pool = Column(UUID, nullable=False)
    basis = Column(UUID, nullable=False)
    effect = Column(Text, nullable=False)
    slot = Column(Integer, nullable=True)
    points = Column(Integer, nullable=True)
    valid_from = Column(DateTime(timezone=True), nullable=False)
    valid_to = Column(DateTime(timezone=True), nullable=False)
    observation = Column(UUID, nullable=False)
    decision = Column(UUID, nullable=False)


class EntranceExam(Base):
    __tablename__ = "entrance_exam"
    __table_args__ = (
        ForeignKeyConstraint(["c"], ["adm.campaign.id"], name="entrance_exam_c_fkey"),
        UniqueConstraint(
            "c", "subject", "channel", name="entrance_exam_c_subject_channel_key"
        ),
        PrimaryKeyConstraint("c", "id", name="entrance_exam_pkey"),
        {"schema": "adm"},
    )
    c = Column(UUID, nullable=False)
    id = Column(UUID, nullable=False)
    subject = Column(Text, nullable=False)
    channel = Column(Text, nullable=False)


class Incident(Base):
    __tablename__ = "incident"
    __table_args__ = (
        ForeignKeyConstraint(
            ["c", "channel"],
            ["adm.channel.c", "adm.channel.id"],
            name="incident_c_channel_fkey",
        ),
        ForeignKeyConstraint(
            ["observation"], ["prv.observation.id"], name="incident_observation_fkey"
        ),
        PrimaryKeyConstraint("c", "version", name="incident_pkey"),
        ForeignKeyConstraint(["sender"], ["gov.actor.id"], name="incident_sender_fkey"),
        {"schema": "adm"},
    )
    c = Column(UUID, nullable=False)
    channel = Column(UUID, nullable=True)
    version = Column(BigInteger, nullable=False)
    observation = Column(UUID, nullable=False)
    sender = Column(UUID, nullable=False)
    received_at = Column(DateTime(timezone=True), nullable=False)


class JointPart(Base):
    __tablename__ = "joint_part"
    __table_args__ = (
        UniqueConstraint("batch", "c", name="joint_part_batch_c_key"),
        ForeignKeyConstraint(
            ["c", "cert"],
            ["adm.certificate.c", "adm.certificate.id"],
            name="joint_part_c_cert_fkey",
        ),
        PrimaryKeyConstraint("c", "cert", name="joint_part_pkey"),
        {"schema": "adm"},
    )
    c = Column(UUID, nullable=False)
    cert = Column(UUID, nullable=False)
    batch = Column(UUID, nullable=False)
    group_id = Column(UUID, nullable=False)
    parts = Column(Integer, nullable=False)


class Mandate(Base):
    __tablename__ = "mandate"
    __table_args__ = (
        ForeignKeyConstraint(["c"], ["adm.campaign.id"], name="mandate_c_fkey"),
        ForeignKeyConstraint(
            ["decision"], ["gov.editorial_decision.id"], name="mandate_decision_fkey"
        ),
        ForeignKeyConstraint(
            ["observation"], ["prv.observation.id"], name="mandate_observation_fkey"
        ),
        PrimaryKeyConstraint("c", name="mandate_pkey"),
        {"schema": "adm"},
    )
    c = Column(UUID, nullable=False)
    group_id = Column(UUID, nullable=False)
    members = Column(ARRAY(UUID), nullable=False)
    agreement = Column(Text, nullable=False)
    threshold = Column(Integer, nullable=False)
    valid_until = Column(DateTime(timezone=True), nullable=False)
    corpus = Column(Text, nullable=False)
    observation = Column(UUID, nullable=False)
    decision = Column(UUID, nullable=False)


class Movement(Base):
    __tablename__ = "movement"
    __table_args__ = (
        ForeignKeyConstraint(
            ["c", "resource"],
            ["adm.resource.c", "adm.resource.id"],
            name="movement_c_resource_fkey",
        ),
        PrimaryKeyConstraint("c", "resource", "epoch", name="movement_pkey"),
        {"schema": "adm"},
    )
    c = Column(UUID, nullable=False)
    resource = Column(UUID, nullable=False)
    epoch = Column(BigInteger, nullable=False)
    delta = Column(Integer, nullable=False)
    capacity_delta = Column(Integer, nullable=False)
    command_key = Column(Text, nullable=False)
    person = Column(UUID, nullable=True)


class Notice(Base):
    __tablename__ = "notice"
    __table_args__ = (
        UniqueConstraint("c", "pool", "code", name="notice_c_pool_code_key"),
        ForeignKeyConstraint(
            ["c", "pool"],
            ["adm.competition_pool.c", "adm.competition_pool.id"],
            name="notice_c_pool_fkey",
        ),
        ForeignKeyConstraint(
            ["c", "pool", "parent"],
            ["adm.notice.c", "adm.notice.pool", "adm.notice.code"],
            name="notice_c_pool_parent_fkey",
        ),
        UniqueConstraint("code", name="notice_code_key"),
        PrimaryKeyConstraint("c", "pool", "rev", name="notice_pkey"),
        {"schema": "adm"},
    )
    c = Column(UUID, nullable=False)
    pool = Column(UUID, nullable=False)
    rev = Column(BigInteger, nullable=False)
    code = Column(Text, nullable=False)
    parent = Column(Text, nullable=True)
    operation = Column(Text, nullable=False)
    seats = Column(Integer, nullable=False)


class Offering(Base):
    __tablename__ = "offering"
    __table_args__ = (
        ForeignKeyConstraint(["c"], ["adm.campaign.id"], name="offering_c_fkey"),
        ForeignKeyConstraint(
            ["direction"],
            ["prg.direction_version.version_id"],
            name="offering_direction_fkey",
        ),
        ForeignKeyConstraint(
            ["implementation"],
            ["prg.implementation_version.version_id"],
            name="offering_implementation_fkey",
        ),
        PrimaryKeyConstraint("c", "id", name="offering_pkey"),
        ForeignKeyConstraint(
            ["study_form"], ["prg.study_form.code"], name="offering_study_form_fkey"
        ),
        {"schema": "adm"},
    )
    c = Column(UUID, nullable=False)
    id = Column(UUID, nullable=False)
    scope_id = Column(UUID, nullable=False)
    implementation = Column(UUID, nullable=False)
    direction = Column(UUID, nullable=False)
    study_form = Column(Text, nullable=False)


class OfferingPoolParticipation(Base):
    __tablename__ = "offering_pool_participation"
    __table_args__ = (
        ForeignKeyConstraint(
            ["c", "offering"],
            ["adm.offering.c", "adm.offering.id"],
            name="offering_pool_participation_c_offering_fkey",
        ),
        ForeignKeyConstraint(
            ["c", "pool"],
            ["adm.competition_pool.c", "adm.competition_pool.id"],
            name="offering_pool_participation_c_pool_fkey",
        ),
        PrimaryKeyConstraint(
            "c", "offering", "pool", name="offering_pool_participation_pkey"
        ),
        {"schema": "adm"},
    )
    c = Column(UUID, nullable=False)
    offering = Column(UUID, nullable=False)
    pool = Column(UUID, nullable=False)


class OrderEntry(Base):
    __tablename__ = "order_entry"
    __table_args__ = (
        ForeignKeyConstraint(
            ["c", "cert", "person"],
            ["adm.assignment.c", "adm.assignment.cert", "adm.assignment.person"],
            name="order_entry_c_cert_person_fkey",
        ),
        ForeignKeyConstraint(
            ["decision"],
            ["gov.editorial_decision.id"],
            name="order_entry_decision_fkey",
        ),
        ForeignKeyConstraint(
            ["document"], ["prv.observation.id"], name="order_entry_document_fkey"
        ),
        PrimaryKeyConstraint("c", "cert", "person", "version", name="order_entry_pkey"),
        {"schema": "adm"},
    )
    c = Column(UUID, nullable=False)
    cert = Column(UUID, nullable=False)
    person = Column(UUID, nullable=False)
    version = Column(BigInteger, nullable=False)
    outcome = Column(Text, nullable=False)
    document = Column(UUID, nullable=False)
    decision = Column(UUID, nullable=False)


class Packet(Base):
    __tablename__ = "packet"
    __table_args__ = (
        ForeignKeyConstraint(
            ["c", "channel"],
            ["adm.channel.c", "adm.channel.id"],
            name="packet_c_channel_fkey",
        ),
        ForeignKeyConstraint(
            ["observation"], ["prv.observation.id"], name="packet_observation_fkey"
        ),
        PrimaryKeyConstraint("c", "channel", "seq", name="packet_pkey"),
        Index("adm_packet_event", "c", "event"),
        {"schema": "adm"},
    )
    c = Column(UUID, nullable=False)
    channel = Column(UUID, nullable=False)
    seq = Column(Integer, nullable=False)
    event = Column(UUID, nullable=False)
    person = Column(UUID, nullable=False)
    occurred_at = Column(DateTime(timezone=True), nullable=False)
    received_at = Column(DateTime(timezone=True), nullable=False)
    parents = Column(ARRAY(UUID), nullable=False)
    digest = Column(Text, nullable=False)
    observation = Column(UUID, nullable=False)


class Preference(Base):
    __tablename__ = "preference"
    __table_args__ = (
        ForeignKeyConstraint(
            ["c", "event"],
            ["adm.application.c", "adm.application.event"],
            name="preference_c_event_fkey",
        ),
        ForeignKeyConstraint(
            ["c", "pool", "basis"],
            [
                "adm.rule_exception.c",
                "adm.rule_exception.pool",
                "adm.rule_exception.basis",
            ],
            name="preference_c_pool_basis_fkey",
        ),
        ForeignKeyConstraint(
            ["c", "right_id"],
            ["adm.resource.c", "adm.resource.id"],
            name="preference_c_right_id_fkey",
        ),
        PrimaryKeyConstraint("c", "event", "pool", "basis", name="preference_pkey"),
        {"schema": "adm"},
    )
    c = Column(UUID, nullable=False)
    event = Column(UUID, nullable=False)
    pool = Column(UUID, nullable=False)
    basis = Column(UUID, nullable=False)
    priority = Column(Integer, nullable=False)
    bonus = Column(Integer, nullable=False)
    right_id = Column(UUID, nullable=True)


class Quota(Base):
    __tablename__ = "quota"
    __table_args__ = (
        ForeignKeyConstraint(["c"], ["adm.campaign.id"], name="quota_c_fkey"),
        PrimaryKeyConstraint("c", "id", name="quota_pkey"),
        {"schema": "adm"},
    )
    c = Column(UUID, nullable=False)
    id = Column(UUID, nullable=False)
    lo = Column(Integer, nullable=False)
    hi = Column(Integer, nullable=False)


class QuotaMember(Base):
    __tablename__ = "quota_member"
    __table_args__ = (
        ForeignKeyConstraint(
            ["c", "pool", "basis"],
            [
                "adm.rule_exception.c",
                "adm.rule_exception.pool",
                "adm.rule_exception.basis",
            ],
            name="quota_member_c_pool_basis_fkey",
        ),
        ForeignKeyConstraint(
            ["c", "quota"],
            ["adm.quota.c", "adm.quota.id"],
            name="quota_member_c_quota_fkey",
        ),
        PrimaryKeyConstraint("c", "quota", "pool", "basis", name="quota_member_pkey"),
        {"schema": "adm"},
    )
    c = Column(UUID, nullable=False)
    quota = Column(UUID, nullable=False)
    pool = Column(UUID, nullable=False)
    basis = Column(UUID, nullable=False)


class Receipt(Base):
    __tablename__ = "receipt"
    __table_args__ = (
        ForeignKeyConstraint(["actor"], ["gov.actor.id"], name="receipt_actor_fkey"),
        ForeignKeyConstraint(["c"], ["adm.campaign.id"], name="receipt_c_fkey"),
        ForeignKeyConstraint(
            ["org"], ["core.organization.id"], name="receipt_org_fkey"
        ),
        PrimaryKeyConstraint("org", "actor", "op", "command_key", name="receipt_pkey"),
        {"schema": "adm"},
    )
    org = Column(UUID, nullable=False)
    actor = Column(UUID, nullable=False)
    op = Column(Text, nullable=False)
    command_key = Column(Text, nullable=False)
    c = Column(UUID, nullable=False)
    digest = Column(Text, nullable=False)
    result = Column(JSONB, nullable=False)
    recorded_at = Column(DateTime(timezone=True), nullable=False)


class Refund(Base):
    __tablename__ = "refund"
    __table_args__ = (
        ForeignKeyConstraint(
            ["c", "cert", "person"],
            ["adm.assignment.c", "adm.assignment.cert", "adm.assignment.person"],
            name="refund_c_cert_person_fkey",
        ),
        ForeignKeyConstraint(
            ["decision"], ["gov.editorial_decision.id"], name="refund_decision_fkey"
        ),
        PrimaryKeyConstraint("c", "cert", "person", name="refund_pkey"),
        {"schema": "adm"},
    )
    c = Column(UUID, nullable=False)
    cert = Column(UUID, nullable=False)
    person = Column(UUID, nullable=False)
    reason = Column(Text, nullable=False)
    decision = Column(UUID, nullable=False)


class RequirementFact(Base):
    __tablename__ = "requirement_fact"
    __table_args__ = (
        ForeignKeyConstraint(
            ["c", "event"],
            ["adm.application.c", "adm.application.event"],
            name="requirement_fact_c_event_fkey",
        ),
        ForeignKeyConstraint(
            ["c", "exam"],
            ["adm.entrance_exam.c", "adm.entrance_exam.id"],
            name="requirement_fact_c_exam_fkey",
        ),
        PrimaryKeyConstraint("c", "event", "exam", name="requirement_fact_pkey"),
        {"schema": "adm"},
    )
    c = Column(UUID, nullable=False)
    event = Column(UUID, nullable=False)
    exam = Column(UUID, nullable=False)
    score = Column(Integer, nullable=True)
    state = Column(Text, nullable=False)


class RequirementNode(Base):
    __tablename__ = "requirement_node"
    __table_args__ = (
        ForeignKeyConstraint(
            ["c", "exam"],
            ["adm.entrance_exam.c", "adm.entrance_exam.id"],
            name="requirement_node_c_exam_fkey",
        ),
        UniqueConstraint("c", "pool", "exam", name="requirement_node_c_pool_exam_key"),
        ForeignKeyConstraint(
            ["c", "pool"],
            ["adm.requirement_rule_set.c", "adm.requirement_rule_set.pool"],
            name="requirement_node_c_pool_fkey",
        ),
        PrimaryKeyConstraint("c", "pool", "slot", "exam", name="requirement_node_pkey"),
        {"schema": "adm"},
    )
    c = Column(UUID, nullable=False)
    pool = Column(UUID, nullable=False)
    slot = Column(Integer, nullable=False)
    exam = Column(UUID, nullable=False)
    minimum = Column(Integer, nullable=False)
    priority = Column(Integer, nullable=False)


class RequirementRuleSet(Base):
    __tablename__ = "requirement_rule_set"
    __table_args__ = (
        ForeignKeyConstraint(
            ["c", "pool"],
            ["adm.competition_pool.c", "adm.competition_pool.id"],
            name="requirement_rule_set_c_pool_fkey",
        ),
        PrimaryKeyConstraint("c", "pool", name="requirement_rule_set_pkey"),
        {"schema": "adm"},
    )
    c = Column(UUID, nullable=False)
    pool = Column(UUID, nullable=False)
    route = Column(UUID, nullable=False)


class Resource(Base):
    __tablename__ = "resource"
    __table_args__ = (
        ForeignKeyConstraint(["c"], ["adm.campaign.id"], name="resource_c_fkey"),
        UniqueConstraint("id", name="resource_id_key"),
        PrimaryKeyConstraint("c", "id", name="resource_pkey"),
        {"schema": "adm"},
    )
    c = Column(UUID, nullable=False)
    id = Column(UUID, nullable=False)
    kind = Column(Text, nullable=False)
    holder = Column(UUID, nullable=True)
    reusable = Column(Boolean, nullable=False)
    capacity = Column(Integer, nullable=False)
    used = Column(Integer, nullable=False)
    epoch = Column(BigInteger, nullable=False)


class Review(Base):
    __tablename__ = "review"
    __table_args__ = (
        ForeignKeyConstraint(["c"], ["adm.campaign.id"], name="review_c_fkey"),
        ForeignKeyConstraint(
            ["decision"], ["gov.editorial_decision.id"], name="review_decision_fkey"
        ),
        PrimaryKeyConstraint("c", "id", name="review_pkey"),
        Index(
            "adm_pending", "c", unique=True, postgresql_where=text("state='prepared'")
        ),
        {"schema": "adm"},
    )
    c = Column(UUID, nullable=False)
    id = Column(UUID, nullable=False)
    base_rev = Column(BigInteger, nullable=False)
    state = Column(Text, nullable=False)
    decision = Column(UUID, nullable=False)


class RuleException(Base):
    __tablename__ = "rule_exception"
    __table_args__ = (
        ForeignKeyConstraint(
            ["c", "pool"],
            ["adm.competition_pool.c", "adm.competition_pool.id"],
            name="rule_exception_c_pool_fkey",
        ),
        PrimaryKeyConstraint("c", "pool", "basis", name="rule_exception_pkey"),
        {"schema": "adm"},
    )
    c = Column(UUID, nullable=False)
    pool = Column(UUID, nullable=False)
    basis = Column(UUID, nullable=False)
    effect = Column(Text, nullable=False)
    cap = Column(Integer, nullable=False)


class Seal(Base):
    __tablename__ = "seal"
    __table_args__ = (
        ForeignKeyConstraint(
            ["c", "channel"],
            ["adm.channel.c", "adm.channel.id"],
            name="seal_c_channel_fkey",
        ),
        ForeignKeyConstraint(
            ["decision"], ["gov.editorial_decision.id"], name="seal_decision_fkey"
        ),
        PrimaryKeyConstraint("c", "channel", name="seal_pkey"),
        {"schema": "adm"},
    )
    c = Column(UUID, nullable=False)
    channel = Column(UUID, nullable=False)
    last_seq = Column(Integer, nullable=False)
    decision = Column(UUID, nullable=False)


class SeatAllocation(Base):
    __tablename__ = "seat_allocation"
    __table_args__ = (
        ForeignKeyConstraint(
            ["c", "fund"],
            ["adm.resource.c", "adm.resource.id"],
            name="seat_allocation_c_fund_fkey",
        ),
        PrimaryKeyConstraint("c", "id", name="seat_allocation_pkey"),
        {"schema": "adm"},
    )
    c = Column(UUID, nullable=False)
    id = Column(UUID, nullable=False)
    fund = Column(UUID, nullable=False)
    quantity = Column(Integer, nullable=True)
    state = Column(Text, nullable=False)
    semantics = Column(Text, nullable=False)
    locator = Column(Text, nullable=False)


class TuitionStatement(Base):
    __tablename__ = "tuition_statement"
    __table_args__ = (
        ForeignKeyConstraint(
            ["c", "pool"],
            ["adm.competition_pool.c", "adm.competition_pool.id"],
            name="tuition_statement_c_pool_fkey",
        ),
        PrimaryKeyConstraint("c", "pool", "period", name="tuition_statement_pkey"),
        {"schema": "adm"},
    )
    c = Column(UUID, nullable=False)
    pool = Column(UUID, nullable=False)
    period = Column(Text, nullable=False)
    amount = Column(Numeric, nullable=True)
    currency = Column(Text, nullable=False)
    state = Column(Text, nullable=False)


class Withdrawal(Base):
    __tablename__ = "withdrawal"
    __table_args__ = (
        ForeignKeyConstraint(
            ["c", "cert", "person"],
            ["adm.refund.c", "adm.refund.cert", "adm.refund.person"],
            name="withdrawal_c_cert_person_fkey",
        ),
        PrimaryKeyConstraint("c", "person", name="withdrawal_pkey"),
        {"schema": "adm"},
    )
    c = Column(UUID, nullable=False)
    person = Column(UUID, nullable=False)
    cert = Column(UUID, nullable=False)


class CatalogVersion(Base):
    __tablename__ = "catalog_version"
    __table_args__ = (
        ForeignKeyConstraint(["c"], ["adm.campaign.id"]),
        ForeignKeyConstraint(["release_id"], ["pub.release.id"]),
        ForeignKeyConstraint(["activation"], ["pub.release_activation.id"]),
        ForeignKeyConstraint(["observation"], ["prv.observation.id"]),
        ForeignKeyConstraint(["decision"], ["gov.editorial_decision.id"]),
        PrimaryKeyConstraint("c", "version"),
        UniqueConstraint("c", "activation"),
        {"schema": "adm"},
    )
    c = Column(UUID, nullable=False)
    version = Column(BigInteger, nullable=False)
    release_id = Column(UUID, nullable=False)
    activation = Column(UUID, nullable=False)
    valid_from = Column(Date, nullable=False)
    valid_to = Column(Date, nullable=False)
    recorded_at = Column(DateTime(timezone=True), nullable=False)
    document = Column(JSONB, nullable=False)
    observation = Column(UUID, nullable=False)
    decision = Column(UUID, nullable=False)
    digest = Column(Text, nullable=False)


class AdmissionPerson(Base):
    __tablename__ = "person"
    __table_args__ = (
        ForeignKeyConstraint(["org"], ["core.organization.id"]),
        ForeignKeyConstraint(["decision"], ["gov.editorial_decision.id"]),
        ForeignKeyConstraint(["kind", "id"], ["idn.identity.entity_kind", "idn.identity.entity_id"]),
        PrimaryKeyConstraint("id"),
        {"schema": "adm"},
    )
    id = Column(UUID, nullable=False)
    org = Column(UUID, nullable=False)
    kind = Column(Text, nullable=False)
    decision = Column(UUID, nullable=False)


class ApplicationLink(Base):
    __tablename__ = "application_link"
    __table_args__ = (
        ForeignKeyConstraint(["c"], ["adm.campaign.id"]),
        ForeignKeyConstraint(["c", "event"], ["adm.application.c", "adm.application.event"]),
        ForeignKeyConstraint(["person_id"], ["adm.person.id"]),
        ForeignKeyConstraint(["observation"], ["prv.observation.id"]),
        ForeignKeyConstraint(["decision"], ["gov.editorial_decision.id"]),
        PrimaryKeyConstraint("c", "event", "version"),
        {"schema": "adm"},
    )
    c = Column(UUID, nullable=False)
    event = Column(UUID, nullable=False)
    version = Column(BigInteger, nullable=False)
    application_id = Column(UUID, nullable=False)
    person_id = Column(UUID, nullable=False)
    valid_from = Column(DateTime(timezone=True), nullable=False)
    valid_to = Column(DateTime(timezone=True), nullable=False)
    recorded_at = Column(DateTime(timezone=True), nullable=False)
    observation = Column(UUID, nullable=False)
    decision = Column(UUID, nullable=False)


class BenefitBundle(Base):
    __tablename__ = "benefit_bundle"
    __table_args__ = (
        ForeignKeyConstraint(
            ["c", "right_id", "pool", "basis"],
            ["adm.entitlement.c", "adm.entitlement.right_id", "adm.entitlement.pool", "adm.entitlement.basis"],
        ),
        PrimaryKeyConstraint("c", "right_id", "pool", "basis"),
        {"schema": "adm"},
    )
    c = Column(UUID, nullable=False)
    right_id = Column(UUID, nullable=False)
    pool = Column(UUID, nullable=False)
    basis = Column(UUID, nullable=False)
    effects = Column(JSONB, nullable=False)


class SelectionPolicy(Base):
    __tablename__ = "selection_policy"
    __table_args__ = (
        ForeignKeyConstraint(["c"], ["adm.campaign.id"]),
        ForeignKeyConstraint(["observation"], ["prv.observation.id"]),
        ForeignKeyConstraint(["decision"], ["gov.editorial_decision.id"]),
        PrimaryKeyConstraint("c"),
        {"schema": "adm"},
    )
    c = Column(UUID, nullable=False)
    method = Column(Text, nullable=False)
    contests = Column(JSONB, nullable=False)
    observation = Column(UUID, nullable=False)
    decision = Column(UUID, nullable=False)


class RightSet(Base):
    __tablename__ = "right_set"
    __table_args__ = (
        ForeignKeyConstraint(
            ["c", "primary_right", "pool", "basis"],
            ["adm.entitlement.c", "adm.entitlement.right_id", "adm.entitlement.pool", "adm.entitlement.basis"],
        ),
        ForeignKeyConstraint(["observation"], ["prv.observation.id"]),
        ForeignKeyConstraint(["decision"], ["gov.editorial_decision.id"]),
        PrimaryKeyConstraint("c", "pool", "basis", "primary_right"),
        {"schema": "adm"},
    )
    c = Column(UUID, nullable=False)
    pool = Column(UUID, nullable=False)
    basis = Column(UUID, nullable=False)
    primary_right = Column(UUID, nullable=False)
    additional = Column(ARRAY(UUID), nullable=False)
    observation = Column(UUID, nullable=False)
    decision = Column(UUID, nullable=False)


class AssignmentExtraRight(Base):
    __tablename__ = "assignment_extra_right"
    __table_args__ = (
        ForeignKeyConstraint(
            ["c", "cert", "person"], ["adm.assignment.c", "adm.assignment.cert", "adm.assignment.person"]
        ),
        ForeignKeyConstraint(["c", "right_id"], ["adm.resource.c", "adm.resource.id"]),
        PrimaryKeyConstraint("c", "cert", "person", "right_id"),
        {"schema": "adm"},
    )
    c = Column(UUID, nullable=False)
    cert = Column(UUID, nullable=False)
    person = Column(UUID, nullable=False)
    right_id = Column(UUID, nullable=False)
