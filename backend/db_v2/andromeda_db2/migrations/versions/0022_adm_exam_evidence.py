"""Distinguish confirmed absence of an exam result from missing evidence."""

from andromeda_db2.migrations._util import run_sql

revision = "0022_adm_exam_evidence"
down_revision = "0021_adm_selection"
branch_labels = None
depends_on = None


def upgrade() -> None:
    run_sql("0022_exam_evidence.sql")


def downgrade() -> None:
    raise RuntimeError("Retain admission evidence. Use a verified backup.")
