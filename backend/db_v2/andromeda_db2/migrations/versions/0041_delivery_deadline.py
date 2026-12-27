"""Pin authenticated reads and expose expiry to the final delivery check."""

from andromeda_db2.migrations._util import run_sql

revision = "0041_delivery_deadline"
down_revision = "0040_compat_decision"
branch_labels = None
depends_on = None


def upgrade() -> None:
    run_sql("0041_delivery_deadline.sql")


def downgrade() -> None:
    raise RuntimeError("Restore a verified backup and keep concurrent writes stopped.")
