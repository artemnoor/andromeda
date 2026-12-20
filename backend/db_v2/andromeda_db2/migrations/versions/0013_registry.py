"""Keep a stable projection when modules install new typed storage."""

from andromeda_db2.migrations._util import run_sql

revision = "0013_registry"
down_revision = "0012_extension"
branch_labels = None
depends_on = None


def upgrade() -> None:
    run_sql("0013_registry.sql")
    run_sql("0013_basis.sql")
    run_sql("0013_participants.sql")
    run_sql("0013_selection.sql")


def downgrade() -> None:
    raise RuntimeError("Stage 05.1 migrations are forward-only")
