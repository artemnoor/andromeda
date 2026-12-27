"""REQ-PUB-03 through the ordinary service roles on isolated PostgreSQL."""

import json
from contextlib import ExitStack
from datetime import datetime
from uuid import uuid4

import psycopg
import pytest
from test_0512_legacy import _upgrade
from test_0512_legacy import legacy as legacy  # noqa: PLC0414
from test_m1_foundation import insert_grant
from test_portal import Lab, compete, error

from andromeda_db2.portal import Portal

WHY = "Получена новая редакция правил. Проверка не завершена."


def count_decisions(db):
    with db.admin() as root:
        return root.execute(
            """SELECT (SELECT count(*) FROM portal.release),
                      (SELECT count(*) FROM portal.outbox),
                      (SELECT count(*) FROM gov.editorial_decision WHERE decision_kind='retract')"""
        ).fetchone()


def test_explicit_decision_exact_event_and_visibility(db):
    lab = Lab(db)
    before = lab.install()
    card = lab.reader.program(lab.id)
    key = uuid4()
    receipt = lab.editor.revoke(lab.id, before, key, "\t " + WHY + "\n")
    release = receipt["release_id"]
    assert not receipt["replayed"]
    assert receipt["action"] == "revoke"
    assert lab.editor.revoke(lab.id, before, key, WHY) == dict(receipt, replayed=True)
    error(409, lab.editor.revoke, lab.id, before, key, WHY + " Отмена проверки.")
    error(404, lab.reader.program, lab.id)
    error(404, lab.editor.history, lab.id, release)
    error(403, lab.reader.withdrawal, lab.id, release)
    error(403, lab.importer.withdrawal, lab.id, release)
    error(404, lab.editor.withdrawal, lab.bound[1]["id"], release)
    error(404, lab.editor.withdrawal, lab.id, before)
    error(404, lab.editor.withdrawal, lab.id, uuid4())
    error(422, lab.editor.withdrawal, lab.id, "bad-revision")
    event = lab.editor.withdrawal(lab.id, release)
    assert event["reason_status"] == "recorded"
    assert event["reason"] == WHY
    assert event["release_id"] == release
    assert event["id"] == lab.id
    assert event["previous_release_id"] == before
    assert event["source_sha256"] == card["source"]["sha256"]
    assert datetime.fromisoformat(event["recorded_at"]).tzinfo is not None
    with db.admin() as root:
        decision, reason, actor, kind, stamp, note, locator = root.execute(
            """SELECT r.decision_id,g.rationale,g.actor_id,g.decision_kind,r.recorded_at,d.note,d.locator
            FROM portal.release r JOIN gov.editorial_decision g ON r.decision_id=g.id
            JOIN portal.delta d ON d.revision=r.revision AND d.decision_id=g.id
            WHERE r.id=%s AND r.actor_id=g.actor_id AND d.withdrawn""",
            (release,),
        ).fetchone()
    assert reason == event["reason"]
    assert str(decision) == event["decision_id"]
    assert kind == "retract"
    assert str(actor) == str(lab.keys["editor"]["actor_id"])
    assert stamp == datetime.fromisoformat(event["recorded_at"])
    assert note is locator is None
    assert lab.editor.history(lab.id, before) == card
    assert WHY not in json.dumps(
        [receipt, card, lab.reader.catalog()], ensure_ascii=False
    )
    later = lab.editor.revoke(
        lab.bound[1]["id"], release, uuid4(), "Другой набор закрыт"
    )
    error(404, lab.editor.withdrawal, lab.id, later["release_id"])
    assert lab.editor.withdrawal(lab.id, release) == event


@pytest.mark.parametrize(
    "reason",
    [
        None,
        False,
        {},
        2,
        "",
        "\t \n",
        "\u200b\u200d",
        "Portal revoke",
        " PORTAL \t Revoke ",
        "Portal\u200b revoke",
        "a" * 501,
    ],
    ids=[
        "null",
        "bool",
        "record",
        "number",
        "empty",
        "blank",
        "invisible",
        "legacy",
        "alternate-space",
        "hidden-placeholder",
        "long",
    ],
)
def test_missing_or_unusable_reason_rejected_independently_on_both_paths(db, reason):
    lab = Lab(db)
    before = lab.install()
    initial = count_decisions(db)
    key = uuid4()
    error(422, lab.editor.revoke, lab.id, before, key, reason)
    error(
        422,
        lab.editor._activate,
        "revoke",
        before,
        key,
        card=lab.id,
        correction={"reason": reason},
    )
    assert lab.reader.program(lab.id)["release_id"] == before
    assert count_decisions(db) == initial


def test_reject_other_payloads_without_consuming_the_key(db):
    lab = Lab(db)
    before = lab.install()
    key = uuid4()
    start = count_decisions(db)
    for payload in [
        None,
        {},
        [],
        "reason",
        {"reason": WHY, "note": "surplus"},
        lab.correction,
    ]:
        error(
            422,
            lab.editor._activate,
            "revoke",
            before,
            key,
            card=lab.id,
            correction=payload,
        )
    error(422, lab.editor.revoke, lab.id, before, key, "\x00")
    error(422, lab.editor.publish, lab.id, before, key, {"reason": WHY})
    assert count_decisions(db) == start
    release = lab.editor.revoke(lab.id, before, key, "я" * 500)["release_id"]
    assert lab.editor.withdrawal(lab.id, release)["reason"] == "я" * 500
    assert count_decisions(db) == tuple(n + 1 for n in start)


@pytest.mark.parametrize("same", [True, False], ids=["retry", "different-reasons"])
def test_competing_retractions_keep_exactly_the_winning_reason(db, same):
    lab = Lab(db)
    before = lab.install()
    initial = count_decisions(db)
    key = uuid4()
    other = WHY if same else "Заявление отозвано владельцем источника"
    results = compete(
        lambda: lab.editor.revoke(lab.id, before, key, WHY),
        lambda: lab.editor.revoke(lab.id, before, key, other),
    )
    if same:
        assert sorted(item["replayed"] for item in results) == [False, True]
        assert results[0]["release_id"] == results[1]["release_id"]
    else:
        assert results.count(409) == 1
    winner = next(
        i for i, v in enumerate(results) if isinstance(v, dict) and not v["replayed"]
    )
    event = lab.editor.withdrawal(lab.id, results[winner]["release_id"])
    assert event["reason"] == (WHY, other)[winner]
    assert count_decisions(db) == tuple(n + 1 for n in initial)


def test_upgrade_keeps_legacy_reason_unknown_and_exact_replay(legacy):
    _upgrade(legacy.migrator_dsn, legacy.database, "0037_evidence_order")
    lab = Lab(legacy)
    before = lab.install()
    key = uuid4()
    old = lab.editor._activate("revoke", before, key, card=lab.id)
    release = old["release_id"]
    count = count_decisions(legacy)
    for _ in range(2):
        _upgrade(legacy.migrator_dsn, legacy.database, "head")
    assert count_decisions(legacy) == count
    event = lab.editor.withdrawal(lab.id, release)
    assert event["reason_status"] == "legacy_unknown"
    assert event["reason"] is None
    assert lab.editor._activate("revoke", before, key, card=lab.id) == dict(
        old, replayed=True
    )
    error(409, lab.editor.revoke, lab.id, before, key, WHY)
    other = lab.bound[1]["id"]
    error(422, lab.editor._activate, "revoke", release, uuid4(), card=other)
    current = lab.editor.revoke(other, release, uuid4(), WHY)
    assert lab.editor.withdrawal(other, current["release_id"])["reason"] == WHY
    assert lab.editor.withdrawal(lab.id, release) == event
    with legacy.admin() as root:
        assert root.execute(
            "SELECT rationale FROM gov.editorial_decision WHERE id=%s",
            (event["decision_id"],),
        ).fetchone() == ("Portal revoke",)


def test_audit_history_follows_current_partners_and_emission_gate(db):
    first = Lab(db)
    before = first.install()
    withdrawal = first.editor.revoke(first.id, before, uuid4(), WHY)["release_id"]
    other = Lab(db, "second")
    other.install(withdrawal)
    row = first.bound[0]
    with db.admin() as root:
        pid = root.execute(
            "SELECT entity_id FROM prg.program_version WHERE version_id=%s",
            (row["program_version_id"],),
        ).fetchone()[0]
        insert_grant(
            root,
            organization_id=other.org,
            actor_id=first.keys["editor"]["actor_id"],
            permission="edit",
            module_scope="explicit:academic",
        )

    def partner(conn):
        conn.execute(
            "SELECT prg.add_program_owner(%s,%s,%s,%s,'partner',%s,%s,'withdrawal-partner')",
            (
                first.keys["editor"]["token"],
                first.org,
                pid,
                other.org,
                row["observation_id"],
                row["academic_decision_id"],
            ),
        )

    with ExitStack() as lifetime:
        portal = Portal(
            db.role_dsns["editor"],
            first.keys["editor"]["token"],
            read_lifetime=lifetime,
        )
        event = portal.withdrawal(first.id, withdrawal)
        assert event["reason"] == WHY
        with db.connect("editor") as conn:
            conn.execute("SET LOCAL lock_timeout='250ms'")
            with pytest.raises(psycopg.errors.LockNotAvailable):
                partner(conn)
            conn.rollback()
    with db.connect("editor") as conn:
        partner(conn)
    error(403, first.editor.history, first.id, before)
    error(403, first.editor.withdrawal, first.id, withdrawal)
    with db.admin() as root:
        insert_grant(
            root,
            organization_id=other.org,
            actor_id=first.keys["editor"]["actor_id"],
            module_scope="explicit:portal",
            release_scope="unrestricted",
            data_status_scope="explicit:history",
        )
    assert first.editor.withdrawal(first.id, withdrawal) == event
    error(404, first.reader.program, first.id)
