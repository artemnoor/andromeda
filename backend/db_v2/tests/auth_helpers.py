"""Reusable trusted setup helpers for integration tests (actors, grants, sessions, provenance)."""
from __future__ import annotations

import secrets
import uuid

from test_m1_foundation import insert_grant


def setup_org_roles(
    db,
    organization_id: str,
    *,
    ingest: bool = True,
    edit: bool = True,
    decide: bool = True,
    read: bool = False,
    administer: bool = False,
) -> dict:
    """Create separate importer/reviewer/editor actors with grants and issue sessions after all grants."""
    specs: dict[str, dict] = {}
    for role_key, permissions in (
        ("importer", ["ingest"] if ingest else []),
        ("reviewer", ["decide"] if decide else []),
        ("editor", ["edit", "publish"] if edit else []),
        ("reader", ["read"] if read else []),
        ("service", ["administer"] if administer else []),
    ):
        if not permissions:
            continue
        actor_name = f"{role_key}-{secrets.token_hex(4)}"
        with db.admin() as admin:
            actor_id = db.create_actor(admin, actor_name, "editor" if role_key != "service" else "service")
            admin.commit()
        for permission in permissions:
            with db.admin() as admin:
                insert_grant(
                    admin,
                    organization_id=organization_id,
                    actor_id=actor_id,
                    permission=permission,
                    module_scope="unrestricted",
                    object_scope="unrestricted",
                    operation_scope=f"explicit:{permission}",
                    release_scope="unrestricted",
                    data_status_scope="unrestricted",
                )
                admin.commit()
        specs[role_key] = {"actor_id": actor_id, "permissions": permissions}
    # All grants inserted: issue server sessions with current epoch.
    for role_key, spec in specs.items():
        spec["token"] = db.issue_token_for(role_key, spec["actor_id"], [role_key], organization_id)
    specs["organization_id"] = organization_id
    return specs


def seed_provenance(
    db,
    organization_id: str,
    roles: dict,
    *,
    label: str | None = None,
    payload: bytes | None = None,
    raw_value: str | None = None,
    observed_at: str = "2026-12-12T09:02:52+00:00",
    decision_kind: str = "accept",
    rationale: str = "trusted test fixture decision",
) -> dict:
    """Register an immutable source/artifact/edition/observation and a reviewer decision."""
    label = label or secrets.token_hex(4)
    # Supplier labels and document numbers may repeat at different schools.
    # Keep the original payload and bind the issuer to this school's source.
    source_key = f"fixture-{organization_id}-{label}"
    payload = payload if payload is not None else f'{{"fixture":"{label}"}}\n'.encode()
    raw_value = raw_value if raw_value is not None else payload.decode("utf-8").strip()
    importer = roles["importer"]["token"]
    reviewer = roles["reviewer"]["token"]
    with db.connect("importer", autocommit=True) as conn:
        source_id = conn.execute(
            "SELECT prv.register_source(%s,%s::uuid,%s,%s,'document_repository','official_primary','unknown',NULL)",
            (importer, organization_id, source_key, f"Fixture source {label}"),
        ).fetchone()[0]
        artifact_id = conn.execute(
            """SELECT prv.ingest_artifact(%s,%s::uuid,%s::uuid,%s,%s,%s::timestamptz,
                'application/json',%s,'stored','fixture')""",
            (importer, organization_id, source_id,
             f"https://example.test/fixture/{label}", f"https://example.test/fixture/{label}",
             observed_at, payload),
        ).fetchone()[0]
        edition_id = conn.execute(
            """SELECT prv.register_document_edition(%s,%s::uuid,%s::uuid,
                'source',%s::uuid,%s,'fixture',%s,NULL,NULL,%s,'2026-12-12')""",
            (importer, organization_id, artifact_id, source_id,
             f"Fixture document {label}", f"fixture-{label}", label),
        ).fetchone()[0]
        observation_id = conn.execute(
            """SELECT prv.record_observation(%s,%s::uuid,%s::uuid,%s::uuid,
                'line','1',%s,%s,'import',%s::timestamptz,'ok','known','fixture')""",
            (importer, organization_id, artifact_id, edition_id,
             raw_value, f"fixture-{label}", observed_at),
        ).fetchone()[0]
    with db.connect("reviewer", autocommit=True) as conn:
        decision_id = conn.execute(
            "SELECT gov.create_decision(%s,%s::uuid,%s,ARRAY['fixture']::text[],%s,'{}'::text[],NULL,NULL,%s)",
            (reviewer, organization_id, decision_kind, rationale, f"fixture-decision-{label}"),
        ).fetchone()[0]
    return {
        "source_id": str(source_id),
        "artifact_id": str(artifact_id),
        "edition_id": str(edition_id),
        "observation_id": str(observation_id),
        "decision_id": str(decision_id),
    }


def create_org_with_provenance(db, org_id: str | None = None, *, label: str = "org") -> dict:
    org_id = org_id or str(uuid.uuid4())
    roles = setup_org_roles(db, org_id)
    prov = seed_provenance(db, org_id, roles, label=f"{label}-{secrets.token_hex(3)}")
    with db.connect("editor", autocommit=True) as conn:
        result = conn.execute(
            """SELECT core.create_organization(%s,%s::uuid,%s,'university',NULL,'https://example.test','active',
                NULL,NULL,false,false,%s::uuid,%s::uuid,%s)""",
            (roles["editor"]["token"], org_id, f"Organization {label}",
             prov["observation_id"], prov["decision_id"], f"create-org-{label}-{secrets.token_hex(3)}"),
        ).fetchone()[0]
    return {"org_id": org_id, "roles": roles, "prov": prov, "organization": result}
