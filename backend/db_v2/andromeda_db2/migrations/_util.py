"""Helpers used by DB 2.0 migrations."""
from __future__ import annotations

from pathlib import Path

from alembic import op

SQL_DIR = Path(__file__).resolve().parents[1] / "sql"


def run_sql(filename: str) -> None:
    path = SQL_DIR / filename
    sql = path.read_text(encoding="utf-8")
    bind = op.get_bind()
    raw = bind.connection.driver_connection
    raw.execute(sql)
