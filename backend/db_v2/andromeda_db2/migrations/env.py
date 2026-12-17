"""Alembic environment for DB 2.0 isolated migration chain."""
from __future__ import annotations

import os
import sys
from logging.config import fileConfig
from pathlib import Path

from alembic import context
from sqlalchemy import create_engine, text

PROJECT_ROOT = Path(__file__).resolve().parents[2]
if str(PROJECT_ROOT) not in sys.path:
    sys.path.insert(0, str(PROJECT_ROOT))

from andromeda_db2.config import ROLE_OWNER, assert_safe_migration_target, target_from_env
from andromeda_db2.models import Base
from andromeda_db2.migrations.autogen import include_object

config = context.config

if config.config_file_name is not None:
    fileConfig(config.config_file_name)

target_metadata = Base.metadata


def _url() -> str:
    target_from_env()  # fail early with clear message
    url = os.environ.get("ANDROMEDA_DB2_URL")
    if not url:
        raise RuntimeError("ANDROMEDA_DB2_URL is required for DB 2.0 migrations")
    return url


def run_migrations_offline() -> None:
    raise RuntimeError("DB 2.0 migrations refuse offline mode: target database must be verified")


def run_migrations_online() -> None:
    engine = create_engine(_url(), pool_pre_ping=True, future=True)
    with engine.connect() as connection:
        marker = assert_safe_migration_target(connection)
        raw = connection.connection.driver_connection
        raw.execute(f'SET ROLE "{ROLE_OWNER}"')
        if raw.execute("SELECT current_user").fetchone()[0] != ROLE_OWNER:
            raise RuntimeError("unsafe_migration_target: failed to assume owner role")
        context.configure(
            connection=connection,
            target_metadata=target_metadata,
            include_schemas=True,
            compare_type=True,
            include_object=include_object,
            version_table_schema="db2_meta",
            version_table="alembic_version_db2",
            transaction_per_migration=True,
        )
        with context.begin_transaction():
            context.run_migrations()
        connection.commit()
    engine.dispose()


run_migrations_online()
