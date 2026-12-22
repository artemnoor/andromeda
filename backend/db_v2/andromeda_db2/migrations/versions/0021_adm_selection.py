"""Reviewed competition methods and joint consumption of admission rights."""

from andromeda_db2.migrations._util import run_sql

revision = "0021_adm_selection"
down_revision = "0020_adm_temporal"
branch_labels = None
depends_on = None


def upgrade() -> None:
    for name in ("rules", "linear", "deferred", "apply"):
        run_sql(f"0021_{name}.sql")


def downgrade() -> None:
    raise RuntimeError("Retain allocation and rights history. Use a verified backup.")
