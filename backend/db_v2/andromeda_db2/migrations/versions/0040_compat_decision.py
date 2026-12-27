"""Record service decisions on the compatibility snapshot."""

from andromeda_db2.migrations._util import run_sql

revision = "0040_compat_decision"
down_revision = "0039_taxonomy_guard"
branch_labels = None
depends_on = None


def upgrade() -> None:
    run_sql("0040_compat_decision.sql")


def downgrade() -> None:
    raise RuntimeError("Restore a verified backup and keep concurrent writes stopped.")
