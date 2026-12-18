"""Close gaps in participation, evidence and operation lifecycles."""
from andromeda_db2.migrations._util import run_sql

revision = "0011_hardening"
down_revision = "0010_snapshot"
branch_labels = None
depends_on = None


def upgrade() -> None:
    run_sql("0011_identity.sql")
    run_sql("0011_ingest.sql")
    run_sql("0011_scope.sql")
    run_sql("0011_participation.sql")
    run_sql("0011_proof.sql")


def downgrade() -> None:
    raise RuntimeError("Stage 05.1 migrations are forward-only")
