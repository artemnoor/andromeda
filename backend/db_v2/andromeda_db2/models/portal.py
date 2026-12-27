"""Typed application read models. SQL is authoritative. Changes require the drift test."""

from sqlalchemy import (
    BigInteger,
    Boolean,
    Column,
    DateTime,
    ForeignKeyConstraint,
    Index,
    Integer,
    PrimaryKeyConstraint,
    Table,
    Text,
    UniqueConstraint,
    text,
)
from sqlalchemy.dialects.postgresql import JSONB, UUID

from .base import Base

compat_publication = Table(
    "publication",
    Base.metadata,
    Column("release_key", Text, nullable=False),
    Column("source_bundle_sha256", Text, nullable=False),
    Column("mapper_version", Text, nullable=False),
    Column("projection_sha256", Text, nullable=False),
    Column("row_count", Integer, nullable=False),
    Column("activated_at", DateTime(timezone=True), nullable=False),
    PrimaryKeyConstraint(*["release_key"], name="publication_pkey"),
    schema="compat",
)
compat_decision_event = Table(
    "decision_event",
    Base.metadata,
    Column("decision_id", UUID, nullable=False),
    Column("release_key", Text, nullable=False),
    Column("action", Text, nullable=False),
    Column("actor", Text, nullable=False),
    Column("reason", Text, nullable=False),
    ForeignKeyConstraint(
        ["release_key"],
        ["compat.publication.release_key"],
        name="decision_event_release_key_fkey",
    ),
    PrimaryKeyConstraint("decision_id", name="decision_event_pkey"),
    UniqueConstraint("release_key", "action", name="decision_event_release_key_action_key"),
    schema="compat",
)
compat_record = Table(
    "record",
    Base.metadata,
    Column("release_key", Text, nullable=False),
    Column("kind", Text, nullable=False),
    Column("external_key", Text, nullable=False),
    Column("body", JSONB, nullable=False),
    ForeignKeyConstraint(
        ["release_key"],
        ["compat.publication.release_key"],
        name="record_release_key_fkey",
    ),
    PrimaryKeyConstraint(*["release_key", "kind", "external_key"], name="record_pkey"),
    Index(
        "compat_plan",
        "release_key",
        text("(body->>'study_plan_key')"),
        "external_key",
        postgresql_where=text("kind='items'"),
    ),
    schema="compat",
)
compat_result = Table(
    "result",
    Base.metadata,
    Column("token_sha256", Text, nullable=False),
    Column("result_id", UUID, nullable=False),
    Column("release_key", Text, nullable=False),
    Column("policy_version", Text, nullable=False),
    Column("algorithm_version", Text, nullable=False),
    Column("schema_version", Integer, nullable=False),
    Column("retention_seconds", Integer, nullable=False),
    Column("saved_at", DateTime(timezone=True), nullable=False),
    Column("expires_at", DateTime(timezone=True), nullable=False),
    Column("status", Text, nullable=False),
    Column("revoked_at", DateTime(timezone=True), nullable=True),
    Column("payload", JSONB, nullable=True),
    Column("payload_sha256", Text, nullable=True),
    ForeignKeyConstraint(
        ["policy_version", "algorithm_version", "schema_version", "retention_seconds"],
        [
            "compat.result_policy.policy_version",
            "compat.result_policy.algorithm_version",
            "compat.result_policy.schema_version",
            "compat.result_policy.retention_seconds",
        ],
        name="result_policy_version_algorithm_version_schema_version_ret_fkey",
    ),
    ForeignKeyConstraint(
        ["release_key"],
        ["compat.publication.release_key"],
        name="result_release_key_fkey",
    ),
    PrimaryKeyConstraint(*["token_sha256"], name="result_pkey"),
    UniqueConstraint(*["result_id"], name="result_result_id_key"),
    Index("result_due", "expires_at", postgresql_where=text("status='active'")),
    schema="compat",
)
compat_result_event = Table(
    "result_event",
    Base.metadata,
    Column("event_id", UUID, nullable=False),
    Column("result_id", UUID, nullable=True),
    Column("action", Text, nullable=False),
    Column("occurred_at", DateTime(timezone=True), nullable=False),
    ForeignKeyConstraint(
        ["result_id"], ["compat.result.result_id"], name="result_event_result_id_fkey"
    ),
    PrimaryKeyConstraint(*["event_id"], name="result_event_pkey"),
    schema="compat",
)
compat_result_policy = Table(
    "result_policy",
    Base.metadata,
    Column("policy_version", Text, nullable=False),
    Column("algorithm_version", Text, nullable=False),
    Column("ranking_blob", Text, nullable=False),
    Column("verifier_sha256", Text, nullable=False),
    Column("schema_version", Integer, nullable=False),
    Column("profile_schema", Integer, nullable=False),
    Column("profile_method", Text, nullable=False),
    Column("mapper_version", Text, nullable=False),
    Column("retention_seconds", Integer, nullable=False),
    PrimaryKeyConstraint(*["policy_version"], name="result_policy_pkey"),
    UniqueConstraint(
        *["policy_version", "algorithm_version", "schema_version", "retention_seconds"],
        name="result_policy_policy_version_algorithm_version_schema_versi_key",
    ),
    schema="compat",
)
compat_result_window = Table(
    "result_window",
    Base.metadata,
    Column("endpoint", Text, nullable=False),
    Column("slot", Integer, nullable=False),
    Column("used_at", DateTime(timezone=True), nullable=True),
    PrimaryKeyConstraint(*["endpoint", "slot"], name="result_window_pkey"),
    schema="compat",
)
compat_withdrawal = Table(
    "withdrawal",
    Base.metadata,
    Column("release_key", Text, nullable=False),
    Column("withdrawn_at", DateTime(timezone=True), nullable=False),
    ForeignKeyConstraint(
        ["release_key"],
        ["compat.publication.release_key"],
        name="withdrawal_release_key_fkey",
    ),
    PrimaryKeyConstraint(*["release_key"], name="withdrawal_pkey"),
    schema="compat",
)
portal_admission = Table(
    "admission",
    Base.metadata,
    Column("delivery_id", UUID, nullable=False),
    Column("card_key", Text, nullable=False),
    Column("ordinal", Integer, nullable=False),
    Column("organization_id", UUID, nullable=False),
    Column("campaign_year", Integer, nullable=False),
    Column("statement", Text, nullable=False),
    Column("source_id", UUID, nullable=False),
    Column("locator", Text, nullable=False),
    ForeignKeyConstraint(
        ["delivery_id", "card_key"],
        ["portal.card.delivery_id", "portal.card.card_key"],
        name="admission_delivery_id_card_key_fkey",
    ),
    ForeignKeyConstraint(
        ["organization_id", "delivery_id"],
        ["portal.delivery.registered_organization_id", "portal.delivery.id"],
        name="admission_organization_id_delivery_id_fkey",
    ),
    ForeignKeyConstraint(
        ["organization_id", "source_id"],
        ["portal.source.organization_id", "portal.source.id"],
        name="admission_organization_id_source_id_fkey",
    ),
    PrimaryKeyConstraint(
        *["delivery_id", "card_key", "ordinal"], name="admission_pkey"
    ),
    schema="portal",
)
portal_card = Table(
    "card",
    Base.metadata,
    Column("delivery_id", UUID, nullable=False),
    Column("organization_id", UUID, nullable=False),
    Column("card_key", Text, nullable=False),
    Column("program_key", Text, nullable=False),
    Column("university", Text, nullable=False),
    Column("code", Text, nullable=False),
    Column("title", Text, nullable=False),
    Column("campus", Text, nullable=True),
    Column("level_code", Text, nullable=False),
    Column("direction", Text, nullable=False),
    Column("cohort", Integer, nullable=True),
    Column("coverage", Text, nullable=False),
    Column("source_id", UUID, nullable=False),
    Column("locator", Text, nullable=False),
    Column("program_version_id", UUID, nullable=False),
    Column("direction_version_id", UUID, nullable=False),
    Column("implementation_version_id", UUID, nullable=True),
    Column("edition_id", UUID, nullable=True),
    Column("curriculum_release", UUID, nullable=True),
    Column("observation_id", UUID, nullable=False),
    Column("academic_decision_id", UUID, nullable=False),
    Column("route_scope", Text, nullable=True),
    Column("academic_key", Text, nullable=True),
    Column("academic_name", Text, nullable=True),
    Column("publisher_code", Text, nullable=True),
    Column("study_form", Text, nullable=True),
    Column("duration_months", Integer, nullable=True),
    Column("delivery_mode", Text, nullable=True),
    ForeignKeyConstraint(
        ["academic_decision_id"],
        ["gov.editorial_decision.id"],
        name="card_academic_decision_id_fkey",
    ),
    ForeignKeyConstraint(
        ["direction_version_id"],
        ["prg.direction_version.version_id"],
        name="card_direction_version_id_fkey",
    ),
    ForeignKeyConstraint(
        ["implementation_version_id"],
        ["prg.implementation_version.version_id"],
        name="card_implementation_version_id_fkey",
    ),
    ForeignKeyConstraint(
        ["observation_id"], ["prv.observation.id"], name="card_observation_id_fkey"
    ),
    ForeignKeyConstraint(
        ["organization_id", "curriculum_release"],
        ["cur.release.organization_id", "cur.release.id"],
        name="card_organization_id_curriculum_release_fkey",
    ),
    ForeignKeyConstraint(
        ["organization_id", "delivery_id"],
        ["portal.delivery.registered_organization_id", "portal.delivery.id"],
        name="card_organization_id_delivery_id_fkey",
    ),
    ForeignKeyConstraint(
        ["organization_id", "edition_id"],
        ["cur.edition.organization_id", "cur.edition.id"],
        name="card_organization_id_edition_id_fkey",
    ),
    ForeignKeyConstraint(
        ["organization_id"],
        ["portal.institution.organization_id"],
        name="card_organization_id_fkey",
    ),
    ForeignKeyConstraint(
        ["organization_id", "source_id"],
        ["portal.source.organization_id", "portal.source.id"],
        name="card_organization_id_source_id_fkey",
    ),
    ForeignKeyConstraint(
        ["program_version_id"],
        ["prg.program_version.version_id"],
        name="card_program_version_id_fkey",
    ),
    ForeignKeyConstraint(
        ["study_form"], ["prg.study_form.code"], name="card_study_form_fkey"
    ),
    PrimaryKeyConstraint(*["delivery_id", "card_key"], name="card_pkey"),
    Index("portal_by_org", "organization_id", "cohort"),
    schema="portal",
)
portal_current_card = Table(
    "current_card",
    Base.metadata,
    Column("card_key", Text, nullable=False),
    Column("revision", BigInteger, nullable=False),
    ForeignKeyConstraint(
        ["card_key", "revision"],
        ["portal.delta.card_key", "portal.delta.revision"],
        name="current_card_card_key_revision_fkey",
    ),
    PrimaryKeyConstraint(*["card_key"], name="current_card_pkey"),
    schema="portal",
)
portal_delivery = Table(
    "delivery",
    Base.metadata,
    Column("id", UUID, nullable=False),
    Column("organization_id", UUID, nullable=False),
    Column("registered_organization_id", UUID, nullable=True),
    Column("actor_id", UUID, nullable=False),
    Column("fingerprint", Text, nullable=False),
    Column("payload", JSONB, nullable=False),
    Column("issue", Text, nullable=True),
    Column("received_at", DateTime(timezone=True), nullable=False),
    ForeignKeyConstraint(["actor_id"], ["gov.actor.id"], name="delivery_actor_id_fkey"),
    ForeignKeyConstraint(
        ["registered_organization_id"],
        ["core.organization.id"],
        name="delivery_registered_organization_id_fkey",
    ),
    PrimaryKeyConstraint(*["id"], name="delivery_pkey"),
    UniqueConstraint(
        *["registered_organization_id", "id"],
        name="delivery_registered_organization_id_id_key",
    ),
    schema="portal",
)
portal_delta = Table(
    "delta",
    Base.metadata,
    Column("revision", BigInteger, nullable=False),
    Column("card_key", Text, nullable=False),
    Column("delivery_id", UUID, nullable=False),
    Column("withdrawn", Boolean, nullable=False),
    Column("note", Text, nullable=True),
    Column("locator", Text, nullable=True),
    Column("decision_id", UUID, nullable=False),
    ForeignKeyConstraint(
        ["decision_id"], ["gov.editorial_decision.id"], name="delta_decision_id_fkey"
    ),
    ForeignKeyConstraint(
        ["delivery_id", "card_key"],
        ["portal.card.delivery_id", "portal.card.card_key"],
        name="delta_delivery_id_card_key_fkey",
    ),
    ForeignKeyConstraint(
        ["revision"], ["portal.release.revision"], name="delta_revision_fkey"
    ),
    PrimaryKeyConstraint(*["card_key", "revision"], name="delta_pkey"),
    Index("portal_delta_revision", "revision"),
    schema="portal",
)
portal_exam = Table(
    "exam",
    Base.metadata,
    Column("delivery_id", UUID, nullable=False),
    Column("card_key", Text, nullable=False),
    Column("admission_ordinal", Integer, nullable=False),
    Column("ordinal", Integer, nullable=False),
    Column("basis", Text, nullable=False),
    Column("funding", Text, nullable=True),
    Column("subject", Text, nullable=False),
    Column("slot", Integer, nullable=True),
    Column("minimum_state", Text, nullable=False),
    Column("minimum", Integer, nullable=True),
    Column("applicability", Text, nullable=False),
    ForeignKeyConstraint(
        ["delivery_id", "card_key", "admission_ordinal"],
        [
            "portal.admission.delivery_id",
            "portal.admission.card_key",
            "portal.admission.ordinal",
        ],
        name="exam_delivery_id_card_key_admission_ordinal_fkey",
    ),
    PrimaryKeyConstraint(
        *["delivery_id", "card_key", "admission_ordinal", "ordinal"], name="exam_pkey"
    ),
    UniqueConstraint(
        *[
            "delivery_id",
            "card_key",
            "admission_ordinal",
            "basis",
            "funding",
            "subject",
        ],
        name="exam_delivery_id_card_key_admission_ordinal_basis_funding_s_key",
        postgresql_nulls_not_distinct=True,
    ),
    schema="portal",
)
portal_head = Table(
    "head",
    Base.metadata,
    Column("singleton", Boolean, nullable=False),
    Column("revision", BigInteger, nullable=True),
    ForeignKeyConstraint(
        ["revision"], ["portal.release.revision"], name="head_revision_fkey"
    ),
    PrimaryKeyConstraint(*["singleton"], name="head_pkey"),
    schema="portal",
)
portal_institution = Table(
    "institution",
    Base.metadata,
    Column("organization_id", UUID, nullable=False),
    Column("slug", Text, nullable=False),
    ForeignKeyConstraint(
        ["organization_id"],
        ["core.organization.id"],
        name="institution_organization_id_fkey",
    ),
    PrimaryKeyConstraint(*["organization_id"], name="institution_pkey"),
    UniqueConstraint(*["slug"], name="institution_slug_key"),
    schema="portal",
)
portal_list_facet = Table(
    "list_facet",
    Base.metadata,
    Column("representative", Text, nullable=False),
    Column("organization_id", UUID, nullable=False),
    Column("slug", Text, nullable=False),
    Column("university", Text, nullable=False),
    Column("cohort", Integer, nullable=True),
    Column("curriculum_release", UUID, nullable=True),
    ForeignKeyConstraint(
        ["organization_id", "curriculum_release"],
        ["cur.release.organization_id", "cur.release.id"],
        name="list_facet_organization_id_curriculum_release_fkey",
    ),
    ForeignKeyConstraint(
        ["organization_id"],
        ["portal.institution.organization_id"],
        name="list_facet_organization_id_fkey",
    ),
    ForeignKeyConstraint(
        ["representative"],
        ["portal.list_item.card_key"],
        name="list_facet_representative_fkey",
    ),
    PrimaryKeyConstraint(*["representative"], name="list_facet_pkey"),
    schema="portal",
)
portal_list_item = Table(
    "list_item",
    Base.metadata,
    Column("card_key", Text, nullable=False),
    Column("revision", BigInteger, nullable=False),
    Column("organization_id", UUID, nullable=False),
    Column("slug", Text, nullable=False),
    Column("university", Text, nullable=False),
    Column("cohort", Integer, nullable=True),
    Column("curriculum_release", UUID, nullable=True),
    Column("search_text", Text, nullable=False),
    Column("body", JSONB, nullable=False),
    ForeignKeyConstraint(
        ["card_key", "revision"],
        ["portal.delta.card_key", "portal.delta.revision"],
        name="list_item_card_key_revision_fkey",
    ),
    ForeignKeyConstraint(
        ["organization_id", "curriculum_release"],
        ["cur.release.organization_id", "cur.release.id"],
        name="list_item_organization_id_curriculum_release_fkey",
    ),
    ForeignKeyConstraint(
        ["organization_id"],
        ["portal.institution.organization_id"],
        name="list_item_organization_id_fkey",
    ),
    PrimaryKeyConstraint(*["card_key"], name="list_item_pkey"),
    Index("portal_list_org", "organization_id", "card_key"),
    Index("portal_list_slug", "slug", "card_key"),
    schema="portal",
)
portal_outbox = Table(
    "outbox",
    Base.metadata,
    Column("release_id", UUID, nullable=False),
    Column("event_type", Text, nullable=False),
    Column("created_at", DateTime(timezone=True), nullable=False),
    ForeignKeyConstraint(
        ["release_id"], ["portal.release.id"], name="outbox_release_id_fkey"
    ),
    PrimaryKeyConstraint(*["release_id"], name="outbox_pkey"),
    schema="portal",
)
portal_plan_projection = Table(
    "plan_projection",
    Base.metadata,
    Column("organization_id", UUID, nullable=False),
    Column("curriculum_release", UUID, nullable=False),
    Column("edition_id", UUID, nullable=False),
    Column("route", JSONB, nullable=False),
    Column("terms", JSONB, nullable=False),
    ForeignKeyConstraint(
        ["organization_id", "curriculum_release"],
        ["cur.release.organization_id", "cur.release.id"],
        name="plan_projection_organization_id_curriculum_release_fkey",
    ),
    ForeignKeyConstraint(
        ["organization_id", "edition_id"],
        ["cur.edition.organization_id", "cur.edition.id"],
        name="plan_projection_organization_id_edition_id_fkey",
    ),
    PrimaryKeyConstraint(
        *["organization_id", "curriculum_release", "edition_id"],
        name="plan_projection_pkey",
    ),
    schema="portal",
)
portal_release = Table(
    "release",
    Base.metadata,
    Column("revision", BigInteger, nullable=False),
    Column("id", UUID, nullable=False),
    Column("previous_id", UUID, nullable=True),
    Column("organization_id", UUID, nullable=False),
    Column("command_id", UUID, nullable=False),
    Column("actor_id", UUID, nullable=False),
    Column("action", Text, nullable=False),
    Column("delivery_id", UUID, nullable=True),
    Column("decision_id", UUID, nullable=False),
    Column("fingerprint", Text, nullable=False),
    Column("manifest_sha256", Text, nullable=False),
    Column("recorded_at", DateTime(timezone=True), nullable=False),
    ForeignKeyConstraint(["actor_id"], ["gov.actor.id"], name="release_actor_id_fkey"),
    ForeignKeyConstraint(
        ["decision_id"], ["gov.editorial_decision.id"], name="release_decision_id_fkey"
    ),
    ForeignKeyConstraint(
        ["delivery_id"], ["portal.review.delivery_id"], name="release_delivery_id_fkey"
    ),
    ForeignKeyConstraint(
        ["organization_id"],
        ["portal.institution.organization_id"],
        name="release_organization_id_fkey",
    ),
    ForeignKeyConstraint(
        ["previous_id"], ["portal.release.id"], name="release_previous_id_fkey"
    ),
    PrimaryKeyConstraint(*["revision"], name="release_pkey"),
    UniqueConstraint(*["command_id"], name="release_command_id_key"),
    UniqueConstraint(*["delivery_id"], name="release_delivery_id_key"),
    UniqueConstraint(*["id"], name="release_id_key"),
    UniqueConstraint(*["previous_id"], name="release_previous_id_key"),
    schema="portal",
)
portal_review = Table(
    "review",
    Base.metadata,
    Column("delivery_id", UUID, nullable=False),
    Column("reviewed_revision", BigInteger, nullable=False),
    Column("decision_id", UUID, nullable=False),
    ForeignKeyConstraint(
        ["decision_id"], ["gov.editorial_decision.id"], name="review_decision_id_fkey"
    ),
    ForeignKeyConstraint(
        ["delivery_id"], ["portal.delivery.id"], name="review_delivery_id_fkey"
    ),
    PrimaryKeyConstraint(*["delivery_id"], name="review_pkey"),
    UniqueConstraint(*["decision_id"], name="review_decision_id_key"),
    schema="portal",
)
portal_source = Table(
    "source",
    Base.metadata,
    Column("id", UUID, nullable=False),
    Column("organization_id", UUID, nullable=False),
    Column("source_key", Text, nullable=False),
    Column("origin", Text, nullable=False),
    Column("sha256", Text, nullable=False),
    Column("observed_at", DateTime(timezone=True), nullable=False),
    Column("origin_fingerprint", Text, nullable=False),
    ForeignKeyConstraint(
        ["organization_id"],
        ["core.organization.id"],
        name="source_organization_id_fkey",
    ),
    PrimaryKeyConstraint(*["id"], name="source_pkey"),
    UniqueConstraint(*["organization_id", "id"], name="source_organization_id_id_key"),
    UniqueConstraint(
        *[
            "organization_id",
            "source_key",
            "sha256",
            "observed_at",
            "origin_fingerprint",
        ],
        name="source_organization_id_source_key_sha256_observed_at_origin_key",
    ),
    schema="portal",
)
