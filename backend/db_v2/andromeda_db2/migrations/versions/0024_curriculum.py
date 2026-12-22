"""Add normalized curriculum deliveries and revision-pinned career releases."""

from andromeda_db2.migrations._util import run_sql

revision = "0024_curriculum"
down_revision = "0023_adm_disclosure"
branch_labels = None
depends_on = None


def upgrade() -> None:
    run_sql("0024_curriculum.sql")
    run_sql("0024_curriculum_delivery.sql")
    run_sql("0024_career.sql")


def downgrade() -> None:
    raise RuntimeError("Restore a verified backup to remove curriculum history.")
