"""Preserve catalog editions and integrate reviewed admission identity and policies."""

from andromeda_db2.migrations._util import run_sql

revision = "0020_adm_temporal"
down_revision = "0019_adm_contract"
branch_labels = None
depends_on = None


def upgrade() -> None:
    for name in ("catalog", "identity", "benefits", "admission"):
        run_sql(f"0020_{name}.sql")


def downgrade() -> None:
    raise RuntimeError("Retain catalog and identity history. Use a verified backup.")
