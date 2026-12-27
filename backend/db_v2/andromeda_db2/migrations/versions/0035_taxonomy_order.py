"""Guarantee one stable position per category within a taxonomy version."""

from andromeda_db2.migrations._util import run_sql

revision = "0035_taxonomy_order"
down_revision = "0034_integrity"
branch_labels = None
depends_on = None


def upgrade() -> None:
    run_sql("0035_taxonomy_order.sql")


def downgrade() -> None:
    raise RuntimeError("Restore a verified backup and keep concurrent writes stopped.")
