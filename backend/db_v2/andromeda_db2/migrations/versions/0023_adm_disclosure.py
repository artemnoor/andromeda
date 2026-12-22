"""Apply ADM disclosure scope at the common statistics read boundary."""

from andromeda_db2.migrations._util import run_sql

revision = "0023_adm_disclosure"
down_revision = "0022_adm_exam_evidence"
branch_labels = None
depends_on = None


def upgrade() -> None:
    run_sql("0023_disclosure.sql")


def downgrade() -> None:
    raise RuntimeError("Retain ADM disclosure guarantees. Use a verified backup.")
