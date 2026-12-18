"""Version the business-date selection, domain adapters and frozen release proof."""
from andromeda_db2.migrations._util import run_sql

revision = "0010_snapshot"
down_revision = "0009_contracts"
branch_labels = None
depends_on = None


def upgrade() -> None:
    run_sql("0010_domain.sql")
    run_sql("0010_snapshot.sql")
    run_sql("0010_proof.sql")
    run_sql("0010_evidence.sql")
    run_sql("0010_manifest.sql")
    run_sql("0010_validation.sql")
    run_sql("0010_read.sql")


def downgrade() -> None:
    raise RuntimeError("Stage 05.1 migrations are forward-only")
