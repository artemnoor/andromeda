"""Concurrent replays of the same logical batch in different row orders."""

from concurrent.futures import ThreadPoolExecutor
from threading import Barrier

import pytest
from extension_approvals import approve_types
from test_0513_extensions import ASSET, _forever, _install, _roles
from test_registry_approval import registry as registry  # noqa: PLC0414

from andromeda_db2.extensions import Contract, Ref, Writer, prepare


@pytest.mark.parametrize("replay", [False, True])
def test_reverse_batch_race(registry, db, replay):
    r = registry
    r.approve(None)
    rows = [
        _forever(r.org, ASSET, "key" + str(i), {"name": "asset" + str(i)})
        for i in range(16)
    ]
    et, it, *_ = _roles(r.org)
    barrier = Barrier(2)

    def write(batch, sync):
        with (
            db.connect("editor", autocommit=True) as e,
            db.connect("importer", autocommit=True) as i,
        ):
            writer = Writer(r.org["org_id"], e, et, i, it)
            if sync:
                barrier.wait(timeout=20)
            saved = writer.write(batch)
            assert list(saved) == [row.key for row in batch]
            return saved

    original = write(rows, False) if replay else None
    with ThreadPoolExecutor(max_workers=2) as pool:
        first = pool.submit(write, rows, True)
        second = pool.submit(write, rows[::-1], True)
        result = first.result(timeout=40)
        assert result == second.result(timeout=40)
    if replay:
        assert original == result
    with db.admin() as root:
        assert root.execute("SELECT count(*) FROM ext.revision").fetchone() == (
            len(rows),
        )
        assert root.execute(
            "SELECT count(*) FROM ext.definition_binding"
        ).fetchone() == (len(rows),)


def test_reverse_revise_race(registry, db):
    r = registry
    r.approve(None)
    link = Contract(
        {
            "kind": "ext_asset_link",
            "channel": "equipment",
            "version": 1,
            "fields": {"target": {"type": "reference", "target": ASSET.kind}},
        }
    )
    _install(db, ASSET, link)
    approve_types(db, r.org, link)

    def rows(label):
        return [
            item
            for i in range(8)
            for item in (
                _forever(r.org, link, f"a{i}", {"target": Ref(f"z{i}")}),
                _forever(r.org, ASSET, f"z{i}", {"name": label + str(i)}),
            )
        ]

    et, it, *_ = _roles(r.org)
    barrier = Barrier(2)

    def write(batch, previous=None):
        with (
            db.connect("editor", autocommit=True) as e,
            db.connect("importer", autocommit=True) as i,
        ):
            writer = Writer(r.org["org_id"], e, et, i, it)
            if previous is None:
                saved = writer.write(batch)
            else:
                barrier.wait(timeout=20)
                saved = writer.revise(batch, previous=previous, edition="two")
            assert list(saved) == [x.key for x in prepare(batch)]
            return saved

    original = write(rows("old"))
    changed = rows("new")
    with ThreadPoolExecutor(max_workers=2) as pool:
        first = pool.submit(write, changed, original)
        second = pool.submit(write, changed[::-1], original)
        saved = first.result(timeout=60)
        assert saved == second.result(timeout=60)
        assert all(x["ordinal"] == 2 for x in saved.values())
    with db.admin() as root:
        assert root.execute("select count(*) from ext.revision").fetchone() == (32,)
