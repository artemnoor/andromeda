"""ADM 1.0: typed catalogue, certified allocation and delivery."""

from andromeda_db2.migrations._util import run_sql

revision = "0018_admission"
down_revision = "0017_temporal_basis"
branch_labels = None
depends_on = None


def upgrade() -> None:
    for part in ("schema", "catalog", "intake", "allocation", "commands"):
        run_sql(f"0018_{part}.sql")


def downgrade() -> None:
    raise RuntimeError("ADM retains decisions and movements. Forward migrations only.")
