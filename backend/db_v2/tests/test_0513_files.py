"""A local file is observed once, then both consumers use its original bytes."""

from concurrent.futures import ThreadPoolExecutor
from dataclasses import replace
from datetime import UTC, datetime, timedelta, timezone
from threading import Barrier
from uuid import uuid4

import psycopg
import pytest
from remediation_helpers import make_org
from test_0513_layout import DATA, LAYOUT, SCHEMA

from andromeda_db2.extensions import Bundle
from andromeda_db2.intake import claim_run
from andromeda_db2.sources import CapturedFile, _observe_files, claim_files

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
        ).fetchone() == (
            "text/csv",
            FILE.payload,
            FILE.content_digest,
            None,
            None,
            WHEN,
        )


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
            FILE.input_digest,
            [stored.artifact_id],
        )
        with claim_run(*args) as run:
            bound = run.writer(importer, importer_token, "ingest")
            with pytest.raises(ValueError, match="bound importer"):
                _observe_files(
                    run.writer(editor, editor_token, "edit"), {"file": stored}
                )
            observation = _observe_files(bound, {"file": stored})["file"]
            assert _observe_files(bound, {"file": stored})["file"] == observation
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
                revised.input_digest,
                [next_file.artifact_id],
            ) as change,
            pytest.raises(psycopg.errors.CheckViolation, match="edition_conflict"),
        ):
            _observe_files(
                change.writer(importer, importer_token, "ingest"), {"file": next_file}
            )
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
            FILE.content_digest,
            FILE.content_digest,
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
                FILE.input_digest,
                [stored.artifact_id],
            ) as attempt,
        ):
            writer = attempt.writer(importer, importer_token, "ingest")
            with pytest.raises(
                psycopg.errors.CheckViolation, match="effect_artifact_mismatch"
            ):
                _observe_files(writer, {"file": unrelated})
            gate.wait()
            observed = _observe_files(writer, {"file": stored})["file"]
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


@pytest.mark.parametrize("sealed", [False, True], ids=["resume", "finished"])
def test_same_bytes_different_observation_cannot_replay(db, sealed):
    org = make_org(db, "capture-replay")
    oid = org["org_id"]
    importer_token = org["roles"]["importer"]["token"]
    editor_token = org["roles"]["editor"]["token"]
    with (
        db.connect("importer", autocommit=True) as importer,
        db.connect("editor", autocommit=True) as editor,
    ):

        def attempt(file):
            stored = file.store(importer, importer_token, oid)
            assert stored.artifact_id == initial.artifact_id
            return claim_files(
                importer, importer_token, oid, "replay", "layout-v1", {"sheet": file}
            )

        initial = FILE.store(importer, importer_token, oid)
        with attempt(FILE) as (run, original):
            if sealed:
                result = run.finish(
                    editor, editor_token, "succeeded", {"canonical_total": 0}
                )
        expected = "idempotency_conflict" if sealed else "incompatible_recovery"
        for different in (
            replace(FILE, observed_at=WHEN + timedelta(microseconds=1)),
            replace(FILE, name="west.csv"),
            replace(FILE, dataset="archive"),
            replace(FILE, edition="next-edition"),
        ):
            with (
                pytest.raises(psycopg.errors.CheckViolation, match=expected),
                attempt(different),
            ):
                pytest.fail("different observations cannot replay a previous attempt")
        # Another offset for the same instant is an exact replay.
        with attempt(replace(FILE, observed_at=WHEN.astimezone(UTC))) as (
            retry,
            observed,
        ):
            if sealed:
                assert retry.result == result and observed == {}
            else:
                assert observed == original and retry.resumed
                retry.finish(editor, editor_token, "succeeded", {"canonical_total": 0})
        with db.admin() as conn:
            assert conn.execute(
                "SELECT count(*) FROM prv.observation WHERE artifact_id=%s",
                (initial.artifact_id,),
            ).fetchone() == (1,)


def test_atomic_named_file_set_replays_across_order_and_shared_bytes(db):
    org = make_org(db, "file-set")
    oid = org["org_id"]
    importer_token = org["roles"]["importer"]["token"]
    editor_token = org["roles"]["editor"]["token"]
    with (
        db.connect("importer", autocommit=True) as importer,
        db.connect("editor", autocommit=True) as editor,
    ):

        def attempt(key, mapping):
            return claim_files(importer, importer_token, oid, key, "layout-v1", mapping)

        first = FILE
        second = replace(FILE, name="second.csv")
        for invalid in ({}, {"": first}, {"sheet": None}):
            with (
                pytest.raises(TypeError if "sheet" in invalid else ValueError),
                attempt("unbound", invalid),
            ):
                pytest.fail("invalid inputs should not start a run")
        with attempt("active", {"a": first, "b": second}) as (run, original):
            assert run.result is None and not run.resumed
            assert original["a"].artifact_id == original["b"].artifact_id
            assert original["a"].observation_id != original["b"].observation_id
            assert original.keys() == {"a", "b"} and len(set(original.values())) == 2
        with attempt("active", {"b": second, "a": first}) as (retry, observed):
            assert observed == original and retry.resumed
            result = retry.finish(
                editor, editor_token, "succeeded", {"canonical_total": 0}
            )
        with attempt("active", {"a": first, "b": second}) as (replay, observed):
            assert replay.result == result and not observed
        with (
            pytest.raises(psycopg.errors.CheckViolation, match="idempotency_conflict"),
            attempt("active", {"a": second, "b": first}),
        ):
            pytest.fail("swapped files must not replay")
        # A conflicting second file rolls back the first observation as well.
        new = replace(FILE, name="third.csv")
        changed = replace(FILE, payload=FILE.payload + b"003;Extra")
        with (
            pytest.raises(psycopg.errors.CheckViolation, match="edition_conflict"),
            attempt("conflict", {"a": new, "b": changed}),
        ):
            pytest.fail("an edition has different content")
    with db.admin() as conn:
        assert conn.execute(
            "SELECT count(*) FROM prv.document WHERE issuer_id=%s",
            (original["a"].source_id,),
        ).fetchone() == (2,)


def test_file_input_cannot_substitute_bytes_on_an_old_artifact(db):
    org = make_org(db, "bad_file_binding")
    oid = org["org_id"]
    token = org["roles"]["importer"]["token"]
    with db.connect("importer", autocommit=True) as importer:
        prior = FILE.store(importer, token, oid)
        # Reusing a prior registration while editing a file would mix its bytes
        # and the old artifact ID. Only a capture can enter the public workflow.
        changed = replace(
            prior, file=replace(FILE, payload=FILE.payload + b"003;Extra")
        )
        with (
            pytest.raises(TypeError, match="captured file"),
            claim_files(importer, token, oid, "edited", "layout-v1", {"a": changed}),
        ):
            pytest.fail("stale registration must not be a source of file evidence")
