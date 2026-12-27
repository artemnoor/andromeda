"""Saved links in synthetic backups on private PostgreSQL clusters."""

from pathlib import Path
from tempfile import TemporaryDirectory
from types import SimpleNamespace

import psycopg
import pytest
from test_compat import _request, seed_profiles

from andromeda_db2.compat import ResultStore, revoke_result
from andromeda_db2.sandbox import GROUPS, Sandbox

FUNCTIONS = (
    "compat.resolve_result(text)",
    "compat.save_result(text,text,text)",
    "compat.save_attempt(text,text,text,text,text,timestamptz,timestamptz,timestamptz)",
    "compat.resolve_for_delivery(text)",
)


@pytest.fixture
def origin(tmp_path):
    with TemporaryDirectory(dir=tmp_path) as directory:
        box = Sandbox(Path(directory) / "origin", creating=True)
        try:
            box.init_cluster()
            box.prepare_roles()
            yield box
        finally:
            box.stop()


def seed(box):
    seed_profiles(SimpleNamespace(admin=box.connect))
    store = ResultStore(box.dsn("reader"))
    for marker in ("keep", "remove"):
        assert store.save(**_request(marker)) == "created"


def check_access(box, *, sealed):
    with box.connect() as admin:
        for signature in FUNCTIONS:
            for role in GROUPS:
                allowed = admin.execute(
                    "SELECT has_function_privilege(%s,%s,'EXECUTE')",
                    ("rc_" + role, signature),
                ).fetchone()[0]
                assert allowed == (role == "reader" and not sealed), (role, signature)
    with box.connect("reader", autocommit=True) as reader:
        key = _request("keep")["token_sha256"]
        for query in (
            "SELECT compat.resolve_result(%s)",
            "SELECT payload FROM compat.resolve_for_delivery(%s)",
        ):
            if sealed:
                with pytest.raises(psycopg.errors.InsufficientPrivilege):
                    reader.execute(query, (key,))
            else:
                assert reader.execute(query, (key,)).fetchone() == (
                    _request("keep")["payload"],
                )
                removed = _request("remove")["token_sha256"]
                assert reader.execute(query, (removed,)).fetchone() == (None,)


def snapshot(box):
    with box.connect() as admin:
        return admin.execute(
            "SELECT * FROM compat.result ORDER BY result_id"
        ).fetchall()


@pytest.mark.parametrize("revision", ["0040_compat_decision", "0041_delivery_deadline"])
def test_upgrade_preserves_result_seal(origin, revision):
    origin.migrate(revision)
    seed(origin)
    before = snapshot(origin)
    with origin.connect() as admin:
        # Legacy restore closed only the first three functions.
        admin.execute("""REVOKE EXECUTE ON FUNCTION compat.resolve_result(text),
            compat.save_result(text,text,text),
            compat.save_attempt(text,text,text,text,text,timestamptz,timestamptz,timestamptz)
            FROM andromeda_db2_reader""")
    origin.migrate()
    check_access(origin, sealed=True)
    assert snapshot(origin) == before


def test_restore_reconciles_all_result_functions(origin):
    origin.migrate()
    seed(origin)
    before = snapshot(origin)
    archive = origin.home.parent / "links.dump"
    origin.backup(archive)
    assert revoke_result(
        origin.dsn("editor"), token_sha256=_request("remove")["token_sha256"]
    )
    copy = Sandbox(origin.home.parent / "restored", creating=True)
    try:
        assert copy.restore(archive)["results_sealed"]
        check_access(copy, sealed=True)
        assert snapshot(copy) == before
        assert copy.reconcile_results(origin) == {
            "matched": 2,
            "changed": 1,
            "reopened": True,
        }
        check_access(copy, sealed=False)
        assert snapshot(copy) == snapshot(origin)
    finally:
        copy.stop()
