"""An ordinal identifies one position across an entire taxonomy version."""

from concurrent.futures import ThreadPoolExecutor
from threading import Barrier
from time import monotonic, sleep

import psycopg
import pytest
from helpers import EXPECTED_HEAD
from test_0512_legacy import _upgrade
from test_0512_legacy import legacy as legacy  # noqa: PLC0414
from test_integrity_0034 import academic, taxonomy
from test_m3_academic import create_category, create_taxonomy_version


def _category(args, conn, version, code, position):
    _, org, roles, proof = args
    return conn.execute(
        """SELECT cls.create_taxonomy_category(%s,%s,%s,%s,%s,'Test position',%s,
           p_observation_id=>%s,p_decision_id=>%s,p_idempotency_key=>%s)""",
        (
            roles["editor"]["token"],
            org,
            version,
            code,
            code,
            position,
            proof["observation_id"],
            proof["decision_id"],
            f"category-{version}-{code}",
        ),
    ).fetchone()[0]


def _members(db, version):
    with db.admin() as root:
        return root.execute(
            """SELECT code,ordinal FROM cls.taxonomy_category
               WHERE taxonomy_version_id=%s ORDER BY ordinal,code""",
            (version,),
        ).fetchall()


@pytest.mark.parametrize("status", ["draft", "published", "archived"])
def test_order_is_per_version_and_rejected_position_leaves_no_receipt(db, status):
    args = academic(db)
    tax, digest = taxonomy(args)
    with db.connect("editor", autocommit=False) as conn:

        def make(label):
            return create_taxonomy_version(
                *args,
                taxonomy_id=tax,
                digest=digest,
                status=status,
                label=label,
                connection=conn,
            )

        version = make("v1")
        first = _category(args, conn, version, "A", 1)
        with (
            pytest.raises(psycopg.errors.UniqueViolation, match="taxonomy_position"),
            conn.transaction(),
        ):
            _category(args, conn, version, "B", 1)
        second = _category(args, conn, version, "B", 3)
        assert _category(args, conn, make("v2"), "A", 1) != first
    with db.connect("editor", autocommit=False) as conn:
        assert _category(args, conn, version, "A", 1) == first
        assert _category(args, conn, version, "B", 3) == second
    assert _members(db, version) == [("A", 1), ("B", 3)]


def test_order_does_not_restart_below_a_parent(db):
    args = academic(db)
    tax, digest = taxonomy(args)
    with db.connect("editor", autocommit=False) as conn:
        version = create_taxonomy_version(
            *args,
            taxonomy_id=tax,
            digest=digest,
            connection=conn,
        )
        parent = _category(args, conn, version, "root", 1)
        with (
            pytest.raises(psycopg.errors.UniqueViolation, match="taxonomy_position"),
            conn.transaction(),
        ):
            create_category(
                *args,
                version_id=version,
                code="child",
                ordinal=1,
                parent_id=parent,
                connection=conn,
            )
        create_category(
            *args,
            version_id=version,
            code="child",
            ordinal=2,
            parent_id=parent,
            connection=conn,
        )
    assert _members(db, version) == [("root", 1), ("child", 2)]


def test_competing_position_is_unique_and_the_loser_can_retry(db):
    args = academic(db)
    tax, digest = taxonomy(args)
    version = create_taxonomy_version(
        *args,
        taxonomy_id=tax,
        digest=digest,
        status="draft",
    )
    gate = Barrier(2)

    def attempt(code):
        with db.connect("editor", autocommit=False) as conn:
            gate.wait(15)
            try:
                return _category(args, conn, version, code, 1)
            except psycopg.errors.UniqueViolation as exc:
                assert exc.diag.constraint_name == "taxonomy_position"
                conn.rollback()
                return None

    with ThreadPoolExecutor(max_workers=2) as pool:
        ids = dict(zip("AB", pool.map(attempt, "AB"), strict=True))
    assert list(ids.values()).count(None) == 1
    winner = next(k for k in ids if ids[k])
    loser = next(k for k in ids if not ids[k])
    assert _members(db, version) == [(winner, 1)]
    with db.connect("editor", autocommit=False) as conn:
        assert _category(args, conn, version, winner, 1) == ids[winner]
        assert _category(args, conn, version, loser, 2)
    assert _members(db, version) == [(winner, 1), (loser, 2)]


@pytest.mark.parametrize("valid", [False, True])
def test_existing_positions_preserved_on_upgrade_or_rejection(legacy, valid):
    _upgrade(legacy.migrator_dsn, legacy.database, "0034_integrity")
    args = academic(legacy)
    tax, digest = taxonomy(args)
    with legacy.connect("editor", autocommit=False) as conn:
        version = create_taxonomy_version(
            *args,
            taxonomy_id=tax,
            digest=digest,
            connection=conn,
        )
        first = _category(args, conn, version, "A", 1)
        _category(args, conn, version, "B", 2 if valid else 1)
    original = _members(legacy, version)
    for _ in range(2):
        if valid:
            _upgrade(legacy.migrator_dsn, legacy.database, "head")
        else:
            with pytest.raises(AssertionError, match="taxonomy_position"):
                _upgrade(legacy.migrator_dsn, legacy.database, "head")
        assert _members(legacy, version) == original
    with legacy.admin() as root:
        assert root.execute(
            "SELECT version_num FROM db2_meta.alembic_version_db2"
        ).fetchone() == ((EXPECTED_HEAD if valid else "0034_integrity"),)
    with legacy.connect("editor", autocommit=False) as conn:
        assert _category(args, conn, version, "A", 1) == first


@pytest.mark.parametrize("commit", [False, True])
def test_position_waits_for_the_competing_transaction(db, commit):
    args = academic(db)
    tax, digest = taxonomy(args)
    version = create_taxonomy_version(
        *args,
        taxonomy_id=tax,
        digest=digest,
        status="draft",
    )
    with (
        db.connect("editor", autocommit=False) as first,
        db.connect("editor", autocommit=False) as second,
        db.admin() as monitor,
        ThreadPoolExecutor(max_workers=1) as pool,
    ):
        _category(args, first, version, "A", 1)
        pid1, pid2 = first.info.backend_pid, second.info.backend_pid
        pending = pool.submit(_category, args, second, version, "B", 1)
        try:
            until = monotonic() + 10
            while (
                pid1
                not in monitor.execute(
                    "SELECT pg_blocking_pids(%s)", (pid2,)
                ).fetchone()[0]
            ):
                if pending.done():
                    pending.result()
                    pytest.fail("Second category committed without waiting")
                if monotonic() >= until:
                    pytest.fail("No observed dependency on the first transaction")
                sleep(0.01)
            if commit:
                first.commit()
        finally:
            first.rollback()
        if commit:
            with pytest.raises(
                psycopg.errors.UniqueViolation, match="taxonomy_position"
            ):
                pending.result(timeout=15)
            second.rollback()
            assert _category(args, second, version, "B", 2)
        else:
            assert pending.result(timeout=15)
        second.commit()
    assert _members(db, version) == ([("A", 1), ("B", 2)] if commit else [("B", 1)])
