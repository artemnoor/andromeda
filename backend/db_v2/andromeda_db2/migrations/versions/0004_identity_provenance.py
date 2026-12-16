"""Identity resolution, temporal catalog, and provenance receipts.

Revision ID: 0004_identity_provenance
Revises: 0003_academic
"""
from alembic import op

from andromeda_db2.migrations._util import run_sql

revision = "0004_identity_provenance"
down_revision = "0003_academic"
branch_labels = None
depends_on = None


def upgrade() -> None:
    run_sql("0004_identity_provenance.sql")


def downgrade() -> None:
    raise RuntimeError("DB 2.0 migrations are forward-only in Stage 05.1")
