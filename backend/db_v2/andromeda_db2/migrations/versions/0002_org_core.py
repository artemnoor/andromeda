"""Organizational core: typed organizations, units, campuses, designations, relations, agreements.

Revision ID: 0002_org_core
Revises: 0001_foundation
"""
from alembic import op

from andromeda_db2.migrations._util import run_sql

revision = "0002_org_core"
down_revision = "0001_foundation"
branch_labels = None
depends_on = None


def upgrade() -> None:
    run_sql("0002_org_core.sql")


def downgrade() -> None:
    raise RuntimeError("DB 2.0 migrations are forward-only in Stage 05.1")
