"""Preserve permanent offer keys across label variants, resupply and withdrawal."""

from andromeda_db2.migrations._util import run_sql

revision = "0028_offer_identity"
down_revision = "0027_review"
branch_labels = None
depends_on = None


def upgrade() -> None:
    run_sql("0028_offer_identity.sql")


def downgrade() -> None:
    raise RuntimeError(
        "Restore a verified backup to preserve offer identity and release history."
    )
