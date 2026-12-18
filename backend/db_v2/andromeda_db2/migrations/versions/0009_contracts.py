"""Close ingestion attempts and bind evidence to a declared source set."""
from andromeda_db2.migrations._util import run_sql

revision = "0009_contracts"
down_revision = "0008_quarantine"
branch_labels = None
depends_on = None


def upgrade() -> None:
    run_sql("0009_ingest.sql")


def downgrade() -> None:
    raise RuntimeError("Stage 05.1 migrations are forward-only")
