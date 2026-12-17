"""Remediation regression tests for ORM/DDL parity contract (finding F-13)."""
from __future__ import annotations

import json
from pathlib import Path

from alembic.autogenerate import compare_metadata
from alembic.runtime.migration import MigrationContext
from sqlalchemy import create_engine
from sqlalchemy.dialects import postgresql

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


def test_orm_schema_contract_authority_and_alembic_guard(db):
    contract_path = (
        Path(__file__).resolve().parents[1]
        / "andromeda_db2" / "models" / "schema-contract.json"
    )
    contract = json.loads(contract_path.read_text(encoding="utf-8"))
    assert contract["schema_authority"] == "sql_migrations"
    assert contract["create_all_policy"] == "forbidden_for_deployment"
    assert contract["migration_chain"][-1] == "0006_remediation"
    assert contract["alembic_autogenerate"]["include_object"].endswith("autogen.include_object")
    assert "check_constraints" in contract["sql_managed_exceptions"]
    assert "indexes" in contract["sql_managed_exceptions"]
    # ORM metadata must never be used to create deployment schema.
    product_root = Path(__file__).resolve().parents[3]
    for source in (product_root / "backend" / "db_v2" / "andromeda_db2").rglob("*.py"):
        text = source.read_text(encoding="utf-8")
        assert "create_all(" not in text, source

    model_tables = {
        (t.schema, t.name): t for t in Base.metadata.tables.values()
    }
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
            (["gov", "ing", "idn", "prv", "core", "cls", "prg", "pub"],),
        ).fetchall():
            db_cols.setdefault((schema, table), {})[column] = (_type_norm(typ), bool(notnull))

    assert set(db_cols) == set(model_tables)
    with db.connect() as conn:
        db_constraints = {}
        for schema, table, contype, cols, ref_schema, ref_table in conn.execute(
            """SELECT n.nspname, c.relname, pc.contype,
                      array_agg(a.attname ORDER BY k.ord) AS cols,
                      rn.nspname, rc.relname
                 FROM pg_constraint pc
                 JOIN pg_class c ON c.oid = pc.conrelid
                 JOIN pg_namespace n ON n.oid = c.relnamespace
                 LEFT JOIN pg_class rc ON rc.oid = pc.confrelid
                 LEFT JOIN pg_namespace rn ON rn.oid = rc.relnamespace
                 LEFT JOIN LATERAL unnest(pc.conkey) WITH ORDINALITY AS k(attnum, ord) ON true
                 LEFT JOIN pg_attribute a ON a.attrelid = pc.conrelid AND a.attnum = k.attnum
                WHERE n.nspname = ANY(%s::text[]) AND pc.contype IN ('p','u','f')
                GROUP BY n.nspname, c.relname, pc.contype, pc.oid, rn.nspname, rc.relname""",
            (["gov", "ing", "idn", "prv", "core", "cls", "prg", "pub"],),
        ).fetchall():
            db_constraints[(schema, table, contype, tuple(cols), ref_schema, ref_table)] = True

    for key, table in model_tables.items():
        model_cols = {
            c.name: (_type_norm(c.type.compile(dialect=dialect)), not c.nullable)
            for c in table.columns
        }
        assert set(model_cols) == set(db_cols[key]), (key, set(model_cols) ^ set(db_cols[key]))
        for name, model_spec in model_cols.items():
            db_spec = db_cols[key][name]
            assert model_spec[1] == db_spec[1], (key, name, model_spec, db_spec)
            assert model_spec[0] == db_spec[0], (key, name, model_spec, db_spec)

        from sqlalchemy import CheckConstraint, ForeignKeyConstraint, PrimaryKeyConstraint, UniqueConstraint

        for con in table.constraints:
            if isinstance(con, ForeignKeyConstraint):
                cols = tuple(c.name for c in con.columns)
                ref_table = con.elements[0].column.table
                found = any(
                    k[0] == key[0] and k[1] == key[1] and k[2] == "f"
                    and k[3] == cols and k[4] == ref_table.schema and k[5] == ref_table.name
                    for k in db_constraints
                )
                assert found, (key, "FK", cols, ref_table.schema, ref_table.name)
            elif isinstance(con, UniqueConstraint):
                cols = tuple(c.name for c in con.columns)
                found = any(
                    k[0] == key[0] and k[1] == key[1] and k[2] == "u" and k[3] == cols
                    for k in db_constraints
                )
                assert found, (key, "UNIQUE", cols)
            elif isinstance(con, PrimaryKeyConstraint):
                cols = tuple(c.name for c in con.columns)
                found = any(
                    k[0] == key[0] and k[1] == key[1] and k[2] == "p" and k[3] == cols
                    for k in db_constraints
                )
                assert found, (key, "PK", cols)
            elif isinstance(con, CheckConstraint):
                raise AssertionError(f"ORM CheckConstraint is not allowed by SQL-authority contract: {key} {con.name}")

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
            destructive = [
                d for d in diff
                if (
                    isinstance(d, tuple)
                    and str(d[0]).startswith("remove_")
                ) or (
                    isinstance(d, list)
                    and d
                    and any(str(x[0]).startswith("remove_") for x in d if isinstance(x, tuple))
                )
            ]
            assert destructive == [], destructive
            assert diff == [], diff
    finally:
        engine.dispose()
