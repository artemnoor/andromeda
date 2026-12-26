"""Keep issued catalogue pages coherent during curriculum changes."""

from andromeda_db2.migrations._util import run_sql

revision = "0029_catalog_coherence"
down_revision = "0028_offer_identity"
branch_labels = None
depends_on = None


def upgrade() -> None:
    run_sql("0029_catalog_coherence.sql")


def downgrade() -> None:
    raise RuntimeError("Restore a verified backup to preserve catalogue history.")
