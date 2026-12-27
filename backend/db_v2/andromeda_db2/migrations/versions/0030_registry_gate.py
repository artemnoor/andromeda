"""Require a decision on each new extension schema before first use."""

from andromeda_db2.migrations._util import run_sql

revision = "0030_registry_gate"
down_revision = "0029_catalog_coherence"
branch_labels = None
depends_on = None


def upgrade() -> None:
    run_sql("0030_registry_gate.sql")


def downgrade() -> None:
    raise RuntimeError("Restore a verified backup to preserve registration history.")
