"""Admission evidence, independent certification and joint decisions."""

from andromeda_db2.migrations._util import run_sql

revision = "0019_adm_contract"
down_revision = "0018_admission"
branch_labels = None
depends_on = None


def upgrade() -> None:
    for name in ("ledger", "policy", "proof", "operations", "joint"):
        run_sql(f"0019_{name}.sql")


def downgrade() -> None:
    raise RuntimeError("Retain the decision ledger. Use a verified backup.")
