"""Stage 05.1.2. One transactional upgrade, including historical classifications."""
from andromeda_db2.migrations._util import run_sql

revision = "0007_integrity"
down_revision = "0006_remediation"
branch_labels = None
depends_on = None


def upgrade() -> None:
    run_sql("0007_legacy.sql")
    run_sql("0007_coverage.sql")
    run_sql("0007_isolation.sql")
    run_sql("0007_contributors.sql")
    run_sql("0007_evidence.sql")


def downgrade() -> None:
    raise RuntimeError("DB 2.0 migrations are forward-only in Stage 05.1")
