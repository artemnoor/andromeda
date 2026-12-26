"""DB permissions and fail-closed gates before any compatible publication."""

from __future__ import annotations

import psycopg
import pytest

from andromeda_db2.compat import CompatibilityUnavailable, install, snapshot

SOURCE = "296d966d921e8640f149b21a317000997084e3858e1704c48bd21cfcd0404f2c"


def test_reject_unregistered_source_and_unverified_content(db):
    for source in ("0" * 64, SOURCE):
        with pytest.raises(CompatibilityUnavailable):
            install(db.role_dsns["importer"], source, [])
    with db.admin() as conn:
        assert (
            conn.execute("SELECT count(*) FROM compat.publication").fetchone()[0] == 0
        )
    with pytest.raises(CompatibilityUnavailable), snapshot(db.role_dsns["reader"]):
        pytest.fail("unavailable release")


def test_compat_privilege_boundary(db):
    for role, query in [
        ("reader", "SELECT * FROM compat.result"),
        ("reader", "SELECT * FROM compat.record"),
        ("reader", "SELECT compat.withdraw('x')"),
        ("reader", "SELECT compat.install('x','[]')"),
        ("importer", "SELECT compat.current_release()"),
        ("importer", "SELECT compat.resolve_result('x')"),
        ("editor", "SELECT * FROM compat.publication"),
    ]:
        with (
            db.connect(role) as conn,
            pytest.raises(psycopg.errors.InsufficientPrivilege),
        ):
            conn.execute(query)


@pytest.mark.parametrize(
    "dsn", ["", "host=localhost dbname=test", "host=example.invalid dbname=test"]
)
def test_compat_requires_explicit_isolated_target(dsn):
    with pytest.raises(CompatibilityUnavailable), snapshot(dsn):
        pytest.fail("unsafe target")


@pytest.mark.parametrize("variable", ["PGSERVICE", "PGHOSTADDR"])
def test_compat_rejects_routing_overrides(variable, monkeypatch):
    monkeypatch.setenv(variable, "unsupported")

    def forbidden(*args, **kwargs):
        pytest.fail("a connection attempt was made")

    monkeypatch.setattr(psycopg, "connect", forbidden)
    with (
        pytest.raises(CompatibilityUnavailable),
        snapshot("host=127.0.0.1 port=5432 dbname=andromeda_db2_test_example"),
    ):
        pytest.fail("unexpected redirect")
