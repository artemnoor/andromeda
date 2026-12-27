"""Complete declarative constraints and stand-alone indexes after class registration.

SQL migration files remain authoritative. SQL-only CHECKs, constraint triggers and
index definitions are independently pinned in the PostgreSQL contract tests.
"""
from sqlalchemy import ForeignKeyConstraint, Index, UniqueConstraint, text


def register(metadata):
    record = metadata.tables["ing.idempotency_record"]
    Index("idempotency_capture_idx", record.c.capture_tx,
          postgresql_where=text("(state = 'in_progress'::text)"))
    redirect = metadata.tables["idn.identity_redirect"]
    Index("identity_split_target_idx", redirect.c.to_kind, redirect.c.to_id,
          postgresql_where=text("(relation_kind = 'split'::text)"))
    t = metadata.tables["cls.taxonomy_category"]
    t.append_constraint(
        ForeignKeyConstraint(
            ["taxonomy_version_id", "parent_category_id"],
            ["cls.taxonomy_category.taxonomy_version_id", "cls.taxonomy_category.id"],
            name="taxonomy_category_taxonomy_version_id_parent_category_id_fkey",
        )
    )
    t.append_constraint(
        UniqueConstraint("taxonomy_version_id", "code", name="taxonomy_category_taxonomy_version_id_code_key")
    )
    t.append_constraint(
        UniqueConstraint("taxonomy_version_id", "id", name="taxonomy_category_taxonomy_version_id_id_key")
    )

    t.append_constraint(
        UniqueConstraint("taxonomy_version_id", "ordinal", name="taxonomy_position")
    )

    t = metadata.tables["cls.taxonomy_version"]
    Index("cls_taxonomy_version_taxonomy_idx", t.c.taxonomy_id, t.c.status)
    t.append_constraint(
        UniqueConstraint(
            "taxonomy_id", "version_label", name="taxonomy_version_taxonomy_id_version_label_key"
        )
    )

    t = metadata.tables["core.campus_organization"]
    Index("campus_organization_campus_idx", t.c.campus_id, t.c.target_organization_id, t.c.role)

    t = metadata.tables["core.campus_version"]
    Index("campus_version_entity_idx", t.c.entity_id, t.c.recorded_at.desc())

    t = metadata.tables["core.entity_designation"]
    t.append_constraint(
        ForeignKeyConstraint(
            ["subject_kind", "subject_id"],
            ["idn.identity.entity_kind", "idn.identity.entity_id"],
            name="entity_designation_subject_kind_subject_id_fkey",
        )
    )
    Index("entity_designation_subject_idx", t.c.subject_kind, t.c.subject_id, t.c.designation_kind)

    t = metadata.tables["core.external_organization_version"]
    t.append_constraint(
        ForeignKeyConstraint(
            ["entity_id", "organization_id"],
            ["core.external_organization.id", "core.external_organization.organization_id"],
            name="external_organization_version_entity_id_organization_id_fkey",
        )
    )
    Index("external_organization_version_entity_idx", t.c.entity_id, t.c.recorded_at.desc())

    t = metadata.tables["core.joint_agreement"]
    t.append_constraint(
        ForeignKeyConstraint(["program_id"], ["prg.program.id"], name="joint_agreement_program_fk")
    )

    t = metadata.tables["core.joint_agreement_participant"]
    Index(
        "joint_agreement_participant_agreement_idx",
        t.c.agreement_id,
        t.c.participant_organization_id,
        t.c.role,
    )

    t = metadata.tables["core.joint_agreement_version"]
    Index("joint_agreement_version_entity_idx", t.c.entity_id, t.c.recorded_at.desc())

    t = metadata.tables["core.org_relation"]
    Index("org_relation_from_idx", t.c.organization_id, t.c.relation_kind, t.c.from_kind, t.c.from_id)
    Index("org_relation_predecessor_idx", t.c.supersedes_id, postgresql_where=t.c.supersedes_id.is_not(None))
    Index("org_relation_to_idx", t.c.organization_id, t.c.relation_kind, t.c.to_kind, t.c.to_id)

    t = metadata.tables["core.org_unit_version"]
    t.append_constraint(
        ForeignKeyConstraint(
            ["entity_id", "organization_id"],
            ["core.org_unit.id", "core.org_unit.organization_id"],
            name="org_unit_version_entity_id_organization_id_fkey",
        )
    )
    Index("org_unit_version_entity_idx", t.c.entity_id, t.c.recorded_at.desc())

    t = metadata.tables["core.organization_version"]
    Index("organization_version_entity_idx", t.c.entity_id, t.c.recorded_at.desc())

    t = metadata.tables["gov.editorial_decision"]
    Index(
        "editorial_decision_idempotency",
        t.c.organization_id,
        t.c.decision_kind,
        t.c.idempotency_key,
        unique=True,
        postgresql_where=text("(idempotency_key IS NOT NULL)"),
    )

    t = metadata.tables["idn.external_identifier"]
    t.append_constraint(
        ForeignKeyConstraint(
            ["subject_kind", "subject_id"],
            ["idn.identity.entity_kind", "idn.identity.entity_id"],
            name="external_identifier_subject_kind_subject_id_fkey",
        )
    )
    Index(
        "external_identifier_scoped_key_idx",
        t.c.scheme,
        t.c.issuer,
        t.c.publisher_kind,
        t.c.publisher_id,
        t.c.organization_scope_id,
        t.c.entity_type,
        t.c.value,
    )

    t = metadata.tables["idn.identity_change"]
    t.append_constraint(
        UniqueConstraint("reverted_by_change_id", name="identity_change_reverted_by_change_id_key")
    )
    t.append_constraint(UniqueConstraint("reverts_change_id", name="identity_change_reverts_change_id_key"))

    t = metadata.tables["idn.identity_change_source"]
    t.append_constraint(
        ForeignKeyConstraint(
            ["entity_kind", "entity_id"],
            ["idn.identity.entity_kind", "idn.identity.entity_id"],
            name="identity_change_source_entity_kind_entity_id_fkey",
        )
    )

    t = metadata.tables["idn.identity_change_target"]
    t.append_constraint(
        ForeignKeyConstraint(
            ["entity_kind", "entity_id"],
            ["idn.identity.entity_kind", "idn.identity.entity_id"],
            name="identity_change_target_entity_kind_entity_id_fkey",
        )
    )

    t = metadata.tables["idn.identity_match"]
    t.append_constraint(
        ForeignKeyConstraint(
            ["target_kind", "target_id"],
            ["idn.identity.entity_kind", "idn.identity.entity_id"],
            name="identity_match_target_kind_target_id_fkey",
        )
    )
    Index(
        "identity_match_active_confirmed",
        t.c.organization_id,
        t.c.target_kind,
        t.c.target_id,
        t.c.candidate_kind,
        t.c.candidate_id,
        unique=True,
        postgresql_where=text("((match_status = 'confirmed'::text) AND (retracted_at IS NULL))"),
    )

    t = metadata.tables["idn.identity_redirect"]
    t.append_constraint(
        ForeignKeyConstraint(
            ["from_kind", "from_id"],
            ["idn.identity.entity_kind", "idn.identity.entity_id"],
            name="identity_redirect_from_kind_from_id_fkey",
        )
    )
    t.append_constraint(
        ForeignKeyConstraint(
            ["to_kind", "to_id"],
            ["idn.identity.entity_kind", "idn.identity.entity_id"],
            name="identity_redirect_to_kind_to_id_fkey",
        )
    )
    t.append_constraint(
        UniqueConstraint(
            "from_kind",
            "from_id",
            "to_kind",
            "to_id",
            "change_id",
            name="identity_redirect_from_kind_from_id_to_kind_to_id_change_id_key",
        )
    )

    t = metadata.tables["ing.ingestion_run"]
    t.append_constraint(
        UniqueConstraint("organization_id", "run_key", name="ingestion_run_organization_id_run_key_key")
    )

    t = metadata.tables["ing.quarantine_item"]
    t.append_constraint(
        UniqueConstraint(
            "run_id",
            "family",
            "source_line",
            "reason",
            name="quarantine_item_run_id_family_source_line_reason_key",
        )
    )

    t = metadata.tables["prg.classifier_entry"]
    t.append_constraint(
        UniqueConstraint(
            "classifier_key",
            "classifier_version",
            "code",
            "level_code",
            name="classifier_entry_classifier_key_classifier_version_code_lev_key",
        )
    )

    t = metadata.tables["prg.direction"]
    t.append_constraint(UniqueConstraint("id", "organization_id", name="direction_id_organization_id_key"))

    t = metadata.tables["prg.direction_version"]
    t.append_constraint(
        ForeignKeyConstraint(
            ["entity_id", "organization_id"],
            ["prg.direction.id", "prg.direction.organization_id"],
            name="direction_version_entity_id_organization_id_fkey",
        )
    )
    Index("direction_version_code_idx", t.c.organization_id, t.c.level_code, t.c.official_code)
    Index("direction_version_entity_idx", t.c.entity_id, t.c.recorded_at.desc())

    t = metadata.tables["prg.education_standard_version"]
    Index("education_standard_version_entity_idx", t.c.entity_id, t.c.recorded_at.desc())

    t = metadata.tables["prg.implementation"]
    t.append_constraint(UniqueConstraint("id", "program_id", name="implementation_id_program_id_key"))

    t = metadata.tables["prg.implementation_participant"]
    t.append_constraint(
        UniqueConstraint("implementation_id", "agreement_participant_id", name="implementation_member_key")
    )
    Index(
        "direct_member_key", t.c.implementation_id, t.c.organization_id, t.c.role, unique=True,
        postgresql_where=text(
            "agreement_participant_id IS NULL AND "
            "id <> prg._legacy_member_id(implementation_id, organization_id, role)"
        ),
    )

    t = metadata.tables["prg.implementation_version"]
    t.append_constraint(
        ForeignKeyConstraint(
            ["entity_id", "program_id"],
            ["prg.implementation.id", "prg.implementation.program_id"],
            name="implementation_version_entity_id_program_id_fkey",
        )
    )
    Index("implementation_version_entity_idx", t.c.entity_id, t.c.recorded_at.desc())

    t = metadata.tables["prg.profile"]
    t.append_constraint(UniqueConstraint("id", "program_id", name="profile_id_program_id_key"))

    t = metadata.tables["prg.profile_version"]
    t.append_constraint(
        ForeignKeyConstraint(
            ["entity_id", "program_id"],
            ["prg.profile.id", "prg.profile.program_id"],
            name="profile_version_entity_id_program_id_fkey",
        )
    )
    Index("profile_version_entity_idx", t.c.entity_id, t.c.recorded_at.desc())

    t = metadata.tables["prg.program_owner"]
    t.append_constraint(
        UniqueConstraint(
            "program_id", "organization_id", "role", name="program_owner_program_id_organization_id_role_key"
        )
    )

    t = metadata.tables["prg.program_version"]
    Index("program_version_entity_idx", t.c.entity_id, t.c.recorded_at.desc())

    t = metadata.tables["prv.accepted_fact"]
    t.append_constraint(
        ForeignKeyConstraint(
            ["subject_kind", "subject_id"],
            ["idn.identity.entity_kind", "idn.identity.entity_id"],
            name="accepted_fact_subject_kind_subject_id_fkey",
        )
    )
    Index("accepted_fact_predecessor_idx", t.c.supersedes_id, postgresql_where=t.c.supersedes_id.is_not(None))
    Index(
        "accepted_fact_version_predicate_idx",
        t.c.canonical_target_kind,
        t.c.canonical_version_id,
        t.c.predicate,
        postgresql_where=text("(status = 'accepted'::text)"),
    )

    t = metadata.tables["prv.accepted_fact_claim"]
    Index("accepted_fact_claim_claim_idx", t.c.claim_id)

    t = metadata.tables["prv.accepted_fact_scope"]
    t.append_constraint(
        UniqueConstraint(
            "accepted_fact_id",
            "scope_kind",
            "scope_id",
            name="accepted_fact_scope_identity",
            postgresql_nulls_not_distinct=True,
        )
    )

    t = metadata.tables["prv.claim"]
    Index("claim_observation_idx", t.c.observation_id)
    Index("claim_organization_idx", t.c.organization_id)

    t = metadata.tables["prv.claim_scope"]
    t.append_constraint(
        UniqueConstraint(
            "claim_id",
            "scope_kind",
            "scope_id",
            name="claim_scope_identity",
            postgresql_nulls_not_distinct=True,
        )
    )

    t = metadata.tables["prv.document"]
    Index(
        "document_number_scoped",
        t.c.issuer_kind,
        t.c.issuer_id,
        t.c.series,
        t.c.document_number,
        unique=True,
        postgresql_where=text("(document_number IS NOT NULL AND series IS NOT NULL)"),
    )

    t = metadata.tables["prv.document_edition"]
    t.append_constraint(
        UniqueConstraint(
            "document_id", "edition_label", name="document_edition_document_id_edition_label_key"
        )
    )

    t = metadata.tables["prv.document_fragment"]
    t.append_constraint(
        UniqueConstraint(
            "edition_id",
            "artifact_id",
            "locator_type",
            "locator_value",
            "fragment_digest",
            name="document_fragment_identity",
            postgresql_nulls_not_distinct=True,
        )
    )

    t = metadata.tables["prv.evidence_link"]
    Index("evidence_link_claim_observation_idx", t.c.claim_id, t.c.observation_id)

    t = metadata.tables["prv.observation"]
    Index("observation_organization_idx", t.c.organization_id)
    t.append_constraint(
        UniqueConstraint(
            "artifact_id",
            "fragment_id",
            "dataset_name",
            "extraction_method",
            "observed_at",
            "extraction_status",
            "epistemic_status",
            "raw_value_digest",
            name="observation_natural_identity",
            postgresql_nulls_not_distinct=True,
        )
    )

    t = metadata.tables["prv.source_artifact"]
    Index(
        "source_artifact_digest_identity",
        t.c.source_id,
        t.c.artifact_kind,
        t.c.sha256,
        unique=True,
        postgresql_where=text("(sha256 IS NOT NULL)"),
    )

    t = metadata.tables["pub.release"]
    t.append_constraint(
        UniqueConstraint(
            "scope_org_id", "channel", "release_key", name="release_scope_org_id_channel_release_key_key"
        )
    )

    t = metadata.tables["pub.release_activation"]
    Index(
        "release_activation_one_active",
        t.c.channel,
        t.c.scope_org_id,
        unique=True,
        postgresql_where=text("(status = 'active'::text)"),
    )

    t = metadata.tables["pub.release_manifest_entry"]
    Index("manifest_subject_idx", t.c.subject_ref, t.c.release_id, t.c.component_kind, unique=True)
    Index("manifest_legacy_subject_idx", t.c.release_id, t.c.component_kind, postgresql_where=text("(subject_ref IS NULL)"))
    Index("release_legacy_entry_idx", t.c.release_id, postgresql_where=text("(canonicalization_version = 1)"))
    t.append_constraint(
        UniqueConstraint(
            "release_id",
            "component_kind",
            "row_version_ref",
            name="release_manifest_entry_release_id_component_kind_row_versio_key",
        )
    )

    t = metadata.tables["pub.release_validation"]
    t.append_constraint(
        ForeignKeyConstraint(
            ["policy_key", "policy_version"],
            ["pub.publication_policy.policy_key", "pub.publication_policy.policy_version"],
            name="release_validation_policy_key_policy_version_fkey",
        )
    )
