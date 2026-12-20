"""A local file is observed once, then both consumers use its original bytes."""

from concurrent.futures import ThreadPoolExecutor
from dataclasses import replace
from datetime import datetime, timedelta, timezone
from threading import Barrier
from uuid import uuid4

import psycopg
import pytest
from remediation_helpers import make_org
from test_0513_layout import DATA, LAYOUT, SCHEMA

from andromeda_db2.extensions import Bundle
from andromeda_db2.intake import claim_run
from andromeda_db2.sources import CapturedFile

WHEN = datetime(2026, 12, 12, 10, tzinfo=timezone(timedelta(hours=3)))
FILE = CapturedFile(
    name="shelves.csv",
    payload="Код;Название\r\n001;Стеллаж\r\n".encode("utf-8-sig"),
    supplier="east",
    dataset="library",
    edition="december",
    observed_at=WHEN,
)


def test_same_bytes_for_preview_and_write_after_path_replaced(tmp_path):
    path = tmp_path / FILE.name
    path.write_bytes(FILE.payload)
    captured = CapturedFile.read(
        path, supplier="east", dataset="library", edition="december", observed_at=WHEN
    )
    assert captured == FILE and str(path) not in repr(captured)
    assert repr(captured.payload) not in repr(captured)
    path.write_text("changed after capture", encoding="utf-8")
    bundle = Bundle.load(SCHEMA)
    options = {"layout": LAYOUT, "namespace": "east", "partial": True}
    assert bundle.plan(captured, preview=True, **options)["versions"] == {
        "ext_shelf@1": 1
    }
    (item,) = bundle.read(
        captured, observation_id=uuid4(), decision_id=uuid4(), **options
    )
    assert item.key == "east.ext_shelf:001"
    assert item.fields == {"code": "001", "label": "Стеллаж"}
    captured_book = CapturedFile.read(
        DATA[0],
        supplier="east",
        dataset="library",
        edition="december",
        observed_at=WHEN,
    )
    assert captured_book.content_type == "text/tab-separated-values"
    assert bundle.plan(captured_book, DATA[1], layout=LAYOUT, preview=True)["rows"] == 4


def test_file_metadata_and_utf8_are_checked_before_registration():
    for changes in (
        {"supplier": ""},
        {"dataset": " library"},
        {"edition": "v\n2"},
        {"name": "../x.csv"},
        {"name": "a\\x.tsv"},
        {"name": "local:table.csv"},
        {"name": "file.bin"},
        {"payload": b""},
        {"payload": b"x\0y"},
        {"payload": b"\xff"},
        {"payload": bytearray(b"abc")},
        {"observed_at": WHEN.replace(tzinfo=None)},
    ):
        with pytest.raises(ValueError):
            replace(FILE, **changes)


def test_concurrent_file_registration_and_replay(db):
    org = make_org(db, "captured")
    oid = org["org_id"]
    token = org["roles"]["importer"]["token"]
    gate = Barrier(2, timeout=30)

    def store(_):
        with db.connect("importer", autocommit=True) as conn:
            gate.wait()
            return FILE.store(conn, token, oid)

    with ThreadPoolExecutor(max_workers=2) as pool:
        a, b = pool.map(store, range(2))
    assert a == b
    with db.connect("importer", autocommit=True) as importer:
        assert FILE.store(importer, token, oid) == a
        other = replace(FILE, supplier="west").store(importer, token, oid)
        assert other.source_id != a.source_id and other.artifact_id != a.artifact_id
    with db.admin() as conn:
        assert conn.execute(
            """SELECT content_type, payload, sha256, requested_url, final_url, fetched_at
                 FROM prv.source_artifact WHERE id=%s""",
            (a.artifact_id,),
        ).fetchone() == ("text/csv", FILE.payload, FILE.digest, None, None, WHEN)


def test_captured_file_evidence_and_conflicting_edition(db):
    org = make_org(db, "editions")
    oid = org["org_id"]
    importer_token = org["roles"]["importer"]["token"]
    editor_token = org["roles"]["editor"]["token"]
    with (
        db.connect("importer", autocommit=True) as importer,
        db.connect("editor", autocommit=True) as editor,
    ):
        stored = FILE.store(importer, importer_token, oid)
        args = (
            importer,
            importer_token,
            oid,
            "first",
            FILE.edition,
            FILE.digest,
            [stored.artifact_id],
        )
        with claim_run(*args) as run:
            bound = run.writer(importer, importer_token, "ingest")
            with pytest.raises(ValueError, match="bound importer"):
                stored.observe(run.writer(editor, editor_token, "edit"))
            observation = stored.observe(bound)
            assert stored.observe(bound) == observation
            closed = run.finish(
                editor, editor_token, "succeeded", {"canonical_total": 0}
            )
            effects = closed["receipt"]["effects"]["by_table"]
            for table in (
                "prv.document_edition",
                "prv.observation",
                "prv.document_fragment",
            ):
                assert effects[table] == {"INSERT": 1, "REUSE": 1}
        with claim_run(*args) as replay:
            assert replay.result == closed
        revised = replace(FILE, payload=FILE.payload + b"002;North\r\n")
        next_file = revised.store(importer, importer_token, oid)
        assert next_file.artifact_id != stored.artifact_id
        assert next_file.source_id == stored.source_id
        # Keeping an old edition label with different bytes is not a new edition.
        with (
            claim_run(
                importer,
                importer_token,
                oid,
                "conflict",
                revised.edition,
                revised.digest,
                [next_file.artifact_id],
            ) as change,
            pytest.raises(psycopg.errors.CheckViolation, match="edition_conflict"),
        ):
            next_file.observe(change.writer(importer, importer_token, "ingest"))
    with db.admin() as conn:
        assert conn.execute(
            """SELECT f.locator_type, f.locator_value, o.raw_value_digest, f.fragment_digest,
                      convert_to(o.raw_value,'UTF8'), o.observed_at, d.issuer_id::text
                 FROM prv.observation o
                 JOIN prv.document_fragment f ON f.id=o.fragment_id
                 JOIN prv.document_edition ed ON ed.id=f.edition_id
                 JOIN prv.document d ON d.id=ed.document_id
                WHERE o.id=%s""",
            (observation,),
        ).fetchone() == (
            "file",
            FILE.name,
            FILE.digest,
            FILE.digest,
            FILE.payload,
            WHEN,
            stored.source_id,
        )
        assert conn.execute(
            "SELECT count(*) FROM prv.observation WHERE artifact_id=%s",
            (next_file.artifact_id,),
        ).fetchone() == (0,)


def test_file_observation_shared_between_distinct_attempts(db):
    org = make_org(db, "shared_document")
    oid = org["org_id"]
    importer_token = org["roles"]["importer"]["token"]
    editor_token = org["roles"]["editor"]["token"]
    with db.connect("importer", autocommit=True) as conn:
        stored = FILE.store(conn, importer_token, oid)
        unrelated = replace(FILE, supplier="west").store(conn, importer_token, oid)
    gate = Barrier(2, timeout=30)

    def observe(label):
        with (
            db.connect("importer", autocommit=True) as importer,
            db.connect("editor", autocommit=True) as editor,
            claim_run(
                importer,
                importer_token,
                oid,
                label,
                FILE.edition,
                FILE.digest,
                [stored.artifact_id],
            ) as attempt,
        ):
            writer = attempt.writer(importer, importer_token, "ingest")
            with pytest.raises(
                psycopg.errors.CheckViolation, match="effect_artifact_mismatch"
            ):
                unrelated.observe(writer)
            gate.wait()
            observed = stored.observe(writer)
            receipt = attempt.finish(
                editor, editor_token, "succeeded", {"canonical_total": 0}
            )
            return observed, receipt["receipt"]["effects"]["by_table"][
                "prv.observation"
            ]

    with ThreadPoolExecutor(max_workers=2) as pool:
        a, b = pool.map(observe, ["first", "second"])
    assert a[0] == b[0]
    assert sorted([a[1], b[1]], key=lambda d: d.get("REUSE", 0)) == [
        {"INSERT": 1},
        {"REUSE": 1},
    ]
    with db.admin() as conn:
        assert conn.execute(
            "SELECT count(*) FROM prv.document WHERE issuer_id=%s",
            (unrelated.source_id,),
        ).fetchone() == (0,)
