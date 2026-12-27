"""Two real transactions must serialize extension reviews and typed writes."""

from concurrent.futures import ThreadPoolExecutor
from time import monotonic, sleep

import psycopg
import pytest
from test_0513_extensions import ASSET, _v2
from test_registry_approval import VALUES
from test_registry_approval import registry as registry  # noqa: PLC0414


def wait_for_lock(db, blocked, blocker, pending):
    deadline = monotonic() + 20
    with db.admin() as root:
        while monotonic() < deadline:
            if pending.done():
                pending.result()
                pytest.fail("operation completed without waiting for its predecessor")
            if root.execute(
                "SELECT %s=ANY(pg_blocking_pids(%s))", (blocker, blocked)
            ).fetchone()[0]:
                return
            sleep(0.02)
    pytest.fail("could not observe the expected serialization")


def test_review_waits_for_pending_revision_without_a_deadlock(registry, db):
    r = registry
    approved = r.approve(None)
    review = r.reviewer.connection
    review.execute("SET lock_timeout='30s'")
    with ThreadPoolExecutor(max_workers=1) as pool, db.connect("editor") as pending:
        pending.execute("SET LOCAL lock_timeout='30s'")
        stored = r.write("before", connection=pending)
        task = pool.submit(r.approve, None, 1, "archived")
        wait_for_lock(db, review.info.backend_pid, pending.info.backend_pid, task)
        pending.commit()
        assert task.result(timeout=30)["status"] == "archived"
    assert r.write("before") == stored
    with pytest.raises(psycopg.Error, match="definition_not_approved"):
        r.write("after")
    with db.admin() as root:
        assert root.execute(
            "SELECT definition_id::text FROM ext.definition_binding WHERE version_id=%s",
            (stored["version_id"],),
        ).fetchone() == (str(approved["definition_id"]),)
        assert root.execute("SELECT count(*) FROM ext.revision").fetchone() == (1,)


def test_archive_takes_effect_before_a_waiting_write(registry, db):
    r = registry
    r.approve(None)
    review = r.reviewer.connection
    r.editor.execute("SET lock_timeout='30s'")
    writer_pid = r.editor.info.backend_pid
    with ThreadPoolExecutor(max_workers=1) as pool:
        with review.transaction():
            assert r.approve(None, 1, "archived")["status"] == "archived"
            task = pool.submit(r.write, "withdrawn")
            wait_for_lock(db, writer_pid, review.info.backend_pid, task)
        with pytest.raises(psycopg.Error, match="definition_not_approved"):
            task.result(timeout=30)
    with db.admin() as root:
        assert root.execute("SELECT count(*) FROM ext.revision").fetchone() == (0,)
        assert root.execute(
            "SELECT count(*) FROM ext.definition_binding"
        ).fetchone() == (0,)


def test_typed_revisions_share_the_registry_epoch(registry, db):
    r = registry
    r.approve(None)
    r.editor.execute("SET lock_timeout='10s'")
    with db.connect("editor") as pending:
        first = r.write("first", connection=pending)
        second = r.write("independent")
        assert first["entity_id"] != second["entity_id"]
        with db.admin() as root:
            assert root.execute(
                "SELECT count(*) FROM ext.definition_binding"
            ).fetchone() == (1,)
    assert r.write("first") == first
    with db.admin() as root:
        assert root.execute(
            "SELECT count(*) FROM ext.definition_binding"
        ).fetchone() == (2,)


def test_contract_upgrade_waits_for_the_pending_revision(registry, db):
    r = registry
    r.approve(None)
    with (
        ThreadPoolExecutor(max_workers=1) as pool,
        db.admin() as owner,
        db.connect("editor") as pending,
    ):
        owner.execute("SET LOCAL ROLE andromeda_db2_owner")
        owner.execute("SET LOCAL lock_timeout='30s'")
        installer_pid = owner.info.backend_pid
        first = r.write("initial", connection=pending)
        task = pool.submit(_v2().install, owner)
        wait_for_lock(db, installer_pid, pending.info.backend_pid, task)
        pending.commit()
        assert task.result(timeout=30)
    assert r.write("initial") == first
    with pytest.raises(psycopg.Error, match="superseded_contract"):
        r.write("another")
    with db.admin() as root:
        assert root.execute("SELECT count(*) FROM ext.revision").fetchone() == (1,)


def binding_book(db, stored):
    with db.admin() as root:
        return root.execute(
            """
            SELECT f.vocabulary_id::text FROM ext.definition_binding d
            JOIN ext.field_vocabulary f USING(definition_id)
            WHERE d.version_id=%s AND f.field_key='name'
            """,
            (stored["version_id"],),
        ).fetchone()[0]


def test_atomic_vocabulary_and_review_serialize_after_write(registry, db):
    r = registry
    initial = r.publish()
    r.approve(initial)
    review = r.reviewer.connection
    review.execute("SET lock_timeout='30s'")

    def replace_and_approve():
        with review.transaction():
            book = r.publish([dict(VALUES[0], label="Revised")], 1)
            r.approve(book, 1)
            return book

    with ThreadPoolExecutor(max_workers=1) as pool, db.connect("editor") as pending:
        pending.execute("SET LOCAL lock_timeout='30s'")
        original = r.write("a", connection=pending)
        task = pool.submit(replace_and_approve)
        wait_for_lock(db, review.info.backend_pid, pending.info.backend_pid, task)
        pending.commit()
        new = task.result(timeout=30)
    assert r.write("a") == original
    assert binding_book(db, original) == initial["vocabulary_id"]
    assert binding_book(db, r.write("b")) == new["vocabulary_id"]


def test_atomic_vocabulary_and_review_serialize_before_write(registry, db):
    r = registry
    r.approve(r.publish())
    review = r.reviewer.connection
    r.editor.execute("SET lock_timeout='30s'")
    review.execute("SET lock_timeout='30s'")
    with ThreadPoolExecutor(max_workers=1) as pool:
        with review.transaction():
            new = r.publish([dict(VALUES[0], label="Revised")], 1)
            task = pool.submit(r.write, "concurrent")
            wait_for_lock(db, r.editor.info.backend_pid, review.info.backend_pid, task)
            r.approve(new, 1)
        stored = task.result(timeout=30)
    assert binding_book(db, stored) == new["vocabulary_id"]
    assert stored == r.write("concurrent")


def test_vocabulary_without_review_leaves_no_receipt_for_failed_write(registry, db):
    r = registry
    r.approve(r.publish())
    review = r.reviewer.connection
    r.editor.execute("SET lock_timeout='30s'")
    with ThreadPoolExecutor(max_workers=1) as pool:
        with review.transaction():
            new = r.publish([dict(VALUES[0], label="Revised")], 1)
            task = pool.submit(r.write, "concurrent")
            wait_for_lock(db, r.editor.info.backend_pid, review.info.backend_pid, task)
        with pytest.raises(psycopg.Error, match="stale_or_unknown_vocabulary_code"):
            task.result(timeout=30)
    with db.admin() as root:
        assert root.execute("select count(*) from ext.revision").fetchone() == (0,)
        assert root.execute(
            "select count(*) from ing.idempotency_record where scope like 'ext.put_revision:%'"
        ).fetchone() == (0,)
    r.approve(new, 1)
    stored = r.write("concurrent")
    assert binding_book(db, stored) == new["vocabulary_id"]
    assert stored == r.write("concurrent")


def test_aborted_vocabulary_change_does_not_change_binding(registry, db):
    r = registry
    first = r.publish()
    r.approve(first)
    review = r.reviewer.connection
    r.editor.execute("SET lock_timeout='30s'")
    with ThreadPoolExecutor(max_workers=1) as pool:
        with review.transaction(force_rollback=True):
            new = r.publish([dict(VALUES[0], label="Revised")], 1)
            r.approve(new, 1)
            task = pool.submit(r.write, "concurrent")
            wait_for_lock(db, r.editor.info.backend_pid, review.info.backend_pid, task)
        stored = task.result(timeout=30)
    assert binding_book(db, stored) == first["vocabulary_id"]
    assert stored == r.write("concurrent")
    assert len(r.reader.history(ASSET.kind)) == 1
