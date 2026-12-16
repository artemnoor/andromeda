"""Publication: trusted policy, manifest, validation, activation, retraction, reads.

Revision ID: 0005_publication
Revises: 0004_identity_provenance
"""
from alembic import op

from andromeda_db2.migrations._util import run_sql

revision = "0005_publication"
down_revision = "0004_identity_provenance"
branch_labels = None
depends_on = None


def upgrade() -> None:
    run_sql("0005_publication.sql")


def downgrade() -> None:
    raise RuntimeError("DB 2.0 migrations are forward-only in Stage 05.1")
