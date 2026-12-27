"""Preserve evidence chronology and require typed curriculum inputs."""

from andromeda_db2.migrations._util import run_sql

revision = "0037_evidence_order"
down_revision = "0036_receipt_contract"
branch_labels = None
depends_on = None


def upgrade() -> None:
    run_sql("0037_evidence_order.sql")
    run_sql("0037_curriculum_inputs.sql")


def downgrade() -> None:
    raise RuntimeError("Restore a verified backup and keep concurrent writes stopped.")
