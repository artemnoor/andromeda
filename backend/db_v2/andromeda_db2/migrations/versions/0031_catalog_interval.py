"""Require simultaneous academic applicability within an intake."""

from andromeda_db2.migrations._util import run_sql

revision = "0031_catalog_interval"
down_revision = "0030_registry_gate"
branch_labels = None
depends_on = None


def upgrade() -> None:
    run_sql("0031_catalog_interval.sql")


def downgrade() -> None:
    raise RuntimeError("Restore a verified backup to preserve catalogue decisions.")
