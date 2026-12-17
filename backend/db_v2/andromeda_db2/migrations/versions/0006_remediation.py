"""Stage 05.1.1 remediation migration: audit fixes F-01..F-19.

Revision ID: 0006_remediation
Revises: 0005_publication
"""
from alembic import op

from andromeda_db2.migrations._util import run_sql

revision = "0006_remediation"
down_revision = "0005_publication"
branch_labels = None
depends_on = None


def upgrade() -> None:
    run_sql("0006_remediation.sql")


def downgrade() -> None:
    raise RuntimeError("DB 2.0 migrations are forward-only in Stage 05.1")
