"""Keep quarantine evidence in the scope of its ingestion run."""
from andromeda_db2.migrations._util import run_sql

revision = "0008_quarantine"
down_revision = "0007_integrity"
branch_labels = None
depends_on = None


def upgrade() -> None:
    run_sql("0008_quarantine.sql")


def downgrade() -> None:
    raise RuntimeError("DB 2.0 migrations are forward-only in Stage 05.1")
