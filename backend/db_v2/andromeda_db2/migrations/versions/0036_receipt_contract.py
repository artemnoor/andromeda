"""Portable fact receipts and precise publication coverage diagnostics."""

from andromeda_db2.migrations._util import run_sql

revision = "0036_receipt_contract"
down_revision = "0035_taxonomy_order"
branch_labels = None
depends_on = None


def upgrade() -> None:
    run_sql("0036_receipts.sql")
    run_sql("0036_validation.sql")


def downgrade() -> None:
    raise RuntimeError("Restore a verified backup and keep concurrent writes stopped.")
