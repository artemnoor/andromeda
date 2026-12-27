"""Cross-path regression cases for academic identifiers and catalog publication."""

from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor
from threading import Barrier
from uuid import uuid4

import psycopg
import pytest
from auth_helpers import create_org_with_provenance
from test_0512_legacy import _upgrade
from test_0512_legacy import legacy as legacy  # noqa: PLC0414
from test_m3_academic import (
    create_category,
    create_direction,
    create_implementation,
    create_profile,
    create_program,
    create_taxonomy,
    create_taxonomy_version,
)

from andromeda_db2.adm.details import aggregate_seats


def academic(db):
    org = create_org_with_provenance(db, label="academic-34")
    return db, org["org_id"], org["roles"], org["prov"]


@pytest.mark.parametrize(
    "column", ["language", "duration_text", "profile_code", "classifier_version"]
)
@pytest.mark.parametrize(
    "value", ["", "\t\u00a0\u200b\ufeff", "\u2066", "\u00ad\ufe0f"]
)
def test_empty_academic_fields_are_not_assertions(db, column, value):
    args = academic(db)
    direction = create_direction(*args)
    program = create_program(*args, direction_id=direction["entity_id"])["entity_id"]
    _, org, roles, proof = args
    if column == "profile_code":
        with pytest.raises(psycopg.errors.CheckViolation):
            create_profile(*args, program_id=program, code=value, code_status="known")
        create_profile(*args, program_id=program, code=None, code_status="unknown")
    elif column == "classifier_version":
        with (
            db.connect("editor", autocommit=True) as conn,
            pytest.raises(psycopg.errors.CheckViolation),
        ):
            conn.execute(
                """SELECT prg.create_classifier_entry(%s,%s,'okso',%s,'01.03.02','Direction',
                p_level_code=>'bachelor',p_observation_id=>%s,p_decision_id=>%s)""",
                (
                    roles["editor"]["token"],
                    org,
                    value,
                    proof["observation_id"],
                    proof["decision_id"],
                ),
            )
    else:
        with pytest.raises(psycopg.errors.CheckViolation):
            create_implementation(
                *args, program_id=program, idem="fresh", **{column: value}
            )
        first = create_implementation(
            *args,
            program_id=program,
            idem="fresh",
            language=None,
            language_status="unknown",
            duration_text=None,
        )
        with pytest.raises(psycopg.errors.CheckViolation):
            create_implementation(
                *args,
                program_id=program,
                implementation_id=first["entity_id"],
                supersedes=first["version_id"],
                idem="next",
                **{column: value},
            )
        valid = {
            "program_id": program,
            "implementation_id": first["entity_id"],
            "supersedes": first["version_id"],
            "language": "русский",
            "idem": "next",
        }
        assert create_implementation(*args, **valid) == create_implementation(
            *args, **valid
        )


def document(args, kind, issuer, number="42", *, title="Guide", series="S"):
    db, org, roles, prov = args
    with db.connect("importer", autocommit=True) as conn:
        return conn.execute(
            """SELECT prv.register_document_edition(%s,%s,%s,%s,%s,%s,'reference',%s,%s,'ru','rev1')""",
            (
                roles["importer"]["token"],
                org,
                prov["artifact_id"],
                kind,
                issuer,
                title,
                number,
                series,
            ),
        ).fetchone()[0]


@pytest.mark.parametrize("kind", ["organization", "external_organization", "unknown"])
def test_numbered_edition_requires_identified_issuer(db, kind):
    args = academic(db)
    with pytest.raises(psycopg.errors.CheckViolation):
        document(args, kind, None)
    with pytest.raises(psycopg.errors.CheckViolation):
        document(args, kind, uuid4())
    own = document(args, "organization", args[1])
    assert own == document(args, "organization", args[1])
    assert document(args, "unknown", None, None) != own


def test_source_issuer_is_bound_to_artifact_and_number_is_scoped(db):
    args = academic(db)
    implicit = document(args, "source", None)
    with db.admin() as conn:
        actual, expected = conn.execute(
            """SELECT d.issuer_id,a.source_id FROM prv.document d
               JOIN prv.document_edition e ON e.document_id=d.id
               JOIN prv.source_artifact a ON a.id=%s WHERE e.id=%s""",
            (args[3]["artifact_id"], implicit),
        ).fetchone()
    assert actual == expected
    assert implicit == document(args, "source", expected)
    with pytest.raises(psycopg.errors.CheckViolation):
        document(args, "source", uuid4())
    with pytest.raises(psycopg.errors.CheckViolation):
        document(args, "source", expected, "\u00a0\t")
    assert implicit != document(args, "organization", args[1])


@pytest.mark.parametrize("primary", [None, False])
def test_query_aliases_survive_invalid_context(primary):
    scope = {"as_of": "2026-03-16"}
    result = aggregate_seats(
        [],
        {
            "query_kind": "pool_capacity",
            "target_ids": None,
            "query_targets": ["P"],
            "context": primary,
            "query_context": scope,
        },
        [],
        query_scope="review",
        proof=None,
        corpus_checksum="a" * 64,
    )
    assert result["status"] == "invalid_context"
    assert result["value"] is None and result["query_targets"] == ["P"]
    assert result["context"] == (scope if primary is None else primary)
    assert result["reasons"] == (
        ["missing_query_context:campaign_ref"]
        if primary is None
        else ["invalid_context"]
    )


def taxonomy(args):
    db, _, _, proof = args
    with db.admin() as conn:
        digest = conn.execute(
            "SELECT sha256 FROM prv.source_artifact WHERE id=%s",
            (proof["artifact_id"],),
        ).fetchone()[0]
    return create_taxonomy(*args), digest


@pytest.mark.parametrize("status", ["published", "archived"])
def test_taxonomy_membership_is_atomic_and_receipts_survive(db, status):
    args = academic(db)
    _, org, roles, proof = args
    tax, digest = taxonomy(args)
    base = roles["editor"]["token"], org
    links = proof["observation_id"], proof["decision_id"]

    def build(conn):
        version = conn.execute(
            """SELECT cls.create_taxonomy_version(%s,%s,%s,'v1',%s,p_status=>%s,
                p_observation_id=>%s,p_decision_id=>%s,p_idempotency_key=>'version-1')""",
            (*base, tax, digest, status, *links),
        ).fetchone()[0]
        with conn.transaction():
            category = conn.execute(
                """SELECT cls.create_taxonomy_category(%s,%s,%s,'A','First','Label',1,
                    p_observation_id=>%s,p_decision_id=>%s,p_idempotency_key=>'first')""",
                (*base, version, *links),
            ).fetchone()[0]
        return version, category

    with db.connect("editor", autocommit=False) as conn:
        expected = build(conn)
        conn.rollback()
        assert build(conn) == expected
    with db.connect("editor", autocommit=False) as conn:
        assert build(conn) == expected
    gate = Barrier(2)

    def append(n):
        gate.wait(15)
        with pytest.raises(
            psycopg.errors.CheckViolation, match="taxonomy_membership_closed"
        ):
            create_category(*args, version_id=expected[0], code=str(n), ordinal=n)

    with ThreadPoolExecutor(max_workers=2) as pool:
        list(pool.map(append, [2, 3]))
    draft = create_taxonomy_version(
        *args, taxonomy_id=tax, digest=digest, label="v2", status="draft"
    )
    assert create_category(*args, version_id=draft, code="new")
    with db.admin() as conn:
        assert conn.execute(
            "SELECT id FROM cls.taxonomy_category WHERE taxonomy_version_id=%s",
            (expected[0],),
        ).fetchall() == [(expected[1],)]
        assert (
            conn.execute("SELECT count(*) FROM cls.taxonomy_build").fetchone()[0] == 0
        )


def test_document_scope_replay_and_unknown_series(db):
    args = academic(db)
    gate = Barrier(2)

    def bind(_):
        gate.wait(15)
        return document(args, "organization", args[1])

    with ThreadPoolExecutor(max_workers=2) as pool:
        first, second = pool.map(bind, [1, 2])
    assert first == second
    with pytest.raises(psycopg.errors.UniqueViolation):
        document(args, "organization", args[1], title="Other")
    with pytest.raises(psycopg.errors.CheckViolation):
        document(args, "organization", args[1], series="\t")
    no_series = document(args, "organization", args[1], series=None)
    other = document(args, "organization", args[1], series=None, title="Other")
    assert len({first, no_series, other}) == 3
    assert no_series == document(args, "organization", args[1], series=None)


def test_published_hierarchy_survives_upgrade_as_a_closed_set(legacy):
    _upgrade(legacy.migrator_dsn, legacy.database, "0033_vocabulary_order")
    args = academic(legacy)
    tax, digest = taxonomy(args)
    version = create_taxonomy_version(*args, taxonomy_id=tax, digest=digest)
    category = create_category(*args, version_id=version, code="A")
    _upgrade(legacy.migrator_dsn, legacy.database, "head")
    _upgrade(legacy.migrator_dsn, legacy.database, "head")
    with pytest.raises(
        psycopg.errors.CheckViolation, match="taxonomy_membership_closed"
    ):
        create_category(*args, version_id=version, code="B", ordinal=2)
    with legacy.admin() as root:
        assert root.execute(
            "SELECT id,code FROM cls.taxonomy_category WHERE taxonomy_version_id=%s",
            (version,),
        ).fetchall() == [(category, "A")]


@pytest.mark.parametrize("old", ["blank_language", "missing_issuer", "legacy_source"])
def test_failed_integrity_upgrade_preserves_unresolved_population(legacy, old):
    _upgrade(legacy.migrator_dsn, legacy.database, "0033_vocabulary_order")
    args = academic(legacy)
    if old != "blank_language":
        document(args, "organization" if old == "missing_issuer" else "source", None)
        rejected = "document_key_present"
    else:
        d = create_direction(*args)
        p = create_program(*args, direction_id=d["entity_id"])
        create_implementation(*args, program_id=p["entity_id"], language="")
        rejected = "implementation_terms_present"
    with pytest.raises(AssertionError, match=rejected):
        _upgrade(legacy.migrator_dsn, legacy.database, "head")
    with legacy.admin() as root:
        assert root.execute(
            "SELECT version_num, to_regclass('cls.taxonomy_build') FROM db2_meta.alembic_version_db2"
        ).fetchall() == [("0033_vocabulary_order", None)]
        if old != "blank_language":
            assert root.execute(
                "SELECT issuer_id FROM prv.document WHERE document_number='42'"
            ).fetchall() == [(None,)]
        else:
            assert root.execute(
                "SELECT language,language_status FROM prg.implementation_version"
            ).fetchall() == [("", "known")]
