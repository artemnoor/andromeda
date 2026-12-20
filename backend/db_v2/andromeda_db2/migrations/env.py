"""Alembic environment for DB 2.0 isolated migration chain."""

from __future__ import annotations

import os
import sys
from logging.config import fileConfig
from pathlib import Path

from alembic import command, context
from sqlalchemy import create_engine
from sqlalchemy.engine import Connection
from sqlalchemy.pool import NullPool

PROJECT_ROOT = Path(__file__).resolve().parents[2]
if str(PROJECT_ROOT) not in sys.path:
    sys.path.insert(0, str(PROJECT_ROOT))

from andromeda_db2.config import target_from_env
from andromeda_db2.migrations.autogen import include_object, metadata_for
from andromeda_db2.migrations.transaction import run_transaction

config = context.config

if config.config_file_name is not None:
    fileConfig(config.config_file_name)


def _url() -> str:
    target_from_env()  # fail early with clear message
    url = os.environ.get("ANDROMEDA_DB2_URL")
    if not url:
        raise RuntimeError("ANDROMEDA_DB2_URL is required for DB 2.0 migrations")
    return url


def run_migrations_offline() -> None:
    raise RuntimeError(
        "DB 2.0 migrations refuse offline mode: target database must be verified"
    )


def _migrate(connection: Connection) -> None:
    context.configure(
        connection=connection,
        target_metadata=metadata_for(connection),
        include_schemas=True,
        compare_type=True,
        include_object=include_object,
        version_table_schema="db2_meta",
        version_table="alembic_version_db2",
        transaction_per_migration=False,
    )
    with context.begin_transaction():
        context.run_migrations()


def run_migrations_online() -> None:
    # Each attempt obtains a fresh session. The outer transaction owns all
    # revisions, the advisory lock and the version table update.
    engine = create_engine(_url(), isolation_level="READ COMMITTED", poolclass=NullPool)
    try:
        # CLI autogeneration and custom commands can have effects outside SQL.
        # Only the standard upgrade command is automatically replayed.
        cmd = getattr(config.cmd_opts, "cmd", None)
        run_transaction(engine, _migrate, retry=bool(cmd and cmd[0] is command.upgrade))
    finally:
        engine.dispose()


if context.is_offline_mode():
    run_migrations_offline()
else:
    run_migrations_online()
