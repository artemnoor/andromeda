"""Link import effects, complete split operations and install typed domain contracts."""

from alembic import op
from psycopg import sql

from andromeda_db2.migrations._util import SQL_DIR, run_sql

revision = "0012_extension"
down_revision = "0011_hardening"
branch_labels = None
depends_on = None


def upgrade() -> None:
    run_sql("0012_domain.sql")
    run_sql("0012_identity.sql")
    run_sql("0012_identifiers.sql")
    # The offline compiler reads the same versioned mapping as PostgreSQL.
    # Joint and ordinary program writers share one opaque identity kind.
    mapping = (SQL_DIR / "0012_identity_types.json").read_text(encoding="utf-8")
    conn = op.get_bind().connection.driver_connection
    conn.execute(
        sql.SQL(
            "CREATE VIEW idn.builtin_writer WITH (security_invoker=true) AS "
            "SELECT key AS writer, value AS kind FROM jsonb_each_text({}::jsonb)"
        ).format(sql.Literal(mapping))
    )
    conn.execute("REVOKE ALL ON idn.builtin_writer FROM PUBLIC")
    run_sql("0012_publication.sql")
    run_sql("0012_manifest.sql")
    run_sql("0012_period.sql")
    run_sql("0012_decision.sql")
    run_sql("0012_ingest.sql")
    run_sql("0012_contract.sql")
    run_sql("0012_writer.sql")
    run_sql("0012_provenance.sql")
    run_sql("0012_facts.sql")


def downgrade() -> None:
    raise RuntimeError("Stage 05.1 migrations are forward-only")
