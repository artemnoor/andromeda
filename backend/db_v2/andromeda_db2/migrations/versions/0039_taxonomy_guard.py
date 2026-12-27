"""Protect the private taxonomy assembly table with row security."""

from andromeda_db2.migrations._util import run_sql

revision = "0039_taxonomy_guard"
down_revision = "0038_withdrawal_reason"
branch_labels = None
depends_on = None


def upgrade() -> None:
    run_sql("0039_taxonomy_guard.sql")


def downgrade() -> None:
    raise RuntimeError("Restore a verified backup and keep concurrent writes stopped.")
