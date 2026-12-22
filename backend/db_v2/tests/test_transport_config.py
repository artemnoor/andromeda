"""TLS options and the isolated DB 2.0 migration boundary."""

import psycopg
import pytest

from andromeda_db2.bootstrap import _replace_database, _replace_user_password
from andromeda_db2.config import UnsafeMigrationTarget, target_from_env

DB = "andromeda_db2_test_transport"
SOURCE = (
    "host=127.0.0.1 port=5432 dbname=postgres sslmode=verify-full "
    "sslrootcert='some directory/ca.crt' channel_binding=require gssencmode=disable connect_timeout=3"
)


@pytest.fixture
def migration_env(monkeypatch):
    monkeypatch.setenv("ANDROMEDA_DB2_ENVIRONMENT", "test")
    monkeypatch.setenv("ANDROMEDA_DB2_EXPECTED_DATABASE", DB)
    monkeypatch.delenv("PGHOSTADDR", raising=False)
    monkeypatch.delenv("PGSERVICE", raising=False)
    return monkeypatch


def transport(dsn):
    options = psycopg.conninfo.conninfo_to_dict(dsn.replace("postgresql+psycopg://", "postgresql://", 1))
    return {key: value for key, value in options.items()
            if key in {"sslmode", "sslrootcert", "channel_binding", "gssencmode", "connect_timeout"}}


def test_bootstrap_retains_transport_when_replacing_database_or_login():
    assert transport(_replace_database(SOURCE, DB)) == transport(SOURCE)
    assert transport(_replace_user_password(SOURCE, "test_login", "fixture", DB)) == transport(SOURCE)
    assert transport(_replace_user_password(SOURCE, "test_migrator", "fixture", DB, sqlalchemy=True)) == transport(SOURCE)


def test_migration_guard_retains_transport_in_keyword_dsn(migration_env):
    migration_env.setenv("ANDROMEDA_DB2_URL", SOURCE.replace("dbname=postgres", f"dbname={DB}"))
    assert transport(target_from_env().url) == transport(SOURCE)


@pytest.mark.parametrize("route", ["hostaddr", "service", "PGHOSTADDR", "PGSERVICE"])
def test_migration_guard_checks_alternate_routing_before_connecting(migration_env, route):
    dsn = f"postgresql+psycopg://127.0.0.1/{DB}"
    value = "192.0.2.1" if route.lower() == "hostaddr" or route == "PGHOSTADDR" else "test-routing-profile"
    if route.islower():
        dsn += f"?{route}={value}"
    else:
        migration_env.setenv(route, value)
    migration_env.setenv("ANDROMEDA_DB2_URL", dsn)
    with pytest.raises(UnsafeMigrationTarget, match="unsafe_migration_target"):
        target_from_env()
