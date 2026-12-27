"""Order extension registry locks before typed revision locks."""

from andromeda_db2.migrations._util import run_sql

revision = "0032_registry_order"
down_revision = "0031_catalog_interval"
branch_labels = None
depends_on = None


def upgrade() -> None:
    run_sql("0032_registry_order.sql")


def downgrade() -> None:
    raise RuntimeError("Restore a verified backup and keep concurrent writes stopped.")
