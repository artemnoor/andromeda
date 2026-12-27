"""Remediation regression tests for ORM/DDL parity contract (finding F-13)."""
from __future__ import annotations

import json
from pathlib import Path

import pytest
from alembic.autogenerate import compare_metadata
from alembic.runtime.migration import MigrationContext
from alembic.script import ScriptDirectory
from sqlalchemy import (
    CheckConstraint,
    ForeignKeyConstraint,
    PrimaryKeyConstraint,
    UniqueConstraint,
    create_engine,
)
from sqlalchemy.dialects import postgresql
from sqlalchemy.schema import CreateIndex, DropIndex

from andromeda_db2.migrations.autogen import include_object
from andromeda_db2.models import Base


def _type_norm(value: str) -> str:
    value = value.lower().strip()
    if value == "name":
        return "varchar(63)"
    value = value.replace("character varying", "varchar")
    value = value.replace("character(", "char(")
    value = value.replace(" with time zone", "tz")
    value = value.replace("timestamp without time zone", "timestamp")
    value = value.replace(" ", "")
    return value


@pytest.mark.filterwarnings("error::sqlalchemy.exc.SAWarning")
def test_orm_schema_contract_authority_and_alembic_guard(db):
    contract_path = Path(__file__).resolve().parents[1] / "andromeda_db2" / "models" / "schema-contract.json"
    contract = json.loads(contract_path.read_text(encoding="utf-8"))
    assert contract["schema_authority"] == "sql_migrations"
    assert contract["create_all_policy"] == "forbidden_for_deployment"
    history = ScriptDirectory(str(contract_path.parents[1] / "migrations"))
    versions = list(reversed(list(history.walk_revisions())))
    assert [r.revision for r in versions] == contract["migration_chain"]
    assert [r.down_revision for r in versions] == [None, *contract["migration_chain"][:-1]]
    assert contract["migration_chain"][11:] == [
        "0012_extension", "0013_registry", "0014_manifest", "0015_receipts",
        "0016_dependencies", "0017_temporal_basis", "0018_admission",
        "0019_adm_contract", "0020_adm_temporal", "0021_adm_selection", "0022_adm_exam_evidence",
        "0023_adm_disclosure", "0024_curriculum", "0025_portal", "0026_compat", "0027_review", "0028_offer_identity", "0029_catalog_coherence", "0030_registry_gate", "0031_catalog_interval", "0032_registry_order", "0033_vocabulary_order", "0034_integrity", "0035_taxonomy_order", "0036_receipt_contract", "0037_evidence_order", "0038_withdrawal_reason", "0039_taxonomy_guard", "0040_compat_decision", "0041_delivery_deadline", "0042_result_seal",
    ]
    assert contract["alembic_autogenerate"]["include_object"].endswith("autogen.include_object")
    assert "check_constraints" in contract["sql_managed_exceptions"]
    assert "indexes" in contract["sql_managed_exceptions"]
    # ORM metadata must never be used to create deployment schema.
    product_root = Path(__file__).resolve().parents[3]
    for source in (product_root / "backend" / "db_v2" / "andromeda_db2").rglob("*.py"):
        text = source.read_text(encoding="utf-8")
        assert "create_all(" not in text, source

    model_tables = {(t.schema, t.name): t for t in Base.metadata.tables.values()}
    dialect = postgresql.dialect()
    with db.connect() as conn:
        db_cols = {}
        for schema, table, column, typ, notnull in conn.execute(
            """SELECT n.nspname, c.relname, a.attname,
                      format_type(a.atttypid, a.atttypmod), a.attnotnull
                 FROM pg_attribute a
                 JOIN pg_class c ON c.oid = a.attrelid
                 JOIN pg_namespace n ON n.oid = c.relnamespace
                WHERE c.relkind = 'r' AND a.attnum > 0 AND NOT a.attisdropped
                  AND n.nspname = ANY(%s::text[])
                ORDER BY 1,2,3""",
            (["gov", "ing", "idn", "prv", "core", "cls", "prg", "pub", "ext", "adm", "cur", "portal", "compat"],),
        ).fetchall():
            db_cols.setdefault((schema, table), {})[column] = (_type_norm(typ), bool(notnull))

    assert set(db_cols) == set(model_tables)
    for key, table in model_tables.items():
        model_cols = {
            c.name: (_type_norm(c.type.compile(dialect=dialect)), not c.nullable) for c in table.columns
        }
        assert set(model_cols) == set(db_cols[key]), (key, set(model_cols) ^ set(db_cols[key]))
        for name, model_spec in model_cols.items():
            db_spec = db_cols[key][name]
            assert model_spec[1] == db_spec[1], (key, name, model_spec, db_spec)
            assert model_spec[0] == db_spec[0], (key, name, model_spec, db_spec)

        assert not any(isinstance(c, CheckConstraint) for c in table.constraints)

    with db.connect() as conn:
        conn.execute("SET LOCAL search_path=pg_catalog")
        schemas = sorted({t.schema for t in model_tables.values()})
        # Compare ordered columns on BOTH sides of every FK, including composite
        # references. Alembic alone would not detect a missing primary key.
        actual = conn.execute(
            """SELECT conrelid::regclass::text, contype::text,
                      ARRAY(SELECT attname FROM unnest(conkey) WITH ORDINALITY AS k(num,pos)
                            JOIN pg_attribute ON attrelid=conrelid AND attnum=k.num ORDER BY k.pos),
                      ARRAY(SELECT confrelid::regclass::text||'.'||attname
                            FROM unnest(confkey) WITH ORDINALITY AS k(num,pos)
                            JOIN pg_attribute ON attrelid=confrelid AND attnum=k.num ORDER BY k.pos)
                 FROM pg_constraint WHERE contype IN ('p','f','u')
                 AND connamespace::regnamespace::text=ANY(%s)""",
            (schemas,),
        ).fetchall()
        expected = []
        kinds = {ForeignKeyConstraint: "f", PrimaryKeyConstraint: "p", UniqueConstraint: "u"}
        for table in model_tables.values():
            for con in table.constraints:
                refs = (
                    [el.target_fullname for el in con.elements]
                    if isinstance(con, ForeignKeyConstraint)
                    else []
                )
                expected.append((table.fullname, kinds[type(con)], list(con.columns.keys()), refs))
        assert sorted(actual) == sorted(expected)
        frozen = {}
        for snapshot in ("pg16-contract.json", "pg16-curriculum-contract.json", "pg16-portal-contract.json", "pg16-review-contract.json", "pg16-registry-contract.json", "pg16-integrity-contract.json", "pg16-taxonomy-order-contract.json", "pg16-receipt-contract.json", "pg16-compat-decision-contract.json"):
            frozen.update(json.loads(Path(__file__).with_name(snapshot).read_text(encoding="utf8")))
        assert _physical_contract(conn, schemas) == frozen
        # Alembic can overlook predicate drift. Round-trip every mapped
        # stand-alone index through PostgreSQL's own parser and deparser,
        # only in a rolled-back transaction on this disposable database.
        with conn.transaction(force_rollback=True):
            for table in model_tables.values():
                for index in table.indexes:
                    conn.execute(str(DropIndex(index).compile(dialect=dialect)))
                    conn.execute(str(CreateIndex(index).compile(dialect=dialect)))
            assert _physical_contract(conn, schemas) == frozen
        # Exercise detection of a changed predicate under the same index name
        # and a new SQL-only check. Roll back the isolated mutations.
        with conn.transaction(force_rollback=True):
            conn.execute("DROP INDEX pub.release_legacy_entry_idx")
            conn.execute(
                """CREATE INDEX release_legacy_entry_idx ON pub.release_manifest_entry(release_id)
                            WHERE canonicalization_version = 2"""
            )
            conn.execute("ALTER TABLE pub.release ADD CONSTRAINT drift_check CHECK (true)")
            changed = _physical_contract(conn, schemas)
            assert changed.keys() - frozen.keys() == {"pub.release c drift_check"}
            assert [k for k in frozen if changed[k] != frozen[k]] == [
                "pub.release_manifest_entry i release_legacy_entry_idx"
            ]

    engine = create_engine(db.admin_dsn.replace("postgresql://", "postgresql+psycopg://", 1), future=True)
    try:
        with engine.connect() as conn:
            # Autogenerate with the configured filter must not propose destructive changes.
            mc = MigrationContext.configure(
                conn,
                opts={
                    "include_schemas": True,
                    "include_object": include_object,
                    "compare_type": True,
                },
            )
            diff = compare_metadata(mc, Base.metadata)
            assert diff == [], diff
            conn.exec_driver_sql("CREATE INDEX drift_idx ON pub.release(release_key)")
            diff = compare_metadata(mc, Base.metadata)
            assert any(item[0] == "remove_index" and item[1].name == "drift_idx" for item in diff)
    finally:
        engine.dispose()


def _physical_contract(conn, schemas):
    return dict(
        conn.execute(
            """SELECT conrelid::regclass::text||' '||contype::text||' '||conname, pg_get_constraintdef(oid)
             FROM pg_constraint WHERE contype IN ('c','t') AND connamespace::regnamespace::text=ANY(%s)
            UNION ALL
           SELECT indrelid::regclass::text||' i '||c.relname, pg_get_indexdef(c.oid)
             FROM pg_index JOIN pg_class c ON c.oid=indexrelid
            WHERE c.relnamespace::regnamespace::text=ANY(%s) AND indisvalid AND indisready""",
            (schemas, schemas),
        ).fetchall()
    )
