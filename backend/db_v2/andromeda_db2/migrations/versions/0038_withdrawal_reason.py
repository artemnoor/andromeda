"""Require a reason for new portal withdrawals. Preserve earlier evidence."""

from andromeda_db2.migrations._util import run_sql

revision = "0038_withdrawal_reason"
down_revision = "0037_evidence_order"
branch_labels = None
depends_on = None


def upgrade() -> None:
    run_sql("0038_withdrawal_reason.sql")


def downgrade() -> None:
    raise RuntimeError("Restore a verified backup and keep concurrent writes stopped.")
