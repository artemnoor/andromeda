"""Resolve dependencies from typed rows for both batches and point reads."""

from andromeda_db2.migrations._util import run_sql

revision = "0016_dependencies"
down_revision = "0015_receipts"
branch_labels = None
depends_on = None


def upgrade() -> None:
    run_sql("0016_dependencies.sql")


def downgrade() -> None:
    raise RuntimeError("Stage 05.1 migrations are forward-only")
