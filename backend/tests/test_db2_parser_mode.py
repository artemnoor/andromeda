"""Standalone parser and installed operator share the offline CLI boundary."""

import runpy
import sys

import pytest
from andromeda_ingestion_cli import cli


def invoke(monkeypatch, entry, *args):
    if entry == "operator":
        raise SystemExit(cli.main(list(args)))
    monkeypatch.setattr(sys, "argv", ["andromeda_parser", *args])
    runpy.run_module("andromeda_parser", run_name="__main__")


@pytest.mark.parametrize("entry", ["module", "operator"])
@pytest.mark.parametrize("args", [("ingest",), ("ingest", "capture")])
def test_db2_local_grammar(monkeypatch, capsys, entry, args):
    monkeypatch.setenv("ANDROMEDA_DATA_MODE", "db2")
    with pytest.raises(SystemExit) as result:
        invoke(monkeypatch, entry, *args, "--help")
    assert result.value.code == 0
    help_text = capsys.readouterr().out
    assert "fixture" in help_text
    for action in ("probe", "live", "commit", "stage"):
        assert action not in help_text


@pytest.mark.parametrize("entry", ["module", "operator"])
def test_invalid_mode_rejected_before_dispatch(monkeypatch, capsys, entry):
    monkeypatch.setenv("ANDROMEDA_DATA_MODE", "db-2")
    with pytest.raises(SystemExit) as result:
        invoke(monkeypatch, entry, "list")
    assert result.value.code == 2
    assert not capsys.readouterr().out


@pytest.mark.parametrize("mode", [None, "db1"])
def test_legacy_module_keeps_opt_in_capture(monkeypatch, capsys, mode):
    if mode is None:
        monkeypatch.delenv("ANDROMEDA_DATA_MODE", raising=False)
    else:
        monkeypatch.setenv("ANDROMEDA_DATA_MODE", mode)
    with pytest.raises(SystemExit) as result:
        invoke(monkeypatch, "module", "ingest", "capture", "--help")
    assert result.value.code == 0
    assert "{fixture,live}" in capsys.readouterr().out
