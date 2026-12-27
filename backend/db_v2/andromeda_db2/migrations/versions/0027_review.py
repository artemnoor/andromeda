"""Version scoped authority decisions and editorial evidence review."""

from andromeda_db2.migrations._util import run_sql

revision = "0027_review"
down_revision = "0026_compat"
branch_labels = None
depends_on = None


def upgrade() -> None:
    run_sql("0027_resolution.sql")
    run_sql("0027_academic.sql")
    run_sql("0027_vocabulary.sql")
    run_sql("0027_adm_details.sql")
    run_sql("0027_decisions.sql")
    run_sql("0027_career.sql")
    run_sql("0027_labels.sql")
    run_sql("0027_measures.sql")


def downgrade() -> None:
    raise RuntimeError(
        "Restore a verified backup to preserve editorial evidence and receipts."
    )
