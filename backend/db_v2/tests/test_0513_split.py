"""AC-10. Synthetic rows, disposable PostgreSQL only."""

from datetime import UTC, datetime
from uuid import uuid4

import psycopg
import pytest
from remediation_helpers import add_full_dataset, make_org
from test_0512_isolation import _decision, _grant, _revoke
from test_0513_identity import _program, _write

from andromeda_db2.operations_identity import (
    materialize_split,
    reserve_split,
    split_writers,
)

AT = datetime(2026, 12, 15, tzinfo=UTC)


def _reserve(c, org, kind, source, decision):
    return reserve_split(
        c,
        org["roles"]["editor"]["token"],
        org["org_id"],
        kind,
        source,
        [uuid4(), uuid4()],
        decision_id=decision,
        effective_at=AT,
        key=f"reserve-{kind}",
    )


def test_all_split_domains_and_replay(db):
    org, other = make_org(db, "typed"), make_org(db, "foreign")
    ds = add_full_dataset(db, org)
    tok, oid = org["roles"]["editor"]["token"], org["org_id"]
    basis = {key: org["prov"][key] for key in ("observation_id", "decision_id")}
    dec = _decision(db, org, "split")
    with db.admin() as c:
        sha = c.execute(
            "SELECT sha256 FROM prv.source_artifact WHERE id=%s",
            (org["prov"]["artifact_id"],),
        ).fetchone()[0]
        assert (
            c.execute("""SELECT count(*) FROM pg_proc p JOIN pg_namespace n ON p.pronamespace=n.oid
            WHERE n.nspname IN ('core','cls','prg') AND starts_with(p.proname::text,'_create_')
            AND has_function_privilege('andromeda_db2_editor',p.oid,'execute')""").fetchone()[
                0
            ]
            == 0
        )
    with db.connect("editor", autocommit=True) as c:
        base = (tok, oid, basis["observation_id"], basis["decision_id"])
        external = c.execute(
            """SELECT core.create_external_organization(%s,%s,'Outside',NULL,NULL,NULL,
             ARRAY['partner'],'active',p_observation_id=>%s,p_decision_id=>%s)""",
            base,
        ).fetchone()[0]
        standard = c.execute(
            """SELECT prg.create_education_standard(%s,%s,'ED-1','v1','Before','bachelor',
             p_observation_id=>%s,p_decision_id=>%s)""",
            base,
        ).fetchone()[0]
        program = ds["program"]["entity_id"]
        cases = {
            "external_organization": (
                external["entity_id"],
                {
                    "legal_name": "Another",
                    "inn": None,
                    "kpp": None,
                    "ogrn": None,
                    "organization_role": ["partner"],
                    "status": "active",
                },
            ),
            "education_standard": (
                standard["entity_id"],
                {
                    "standard_code": "ED-2",
                    "version_label": "v1",
                    "standard_name": "Separate",
                    "level_code": "bachelor",
                },
            ),
            "campus": (
                ds["campus"]["entity_id"],
                {
                    "name": "East",
                    "name_status": "known",
                    "address": None,
                    "city": None,
                    "region": None,
                    "coordinates": None,
                    "status": "active",
                },
            ),
            "org_unit": (
                ds["unit"]["entity_id"],
                {
                    "unit_type_code": "department",
                    "name": "East",
                    "official_code": "02",
                    "official_code_status": "known",
                    "status": "active",
                    "branch_status": "main_unit",
                    "description": None,
                },
            ),
            "direction": (
                ds["direction"]["entity_id"],
                {
                    "level_code": "bachelor",
                    "official_code": "02.03.02",
                    "name": "Separate",
                },
            ),
            "profile": (
                ds["profile"]["entity_id"],
                {"program_id": program, "name": "Independent profile"},
            ),
            "implementation": (
                ds["implementation"]["entity_id"],
                {
                    "program_id": program,
                    "admission_year": 2027,
                    "profile_id": ds["profile"]["entity_id"],
                },
            ),
            "taxonomy_version": (
                ds["taxonomy"]["version_id"],
                {
                    "taxonomy_id": ds["taxonomy"]["taxonomy_id"],
                    "version_label": "v2",
                    "definition_digest": sha,
                },
            ),
            "taxonomy_category": (
                ds["taxonomy"]["category_id"],
                {
                    "taxonomy_version_id": ds["taxonomy"]["version_id"],
                    "code": "C2",
                    "name": "Separate",
                    "definition": "Second",
                    "ordinal": 2,
                },
            ),
        }
        assert set(split_writers(c)) == cases.keys() | {
            "organization",
            "program",
            "joint_program",
            "joint_agreement",
        }
        calls = {}
        for kind, (source, fields) in cases.items():
            receipt = _reserve(c, org, kind, source, dec)
            target = receipt["target_ids"][0]
            args = (c, tok, oid, kind, receipt, target)
            with pytest.raises(ValueError, match="unexpected"):
                materialize_split(*args, **basis, **fields, idempotency_key="never")
            calls[kind] = (args, fields)

        # A category split cannot append to the already committed v1. A rejected
        # request must leave its reservation available for the correct v2.
        args, category = calls["taxonomy_category"]
        with pytest.raises(
            psycopg.errors.CheckViolation, match="taxonomy_membership_closed"
        ):
            materialize_split(*args, **basis, **category)
        results = {}
        with c.transaction():
            for kind, (args, fields) in calls.items():
                if kind == "taxonomy_category":
                    fields["taxonomy_version_id"] = results["taxonomy_version"][
                        "entity_id"
                    ]
                with (
                    pytest.raises(
                        (psycopg.errors.InsufficientPrivilege, psycopg.IntegrityError)
                    ),
                    c.transaction(),
                ):
                    materialize_split(
                        *args,
                        **(
                            basis
                            | fields
                            | {"observation_id": other["prov"]["observation_id"]}
                        ),
                    )
                results[kind] = materialize_split(*args, **basis, **fields)

        # Replay every receipt only after commit, when both versions are sealed.
        for kind, (args, fields) in calls.items():
            target = args[-1]
            result = results[kind]
            assert (
                result["entity_id"] == target
                and result["change_id"] == args[-2]["change_id"]
            )
            assert result["version_id"] and result == materialize_split(
                *args, **basis, **fields
            )
            with pytest.raises(
                psycopg.errors.CheckViolation, match="idempotency_conflict"
            ):
                materialize_split(*args, **basis, **fields, recorded_at=AT)
            with db.admin() as admin:
                assert (
                    admin.execute(
                        "SELECT pub._academic_entity(%s,%s)::text",
                        (kind, result["version_id"]),
                    ).fetchone()[0]
                    == target
                )

        with db.admin() as admin:
            for version, member in (
                (ds["taxonomy"]["version_id"], ds["taxonomy"]["category_id"]),
                (
                    results["taxonomy_version"]["entity_id"],
                    results["taxonomy_category"]["entity_id"],
                ),
            ):
                assert admin.execute(
                    "SELECT id::text FROM cls.taxonomy_category WHERE taxonomy_version_id=%s",
                    (version,),
                ).fetchall() == [(member,)]


def test_taxonomy_split_all_targets_rollback_and_reverse_replay(db):
    org = make_org(db, "split-pair")
    source = add_full_dataset(db, org)["taxonomy"]
    tok, oid = org["roles"]["editor"]["token"], org["org_id"]
    basis = {key: org["prov"][key] for key in ("observation_id", "decision_id")}
    dec = _decision(db, org, "split")
    with db.admin() as root:
        digest = root.execute(
            "SELECT sha256 FROM prv.source_artifact WHERE id=%s",
            (org["prov"]["artifact_id"],),
        ).fetchone()[0]
    with db.connect("editor", autocommit=True) as c:
        versions = _reserve(c, org, "taxonomy_version", source["version_id"], dec)
        categories = _reserve(c, org, "taxonomy_category", source["category_id"], dec)

    def branch(conn, index):
        version = materialize_split(
            conn,
            tok,
            oid,
            "taxonomy_version",
            versions,
            versions["target_ids"][index],
            taxonomy_id=source["taxonomy_id"],
            version_label=f"branch-{index}",
            definition_digest=digest,
            **basis,
        )
        category = materialize_split(
            conn,
            tok,
            oid,
            "taxonomy_category",
            categories,
            categories["target_ids"][index],
            taxonomy_version_id=version["entity_id"],
            code="A",
            name="Entry",
            definition=f"Branch {index}",
            ordinal=1,
            **basis,
        )
        return version, category

    def members():
        with db.admin() as root:
            assert root.execute(
                "SELECT count(*) FROM cls.taxonomy_build"
            ).fetchone() == (0,)
            return set(
                root.execute(
                    """SELECT c.taxonomy_version_id::text,c.id::text FROM cls.taxonomy_category c
                JOIN cls.taxonomy_version v ON v.id=c.taxonomy_version_id
                WHERE v.taxonomy_id=%s""",
                    (source["taxonomy_id"],),
                ).fetchall()
            )

    original = {(source["version_id"], source["category_id"])}
    with db.connect("editor", autocommit=False) as c:
        attempted = [branch(c, index) for index in (0, 1)]
        c.rollback()
    assert members() == original
    with db.connect("editor", autocommit=False) as c:
        assert [branch(c, index) for index in (1, 0)] == attempted[::-1]
    expected = original | set(
        zip(versions["target_ids"], categories["target_ids"], strict=True)
    )
    assert len(expected) == 3 and members() == expected
    with db.connect("editor", autocommit=True) as c:
        assert [branch(c, index) for index in (0, 1)] == attempted
    assert members() == expected


def test_split_joint_paths_and_revocation(db):
    args, other, org = _program(db)
    partner = make_org(db, "split-partner")
    basis = {"observation_id": args["obs"], "decision_id": args["decision"]}
    fields = dict(
        direction_id=args["direction"],
        name="Joint",
        partner_organization_ids=[partner["org_id"]],
        agreement_title="Shared",
        document_edition_id=org["prov"]["edition_id"],
        **basis,
    )
    receipt = {
        "source_id": args["source"],
        "change_id": args["change"],
        "target_ids": [args["target"], other],
    }
    with db.connect("editor", autocommit=True) as c:

        def joint(tok):
            return materialize_split(
                c, tok, args["oid"], "joint_program", receipt, args["target"], **fields
            )

        with pytest.raises(psycopg.errors.InsufficientPrivilege):
            joint(args["token"])
        grant = _grant(db, org, partner)
        created = joint(args["token"])
        assert (
            created == joint(args["token"]) and created["entity_id"] == args["target"]
        )
        with pytest.raises(psycopg.errors.CheckViolation, match="idempotency_conflict"):
            _write(c, args)
        sub = _reserve(
            c,
            org,
            "joint_agreement",
            created["agreement_id"],
            _decision(db, org, "split"),
        )

        def agreement(tok):
            return materialize_split(
                c,
                tok,
                args["oid"],
                "joint_agreement",
                sub,
                sub["target_ids"][0],
                program_id=created["entity_id"],
                title="Separate",
                document_edition_id=org["prov"]["edition_id"],
                status="active",
                **basis,
            )

        assert agreement(args["token"]) == agreement(args["token"])
        _revoke(db, grant)
        fresh = db.issue_token_for(
            "editor", org["roles"]["editor"]["actor_id"], ["editor"], args["oid"]
        )
        for action in (joint, agreement):
            with pytest.raises(psycopg.errors.InsufficientPrivilege):
                action(fresh)
