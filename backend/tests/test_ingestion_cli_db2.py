"""Operator contract for the installed andromeda-bmstu entry point."""

from __future__ import annotations

import json
import logging
import socket
from pathlib import Path
from zipfile import ZipFile

import psycopg
import pymupdf
import pytest
from andromeda_ingestion_cli import cli

ROOT = Path(__file__).resolve().parents[1]
FIXTURE = ROOT / "tests/fixtures/bmstu/ingestion"
BUNDLE = ROOT / "data/bmstu-2026"


@pytest.fixture(autouse=True)
def offline(monkeypatch):
    def forbidden(*args, **kwargs):
        pytest.fail("offline command crossed an application or network boundary")

    monkeypatch.setenv("ANDROMEDA_DATA_MODE", "db2")
    monkeypatch.delenv("ANDROMEDA_DB2_IMPORTER_DSN", raising=False)
    monkeypatch.setattr(cli, "ApiIngestionOperations", forbidden)
    monkeypatch.setattr(psycopg.Connection, "connect", forbidden)
    monkeypatch.setattr(socket.socket, "connect", forbidden)
    # Restore process logging after running several console entry points in one process.
    root = logging.getLogger()
    level = root.level
    monkeypatch.setattr(root, "handlers", list(root.handlers))
    for handler in root.handlers:
        monkeypatch.setattr(handler, "filters", list(handler.filters))
    yield
    root.setLevel(level)


def test_installed_parser_inventory(capsys):
    assert cli.main(["list"]) == 0
    assert "catalog-html" in capsys.readouterr().out.splitlines()


@pytest.mark.parametrize(
    ("arguments", "expected"),
    [
        ([], "db2-publish"),
        (["ingest"], "parse-admission-plan"),
        (["db2-publish"], "--input"),
    ],
)
def test_operator_help(arguments, expected, capsys):
    with pytest.raises(SystemExit) as exc:
        cli.main([*arguments, "--help"])
    assert exc.value.code == 0
    assert expected in capsys.readouterr().out


def test_catalog_and_frozen_capture(tmp_path):
    catalog = tmp_path / "catalog.json"
    assert (
        cli.main(
            [
                "parse",
                "catalog-html",
                "--input",
                str(FIXTURE / "catalog.html"),
                "--output",
                str(catalog),
            ]
        )
        == 0
    )
    assert json.loads(catalog.read_text(encoding="utf-8"))
    capture = tmp_path / "capture"
    assert (
        cli.main(
            [
                "ingest",
                "capture",
                "--fixture-dir",
                str(FIXTURE),
                "--output",
                str(capture),
            ]
        )
        == 0
    )
    report = tmp_path / "report.json"
    assert (
        cli.main(["ingest", "parse", "--input", str(capture), "--output", str(report)])
        == 0
    )
    result = json.loads(report.read_text(encoding="utf-8"))
    assert (
        result["source_capture_digest"]
        == "dedc5d2731b78a285c42bfdcdf85d6e8e6634d729a1a975ecd7d7f00b0145afc"
    )
    assert len(result["sources"]) == 7
    assert len(result["normalized"]["programs"]) == 2


def test_admission_plan_reaches_local_pdf_validation(tmp_path, capsys):
    output = tmp_path / "plan.json"
    with pytest.raises(SystemExit) as exc:
        cli.main(
            [
                "ingest",
                "parse-admission-plan",
                "--input",
                str(FIXTURE / "catalog.html"),
                "--output",
                str(output),
            ]
        )
    assert exc.value.code == 2
    assert "not a PDF document" in capsys.readouterr().err
    assert not output.exists()


def test_local_admission_plan(tmp_path):
    # A synthetic single-row appendix with a visible campus heading.
    source = tmp_path / "input.pdf"
    output = tmp_path / "plan.json"
    with pymupdf.open() as pdf:
        page = pdf.new_page(width=800)
        page.insert_font(fontname="Test", fontbuffer=pymupdf.Font("helv").buffer)
        page.insert_text((10, 25), "Приложение 8.1 2026", fontname="Test")
        page.insert_text((10, 50), "город Москва", fontname="Test")
        for x in range(10, 781, 70):
            page.draw_line((x, 70), (x, 95))
        for y in (70, 95):
            page.draw_line((10, y), (780, y))
        row = ["1", "09.03.01", "ИТ", "ИУ5", "Тест", "Модель", "4", "10", "0", "1", "1"]
        for i, value in enumerate(row):
            page.insert_text((12 + i * 70, 85), value, fontname="Test")
        pdf.save(source)
    assert (
        cli.main(
            [
                "ingest",
                "parse-admission-plan",
                "--input",
                str(source),
                "--output",
                str(output),
            ]
        )
        == 0
    )
    report = json.loads(output.read_text(encoding="utf-8"))
    offers = report["normalized"]["authoritative_admission_plan"]["source_offers"]
    assert len(offers) == 1
    assert offers[0]["direction_code"] == "09.03.01"
    assert offers[0]["budget_places_at_department"] == 10
    assert offers[0]["paid_places_at_department"] == 0


def test_invalid_bundle_preserves_negative_report(tmp_path):
    root = tmp_path / "incomplete"
    root.mkdir()
    (root / "source_artifacts.jsonl").write_text("", encoding="utf-8")
    (root / "validation_report.json").write_text("{}", encoding="utf-8")
    report = tmp_path / "report.json"
    assert (
        cli.main(["ingest", "validate", "--input", str(root), "--output", str(report)])
        == 2
    )
    assert not json.loads(report.read_text(encoding="utf-8"))["valid"]


def test_reviewed_bundle_and_compatibility_projection(tmp_path):
    for action in ("validate", "dry-run"):
        output = tmp_path / (action + ".json")
        assert (
            cli.main(
                ["ingest", action, "--input", str(BUNDLE), "--output", str(output)]
            )
            == 0
        )
    check = json.loads((tmp_path / "validate.json").read_text(encoding="utf-8"))
    preview = json.loads((tmp_path / "dry-run.json").read_text(encoding="utf-8"))
    assert check["valid"] and check["errors"] == 0
    # Git checks out six text files with LF or CRLF. Pin both byte-level
    # identities while requiring the same reviewed projection on every host.
    assert check["digest"] == preview["input_digest"]
    assert check["digest"] in {
        "09ad35d134f4dd109e38605dc6e7fed3808c31bdb30d28a316d67aea69fc0a41",
        "296d966d921e8640f149b21a317000997084e3858e1704c48bd21cfcd0404f2c",
    }
    assert preview["outcome"] == "dry_run"
    assert preview["database_connection_opened"] is False
    assert preview["active_release_compared"] is False
    assert preview["network_requests"] == 0
    assert preview["dto_rows"] == 17936
    assert (
        preview["dto_sha256"]
        == "ebc7570133ec00da4f559c562dc185d517c91d5cc8e808419c4f26f719bde0ad"
    )


@pytest.mark.parametrize("action", ["validate", "dry-run"])
def test_candidate_is_not_a_reviewed_bundle(action, tmp_path, capsys):
    (tmp_path / "data").mkdir()
    (tmp_path / "data/bmstu_ingestion_candidates.jsonl").touch()
    archive = tmp_path / "staged.zip"
    with ZipFile(archive, "w") as bundle:
        bundle.writestr("data/bmstu_ingestion_candidates.jsonl", "")
        bundle.writestr("validation_report.json", "{}")
        bundle.writestr("source_artifacts.jsonl", "")
    for path in (tmp_path, archive):
        with pytest.raises(SystemExit) as exc:
            cli.main(["ingest", action, "--input", str(path)])
        assert exc.value.code == 2
        assert "unreviewed candidate" in capsys.readouterr().err


@pytest.mark.parametrize(
    "action",
    ["stage", "diff", "review", "commit", "probe", "review-template", "remoderate"],
)
def test_legacy_or_live_actions_are_not_registered(action):
    with pytest.raises(SystemExit) as exc:
        cli.main(["ingest", action, "--help"])
    assert exc.value.code == 2


def test_capture_does_not_accept_live_mode(tmp_path):
    target = tmp_path / "capture"
    with pytest.raises(SystemExit) as exc:
        cli.main(["ingest", "capture", "--mode=live", "--output", str(target)])
    assert exc.value.code == 2
    assert not target.exists()


@pytest.mark.parametrize("mode", [None, "db1"])
def test_default_and_explicit_legacy_mode_keep_their_adapter(monkeypatch, mode):
    if mode is None:
        monkeypatch.delenv("ANDROMEDA_DATA_MODE")
    else:
        monkeypatch.setenv("ANDROMEDA_DATA_MODE", mode)
    legacy = object()
    monkeypatch.setattr(cli, "ApiIngestionOperations", lambda: legacy)
    calls = []
    monkeypatch.setattr(
        cli, "ingestion_main", lambda args, **kw: calls.append((args, kw)) or 0
    )
    assert cli.main(["ingest", "stage"]) == 0
    assert calls == [(["ingest", "stage"], {"application": legacy})]


def test_unknown_mode_is_not_a_legacy_request(monkeypatch):
    monkeypatch.setenv("ANDROMEDA_DATA_MODE", "db-2")
    assert cli.main(["list"]) == 2


def test_publish_routes_only_to_compat_import(tmp_path, monkeypatch):
    from andromeda_api.application import compat_import

    calls = []
    monkeypatch.setattr(compat_import, "main", lambda args: calls.append(args) or 0)
    args = ["db2-publish", "--input", str(tmp_path)]
    assert cli.main(args) == 0
    assert calls == [args]
