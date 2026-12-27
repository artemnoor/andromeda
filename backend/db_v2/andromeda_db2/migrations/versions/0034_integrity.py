"""Preserve academic identity, immutable taxonomies and admission catalog revisions."""

from andromeda_db2.migrations._util import run_sql

revision = "0034_integrity"
down_revision = "0033_vocabulary_order"
branch_labels = None
depends_on = None


def upgrade() -> None:
    run_sql("0034_integrity.sql")
    run_sql("0034_adm_catalog.sql")


def downgrade() -> None:
    raise RuntimeError("Restore a verified backup and keep concurrent writes stopped.")
