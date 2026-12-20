"""Bind applicable receipts and apply temporal replacement to organization relations."""

from andromeda_db2.migrations._util import run_sql

revision = "0017_temporal_basis"
down_revision = "0016_dependencies"
branch_labels = None
depends_on = None


def upgrade() -> None:
    run_sql("0017_lineage.sql")
    run_sql("0017_selection.sql")
    run_sql("0017_evidence.sql")
    run_sql("0017_validation.sql")


def downgrade() -> None:
    raise RuntimeError("Stage 05.1 migrations are forward-only")
