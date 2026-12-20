"""Pin selected primary evidence and unify temporal identity outcomes."""

from andromeda_db2.migrations._util import run_sql

revision = "0015_receipts"
down_revision = "0014_manifest"
branch_labels = None
depends_on = None


def upgrade() -> None:
    run_sql("0015_primary.sql")
    run_sql("0015_lineage.sql")
    run_sql("0015_identifiers.sql")


def downgrade() -> None:
    raise RuntimeError("Stage 05.1 migrations are forward-only")
