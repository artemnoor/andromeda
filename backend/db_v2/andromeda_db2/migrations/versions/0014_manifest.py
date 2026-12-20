"""Keep first-load manifest probes independent of prior ANALYZE runs."""

from andromeda_db2.migrations._util import run_sql

revision = "0014_manifest"
down_revision = "0013_registry"
branch_labels = None
depends_on = None


def upgrade() -> None:
    run_sql("0014_manifest.sql")


def downgrade() -> None:
    raise RuntimeError("Stage 05.1 migrations are forward-only")
