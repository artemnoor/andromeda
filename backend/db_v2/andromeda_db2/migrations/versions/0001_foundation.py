"""Foundation: schemas gov/ing/idn/prv, temporal/provenance/auth primitives.

Revision ID: 0001_foundation
Revises:
"""
from alembic import op

from andromeda_db2.migrations._util import run_sql

revision = "0001_foundation"
down_revision = None
branch_labels = None
depends_on = None


def upgrade() -> None:
    run_sql("0001_foundation.sql")


def downgrade() -> None:
    raise RuntimeError("DB 2.0 migrations are forward-only in Stage 05.1")
