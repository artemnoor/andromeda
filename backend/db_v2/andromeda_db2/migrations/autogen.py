"""Alembic autogenerate policy for DB 2.0.

SQL migrations are the normative DDL source. SQLAlchemy metadata covers tables,
columns and selected declarative constraints for typed access, but it deliberately
does not duplicate complex PostgreSQL CHECK constraints, partial/expression
indexes, RLS policies, triggers or functions. Autogenerate must never propose
dropping those SQL-managed objects merely because they are not represented in
Python metadata.
"""
from __future__ import annotations

SQL_ONLY_REFLECTED_TYPES = {
    "index",
    "unique_constraint",
    "foreign_key_constraint",
    "check_constraint",
}


def include_object(obj, name, type_, reflected, compare_to):
    # db2_meta contains bootstrap/environment and Alembic version bookkeeping,
    # not application schema tables.
    schema = getattr(obj, "schema", None)
    if schema == "db2_meta":
        return False
    if type_ == "table" and name == "alembic_version_db2":
        return False
    if type_ in SQL_ONLY_REFLECTED_TYPES and reflected and compare_to is None:
        return False
    return True
