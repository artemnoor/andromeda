"""Publish scoped cross-university snapshots and their editorial journal."""

from andromeda_db2.migrations._util import run_sql

revision = "0025_portal"
down_revision = "0024_curriculum"
branch_labels = None
depends_on = None


def upgrade() -> None:
    run_sql("0025_portal.sql")


def downgrade() -> None:
    raise RuntimeError("Restore a verified backup to preserve editorial history.")
