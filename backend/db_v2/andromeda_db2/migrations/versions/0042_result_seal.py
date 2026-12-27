"""Keep saved result delivery closed until restore reconciliation succeeds."""

from andromeda_db2.migrations._util import run_sql

revision = "0042_result_seal"
down_revision = "0041_delivery_deadline"
branch_labels = None
depends_on = None


def upgrade() -> None:
    run_sql("0042_result_seal.sql")


def downgrade() -> None:
    raise RuntimeError("Restore a verified backup and keep concurrent writes stopped.")
