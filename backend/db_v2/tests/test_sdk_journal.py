"""Recovery and isolation of the SDK's local identity map and phase log."""

import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from threading import Barrier
from uuid import uuid4

import pytest

from andromeda_db2.extensions import journal
from andromeda_db2.extensions.codec import ContractError
from andromeda_db2.extensions.journal import Journal


@pytest.fixture
def store(tmp_path):
    return Journal(tmp_path / "пример #1.sqlite", namespace="test")


def receipt(key="A"):
    return {
        "kind": "ext_track",
        "source_key": key,
        "schema_version": 1,
        "entity_id": str(uuid4()),
        "version_id": str(uuid4()),
    }


def start(store, org, key="k", base=None):
    return store.begin(
        org, "tracks", key, fingerprint="request", base=base, context="settings"
    )


def test_durable_maps_and_replay(store, tmp_path):
    org, rid, other = uuid4(), uuid4(), uuid4()
    scope = (org, "tracks")
    first = start(store, org)
    assert first.context == "settings" and first.bindings == {}
    assert first == store.pending(*scope) == start(store, str(org))
    row = receipt()
    rows = {"A": row}
    written = store.advance(
        first, "written", bindings={"A": {**row, "fields": {"note": "private-payload"}}}
    )
    assert written == store.advance(first, "written", bindings=rows)
    written.bindings.clear()
    assert written.bindings == rows
    assert b"private-payload" not in store.path.read_bytes()
    backup = tmp_path / "pending.sqlite"
    store.backup(backup)
    with pytest.raises(FileExistsError):
        store.backup(backup)
    fresh = Journal(backup, namespace="test")
    assert fresh.pending(*scope) == written
    finished = fresh.advance(written, "finished")
    draft = fresh.advance(finished, "draft", release_id=rid)
    validated = fresh.advance(draft, "validated")
    assert validated.release_id == str(rid)
    with pytest.raises(ContractError, match="adoption"):
        fresh.adopt(*scope, rid, rows)
    with pytest.raises(ContractError, match="no bindings"):
        fresh.bindings(*scope, rid)
    active = fresh.advance(validated, "active")
    assert fresh.advance(validated, "active") == active
    assert fresh.pending(*scope) is None
    assert fresh.bindings(*scope, rid) == rows
    second = start(fresh, org, "second", rid)
    assert second.bindings == rows
    updated = {"A": {**row, "version_id": str(uuid4())}, "B": receipt("B")}
    phase = fresh.advance(second, "written", bindings=updated)
    phase = fresh.advance(phase, "finished")
    phase = fresh.advance(phase, "draft", release_id=other)
    phase = fresh.advance(phase, "validated")
    fresh.advance(phase, "active")
    assert fresh.bindings(*scope, other) == updated
    assert fresh.bindings(*scope, rid) == rows
    assert start(fresh, org) == active
    assert store.pending(*scope) == written


def test_atomic_activation(store, monkeypatch):
    org, rid = uuid4(), uuid4()
    phase = store.advance(start(store, org), "written", bindings={"A": receipt()})
    phase = store.advance(phase, "finished")
    phase = store.advance(phase, "draft", release_id=rid)
    phase = store.advance(phase, "validated")
    save = journal._save

    def crash(*args):
        save(*args)
        raise RuntimeError("interrupted")

    monkeypatch.setattr(journal, "_save", crash)
    with pytest.raises(RuntimeError, match="interrupted"):
        store.advance(phase, "active")
    reopened = Journal(store.path, namespace="test")
    assert reopened.pending(org, "tracks") == phase
    with pytest.raises(ContractError, match="no bindings"):
        reopened.bindings(org, "tracks", rid)


def test_adoption_and_rejections(store):
    org, rid = uuid4(), uuid4()
    scope = (org, "tracks")
    rows = {"A": receipt()}
    with pytest.raises(ContractError, match="no bindings"):
        start(store, org, base=rid)
    store.adopt(*scope, rid, rows)
    store.adopt(*scope, rid, rows)
    with pytest.raises(ContractError, match="immutable"):
        store.adopt(*scope, rid, {"A": receipt()})
    original = start(store, org, base=rid)
    with pytest.raises(ContractError, match="conflicts"):
        start(store, org)
    for fingerprint, context in [("changed", "settings"), ("request", "changed")]:
        with pytest.raises(ContractError, match="conflicts"):
            store.begin(*scope, "k", fingerprint=fingerprint, base=rid, context=context)
    for phase in ("active", "finished", "draft", "started", "invalid", "written"):
        with pytest.raises(ContractError):
            store.advance(original, phase)
    for bad in (
        {"A": receipt()},
        {"B": receipt("B")},
        {},
        {"A": rows["A"], "B": {**rows["A"], "source_key": "B"}},
    ):
        with pytest.raises(ContractError):
            store.advance(original, "written", bindings=bad)
    assert store.get(*scope, "k") == original
    other = Journal(store.path, namespace="other")
    assert other.pending(*scope) is None
    assert store.pending(uuid4(), "tracks") is None
    assert store.pending(org, "other") is None
    with pytest.raises(ContractError, match="namespace"):
        other.advance(original, "written", bindings=rows)
    with pytest.raises(ContractError, match="no bindings"):
        other.bindings(*scope, rid)


def test_concurrent_handles(store):
    org = uuid4()
    gate = Barrier(2, timeout=10)

    def race(key):
        handle = Journal(store.path, namespace="test")
        gate.wait()
        try:
            return start(handle, org, key)
        except ContractError as error:
            assert "pending" in str(error)
            return None

    with ThreadPoolExecutor(max_workers=2) as pool:
        results = list(pool.map(race, ("left", "right")))
    assert results.count(None) == 1
    winner = store.pending(org, "tracks")
    assert winner in results

    def write(_):
        handle = Journal(store.path, namespace="test")
        gate.wait()
        try:
            return handle.advance(winner, "written", bindings={"A": receipt()})
        except ContractError as error:
            assert "stale" in str(error)
            return None

    with ThreadPoolExecutor(max_workers=2) as pool:
        results = list(pool.map(write, range(2)))
    assert results.count(None) == 1
    assert store.pending(org, "tracks") in results


def test_process_loss_during_activation(store):
    org, rid = uuid4(), uuid4()
    phase = store.advance(start(store, org), "written", bindings={"A": receipt()})
    phase = store.advance(phase, "finished")
    phase = store.advance(phase, "draft", release_id=rid)
    phase = store.advance(phase, "validated")
    # Simulate host process loss after snapshot insertion but before phase commit.
    child = """
import os, sys
from andromeda_db2.extensions import journal
save=journal._save
def crash(*args):
    save(*args)
    os._exit(73)
journal._save=crash
store=journal.Journal(sys.argv[1],namespace="test")
store.advance(store.pending(sys.argv[2],"tracks"),"active")
"""
    result = subprocess.run(
        [sys.executable, "-B", "-c", child, str(store.path), str(org)],
        cwd=Path(__file__).resolve().parents[1],
        capture_output=True,
        timeout=60,
        check=False,
    )
    assert result.returncode == 73, result.stderr
    reopened = Journal(store.path, namespace="test")
    assert reopened.pending(org, "tracks") == phase
    with pytest.raises(ContractError, match="no bindings"):
        reopened.bindings(org, "tracks", rid)
    reopened.advance(phase, "active")
    assert reopened.bindings(org, "tracks", rid) == phase.bindings


def test_file_and_scope_validation(store, tmp_path):
    other = tmp_path / "other.sqlite"
    other.write_bytes(b"existing contents")
    with pytest.raises(ContractError):
        Journal(other, namespace="wrong")
    assert other.read_bytes() == b"existing contents"
    with pytest.raises(ContractError):
        Journal(":memory:", namespace="test")
    with pytest.raises(ContractError):
        store.begin(True, "test", "operation", fingerprint="A", base=None)
    with pytest.raises(ContractError):
        store.begin(uuid4(), "test", None, fingerprint="A", base=None)
    with pytest.raises(ContractError):
        store.begin(uuid4(), "test", "operation", fingerprint="", base=None)
    with pytest.raises(ContractError):
        store.begin(
            uuid4(), "test", "operation", fingerprint="A", base=None, context=False
        )


def test_cli_status_and_backup(store, tmp_path, capsys):
    import json

    from andromeda_db2.extensions.__main__ import main

    org = uuid4()
    args = [
        "journal-status",
        str(store.path),
        "--namespace",
        store.namespace,
        "--organization",
        str(org),
        "--channel",
        "tracks",
    ]
    assert main(args) == 0
    assert json.loads(capsys.readouterr().out) == {"pending": False, "phase": None}
    pending = start(store, org, key="private-key")
    assert main(args) == 0
    assert json.loads(capsys.readouterr().out) == {"pending": True, "phase": "started"}
    target = tmp_path / "cli.sqlite"
    assert main(["journal-backup", str(store.path), "-o", str(target)]) == 0
    assert (
        Journal(target, namespace=store.namespace, create=False).pending(org, "tracks")
        == pending
    )
    with pytest.raises(SystemExit):
        main(["journal-backup", str(store.path), "-o", str(target)])
    missing = tmp_path / "absent.sqlite"
    with pytest.raises(SystemExit):
        main(["journal-status", str(missing), *args[2:]])
    assert not missing.exists()
