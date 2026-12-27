"""Add the scoped BMSTU v1 projection and version-bound result API."""

from andromeda_db2.migrations._util import run_sql

revision = "0026_compat"
down_revision = "0025_portal"
branch_labels = None
depends_on = None


def upgrade() -> None:
    run_sql("0026_compat.sql")


def downgrade() -> None:
    raise RuntimeError(
        "Restore a verified backup to remove the projection and saved results."
    )
