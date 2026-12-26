"""Typed application read models. SQL is authoritative. Changes require the drift test."""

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
    Table,
    Text,
    UniqueConstraint,
    text,
)
from sqlalchemy.dialects.postgresql import JSONB, UUID

from .base import Base

adm_achievement_detail = Table(
    "achievement_detail",
    Base.metadata,
    Column("c", UUID, nullable=False),
    Column("detail_id", UUID, nullable=False),
    Column("pool", UUID, nullable=False),
    Column("achievement_code", Text, nullable=False),
    Column("achievement_name", Text, nullable=False),
    Column("rule_version", Text, nullable=False),
    Column("additional_points", Integer, nullable=True),
    ForeignKeyConstraint(
        ["c", "detail_id"],
        ["adm.detail_revision.c", "adm.detail_revision.id"],
        name="achievement_detail_c_detail_id_fkey",
    ),
    ForeignKeyConstraint(
        ["c", "pool"],
        ["adm.achievement_rule.c", "adm.achievement_rule.pool"],
        name="achievement_detail_c_pool_fkey",
    ),
    PrimaryKeyConstraint(*["detail_id"], name="achievement_detail_pkey"),
    schema="adm",
)
adm_detail_revision = Table(
    "detail_revision",
    Base.metadata,
    Column("id", UUID, nullable=False),
    Column("c", UUID, nullable=False),
    Column("catalog_version", BigInteger, nullable=False),
    Column("kind", Text, nullable=False),
    Column("target_digest", Text, nullable=False),
    Column("revision", BigInteger, nullable=False),
    Column("previous_id", UUID, nullable=True),
    Column("withdrawn", Boolean, nullable=False),
    Column("observation_id", UUID, nullable=False),
    Column("decision_id", UUID, nullable=False),
    Column("recorded_at", DateTime(timezone=True), nullable=False),
    ForeignKeyConstraint(
        ["c", "catalog_version"],
        ["adm.catalog_version.c", "adm.catalog_version.version"],
        name="detail_revision_c_catalog_version_fkey",
    ),
    ForeignKeyConstraint(
        ["c", "kind", "target_digest", "previous_id"],
        [
            "adm.detail_revision.c",
            "adm.detail_revision.kind",
            "adm.detail_revision.target_digest",
            "adm.detail_revision.id",
        ],
        name="detail_revision_c_kind_target_digest_previous_id_fkey",
    ),
    ForeignKeyConstraint(
        ["decision_id"],
        ["gov.editorial_decision.id"],
        name="detail_revision_decision_id_fkey",
    ),
    ForeignKeyConstraint(
        ["observation_id"],
        ["prv.observation.id"],
        name="detail_revision_observation_id_fkey",
    ),
    PrimaryKeyConstraint(*["id"], name="detail_revision_pkey"),
    UniqueConstraint(*["c", "id"], name="detail_revision_c_id_key"),
    UniqueConstraint(
        *["c", "kind", "target_digest", "id"],
        name="detail_revision_c_kind_target_digest_id_key",
    ),
    UniqueConstraint(
        *["c", "kind", "target_digest", "revision"],
        name="detail_revision_c_kind_target_digest_revision_key",
    ),
    UniqueConstraint(*["decision_id"], name="detail_revision_decision_id_key"),
    UniqueConstraint(*["observation_id"], name="detail_revision_observation_id_key"),
    schema="adm",
)
adm_exam_detail = Table(
    "exam_detail",
    Base.metadata,
    Column("c", UUID, nullable=False),
    Column("detail_id", UUID, nullable=False),
    Column("exam", UUID, nullable=False),
    Column("code", Text, nullable=False),
    Column("name", Text, nullable=False),
    ForeignKeyConstraint(
        ["c", "detail_id"],
        ["adm.detail_revision.c", "adm.detail_revision.id"],
        name="exam_detail_c_detail_id_fkey",
    ),
    ForeignKeyConstraint(
        ["c", "exam"],
        ["adm.entrance_exam.c", "adm.entrance_exam.id"],
        name="exam_detail_c_exam_fkey",
    ),
    PrimaryKeyConstraint(*["detail_id"], name="exam_detail_pkey"),
    schema="adm",
)
adm_exception_detail = Table(
    "exception_detail",
    Base.metadata,
    Column("c", UUID, nullable=False),
    Column("detail_id", UUID, nullable=False),
    Column("pool", UUID, nullable=False),
    Column("basis", UUID, nullable=False),
    Column("justification", Text, nullable=False),
    ForeignKeyConstraint(
        ["c", "detail_id"],
        ["adm.detail_revision.c", "adm.detail_revision.id"],
        name="exception_detail_c_detail_id_fkey",
    ),
    ForeignKeyConstraint(
        ["c", "pool", "basis"],
        ["adm.rule_exception.c", "adm.rule_exception.pool", "adm.rule_exception.basis"],
        name="exception_detail_c_pool_basis_fkey",
    ),
    PrimaryKeyConstraint(*["detail_id"], name="exception_detail_pkey"),
    schema="adm",
)
adm_participation_detail = Table(
    "participation_detail",
    Base.metadata,
    Column("c", UUID, nullable=False),
    Column("detail_id", UUID, nullable=False),
    Column("offering", UUID, nullable=False),
    Column("pool", UUID, nullable=False),
    Column("relation_type", Text, nullable=False),
    Column("status", Text, nullable=False),
    ForeignKeyConstraint(
        ["c", "detail_id"],
        ["adm.detail_revision.c", "adm.detail_revision.id"],
        name="participation_detail_c_detail_id_fkey",
    ),
    ForeignKeyConstraint(
        ["c", "offering", "pool"],
        [
            "adm.offering_pool_participation.c",
            "adm.offering_pool_participation.offering",
            "adm.offering_pool_participation.pool",
        ],
        name="participation_detail_c_offering_pool_fkey",
    ),
    PrimaryKeyConstraint(*["detail_id"], name="participation_detail_pkey"),
    schema="adm",
)
adm_pool_detail = Table(
    "pool_detail",
    Base.metadata,
    Column("c", UUID, nullable=False),
    Column("detail_id", UUID, nullable=False),
    Column("pool", UUID, nullable=False),
    Column("scope_level", Text, nullable=False),
    ForeignKeyConstraint(
        ["c", "detail_id"],
        ["adm.detail_revision.c", "adm.detail_revision.id"],
        name="pool_detail_c_detail_id_fkey",
    ),
    ForeignKeyConstraint(
        ["c", "pool"],
        ["adm.competition_pool.c", "adm.competition_pool.id"],
        name="pool_detail_c_pool_fkey",
    ),
    PrimaryKeyConstraint(*["detail_id"], name="pool_detail_pkey"),
    schema="adm",
)
adm_relation_detail = Table(
    "relation_detail",
    Base.metadata,
    Column("c", UUID, nullable=False),
    Column("detail_id", UUID, nullable=False),
    Column("a", UUID, nullable=False),
    Column("b", UUID, nullable=False),
    Column("basis", Text, nullable=False),
    ForeignKeyConstraint(
        ["c", "a", "b"],
        [
            "adm.allocation_relation.c",
            "adm.allocation_relation.a",
            "adm.allocation_relation.b",
        ],
        name="relation_detail_c_a_b_fkey",
    ),
    ForeignKeyConstraint(
        ["c", "detail_id"],
        ["adm.detail_revision.c", "adm.detail_revision.id"],
        name="relation_detail_c_detail_id_fkey",
    ),
    PrimaryKeyConstraint(*["detail_id"], name="relation_detail_pkey"),
    schema="adm",
)
adm_rule_detail = Table(
    "rule_detail",
    Base.metadata,
    Column("c", UUID, nullable=False),
    Column("detail_id", UUID, nullable=False),
    Column("pool", UUID, nullable=False),
    Column("version_label", Text, nullable=False),
    ForeignKeyConstraint(
        ["c", "detail_id"],
        ["adm.detail_revision.c", "adm.detail_revision.id"],
        name="rule_detail_c_detail_id_fkey",
    ),
    ForeignKeyConstraint(
        ["c", "pool"],
        ["adm.requirement_rule_set.c", "adm.requirement_rule_set.pool"],
        name="rule_detail_c_pool_fkey",
    ),
    PrimaryKeyConstraint(*["detail_id"], name="rule_detail_pkey"),
    schema="adm",
)
adm_stage_detail = Table(
    "stage_detail",
    Base.metadata,
    Column("c", UUID, nullable=False),
    Column("detail_id", UUID, nullable=False),
    Column("stage", UUID, nullable=False),
    Column("label", Text, nullable=False),
    Column("stage_kind", Text, nullable=False),
    ForeignKeyConstraint(
        ["c", "detail_id"],
        ["adm.detail_revision.c", "adm.detail_revision.id"],
        name="stage_detail_c_detail_id_fkey",
    ),
    ForeignKeyConstraint(
        ["c", "stage"],
        ["adm.campaign_stage.c", "adm.campaign_stage.id"],
        name="stage_detail_c_stage_fkey",
    ),
    PrimaryKeyConstraint(*["detail_id"], name="stage_detail_pkey"),
    schema="adm",
)
compat_career_test = Table(
    "career_test",
    Base.metadata,
    Column("test_key", Text, nullable=False),
    Column("name", Text, nullable=False),
    Column("purpose", Text, nullable=False),
    PrimaryKeyConstraint(*["test_key"], name="career_test_pkey"),
    schema="compat",
)
compat_career_version = Table(
    "career_version",
    Base.metadata,
    Column("version_label", Text, nullable=False),
    Column("test_key", Text, nullable=False),
    Column("policy_version", Text, nullable=False),
    Column("verifier_sha256", Text, nullable=False),
    Column("algorithm_key", Text, nullable=False),
    Column("algorithm_description", Text, nullable=False),
    Column("status", Text, nullable=False),
    ForeignKeyConstraint(
        ["policy_version"],
        ["compat.result_policy.policy_version"],
        name="career_version_policy_version_fkey",
    ),
    ForeignKeyConstraint(
        ["test_key"],
        ["compat.career_test.test_key"],
        name="career_version_test_key_fkey",
    ),
    PrimaryKeyConstraint(*["version_label"], name="career_version_pkey"),
    UniqueConstraint(*["policy_version"], name="career_version_policy_version_key"),
    schema="compat",
)
compat_recommendation = Table(
    "recommendation",
    Base.metadata,
    Column("result_id", UUID, nullable=False),
    Column("rank", Integer, nullable=False),
    Column("status", Text, nullable=False),
    Column("release_key", Text, nullable=False),
    Column("plan_kind", Text, nullable=False),
    Column("plan_key", Text, nullable=False),
    ForeignKeyConstraint(
        ["release_key", "plan_kind", "plan_key"],
        [
            "compat.record.release_key",
            "compat.record.kind",
            "compat.record.external_key",
        ],
        name="recommendation_release_key_plan_kind_plan_key_fkey",
    ),
    ForeignKeyConstraint(
        ["result_id"],
        ["compat.test_result.result_id"],
        name="recommendation_result_id_fkey",
    ),
    PrimaryKeyConstraint(*["result_id", "rank"], name="recommendation_pkey"),
    UniqueConstraint(
        *["result_id", "plan_key"], name="recommendation_result_id_plan_key_key"
    ),
    schema="compat",
)
compat_test_attempt = Table(
    "test_attempt",
    Base.metadata,
    Column("result_id", UUID, nullable=False),
    Column("version_label", Text, nullable=False),
    Column("version_source", Text, nullable=False),
    Column("start_status", Text, nullable=False),
    Column("started_at", DateTime(timezone=True), nullable=True),
    ForeignKeyConstraint(
        ["result_id"], ["compat.result.result_id"], name="test_attempt_result_id_fkey"
    ),
    ForeignKeyConstraint(
        ["version_label"],
        ["compat.career_version.version_label"],
        name="test_attempt_version_label_fkey",
    ),
    PrimaryKeyConstraint(*["result_id"], name="test_attempt_pkey"),
    schema="compat",
)
compat_test_option = Table(
    "test_option",
    Base.metadata,
    Column("version_label", Text, nullable=False),
    Column("question_code", Text, nullable=False),
    Column("code", Text, nullable=False),
    Column("ordinal", Integer, nullable=False),
    Column("label", Text, nullable=False),
    ForeignKeyConstraint(
        ["version_label", "question_code"],
        ["compat.test_question.version_label", "compat.test_question.code"],
        name="test_option_version_label_question_code_fkey",
    ),
    PrimaryKeyConstraint(
        *["version_label", "question_code", "code"], name="test_option_pkey"
    ),
    UniqueConstraint(
        *["version_label", "question_code", "ordinal"],
        name="test_option_version_label_question_code_ordinal_key",
    ),
    schema="compat",
)
compat_test_question = Table(
    "test_question",
    Base.metadata,
    Column("version_label", Text, nullable=False),
    Column("code", Text, nullable=False),
    Column("ordinal", Integer, nullable=False),
    Column("title", Text, nullable=False),
    Column("kind", Text, nullable=False),
    Column("taxonomy", Boolean, nullable=False),
    ForeignKeyConstraint(
        ["version_label"],
        ["compat.career_version.version_label"],
        name="test_question_version_label_fkey",
    ),
    PrimaryKeyConstraint(*["version_label", "code"], name="test_question_pkey"),
    UniqueConstraint(
        *["version_label", "ordinal"], name="test_question_version_label_ordinal_key"
    ),
    schema="compat",
)
compat_test_result = Table(
    "test_result",
    Base.metadata,
    Column("result_id", UUID, nullable=False),
    Column("recalculated_at", DateTime(timezone=True), nullable=False),
    Column("recommendations_at", DateTime(timezone=True), nullable=False),
    ForeignKeyConstraint(
        ["result_id"],
        ["compat.test_attempt.result_id"],
        name="test_result_result_id_fkey",
    ),
    PrimaryKeyConstraint(*["result_id"], name="test_result_pkey"),
    schema="compat",
)
cur_block_detail = Table(
    "block_detail",
    Base.metadata,
    Column("organization_id", UUID, nullable=False),
    Column("edition_id", UUID, nullable=False),
    Column("observation_id", UUID, nullable=False),
    Column("block_key", Text, nullable=False),
    Column("block_kind", Text, nullable=False),
    Column("name", Text, nullable=False),
    Column("ordinal", Integer, nullable=False),
    Column("parent_key", Text, nullable=True),
    Column("credits_range", Text, nullable=True),
    Column("source_locator", Text, nullable=False),
    ForeignKeyConstraint(
        ["organization_id", "edition_id", "block_key"],
        ["cur.block.organization_id", "cur.block.edition_id", "cur.block.block_key"],
        name="block_detail_organization_id_edition_id_block_key_fkey",
    ),
    ForeignKeyConstraint(
        ["organization_id", "edition_id", "observation_id"],
        [
            "cur.edition_detail.organization_id",
            "cur.edition_detail.edition_id",
            "cur.edition_detail.observation_id",
        ],
        name="block_detail_organization_id_edition_id_observation_id_fkey",
    ),
    ForeignKeyConstraint(
        ["organization_id", "edition_id", "observation_id", "parent_key"],
        [
            "cur.block_detail.organization_id",
            "cur.block_detail.edition_id",
            "cur.block_detail.observation_id",
            "cur.block_detail.block_key",
        ],
        name="block_detail_organization_id_edition_id_observation_id_par_fkey",
    ),
    PrimaryKeyConstraint(
        *["organization_id", "edition_id", "observation_id", "block_key"],
        name="block_detail_pkey",
    ),
    UniqueConstraint(
        *["organization_id", "edition_id", "observation_id", "parent_key", "ordinal"],
        name="block_detail_organization_id_edition_id_observation_id_pare_key",
        postgresql_nulls_not_distinct=True,
    ),
    schema="cur",
)
cur_choice_group_detail = Table(
    "choice_group_detail",
    Base.metadata,
    Column("organization_id", UUID, nullable=False),
    Column("edition_id", UUID, nullable=False),
    Column("observation_id", UUID, nullable=False),
    Column("group_key", Text, nullable=False),
    Column("name", Text, nullable=False),
    Column("source_locator", Text, nullable=False),
    ForeignKeyConstraint(
        ["organization_id", "edition_id", "group_key"],
        [
            "cur.choice_group.organization_id",
            "cur.choice_group.edition_id",
            "cur.choice_group.group_key",
        ],
        name="choice_group_detail_organization_id_edition_id_group_key_fkey",
    ),
    ForeignKeyConstraint(
        ["organization_id", "edition_id", "observation_id"],
        [
            "cur.edition_detail.organization_id",
            "cur.edition_detail.edition_id",
            "cur.edition_detail.observation_id",
        ],
        name="choice_group_detail_organization_id_edition_id_observation_fkey",
    ),
    PrimaryKeyConstraint(
        *["organization_id", "edition_id", "observation_id", "group_key"],
        name="choice_group_detail_pkey",
    ),
    schema="cur",
)
cur_classification_run = Table(
    "classification_run",
    Base.metadata,
    Column("organization_id", UUID, nullable=False),
    Column("edition_id", UUID, nullable=False),
    Column("run_ref", UUID, nullable=False),
    Column("taxonomy_version_id", UUID, nullable=False),
    Column("algorithm", Text, nullable=False),
    Column("method_kind", Text, nullable=False),
    Column("provider_and_model", Text, nullable=True),
    Column("input_sha256", Text, nullable=False),
    Column("result_sha256", Text, nullable=True),
    Column("started_at", DateTime(timezone=True), nullable=False),
    Column("completed_at", DateTime(timezone=True), nullable=True),
    Column("status", Text, nullable=False),
    Column("cost_amount", Numeric(14, 8), nullable=True),
    Column("cost_currency", Text, nullable=True),
    ForeignKeyConstraint(
        ["organization_id", "edition_id", "run_ref"],
        [
            "cur.edition_detail.organization_id",
            "cur.edition_detail.edition_id",
            "cur.edition_detail.observation_id",
        ],
        name="classification_run_organization_id_edition_id_run_ref_fkey",
    ),
    ForeignKeyConstraint(
        ["taxonomy_version_id"],
        ["cls.taxonomy_version.id"],
        name="classification_run_taxonomy_version_id_fkey",
    ),
    PrimaryKeyConstraint(
        *["organization_id", "run_ref"], name="classification_run_pkey"
    ),
    schema="cur",
)
cur_classification_run_result = Table(
    "classification_run_result",
    Base.metadata,
    Column("organization_id", UUID, nullable=False),
    Column("sequence", BigInteger, nullable=False),
    Column("run_ref", UUID, nullable=False),
    Column("confidence", Numeric(6, 5), nullable=True),
    ForeignKeyConstraint(
        ["organization_id", "run_ref"],
        ["cur.classification_run.organization_id", "cur.classification_run.run_ref"],
        name="classification_run_result_organization_id_run_ref_fkey",
    ),
    ForeignKeyConstraint(
        ["organization_id", "sequence"],
        ["cur.classification.organization_id", "cur.classification.sequence"],
        name="classification_run_result_organization_id_sequence_fkey",
    ),
    PrimaryKeyConstraint(
        *["organization_id", "sequence"], name="classification_run_result_pkey"
    ),
    Index("classification_run_links", "organization_id", "run_ref"),
    schema="cur",
)
cur_component_detail = Table(
    "component_detail",
    Base.metadata,
    Column("organization_id", UUID, nullable=False),
    Column("edition_id", UUID, nullable=False),
    Column("observation_id", UUID, nullable=False),
    Column("locator", Text, nullable=False),
    Column("component_kind", Text, nullable=False),
    Column("ordinal", Integer, nullable=False),
    Column("identity_status", Text, nullable=False),
    Column("discipline_id", UUID, nullable=True),
    ForeignKeyConstraint(
        ["organization_id", "discipline_id"],
        ["cur.discipline_identity.organization_id", "cur.discipline_identity.id"],
        name="component_detail_organization_id_discipline_id_fkey",
    ),
    ForeignKeyConstraint(
        ["organization_id", "edition_id", "locator"],
        [
            "cur.element.organization_id",
            "cur.element.edition_id",
            "cur.element.locator",
        ],
        name="component_detail_organization_id_edition_id_locator_fkey",
    ),
    ForeignKeyConstraint(
        ["organization_id", "edition_id", "locator"],
        [
            "cur.content_version.organization_id",
            "cur.content_version.edition_id",
            "cur.content_version.locator",
        ],
        name="component_detail_organization_id_edition_id_locator_fkey1",
    ),
    ForeignKeyConstraint(
        ["organization_id", "edition_id", "observation_id"],
        [
            "cur.edition_detail.organization_id",
            "cur.edition_detail.edition_id",
            "cur.edition_detail.observation_id",
        ],
        name="component_detail_organization_id_edition_id_observation_id_fkey",
    ),
    PrimaryKeyConstraint(
        *["organization_id", "edition_id", "observation_id", "locator"],
        name="component_detail_pkey",
    ),
    UniqueConstraint(
        *["organization_id", "edition_id", "observation_id", "ordinal"],
        name="component_detail_organization_id_edition_id_observation_id__key",
    ),
    schema="cur",
)
cur_discipline_identity = Table(
    "discipline_identity",
    Base.metadata,
    Column("organization_id", UUID, nullable=False),
    Column("id", UUID, nullable=False),
    Column("first_observation_id", UUID, nullable=False),
    Column("canonical_name", Text, nullable=False),
    Column("discipline_kind", Text, nullable=False),
    Column("identity_basis", Text, nullable=False),
    Column("basis_ref", Text, nullable=False),
    ForeignKeyConstraint(
        ["organization_id", "first_observation_id"],
        ["cur.edition_detail.organization_id", "cur.edition_detail.observation_id"],
        name="discipline_identity_organization_id_first_observation_id_fkey",
    ),
    PrimaryKeyConstraint(*["organization_id", "id"], name="discipline_identity_pkey"),
    schema="cur",
)
cur_edition_detail = Table(
    "edition_detail",
    Base.metadata,
    Column("organization_id", UUID, nullable=False),
    Column("observation_id", UUID, nullable=False),
    Column("edition_id", UUID, nullable=False),
    Column("document_id", UUID, nullable=False),
    Column("at_revision", BigInteger, nullable=False),
    Column("recorded_at", DateTime(timezone=True), nullable=False),
    Column("actor_id", UUID, nullable=False),
    Column("review", Text, nullable=False),
    Column("fingerprint", Text, nullable=False),
    Column("kind", Text, nullable=False),
    Column("title", Text, nullable=True),
    Column("title_locator", Text, nullable=True),
    ForeignKeyConstraint(
        ["actor_id"], ["gov.actor.id"], name="edition_detail_actor_id_fkey"
    ),
    ForeignKeyConstraint(
        ["organization_id", "document_id"],
        ["cur.document.organization_id", "cur.document.id"],
        name="edition_detail_organization_id_document_id_fkey",
    ),
    ForeignKeyConstraint(
        ["organization_id", "edition_id"],
        ["cur.edition.organization_id", "cur.edition.id"],
        name="edition_detail_organization_id_edition_id_fkey",
    ),
    PrimaryKeyConstraint(
        *["organization_id", "observation_id"], name="edition_detail_pkey"
    ),
    UniqueConstraint(
        *["organization_id", "at_revision"],
        name="edition_detail_organization_id_at_revision_key",
    ),
    UniqueConstraint(
        *["organization_id", "edition_id", "observation_id"],
        name="edition_detail_organization_id_edition_id_observation_id_key",
    ),
    Index(
        "edition_detail_history",
        "organization_id",
        "edition_id",
        "kind",
        text("at_revision DESC"),
    ),
    schema="cur",
)
ext_applies_to = Table(
    "applies_to",
    Base.metadata,
    Column("definition_id", UUID, nullable=False),
    Column("subject_kind", Text, nullable=False),
    ForeignKeyConstraint(
        ["definition_id"],
        ["ext.extension_definition.definition_id"],
        name="applies_to_definition_id_fkey",
    ),
    PrimaryKeyConstraint(*["definition_id", "subject_kind"], name="applies_to_pkey"),
    schema="ext",
)
ext_definition_binding = Table(
    "definition_binding",
    Base.metadata,
    Column("version_id", UUID, nullable=False),
    Column("kind", Text, nullable=False),
    Column("schema_version", Integer, nullable=False),
    Column("organization_id", UUID, nullable=False),
    Column("definition_id", UUID, nullable=False),
    ForeignKeyConstraint(
        ["definition_id", "organization_id", "kind", "schema_version"],
        [
            "ext.extension_definition.definition_id",
            "ext.extension_definition.organization_id",
            "ext.extension_definition.kind",
            "ext.extension_definition.schema_version",
        ],
        name="definition_binding_definition_id_organization_id_kind_sche_fkey",
    ),
    ForeignKeyConstraint(
        ["version_id", "kind", "schema_version"],
        ["ext.revision.version_id", "ext.revision.kind", "ext.revision.schema_version"],
        name="definition_binding_version_id_kind_schema_version_fkey",
    ),
    PrimaryKeyConstraint(
        *["version_id", "organization_id"], name="definition_binding_pkey"
    ),
    schema="ext",
)
ext_extension_definition = Table(
    "extension_definition",
    Base.metadata,
    Column("definition_id", UUID, nullable=False),
    Column("organization_id", UUID, nullable=False),
    Column("kind", Text, nullable=False),
    Column("schema_version", Integer, nullable=False),
    Column("event_no", Integer, nullable=False),
    Column("extension_kind", Text, nullable=False),
    Column("definition", Text, nullable=False),
    Column("status", Text, nullable=False),
    Column("decision_id", UUID, nullable=False),
    Column("descriptor_digest", Text, nullable=False),
    Column("recorded_at", DateTime(timezone=True), nullable=False),
    ForeignKeyConstraint(
        ["decision_id"],
        ["gov.editorial_decision.id"],
        name="extension_definition_decision_id_fkey",
    ),
    ForeignKeyConstraint(
        ["kind", "schema_version"],
        ["ext.contract.kind", "ext.contract.schema_version"],
        name="extension_definition_kind_schema_version_fkey",
    ),
    ForeignKeyConstraint(
        ["organization_id"],
        ["core.organization.id"],
        name="extension_definition_organization_id_fkey",
    ),
    PrimaryKeyConstraint(*["definition_id"], name="extension_definition_pkey"),
    UniqueConstraint(*["decision_id"], name="extension_definition_decision_id_key"),
    UniqueConstraint(
        *["definition_id", "organization_id", "kind", "schema_version"],
        name="extension_definition_definition_id_organization_id_kind_sch_key",
    ),
    UniqueConstraint(
        *["organization_id", "kind", "event_no"],
        name="extension_definition_organization_id_kind_event_no_key",
    ),
    schema="ext",
)
ext_field_vocabulary = Table(
    "field_vocabulary",
    Base.metadata,
    Column("definition_id", UUID, nullable=False),
    Column("field_key", Text, nullable=False),
    Column("vocabulary_id", UUID, nullable=False),
    ForeignKeyConstraint(
        ["definition_id"],
        ["ext.extension_definition.definition_id"],
        name="field_vocabulary_definition_id_fkey",
    ),
    ForeignKeyConstraint(
        ["vocabulary_id"],
        ["ext.vocabulary.vocabulary_id"],
        name="field_vocabulary_vocabulary_id_fkey",
    ),
    PrimaryKeyConstraint(*["definition_id", "field_key"], name="field_vocabulary_pkey"),
    schema="ext",
)
ext_vocabulary = Table(
    "vocabulary",
    Base.metadata,
    Column("vocabulary_id", UUID, nullable=False),
    Column("organization_id", UUID, nullable=True),
    Column("vocabulary_key", Text, nullable=False),
    Column("family", Text, nullable=False),
    Column("name", Text, nullable=False),
    Column("description", Text, nullable=False),
    Column("version", Integer, nullable=False),
    Column("status", Text, nullable=False),
    Column("decision_id", UUID, nullable=True),
    Column("recorded_at", DateTime(timezone=True), nullable=False),
    ForeignKeyConstraint(
        ["decision_id"],
        ["gov.editorial_decision.id"],
        name="vocabulary_decision_id_fkey",
    ),
    ForeignKeyConstraint(
        ["organization_id"],
        ["core.organization.id"],
        name="vocabulary_organization_id_fkey",
    ),
    PrimaryKeyConstraint(*["vocabulary_id"], name="vocabulary_pkey"),
    UniqueConstraint(*["decision_id"], name="vocabulary_decision_id_key"),
    UniqueConstraint(
        *["organization_id", "vocabulary_key", "version"],
        name="vocabulary_organization_id_vocabulary_key_version_key",
        postgresql_nulls_not_distinct=True,
    ),
    UniqueConstraint(
        *["vocabulary_id", "family"], name="vocabulary_vocabulary_id_family_key"
    ),
    schema="ext",
)
ext_vocabulary_value = Table(
    "vocabulary_value",
    Base.metadata,
    Column("value_id", UUID, nullable=False),
    Column("vocabulary_id", UUID, nullable=False),
    Column("family", Text, nullable=False),
    Column("code", Text, nullable=False),
    Column("label", Text, nullable=False),
    Column("description", Text, nullable=True),
    Column("ordinal", Integer, nullable=False),
    Column("scope_kind", Text, nullable=True),
    Column("sensitive", Boolean, nullable=True),
    Column("basis_kind", Text, nullable=True),
    Column("assessment_kind", Text, nullable=True),
    Column("recorded_at", DateTime(timezone=True), nullable=False),
    ForeignKeyConstraint(
        ["vocabulary_id", "family"],
        ["ext.vocabulary.vocabulary_id", "ext.vocabulary.family"],
        name="vocabulary_value_vocabulary_id_family_fkey",
    ),
    PrimaryKeyConstraint(*["value_id"], name="vocabulary_value_pkey"),
    UniqueConstraint(
        *["vocabulary_id", "code"], name="vocabulary_value_vocabulary_id_code_key"
    ),
    UniqueConstraint(
        *["vocabulary_id", "ordinal"], name="vocabulary_value_vocabulary_id_ordinal_key"
    ),
    schema="ext",
)
gov_proposal_event = Table(
    "proposal_event",
    Base.metadata,
    Column("task_id", UUID, nullable=False),
    Column("event_no", Integer, nullable=False),
    Column("revision_id", UUID, nullable=False),
    Column("action", Text, nullable=False),
    Column("actor_id", UUID, nullable=False),
    Column("decision_id", UUID, nullable=True),
    Column("receipt_id", UUID, nullable=True),
    Column("recorded_at", DateTime(timezone=True), nullable=False),
    Column("review_kind", Text, nullable=True),
    ForeignKeyConstraint(
        ["actor_id"], ["gov.actor.id"], name="proposal_event_actor_id_fkey"
    ),
    ForeignKeyConstraint(
        ["decision_id"],
        ["gov.editorial_decision.id"],
        name="proposal_event_decision_id_fkey",
    ),
    ForeignKeyConstraint(
        ["receipt_id"], ["prv.accepted_fact.id"], name="proposal_event_receipt_id_fkey"
    ),
    ForeignKeyConstraint(
        ["task_id", "revision_id"],
        ["gov.proposal_revision.task_id", "gov.proposal_revision.revision_id"],
        name="proposal_event_task_id_revision_id_fkey",
    ),
    PrimaryKeyConstraint(*["task_id", "event_no"], name="proposal_event_pkey"),
    UniqueConstraint(*["decision_id"], name="proposal_event_decision_id_key"),
    UniqueConstraint(*["receipt_id"], name="proposal_event_receipt_id_key"),
    schema="gov",
)
gov_proposal_revision = Table(
    "proposal_revision",
    Base.metadata,
    Column("revision_id", UUID, nullable=False),
    Column("task_id", UUID, nullable=False),
    Column("revision_no", Integer, nullable=False),
    Column("proposal_type", Text, nullable=False),
    Column("prior_id", UUID, nullable=True),
    Column("policy_id", UUID, nullable=False),
    Column("base_version", UUID, nullable=False),
    Column("author_id", UUID, nullable=False),
    Column("note", Text, nullable=False),
    Column("outcome", Text, nullable=False),
    Column("contradiction", Boolean, nullable=False),
    Column("winning_digest", Text, nullable=True),
    Column("basis_digest", Text, nullable=False),
    Column("recorded_at", DateTime(timezone=True), nullable=False),
    ForeignKeyConstraint(
        ["author_id"], ["gov.actor.id"], name="proposal_revision_author_id_fkey"
    ),
    ForeignKeyConstraint(
        ["policy_id"],
        ["prv.source_priority_policy.policy_id"],
        name="proposal_revision_policy_id_fkey",
    ),
    ForeignKeyConstraint(
        ["prior_id"],
        ["gov.proposal_revision.revision_id"],
        name="proposal_revision_prior_id_fkey",
    ),
    ForeignKeyConstraint(
        ["task_id"],
        ["prv.resolution_task.task_id"],
        name="proposal_revision_task_id_fkey",
    ),
    PrimaryKeyConstraint(*["revision_id"], name="proposal_revision_pkey"),
    UniqueConstraint(
        *["task_id", "revision_id"], name="proposal_revision_task_id_revision_id_key"
    ),
    UniqueConstraint(
        *["task_id", "revision_no"], name="proposal_revision_task_id_revision_no_key"
    ),
    schema="gov",
)
prv_resolution_candidate = Table(
    "resolution_candidate",
    Base.metadata,
    Column("revision_id", UUID, nullable=False),
    Column("claim_id", UUID, nullable=False),
    Column("source_id", UUID, nullable=True),
    Column("observation_id", UUID, nullable=True),
    Column("fragment_id", UUID, nullable=True),
    Column("priority", Integer, nullable=True),
    Column("value_digest", Text, nullable=True),
    Column("evidence", JSONB, nullable=False),
    Column("gap", Text, nullable=True),
    ForeignKeyConstraint(
        ["claim_id"], ["prv.claim.id"], name="resolution_candidate_claim_id_fkey"
    ),
    ForeignKeyConstraint(
        ["fragment_id"],
        ["prv.document_fragment.id"],
        name="resolution_candidate_fragment_id_fkey",
    ),
    ForeignKeyConstraint(
        ["observation_id"],
        ["prv.observation.id"],
        name="resolution_candidate_observation_id_fkey",
    ),
    ForeignKeyConstraint(
        ["revision_id"],
        ["gov.proposal_revision.revision_id"],
        name="resolution_candidate_revision_id_fkey",
    ),
    ForeignKeyConstraint(
        ["source_id"], ["prv.source.id"], name="resolution_candidate_source_id_fkey"
    ),
    PrimaryKeyConstraint(
        *["revision_id", "claim_id"], name="resolution_candidate_pkey"
    ),
    schema="prv",
)
prv_resolution_task = Table(
    "resolution_task",
    Base.metadata,
    Column("task_id", UUID, nullable=False),
    Column("organization_id", UUID, nullable=False),
    Column("subject_kind", Text, nullable=False),
    Column("subject_id", UUID, nullable=False),
    Column("predicate", Text, nullable=False),
    Column("valid_on", Date, nullable=False),
    Column("priority", Text, nullable=False),
    Column("author_id", UUID, nullable=False),
    Column("recorded_at", DateTime(timezone=True), nullable=False),
    ForeignKeyConstraint(
        ["author_id"], ["gov.actor.id"], name="resolution_task_author_id_fkey"
    ),
    ForeignKeyConstraint(
        ["predicate"], ["prv.predicate.code"], name="resolution_task_predicate_fkey"
    ),
    ForeignKeyConstraint(
        ["subject_kind", "subject_id"],
        ["idn.identity.entity_kind", "idn.identity.entity_id"],
        name="resolution_task_subject_kind_subject_id_fkey",
    ),
    PrimaryKeyConstraint(*["task_id"], name="resolution_task_pkey"),
    schema="prv",
)
prv_source_priority_policy = Table(
    "source_priority_policy",
    Base.metadata,
    Column("policy_id", UUID, nullable=False),
    Column("organization_id", UUID, nullable=False),
    Column("subject_kind", Text, nullable=False),
    Column("predicate", Text, nullable=False),
    Column("version", Integer, nullable=False),
    Column("valid_from", Date, nullable=False),
    Column("valid_to", Date, nullable=False),
    Column("recorded_at", DateTime(timezone=True), nullable=False),
    Column("decision_id", UUID, nullable=False),
    Column("tie_breaker", Text, nullable=False),
    ForeignKeyConstraint(
        ["decision_id"],
        ["gov.editorial_decision.id"],
        name="source_priority_policy_decision_id_fkey",
    ),
    ForeignKeyConstraint(
        ["predicate"],
        ["prv.predicate.code"],
        name="source_priority_policy_predicate_fkey",
    ),
    PrimaryKeyConstraint(*["policy_id"], name="source_priority_policy_pkey"),
    UniqueConstraint(*["decision_id"], name="source_priority_policy_decision_id_key"),
    UniqueConstraint(
        *["organization_id", "subject_kind", "predicate", "version"],
        name="source_priority_policy_organization_id_subject_kind_predica_key",
    ),
    schema="prv",
)
prv_source_priority_rank = Table(
    "source_priority_rank",
    Base.metadata,
    Column("policy_id", UUID, nullable=False),
    Column("source_id", UUID, nullable=False),
    Column("priority", Integer, nullable=False),
    ForeignKeyConstraint(
        ["policy_id"],
        ["prv.source_priority_policy.policy_id"],
        name="source_priority_rank_policy_id_fkey",
    ),
    ForeignKeyConstraint(
        ["source_id"], ["prv.source.id"], name="source_priority_rank_source_id_fkey"
    ),
    PrimaryKeyConstraint(*["policy_id", "source_id"], name="source_priority_rank_pkey"),
    schema="prv",
)
