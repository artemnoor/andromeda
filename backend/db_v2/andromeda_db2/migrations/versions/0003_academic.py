"""Academic core: taxonomies, directions, standards, programs, profiles, implementations, relations.

Revision ID: 0003_academic
Revises: 0002_org_core
"""
from alembic import op

from andromeda_db2.migrations._util import run_sql

revision = "0003_academic"
down_revision = "0002_org_core"
branch_labels = None
depends_on = None


def upgrade() -> None:
    run_sql("0003_academic.sql")


def downgrade() -> None:
    raise RuntimeError("DB 2.0 migrations are forward-only in Stage 05.1")
