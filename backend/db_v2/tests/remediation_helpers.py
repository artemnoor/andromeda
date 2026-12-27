"""Helpers for Stage 05.1.1 remediation regression tests (synthetic data only)."""
from __future__ import annotations

import secrets
import uuid

from auth_helpers import seed_provenance, setup_org_roles
from psycopg.types.json import Jsonb

from andromeda_db2 import operations_publication as ops
from andromeda_db2.adapters.bmstu import _record_version_facts


def make_org(db, label: str = "org", *, extra_roles: bool = True) -> dict:
    org_id = str(uuid.uuid4())
    roles = setup_org_roles(
        db, org_id, ingest=True, edit=True, decide=True, read=extra_roles,
        administer=False,
    )
    prov = seed_provenance(db, org_id, roles, label=label)
    with db.connect("editor", autocommit=True) as c:
        result = c.execute(
            """SELECT core.create_organization(%s,%s::uuid,%s,'university',NULL,
                'https://example.test','active',NULL,NULL,false,false,
                %s::uuid,%s::uuid,%s)""",
            (
                roles["editor"]["token"], org_id, f"Audit Organization {label}",
                prov["observation_id"], prov["decision_id"],
                f"create-org-{label}-{secrets.token_hex(4)}",
            ),
        ).fetchone()[0]
    with db.connect("importer", autocommit=True) as importer_conn, \
         db.connect("editor", autocommit=True) as editor_conn:
        _record_version_facts(
            importer_conn=importer_conn,
            importer_token=roles["importer"]["token"],
            editor_conn=editor_conn,
            editor_token=roles["editor"]["token"],
            org_id=org_id,
            decision_id=prov["decision_id"],
            observation_id=prov["observation_id"],
            kind="organization",
            entity_id=org_id,
            version_id=str(result["version_id"]),
            fields={"official_name": f"Audit Organization {label}", "status": "active"},
            key=f"{label}:organization",
        )
    return {
        "org_id": org_id, "roles": roles, "prov": prov,
        "org_version_id": str(result["version_id"]), "entity_id": str(result["entity_id"]),
    }


def _facts(importer_conn, editor_conn, org_id, roles, prov, kind, entity_id, version_id,
           fields, key):
    _record_version_facts(
        importer_conn=importer_conn,
        importer_token=roles["importer"]["token"],
        editor_conn=editor_conn,
        editor_token=roles["editor"]["token"],
        org_id=org_id,
        decision_id=prov["decision_id"],
        observation_id=prov["observation_id"],
        kind=kind,
        entity_id=str(entity_id),
        version_id=str(version_id),
        fields=fields,
        key=key,
    )


def add_full_dataset(db, org: dict, *, label: str = "ds",
                     with_extra_program: bool = False,
                     with_second_unit: bool = False) -> dict:
    org_id = org["org_id"]
    roles = org["roles"]
    prov = org["prov"]
    tok = roles["editor"]["token"]
    obs = prov["observation_id"]
    dec = prov["decision_id"]
    out: dict = {"components": [("organization", org["org_version_id"])]}
    importer_conn = db.connect("importer", autocommit=True)
    editor_conn = db.connect("editor", autocommit=True)
    try:
        campus = editor_conn.execute(
            """SELECT core.create_campus(%s,%s::uuid,'Main campus','known','Moscow','Moscow',
                NULL,NULL,'active',NULL,NULL,false,false,%s::uuid,%s::uuid,%s)""",
            (tok, org_id, obs, dec, f"{label}-campus-{secrets.token_hex(3)}"),
        ).fetchone()[0]
        out["campus"] = {"entity_id": str(campus["entity_id"]), "version_id": str(campus["version_id"])}
        out["components"].append(("campus", out["campus"]["version_id"]))
        _facts(importer_conn, editor_conn, org_id, roles, prov, "campus",
               campus["entity_id"], campus["version_id"],
               {"name": "Main campus", "status": "active"}, f"{label}:campus")

        unit = editor_conn.execute(
            """SELECT core.create_org_unit(%s,%s::uuid,'department','Department One','01',
                'known','active','main_unit','Audit unit',NULL,NULL,false,false,
                %s::uuid,%s::uuid,%s)""",
            (tok, org_id, obs, dec, f"{label}-unit1-{secrets.token_hex(3)}"),
        ).fetchone()[0]
        out["unit"] = {"entity_id": str(unit["entity_id"]), "version_id": str(unit["version_id"])}
        out["components"].append(("org_unit", out["unit"]["version_id"]))
        _facts(importer_conn, editor_conn, org_id, roles, prov, "org_unit",
               unit["entity_id"], unit["version_id"],
               {"name": "Department One", "official_code": "01", "status": "active"}, f"{label}:unit1")

        rel_id = editor_conn.execute(
            """SELECT core.create_org_relation(%s,%s::uuid,'legal_membership','org_unit',%s::uuid,
                'organization',%s::uuid,false,'verified',NULL,NULL,false,false,NULL,NULL,
                %s::uuid,%s::uuid,%s)""",
            (tok, org_id, unit["entity_id"], org_id, obs, dec,
             f"{label}-rel-{secrets.token_hex(3)}"),
        ).fetchone()[0]
        out["org_relation_id"] = str(rel_id)
        out["components"].append(("org_relation", str(rel_id)))

        desig_id = editor_conn.execute(
            """SELECT core.add_designation(%s,%s::uuid,'organization',%s::uuid,%s,'official','ru',
                NULL,NULL,false,false,'active',NULL,%s::uuid,%s::uuid,%s)""",
            (tok, org_id, org_id, f"Audit Organization {label}", obs, dec,
             f"{label}-desig-{secrets.token_hex(3)}"),
        ).fetchone()[0]
        out["designation_id"] = str(desig_id)
        out["components"].append(("designation", str(desig_id)))

        direction = editor_conn.execute(
            """SELECT prg.create_direction(%s,%s::uuid,'bachelor','02.03.01','Audit Direction',
                NULL,NULL,'active',NULL,NULL,false,false,%s::uuid,%s::uuid,%s)""",
            (tok, org_id, obs, dec, f"{label}-dir-{secrets.token_hex(3)}"),
        ).fetchone()[0]
        out["direction"] = {"entity_id": str(direction["entity_id"]), "version_id": str(direction["version_id"])}
        out["components"].append(("direction", out["direction"]["version_id"]))
        _facts(importer_conn, editor_conn, org_id, roles, prov, "direction",
               direction["entity_id"], direction["version_id"],
               {"official_code": "02.03.01", "name": "Audit Direction", "status": "active"},
               f"{label}:direction")

        program = editor_conn.execute(
            """SELECT prg.create_program(%s,%s::uuid,%s::uuid,'Audit Program','main','active',
                2026,'Audit program',NULL,NULL,false,false,%s::uuid,%s::uuid,%s)""",
            (tok, org_id, direction["entity_id"], obs, dec,
             f"{label}-prog-{secrets.token_hex(3)}"),
        ).fetchone()[0]
        out["program"] = {
            "entity_id": str(program["entity_id"]), "version_id": str(program["version_id"]),
            "owner_id": str(program["owner_id"]),
        }
        out["components"].append(("program", out["program"]["version_id"]))
        out["components"].append(("program_owner", out["program"]["owner_id"]))
        _facts(importer_conn, editor_conn, org_id, roles, prov, "program",
               program["entity_id"], program["version_id"],
               {"name": "Audit Program", "program_kind": "main", "status": "active",
                "first_admission_year": 2026}, f"{label}:program")

        pu = editor_conn.execute(
            """SELECT prg.add_program_unit(%s,%s::uuid,%s::uuid,%s::uuid,'delivery',NULL,NULL,
                false,false,%s::uuid,%s::uuid,%s)""",
            (tok, org_id, program["entity_id"], unit["entity_id"], obs, dec,
             f"{label}-pu-{secrets.token_hex(3)}"),
        ).fetchone()[0]
        out["program_unit_id"] = str(pu)
        out["components"].append(("program_unit", str(pu)))

        profile = editor_conn.execute(
            """SELECT prg.create_profile(%s,%s::uuid,%s::uuid,'Audit Profile','P-01','known',
                'profile','active',NULL,NULL,false,false,%s::uuid,%s::uuid,%s)""",
            (tok, org_id, program["entity_id"], obs, dec,
             f"{label}-prof-{secrets.token_hex(3)}"),
        ).fetchone()[0]
        out["profile"] = {"entity_id": str(profile["entity_id"]), "version_id": str(profile["version_id"])}
        out["components"].append(("profile", out["profile"]["version_id"]))
        _facts(importer_conn, editor_conn, org_id, roles, prov, "profile",
               profile["entity_id"], profile["version_id"],
               {"name": "Audit Profile", "profile_code": "P-01"}, f"{label}:profile")

        impl = editor_conn.execute(
            """SELECT prg.create_implementation(%s,%s::uuid,%s::uuid,2026,%s::uuid,
                'очная','known','ru','known',NULL,NULL,NULL,'known',NULL,'unknown',NULL,'active',
                NULL,NULL,false,false,%s::uuid,%s::uuid,%s)""",
            (tok, org_id, program["entity_id"], profile["entity_id"], obs, dec,
             f"{label}-impl-{secrets.token_hex(3)}"),
        ).fetchone()[0]
        out["implementation"] = {"entity_id": str(impl["entity_id"]), "version_id": str(impl["version_id"])}
        out["components"].append(("implementation", out["implementation"]["version_id"]))
        _facts(importer_conn, editor_conn, org_id, roles, prov, "implementation",
               impl["entity_id"], impl["version_id"],
               {"study_form": "очная", "language": "ru", "admission_year": 2026,
                "status": "active"}, f"{label}:implementation")

        iu = editor_conn.execute(
            """SELECT prg.add_implementation_unit(%s,%s::uuid,%s::uuid,%s::uuid,'delivery',
                NULL,NULL,false,false,%s::uuid,%s::uuid,%s)""",
            (tok, org_id, impl["entity_id"], unit["entity_id"], obs, dec,
             f"{label}-iu-{secrets.token_hex(3)}"),
        ).fetchone()[0]
        out["implementation_unit_id"] = str(iu)
        out["components"].append(("implementation_unit", str(iu)))

        ic = editor_conn.execute(
            """SELECT prg.add_implementation_campus(%s,%s::uuid,%s::uuid,%s::uuid,'delivery',
                NULL,NULL,false,false,%s::uuid,%s::uuid,%s)""",
            (tok, org_id, impl["entity_id"], campus["entity_id"], obs, dec,
             f"{label}-ic-{secrets.token_hex(3)}"),
        ).fetchone()[0]
        out["implementation_campus_id"] = str(ic)
        out["components"].append(("implementation_campus", str(ic)))

        tax_id = editor_conn.execute(
            """SELECT cls.create_taxonomy(%s,%s::uuid,%s,%s,'Audit taxonomy',NULL,'active',
                %s::uuid,%s::uuid,%s)""",
            (tok, org_id, f"audit-tax-{label}-{secrets.token_hex(3)}", f"Audit taxonomy {label}",
             obs, dec, f"{label}-tax-{secrets.token_hex(3)}"),
        ).fetchone()[0]
        with db.admin() as admin:
            artifact_sha = admin.execute(
                "SELECT sha256 FROM prv.source_artifact WHERE id=%s::uuid", (prov["artifact_id"],)
            ).fetchone()[0]
        with editor_conn.transaction():
            tv_id = editor_conn.execute(
                """SELECT cls.create_taxonomy_version(%s,%s::uuid,%s::uuid,'v1',%s,clock_timestamp(),
                    'published',NULL,NULL,false,false,NULL,%s::uuid,%s::uuid,%s)""",
                (tok, org_id, tax_id, artifact_sha, obs, dec,
                 f"{label}-tv-{secrets.token_hex(3)}"),
            ).fetchone()[0]
            tc_id = editor_conn.execute(
                """SELECT cls.create_taxonomy_category(%s,%s::uuid,%s::uuid,'CAT-1','Category One',
                    'Definition one',1,NULL,%s::uuid,%s::uuid,%s)""",
                (tok, org_id, tv_id, obs, dec, f"{label}-tc-{secrets.token_hex(3)}"),
            ).fetchone()[0]
        out["taxonomy"] = {"taxonomy_id": str(tax_id), "version_id": str(tv_id), "category_id": str(tc_id)}
        out["components"].append(("taxonomy_version", str(tv_id)))
        out["components"].append(("taxonomy_category", str(tc_id)))
        _facts(importer_conn, editor_conn, org_id, roles, prov, "taxonomy_version",
               tv_id, tv_id, {"version_label": "v1"}, f"{label}:taxonomy_version")
        _facts(importer_conn, editor_conn, org_id, roles, prov, "taxonomy_category",
               tc_id, tc_id, {"code": "CAT-1"}, f"{label}:taxonomy_category")

        if with_extra_program:
            p2 = editor_conn.execute(
                """SELECT prg.create_program(%s,%s::uuid,%s::uuid,'Audit Program Two','main','active',
                    2026,'Second program',NULL,NULL,false,false,%s::uuid,%s::uuid,%s)""",
                (tok, org_id, direction["entity_id"], obs, dec,
                 f"{label}-prog2-{secrets.token_hex(3)}"),
            ).fetchone()[0]
            _facts(importer_conn, editor_conn, org_id, roles, prov, "program",
                   p2["entity_id"], p2["version_id"],
                   {"name": "Audit Program Two", "program_kind": "main", "status": "active",
                    "first_admission_year": 2026}, f"{label}:program2")
            prof2 = editor_conn.execute(
                """SELECT prg.create_profile(%s,%s::uuid,%s::uuid,'Audit Profile Two','P-02','known',
                    'profile','active',NULL,NULL,false,false,%s::uuid,%s::uuid,%s)""",
                (tok, org_id, p2["entity_id"], obs, dec,
                 f"{label}-prof2-{secrets.token_hex(3)}"),
            ).fetchone()[0]
            _facts(importer_conn, editor_conn, org_id, roles, prov, "profile",
                   prof2["entity_id"], prof2["version_id"],
                   {"name": "Audit Profile Two", "profile_code": "P-02"}, f"{label}:profile2")
            impl2 = editor_conn.execute(
                """SELECT prg.create_implementation(%s,%s::uuid,%s::uuid,2026,%s::uuid,
                    'очная','known','ru','known',NULL,NULL,NULL,'known',NULL,'unknown',NULL,'active',
                    NULL,NULL,false,false,%s::uuid,%s::uuid,%s)""",
                (tok, org_id, p2["entity_id"], prof2["entity_id"], obs, dec,
                 f"{label}-impl2-{secrets.token_hex(3)}"),
            ).fetchone()[0]
            _facts(importer_conn, editor_conn, org_id, roles, prov, "implementation",
                   impl2["entity_id"], impl2["version_id"],
                   {"study_form": "очная", "language": "ru", "admission_year": 2026,
                    "status": "active"}, f"{label}:implementation2")
            pu2 = editor_conn.execute(
                """SELECT prg.add_program_unit(%s,%s::uuid,%s::uuid,%s::uuid,'delivery',NULL,NULL,
                    false,false,%s::uuid,%s::uuid,%s)""",
                (tok, org_id, p2["entity_id"], unit["entity_id"], obs, dec,
                 f"{label}-pu2-{secrets.token_hex(3)}"),
            ).fetchone()[0]
            iu2 = editor_conn.execute(
                """SELECT prg.add_implementation_unit(%s,%s::uuid,%s::uuid,%s::uuid,'delivery',
                    NULL,NULL,false,false,%s::uuid,%s::uuid,%s)""",
                (tok, org_id, impl2["entity_id"], unit["entity_id"], obs, dec,
                 f"{label}-iu2-{secrets.token_hex(3)}"),
            ).fetchone()[0]
            ic2 = editor_conn.execute(
                """SELECT prg.add_implementation_campus(%s,%s::uuid,%s::uuid,%s::uuid,'delivery',
                    NULL,NULL,false,false,%s::uuid,%s::uuid,%s)""",
                (tok, org_id, impl2["entity_id"], campus["entity_id"], obs, dec,
                 f"{label}-ic2-{secrets.token_hex(3)}"),
            ).fetchone()[0]
            out["program2"] = {
                "program_entity_id": str(p2["entity_id"]), "program_version_id": str(p2["version_id"]),
                "program_owner_id": str(p2["owner_id"]),
                "profile_entity_id": str(prof2["entity_id"]), "profile_version_id": str(prof2["version_id"]),
                "implementation_entity_id": str(impl2["entity_id"]),
                "implementation_version_id": str(impl2["version_id"]),
                "program_unit_id": str(pu2), "implementation_unit_id": str(iu2),
                "implementation_campus_id": str(ic2),
            }
            out["components2"] = [
                ("program", out["program2"]["program_version_id"]),
                ("program_owner", out["program2"]["program_owner_id"]),
                ("profile", out["program2"]["profile_version_id"]),
                ("implementation", out["program2"]["implementation_version_id"]),
                ("program_unit", out["program2"]["program_unit_id"]),
                ("implementation_unit", out["program2"]["implementation_unit_id"]),
                ("implementation_campus", out["program2"]["implementation_campus_id"]),
            ]
            out["components"].extend(out["components2"])

        if with_second_unit:
            u2 = editor_conn.execute(
                """SELECT core.create_org_unit(%s,%s::uuid,'department','Department Two','02',
                    'known','active','main_unit','Second unit',NULL,NULL,false,false,
                    %s::uuid,%s::uuid,%s)""",
                (tok, org_id, obs, dec, f"{label}-unit2-{secrets.token_hex(3)}"),
            ).fetchone()[0]
            _facts(importer_conn, editor_conn, org_id, roles, prov, "org_unit",
                   u2["entity_id"], u2["version_id"],
                   {"name": "Department Two", "official_code": "02", "status": "active"},
                   f"{label}:unit2")
            r2 = editor_conn.execute(
                """SELECT core.create_org_relation(%s,%s::uuid,'legal_membership','org_unit',%s::uuid,
                    'organization',%s::uuid,false,'verified',NULL,NULL,false,false,NULL,NULL,
                    %s::uuid,%s::uuid,%s)""",
                (tok, org_id, u2["entity_id"], org_id, obs, dec,
                 f"{label}-rel2-{secrets.token_hex(3)}"),
            ).fetchone()[0]
            out["unit2"] = {
                "entity_id": str(u2["entity_id"]), "version_id": str(u2["version_id"]),
                "org_relation_id": str(r2),
            }
            out["components_unit2"] = [("org_unit", out["unit2"]["version_id"]), ("org_relation", str(r2))]
            out["components"].extend(out["components_unit2"])
    finally:
        importer_conn.close()
        editor_conn.close()
    return out


def publish_release(db, org: dict, refs, *, key: str, activate: bool = True,
                    policy_key: str = "academic-core-05.1", policy_version: str = "1",
                    decision_kind: str = "publish", bounded_criteria=None):
    with db.connect("editor", autocommit=True) as ec, db.connect("reviewer", autocommit=True) as rc:
        release_id = str(ops.create_release(
            ec, org["roles"]["editor"]["token"], org["org_id"], "academic", key,
            idempotency_key=f"create:{key}",
        ))
        if bounded_criteria is not None:
            ec.execute(
                "SELECT pub.set_release_coverage(%s,%s::uuid,'bounded',%s::jsonb)",
                (org["roles"]["editor"]["token"], release_id, Jsonb(bounded_criteria)),
            )
        ops.add_manifest_entries(ec, org["roles"]["editor"]["token"], release_id, refs)
        decision_id = ops.create_decision(
            rc, org["roles"]["reviewer"]["token"], org["org_id"], decision_kind,
            f"Remediation decision for {key}", [key], idempotency_key=f"dec:{key}",
        )
        validation = ops.validate_release(
            rc, org["roles"]["reviewer"]["token"], release_id, decision_id,
            policy_key=policy_key, policy_version=policy_version,
            idempotency_key=f"val:{key}",
        )
        activation = None
        if activate and validation.get("status") == "passed":
            activation = ops.activate_release(
                ec, org["roles"]["editor"]["token"], release_id,
                "remediation test activation", idempotency_key=f"act:{key}",
            )
    return {"release_id": release_id, "decision_id": decision_id,
            "validation": validation, "activation": activation}
