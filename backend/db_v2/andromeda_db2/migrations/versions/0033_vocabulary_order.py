"""Serialize vocabulary changes and preserve receipts for historical references."""

from andromeda_db2.migrations._util import run_sql

revision = "0033_vocabulary_order"
down_revision = "0032_registry_order"
branch_labels = None
depends_on = None


def upgrade() -> None:
    run_sql("0033_vocabulary_order.sql")


def downgrade() -> None:
    raise RuntimeError("Restore a verified backup and keep concurrent writes stopped.")
