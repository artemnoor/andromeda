import json
import sqlite3
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
from itertools import permutations
from threading import Barrier
from uuid import UUID

import pytest

from andromeda_db2.adm import Inbox, delivery_manifest, outcome_items, read_outcomes
from andromeda_db2.adm.messages import checksum, terminal


def uid(n):
    return str(UUID(int=n))


OWNER, CAMPAIGN, STREAM = map(uid, (1, 2, 3))


def envelope(
    batch,
    code,
    parent="root",
    seq=1,
    seats=1,
    *,
    owner=OWNER,
    campaign=CAMPAIGN,
    stream=STREAM,
    operation=None,
):
    event = {
        "release_code": code,
        "predecessor": parent,
        "seats": seats,
        "university": owner,
        "operation": operation or ("initial" if seq == 1 else "event"),
    }
    event["checksum"] = checksum(event)
    return {
        "batch": batch,
        "campaign": campaign,
        "stream": stream,
        "sequence": seq,
        "parts": 1,
        "event": event,
        "manifest": {code: event["checksum"]},
    }


def group(*parts):
    per_owner = {}
    for part in parts:
        event = part["event"]
        per_owner.setdefault(event["university"], {}).update(part["manifest"])
    return [
        {
            **part,
            "parts": len(per_owner),
            "manifest": per_owner[part["event"]["university"]],
        }
        for part in parts
    ]


def packet(*parts):
    return parts[0]["batch"], delivery_manifest(parts), parts


def retry(box, value):
    return box.accept(*value[:2], [])


def receiver(db, recipient="reader", authorize=lambda *_: True):
    return Inbox(db, recipient, authorize)


def heads(db):
    return db.execute(
        "SELECT recipient,owner,campaign,stream,seq,code,seats "
        "FROM current_head ORDER BY 1,2,3,4"
    ).fetchall()


def receipts(db):
    return dict(
        db.execute("SELECT batch,manifest FROM processed WHERE recipient='reader'")
    )


def quarantine(db):
    return dict(
        db.execute("SELECT batch,reason FROM quarantine WHERE recipient='reader'")
    )


@pytest.mark.parametrize("order", list(permutations(("withdraw", "alternate"))))
def test_known_fork_has_only_the_undisputed_head(order):
    root, withdrawal, alternate = (
        packet(envelope("init", "first")),
        packet(envelope("withdraw", "back", "first", 2, 0, operation="withdrawal")),
        packet(envelope("alternate", "reassign", "first", 2)),
    )
    branches = {value[0]: value for value in (withdrawal, alternate)}
    with closing(sqlite3.connect(":memory:")) as db:
        box = receiver(db)
        assert box.accept(*withdrawal) == "pending"
        assert box.accept(*alternate) == "quarantine"
        assert box.accept(*root) == "applied"
        assert [retry(box, branches[name]) for name in order] == ["quarantine"] * 2
        assert heads(db) == [("reader", OWNER, CAMPAIGN, STREAM, 1, "first", 1)]
        assert receipts(db).keys() == {"init"}
        assert quarantine(db) == {"withdraw": "fork", "alternate": "fork"}
        assert box.head(OWNER, CAMPAIGN, STREAM) == {
            "status": "reconciliation_required",
            "head": {"sequence": 1, "code": "first", "seats": 1},
        }


@pytest.mark.parametrize("which", (0, 1))
def test_late_fork_rewinds_atomic_groups_and_descendants_without_rewriting_receipts(
    tmp_path, which
):
    path = tmp_path / "inbox.sqlite"
    other = uid(4)
    roots = packet(
        *group(envelope("roots", "a1"), envelope("roots", "b1", stream=other))
    )
    left = packet(
        *group(
            envelope("left", "a2", "a1", 2, 0),
            envelope("left", "b2", "b1", 2, 0, stream=other),
        )
    )
    right = packet(envelope("right", "a2-alt", "a1", 2))
    suffix = packet(envelope("suffix", "b3", "b2", 3, 0, stream=other))
    choices = (left, right)
    with closing(sqlite3.connect(path)) as db:
        box = receiver(db)
        assert box.accept(*roots) == "applied"
        assert box.accept(*choices[which]) == "applied"
        assert box.accept(*suffix) == ("applied" if which == 0 else "pending")
        historical = receipts(db)
    with closing(sqlite3.connect(path)) as db:
        box = receiver(db)
        assert box.accept(*choices[1 - which]) == "quarantine"
        assert retry(box, choices[which]) == "quarantine"
        assert retry(box, suffix) == "quarantine"
        assert heads(db) == [
            ("reader", OWNER, CAMPAIGN, STREAM, 1, "a1", 1),
            ("reader", OWNER, CAMPAIGN, other, 1, "b1", 1),
        ]
        assert receipts(db) == historical
        assert set(quarantine(db)) == {"left", "right", "suffix"}
        assert db.execute("SELECT COUNT(*) FROM part").fetchone() == (6,)
        assert box.head(OWNER, CAMPAIGN, other)["status"] == "reconciliation_required"


@pytest.mark.parametrize("order", list(permutations(range(3))))
def test_three_link_cycle_survives_restart_and_leaves_other_scopes_usable(
    tmp_path, order
):
    path = tmp_path / "inbox.sqlite"
    cycle = [
        packet(envelope("x", "X", "Z", 2)),
        packet(envelope("y", "Y", "X", 3)),
        packet(envelope("z", "Z", "Y", 4)),
    ]
    for offset, i in enumerate(order):
        with closing(sqlite3.connect(path)) as db:
            box = receiver(db)
            status = box.accept(*cycle[i])
            if offset == 2:
                assert status == "quarantine"
            elif status == "quarantine":
                assert quarantine(db) == {"x": "invalid_chain"}
            else:
                assert status == "pending"
    distinct = (
        packet(envelope("organization", "X", owner=uid(4))),
        packet(envelope("campaign", "other-campaign", campaign=uid(5))),
        packet(envelope("stream", "other-stream", stream=uid(6))),
    )
    with closing(sqlite3.connect(path)) as db:
        box = receiver(db)
        assert [retry(box, item) for item in cycle] == ["quarantine"] * 3
        assert quarantine(db) == dict.fromkeys(("x", "y", "z"), "causal_cycle")
        assert box.head(OWNER, CAMPAIGN, STREAM) == {
            "status": "reconciliation_required",
            "head": None,
        }
        assert receiver(db, "other").accept(*packet(envelope("x", "X"))) == "applied"
        assert [box.accept(*item) for item in distinct] == ["applied"] * 3
        assert len(heads(db)) == 4


def test_cycle_between_atomic_groups_with_acyclic_individual_event_chains():
    other = uid(4)
    a = packet(*group(envelope("a", "a1"), envelope("a", "b2", "b1", 2, stream=other)))
    b = packet(*group(envelope("b", "a2", "a1", 2), envelope("b", "b1", stream=other)))
    with closing(sqlite3.connect(":memory:")) as db:
        box = receiver(db)
        assert box.accept(*a) == "pending"
        assert box.accept(*b) == retry(box, a) == "quarantine"
        assert quarantine(db) == {"a": "causal_cycle", "b": "causal_cycle"}
        assert heads(db) == [] and receipts(db) == {}


def test_pending_manifest_completeness_and_atomic_conflict():
    other = uid(4)
    roots = packet(
        *group(envelope("roots", "a1"), envelope("roots", "b1", stream=other))
    )
    pair = packet(
        *group(
            envelope("pair", "a2", "a1", 2, 0),
            envelope("pair", "b2", "b1", 2, 0, stream=other),
        )
    )
    fork = packet(envelope("fork", "a2-alt", "a1", 2))
    with closing(sqlite3.connect(":memory:")) as db:
        box = receiver(db)
        assert box.accept(*roots) == "applied"
        assert box.accept(*pair[:2], pair[2][:1]) == "pending"
        assert box.head(OWNER, CAMPAIGN, STREAM)["status"] == "pending"
        assert box.accept(*fork) == "quarantine"
        assert box.accept(*pair[:2], pair[2][1:]) == "quarantine"
        assert receipts(db).keys() == {"roots"}
        assert [row[-3:] for row in heads(db)] == [(1, "a1", 1), (1, "b1", 1)]
        assert box.head(OWNER, CAMPAIGN, other)["status"] == "reconciliation_required"


@pytest.mark.parametrize("different", (False, True))
def test_concurrent_retries_serialize_without_partial_receipts(tmp_path, different):
    path = tmp_path / "inbox.sqlite"
    root = packet(envelope("root-batch", "first"))
    a = packet(envelope("a", "next", "first", 2, 0))
    b = packet(envelope("b", "alternate", "first", 2))
    barrier = Barrier(2, timeout=10)
    with closing(sqlite3.connect(path)) as db:
        box = receiver(db)
        assert box.accept(*a) == "pending"
        if different:
            assert box.accept(*b) == "quarantine"
        assert box.accept(*root) == "applied"

    def run(value):
        with closing(sqlite3.connect(path)) as db:
            box = receiver(db)
            barrier.wait()
            return retry(box, value)

    with ThreadPoolExecutor(2) as pool:
        assert sorted(pool.map(run, (a, b if different else a))) == (
            ["quarantine", "quarantine"] if different else ["applied", "duplicate"]
        )
    with closing(sqlite3.connect(path)) as db:
        assert receipts(db).keys() == (
            {"root-batch"} if different else {"root-batch", "a"}
        )
        assert [row[-3:] for row in heads(db)] == (
            [(1, "first", 1)] if different else [(2, "next", 0)]
        )


def test_access_revocation_rolls_back_parts_and_head_then_retry_succeeds(tmp_path):
    path = tmp_path / "inbox.sqlite"
    value = packet(envelope("root-batch", "first"))
    access = iter((True, False))
    with closing(sqlite3.connect(path)) as db:
        box = receiver(db, authorize=lambda *_: next(access))
        with pytest.raises(PermissionError, match="denied"):
            box.accept(*value)
        for table in ("part", "received", "current_head", "processed", "quarantine"):
            assert db.execute(f"SELECT COUNT(*) FROM {table}").fetchone() == (0,)
        assert not db.in_transaction
    with closing(sqlite3.connect(path)) as db:
        box = receiver(db)
        assert box.accept(*value) == "applied"
        with pytest.raises(PermissionError):
            receiver(db, authorize=lambda *_: False).head(OWNER, CAMPAIGN, STREAM)


@pytest.mark.parametrize("old_dispute", (False, True))
def test_sqlite_dev7_pending_queue_and_confirmed_receipt_are_upgraded(
    tmp_path, old_dispute
):
    path = tmp_path / "inbox.sqlite"
    root = packet(envelope("init", "first"))
    next_part = packet(envelope("next-batch", "next", "first", 2, 0))
    alternative = packet(
        *group(
            envelope("alternative", "alternative", "first", 2),
            envelope("alternative", "other", owner=uid(4)),
        )
    )
    canon = lambda obj: json.dumps(obj, sort_keys=True, separators=(",", ":"))
    with closing(sqlite3.connect(path)) as db, db:
        db.executescript("""
            CREATE TABLE part(recipient TEXT,owner TEXT,code TEXT,batch TEXT,body TEXT NOT NULL,
                PRIMARY KEY(recipient,owner,code));
            CREATE TABLE processed(recipient TEXT,batch TEXT,manifest TEXT NOT NULL,
                PRIMARY KEY(recipient,batch));
            CREATE TABLE current_head(recipient TEXT,owner TEXT,campaign TEXT,stream TEXT,
                seq INTEGER,code TEXT,seats INTEGER,PRIMARY KEY(recipient,owner,campaign,stream));
            CREATE TABLE quarantine(recipient TEXT,batch TEXT,reason TEXT,PRIMARY KEY(recipient,batch));
        """)
        db.executemany(
            "INSERT INTO part VALUES (?,?,?,?,?)",
            (
                (
                    "reader",
                    OWNER,
                    value[2][0]["event"]["release_code"],
                    value[0],
                    canon(value[2][0]),
                )
                for value in (root, next_part)
            ),
        )
        db.executemany(
            "INSERT INTO processed VALUES (?,?,?)",
            (
                ("reader", value[0], canon(value[1]))
                for value in ((root, next_part) if old_dispute else (root,))
            ),
        )
        db.execute(
            "INSERT INTO current_head VALUES (?,?,?,?,?,?,?)",
            (
                "reader",
                OWNER,
                CAMPAIGN,
                STREAM,
                *((2, "next", 0) if old_dispute else (1, "first", 1)),
            ),
        )
        if old_dispute:
            db.execute(
                "INSERT INTO quarantine VALUES (?,?,'invalid_envelope')",
                ("reader", alternative[0]),
            )
    with closing(sqlite3.connect(path)) as db:
        box = receiver(db)
        assert retry(box, root) == "duplicate"
        if old_dispute:
            unresolved = {"status": "reconciliation_required", "head": None}
            assert box.head(OWNER, CAMPAIGN, STREAM) == unresolved
            assert retry(box, alternative) == "quarantine"
            assert box.accept(*alternative[:2], alternative[2][1:]) == "quarantine"
            assert box.head(OWNER, CAMPAIGN, STREAM) == unresolved
            assert box.accept(*alternative[:2], alternative[2][:1]) == "quarantine"
            assert box.head(OWNER, CAMPAIGN, STREAM) == {
                "status": "reconciliation_required",
                "head": {"sequence": 1, "code": "first", "seats": 1},
            }
            assert receipts(db)[next_part[0]] == canon(next_part[1])
            return
        assert retry(box, next_part) == "applied"
        assert receipts(db)[root[0]] == canon(root[1])
        assert box.head(OWNER, CAMPAIGN, STREAM)["head"]["seats"] == 0
    with closing(sqlite3.connect(path)) as db:
        assert retry(receiver(db), next_part) == "duplicate"


def test_reused_event_code_and_invalid_untrusted_retry():
    first = packet(envelope("init", "first"))
    revised = packet(envelope("revision", "first", seats=0))
    with closing(sqlite3.connect(":memory:")) as db:
        box = receiver(db)
        assert box.accept(*first) == "applied"
        assert box.accept(*first[:2], revised[2]) == "quarantine"
        assert retry(box, first) == "duplicate"
        assert box.accept(*revised) == "quarantine"
        assert heads(db) == [] and receipts(db).keys() == {"init"}
        assert quarantine(db) == {"init": "key_conflict", "revision": "key_conflict"}


def test_outcome_consumers_accept_single_pass_inputs():
    root = envelope("init", "first")["event"]
    end = envelope("change", "last", "first", 2, 0)["event"]
    events, codes = [root, end], ["first", "last"]

    def items(rows, names):
        return outcome_items(rows, OWNER, uid(7), uid(8), names)

    assert (
        [item.fields for item in items(iter(events), iter(codes))]
        == [item.fields for item in items(events, codes)]
        == events
    )
    release = {
        "entries": [
            {"canonical": {"fields": row}, "component_kind": "ext_adm_outcome"}
            for row in events
        ]
    }
    expected = ("ready", {"last": 0})
    assert terminal(iter(events), OWNER, iter(codes)) == expected
    assert read_outcomes(release, OWNER, iter(codes)) == expected


@pytest.mark.parametrize("order", [(2, 3), (3, 2)])
def test_retry_order_cannot_change_the_safe_prefix_before_a_later_fork(order):
    one = packet(envelope("one", "one"))
    two = packet(envelope("two", "two", "one", 2))
    three = packet(envelope("three", "three", "two", 3, 0))
    left = packet(envelope("left", "left", "three", 4, 0))
    right = packet(envelope("right", "right", "three", 4))
    with closing(sqlite3.connect(":memory:")) as db:
        box = receiver(db)
        assert [box.accept(*p) for p in (two, three, left, right, one)] == [
            "pending",
            "pending",
            "pending",
            "quarantine",
            "applied",
        ]
        for n in order:
            value = {2: two, 3: three}[n]
            assert retry(box, value) == "applied"
            assert retry(box, value) == "duplicate"
        assert heads(db) == [("reader", OWNER, CAMPAIGN, STREAM, 3, "three", 0)]
        assert receipts(db).keys() == {"one", "two", "three"}
        assert box.head(OWNER, CAMPAIGN, STREAM) == {
            "status": "reconciliation_required",
            "head": {"sequence": 3, "code": "three", "seats": 0},
        }


@pytest.mark.parametrize("wrong_scope", (False, True))
def test_provably_wrong_predecessor_cannot_be_a_gap(wrong_scope):
    first = packet(envelope("first", "first"))
    candidate = (
        envelope("next", "next", "first", 2, stream=uid(4))
        if wrong_scope
        else envelope("next", "next", "missing", 2)
    )
    with closing(sqlite3.connect(":memory:")) as db:
        box = receiver(db)
        assert box.accept(*first) == "applied"
        assert box.accept(*packet(candidate)) == "quarantine"
        assert quarantine(db) == {"next": "invalid_chain"}
        assert heads(db) == [("reader", OWNER, CAMPAIGN, STREAM, 1, "first", 1)]


def test_manifest_can_prove_code_conflict_before_contradictory_body_arrives():
    other_owner = uid(4)
    first = packet(envelope("first", "first"))
    parts = group(
        envelope("renew", "first", seats=0),
        envelope("renew", "another", owner=other_owner),
    )
    renewed = packet(*parts)
    with closing(sqlite3.connect(":memory:")) as db:
        box = receiver(db)
        assert box.accept(*first) == "applied"
        assert box.accept(*renewed[:2], [parts[1]]) == "quarantine"
        assert quarantine(db) == {"first": "key_conflict", "renew": "key_conflict"}
        assert receipts(db).keys() == {"first"}
        assert heads(db) == []
        assert box.head(OWNER, CAMPAIGN, STREAM) == {
            "status": "reconciliation_required",
            "head": None,
        }


def test_revoking_participant_denies_pending_group_status():
    another_owner = uid(4)
    first = packet(envelope("init", "first"))
    parts = group(
        envelope("cross", "next", "first", 2, 0),
        envelope("cross", "other", owner=another_owner),
    )
    cross = packet(*parts)
    allowed = {OWNER, another_owner}
    with closing(sqlite3.connect(":memory:")) as db:
        box = receiver(db, authorize=lambda who, owners: owners <= allowed)
        assert box.accept(*first) == "applied"
        assert box.accept(*cross[:2], [parts[0]]) == "pending"
        assert box.head(OWNER, CAMPAIGN, STREAM)["status"] == "pending"
        allowed.remove(another_owner)
        with pytest.raises(PermissionError, match="denied"):
            box.head(OWNER, CAMPAIGN, STREAM)
        assert receipts(db).keys() == {"init"}


def test_current_schema_can_be_read_on_query_only_connection_and_existing_snapshot():
    with closing(sqlite3.connect(":memory:")) as db:
        assert receiver(db).accept(*packet(envelope("init", "first"))) == "applied"
        db.execute("PRAGMA query_only=ON")
        db.execute("BEGIN")
        assert receiver(db).head(OWNER, CAMPAIGN, STREAM)["status"] == "ready"
        assert db.in_transaction
        db.rollback()


def test_oversized_pending_balance_cannot_roll_back_a_valid_predecessor():
    root = packet(envelope("root-batch", "first"))
    oversized = packet(envelope("oversized", "next", "first", 2, 2**63))
    with closing(sqlite3.connect(":memory:")) as db:
        box = receiver(db)
        assert box.accept(*oversized) == "quarantine"
        assert box.accept(*root) == "applied"
        assert receipts(db).keys() == {"root-batch"}
        assert heads(db) == [("reader", OWNER, CAMPAIGN, STREAM, 1, "first", 1)]


def test_process_exit_after_writing_a_group_recovers_without_partial_commit(tmp_path):
    path = tmp_path / "inbox.sqlite"
    value = packet(
        *group(envelope("commit", "first"), envelope("commit", "second", stream=uid(4)))
    )
    script = """
import json, os, sqlite3, sys
from andromeda_db2.adm import Inbox
db = sqlite3.connect(sys.argv[1])
checks = iter([True])
def authorize(*_):
    try:
        return next(checks)
    except StopIteration:
        os._exit(73)
Inbox(db, 'reader', authorize).accept(*json.load(sys.stdin))
"""
    result = subprocess.run(
        [sys.executable, "-B", "-c", script, str(path)],
        input=json.dumps(value),
        text=True,
        capture_output=True,
        timeout=20,
        check=False,
    )
    assert result.returncode == 73, result.stderr
    with closing(sqlite3.connect(path)) as db:
        box = receiver(db)
        assert heads(db) == [] and receipts(db) == {} and quarantine(db) == {}
        assert db.execute("SELECT COUNT(*) FROM part").fetchone() == (0,)
        assert box.accept(*value) == "applied"
        assert len(heads(db)) == 2 and receipts(db).keys() == {"commit"}


@pytest.mark.parametrize("bad_first", (False, True))
def test_verified_manifest_and_valid_parts_survive_a_corrupt_sibling(
    tmp_path, bad_first
):
    path = tmp_path / "manifest.sqlite"
    first = packet(envelope("init", "first"))
    renew = packet(
        *group(
            envelope("renew", "first", seats=0),
            envelope("renew", "peer", owner=uid(4)),
            envelope("renew", "valid", owner=uid(5)),
        )
    )
    _, manifest, (_, peer, valid) = renew
    bad = {**peer, "stream": uid(6)}
    deliveries = [bad, valid] if bad_first else [valid, bad]
    with closing(sqlite3.connect(path)) as db:
        box = receiver(db)
        assert box.accept(*first) == "applied"
        original_receipts = receipts(db)
        assert box.accept(renew[0], manifest, iter(deliveries)) == "quarantine"
        assert heads(db) == []
        assert db.execute("SELECT code FROM part WHERE batch='renew'").fetchall() == [
            ("valid",)
        ]
        assert receipts(db) == original_receipts
    with closing(sqlite3.connect(path)) as db:
        box = receiver(db)
        assert box.head(OWNER, CAMPAIGN, STREAM) == {
            "status": "reconciliation_required",
            "head": None,
        }
        assert retry(box, renew) == "quarantine"
        assert quarantine(db) == {"init": "key_conflict", "renew": "key_conflict"}
        assert receipts(db) == original_receipts


def test_corrupt_delivery_does_not_cancel_a_distinct_verified_head():
    first = packet(envelope("first", "first"))
    following = packet(envelope("following", "next", "first", 2, 0))
    with closing(sqlite3.connect(":memory:")) as db:
        box = receiver(db)
        assert box.accept(*first) == "applied"
        assert (
            box.accept(first[0], first[1], [{**first[2][0], "stream": uid(4)}])
            == "quarantine"
        )
        assert (
            box.accept("invalid", {OWNER: {"first": "not a digest"}}, [])
            == "quarantine"
        )
        assert db.execute("SELECT batch FROM received").fetchall() == [("first",)]
        assert box.head(OWNER, CAMPAIGN, STREAM)["status"] == "ready"
        assert (
            box.accept(
                following[0], following[1], [{**following[2][0], "stream": uid(4)}]
            )
            == "quarantine"
        )
        assert retry(box, following) == "pending"
        assert heads(db) == [("reader", OWNER, CAMPAIGN, STREAM, 1, "first", 1)]
        assert box.accept(*following) == "applied"
        assert heads(db) == [("reader", OWNER, CAMPAIGN, STREAM, 2, "next", 0)]
        assert quarantine(db) == {}


@pytest.mark.parametrize("length", (3, 5))
def test_cycle_proved_from_a_ring_of_partially_delivered_groups(length):
    def group_at(n):
        successor = (n + 1) % length
        return packet(
            *group(
                envelope(f"group{n}", f"head{n}", f"root{n}", 2, stream=uid(n + 11)),
                envelope(f"group{n}", f"root{successor}", stream=uid(successor + 11)),
            )
        )

    packets = [group_at(n) for n in range(length)]
    for delivery in (packets, packets[::-1]):
        with closing(sqlite3.connect(":memory:")) as db:
            box = receiver(db)
            for batch, manifest, parts in delivery[:-1]:
                assert box.accept(batch, manifest, parts[:1]) == "pending"
            batch, manifest, parts = delivery[-1]
            assert box.accept(batch, manifest, parts[:1]) == "quarantine"
            assert quarantine(db) == dict.fromkeys(
                (f"group{n}" for n in range(length)), "causal_cycle"
            )
            assert heads(db) == [] and receipts(db) == {}


@pytest.mark.parametrize("other_recipient", (False, True))
def test_claim_only_predecessor_cannot_cross_owner_or_recipient(other_recipient):
    a = packet(*group(envelope("a", "X2", "X1", 2), envelope("a", "Y1", stream=uid(4))))
    owner = OWNER if other_recipient else uid(5)
    b = packet(
        *group(
            envelope("b", "Y2", "Y1", 2, owner=owner, stream=uid(4)),
            envelope("b", "X1", owner=owner),
        )
    )
    with closing(sqlite3.connect(":memory:")) as db:
        box = receiver(db)
        peer = receiver(db, "other") if other_recipient else box
        assert box.accept(a[0], a[1], a[2][:1]) == "pending"
        assert peer.accept(b[0], b[1], b[2][:1]) == "pending"
        assert retry(box, a) == "pending"
        assert db.execute("SELECT * FROM quarantine").fetchall() == []


def test_claim_with_multiple_batches_quarantines_dependent_without_a_fictitious_cycle():
    a = packet(envelope("a", "next", "root-code", 2))
    b = packet(envelope("b", "root-code"))
    c = packet(envelope("c", "root-code"))
    with closing(sqlite3.connect(":memory:")) as db:
        box = receiver(db)
        assert box.accept(*a) == "pending"
        assert retry(box, b) == "pending"
        assert retry(box, c) == "quarantine"
        assert quarantine(db) == {
            "a": "disputed_predecessor",
            "b": "key_conflict",
            "c": "key_conflict",
        }
        assert heads(db) == []


@pytest.mark.parametrize("failure", ("decoder", "nested"))
def test_trusted_conflict_survives_body_parse_errors(failure):
    first = packet(envelope("init", "first"))
    renew = packet(
        *group(
            envelope("renew", "first", seats=0),
            envelope("renew", "peer", owner=uid(4)),
        )
    )

    def broken_stream():
        yield renew[2][1]
        raise json.JSONDecodeError("truncated part", "", 0)

    nested = []
    for _ in range(sys.getrecursionlimit() + 5):
        nested = [nested]
    rows = (
        broken_stream() if failure == "decoder" else [{**renew[2][1], "extra": nested}]
    )
    with closing(sqlite3.connect(":memory:")) as db:
        box = receiver(db)
        assert box.accept(*first) == "applied"
        original_receipts = receipts(db)
        assert box.accept(renew[0], renew[1], rows) == "quarantine"
        assert heads(db) == []
        assert box.head(OWNER, CAMPAIGN, STREAM)["status"] == "reconciliation_required"
        assert receipts(db) == original_receipts
        assert retry(box, renew) == "quarantine"


@pytest.mark.parametrize("equivocation", (False, True))
def test_cycle_is_distinguished_from_a_blocked_descendant_and_an_equivocation(
    equivocation,
):
    a = packet(*group(envelope("a", "X2", "X1", 2), envelope("a", "Y1", stream=uid(4))))
    b = packet(*group(envelope("b", "Y2", "Y1", 2, stream=uid(4)), envelope("b", "X1")))
    alt = packet(
        *group(
            envelope("b", "Y2", "Y1", 2, stream=uid(4)),
            envelope("b", "Z1", stream=uid(5)),
        )
    )
    dependent = packet(envelope("child", "X3", "X2", 3))
    with closing(sqlite3.connect(":memory:")) as db:
        box = receiver(db)
        box.accept(a[0], a[1], a[2][:1])
        box.accept(b[0], b[1], b[2][:1])
        if equivocation:
            retry(box, alt)
        assert box.accept(*dependent) == "quarantine"
        assert quarantine(db) == {
            "a": "disputed_predecessor" if equivocation else "causal_cycle",
            "b": "manifest_conflict" if equivocation else "causal_cycle",
            "child": "disputed_predecessor",
        }


def test_claimed_predecessor_cannot_arrive_in_an_already_occupied_group_scope():
    parent = packet(
        *group(envelope("parent", "X1"), envelope("parent", "X2", stream=uid(4)))
    )
    child = packet(envelope("child", "X3", "X2", 3))
    with closing(sqlite3.connect(":memory:")) as db:
        box = receiver(db)
        assert box.accept(parent[0], parent[1], parent[2][:1]) == "pending"
        assert box.accept(*child) == "quarantine"
        assert quarantine(db) == {"child": "invalid_chain"}
        assert box.accept(parent[0], parent[1], parent[2][1:]) == "applied"


@pytest.mark.parametrize("ambiguous_claim", (False, True))
def test_incompatible_predecessor_cannot_prove_an_atomic_group_cycle(ambiguous_claim):
    sequence = 2 if ambiguous_claim else 3
    a = packet(
        *group(
            envelope("a", "child", "X1", sequence), envelope("a", "Y1", stream=uid(4))
        )
    )
    b = packet(*group(envelope("b", "Y2", "Y1", 2, stream=uid(4)), envelope("b", "X1")))
    c = packet(envelope("c", "X1"))
    for order in permutations((a, b, c) if ambiguous_claim else (a, b)):
        with closing(sqlite3.connect(":memory:")) as db:
            box = receiver(db)
            for value in order:
                if value is c:
                    retry(box, c)
                else:
                    box.accept(*value)
            expected = (
                {"a": "disputed_predecessor", "b": "key_conflict", "c": "key_conflict"}
                if ambiguous_claim
                else {"a": "invalid_chain", "b": "disputed_predecessor"}
            )
            assert quarantine(db) == expected
            assert heads(db) == []


@pytest.mark.parametrize("retained", (0, 1, 2))
@pytest.mark.parametrize("fault", ("gzip", "json", "adapter", "unexpected"))
def test_stream_failure_separates_verified_evidence_from_decoder(
    tmp_path, retained, fault
):
    import gzip

    from andromeda_db2.adm import PartReadError

    path = tmp_path / "source.sqlite"
    first = packet(envelope("init", "first"))
    renew = packet(
        *group(
            envelope("renew", "first", seats=0),
            envelope("renew", "peer", owner=uid(4)),
            envelope("renew", "third", owner=uid(5)),
        )
    )

    def read_rows():
        assert not db.in_transaction
        yield from renew[2][1 : 1 + retained]
        if fault == "gzip":
            gzip.decompress(gzip.compress(b"[]")[:-1])
        elif fault == "json":
            json.loads("[")
        elif fault == "adapter":
            raise PartReadError("truncated test record")
        else:
            raise RuntimeError("unexpected adapter failure")

    with closing(sqlite3.connect(path)) as db:
        box = receiver(db)
        assert box.accept(*first) == "applied"
        original_receipts = receipts(db)
        if fault == "unexpected":
            with pytest.raises(RuntimeError, match="unexpected adapter failure"):
                box.accept(*renew[:2], read_rows())
        else:
            assert box.accept(*renew[:2], read_rows()) == "quarantine"
        assert not db.in_transaction

    with closing(sqlite3.connect(path)) as db:
        box = receiver(db)
        assert box.head(OWNER, CAMPAIGN, STREAM) == {
            "status": "reconciliation_required",
            "head": None,
        }
        assert db.execute(
            "SELECT COUNT(*) FROM part WHERE batch='renew'"
        ).fetchone() == (retained,)
        assert retry(box, renew) == "quarantine"
        assert receipts(db) == original_receipts


def test_normal_early_end_keeps_group_pending_and_retains_verified_parts():
    value = packet(
        *group(envelope("joint", "first"), envelope("joint", "peer", owner=uid(4)))
    )
    with closing(sqlite3.connect(":memory:")) as db:
        box = receiver(db)
        assert box.accept(*value[:2], iter(value[2][:1])) == "pending"
        assert heads(db) == [] and receipts(db) == {}
        assert retry(box, value) == "pending"
        assert box.accept(*value[:2], value[2][1:]) == "applied"
        assert len(heads(db)) == 2


def test_decoder_cannot_change_attested_index_and_malformed_index_does_not_read():
    value = packet(envelope("root-batch", "first"))
    substituted = packet(envelope("root-batch", "substituted", seats=0))
    manifest = value[1]

    def read_rows():
        manifest[OWNER].clear()
        manifest[OWNER].update(substituted[1][OWNER])
        yield substituted[2][0]

    def untrusted_rows():
        pytest.fail("unvalidated manifest consumed external data")
        yield

    with closing(sqlite3.connect(":memory:")) as db:
        box = receiver(db)
        assert box.accept(*value[:2], read_rows()) == "quarantine"
        assert db.execute("SELECT COUNT(*) FROM part").fetchone() == (0,)
        assert (
            box.accept("invalid", {OWNER: {"first": "not-a-digest"}}, untrusted_rows())
            == "quarantine"
        )
        assert db.execute("SELECT COUNT(*) FROM received").fetchone() == (1,)
        assert box.accept(*packet(envelope("root-batch", "first"))) == "applied"
        assert box.head(OWNER, CAMPAIGN, STREAM)["head"]["seats"] == 1


def test_database_failure_rolls_back_even_when_decoder_failed(tmp_path):
    path = tmp_path / "storage.sqlite"
    first = packet(envelope("init", "first"))
    conflict = packet(envelope("conflict", "first", seats=0))

    def interrupted():
        yield from ()
        raise EOFError("source stopped")

    with closing(sqlite3.connect(path)) as db:
        box = receiver(db)
        assert box.accept(*first) == "applied"
        historical = receipts(db)
        db.execute("""CREATE TRIGGER reject_test_index BEFORE INSERT ON received
            WHEN NEW.batch='conflict' BEGIN SELECT RAISE(ROLLBACK,'test failure'); END""")
        with pytest.raises(sqlite3.IntegrityError, match="test failure"):
            box.accept(*conflict[:2], interrupted())

    with closing(sqlite3.connect(path)) as db:
        box = receiver(db)
        assert box.head(OWNER, CAMPAIGN, STREAM)["status"] == "ready"
        assert db.execute("SELECT COUNT(*) FROM received").fetchone() == (1,)
        assert receipts(db) == historical
        db.execute("DROP TRIGGER reject_test_index")
        assert retry(box, conflict) == "quarantine"
        assert box.head(OWNER, CAMPAIGN, STREAM)["status"] == "reconciliation_required"
        assert receipts(db) == historical


@pytest.mark.parametrize("other_campaign", (False, True))
def test_one_batch_requires_same_parent_at_incompatible_coordinates(
    tmp_path, other_campaign
):
    path = tmp_path / "claims.sqlite"
    parent = packet(envelope("ancestor", "P"))
    other_scope = {"campaign": uid(4)} if other_campaign else {"stream": uid(4)}
    child = packet(
        *group(
            envelope("child", "next", "P", 2),
            envelope("child", "other-next", "P", 2, **other_scope),
        )
    )
    with closing(sqlite3.connect(path)) as db:
        box = receiver(db)
        assert box.accept(*child[:2], child[2][:1]) == "pending"
        assert box.accept(*child[:2], child[2][1:]) == "quarantine"
        assert quarantine(db) == {"child": "invalid_chain"}
    with closing(sqlite3.connect(path)) as db:
        box = receiver(db)
        assert retry(box, parent) == "pending"
        assert retry(box, child) == "quarantine"
        assert box.accept(*parent) == "applied"
        assert quarantine(db) == {"child": "invalid_chain"}
        assert receipts(db).keys() == {"ancestor"}
        assert heads(db) == [("reader", OWNER, CAMPAIGN, STREAM, 1, "P", 1)]


def test_same_parent_across_separate_batches_waits_for_evidence():
    parent = packet(envelope("ancestor", "P"))
    x = packet(envelope("x", "next", "P", 2))
    y = packet(envelope("y", "other-next", "P", 2, stream=uid(4)))
    with closing(sqlite3.connect(":memory:")) as db:
        box = receiver(db)
        assert box.accept(*x) == box.accept(*y) == "pending"
        assert quarantine(db) == {}
        assert box.accept(*parent) == "applied"
        assert receipts(db).keys() == {"ancestor", "x"}
        assert quarantine(db) == {"y": "invalid_chain"}


@pytest.mark.parametrize("kind", ("future", "async", "interrupt"))
def test_source_cancellation_leaves_the_queue_unchanged(kind):
    from asyncio import CancelledError as AsyncCancellation
    from concurrent.futures import CancelledError as FutureCancellation

    error_class = {
        "future": FutureCancellation,
        "async": AsyncCancellation,
        "interrupt": KeyboardInterrupt,
    }[kind]
    first = packet(envelope("init", "first"))
    next_value = packet(envelope("next-batch", "next", "first", 2))

    def cancelled():
        yield from next_value[2]
        raise error_class("cancelled by caller")

    with closing(sqlite3.connect(":memory:")) as db:
        box = receiver(db)
        assert box.accept(*first) == "applied"
        before = list(db.iterdump())
        with pytest.raises(error_class):
            box.accept(*next_value[:2], cancelled())
        assert list(db.iterdump()) == before
        assert box.accept(*next_value) == "applied"


def test_unexpected_error_retains_complete_evidence_without_advancing():
    value = packet(envelope("init", "first"))

    def broken():
        yield from value[2]
        raise RuntimeError("decoder defect")

    with closing(sqlite3.connect(":memory:")) as db:
        box = receiver(db)
        with pytest.raises(RuntimeError, match="decoder defect"):
            box.accept(*value[:2], broken())
        assert db.execute("SELECT COUNT(*) FROM part").fetchone() == (1,)
        assert heads(db) == [] and receipts(db) == {}
        assert retry(box, value) == "applied"
        assert retry(box, value) == "duplicate"


@pytest.mark.parametrize("known_index", (False, True))
def test_group_can_require_incompatible_parent_coordinates_through_prerequisites(
    known_index,
):
    parent = packet(envelope("ancestor", "P"))
    b = packet(envelope("b", "Y2", "P", 2, stream=uid(4)))
    a = packet(
        *group(
            envelope("a", "X2", "P", 2),
            envelope("a", "Y3", "Y2", 3, stream=uid(4)),
        )
    )
    deliveries = [a, b]
    if known_index:
        deliveries.append((*parent[:2], ()))
    for order in permutations(deliveries):
        with closing(sqlite3.connect(":memory:")) as db:
            box = receiver(db)
            for value in order:
                box.accept(*value)
            assert retry(box, b) == "pending"
            assert retry(box, a) == "quarantine"
            assert quarantine(db) == {"a": "invalid_chain"}
            assert receipts(db) == {} and heads(db) == []


def test_inner_sqlite_rollback_keeps_original_upgrade_error():
    with closing(sqlite3.connect(":memory:")) as db:
        receiver(db)
        db.execute("UPDATE adm_inbox_schema SET version=2")
        db.execute("""CREATE TRIGGER reject_test_upgrade BEFORE INSERT ON adm_inbox_schema
            BEGIN SELECT RAISE(ROLLBACK,'test migration'); END""")
        db.commit()
        before = list(db.iterdump())
        with pytest.raises(sqlite3.IntegrityError, match="test migration"):
            receiver(db)
        assert not db.in_transaction and list(db.iterdump()) == before
