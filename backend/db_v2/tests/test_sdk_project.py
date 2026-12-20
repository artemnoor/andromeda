"""CLI project bootstrap and repeatable validation outside the source tree."""

import json
import os
import runpy
import shutil
import subprocess
import sys
import venv
from pathlib import Path

import pytest

from andromeda_db2.extensions import ContractError, project
from andromeda_db2.extensions.__main__ import main

PKG = Path(__file__).resolve().parents[1]
DATA = PKG / "examples/herbarium"


def run(directory, script, source=None, *args):
    env = {**os.environ, "PYTHONPATH": str(PKG), "PYTHONUTF8": "1"}
    env.pop("DB2_INPUT_DIR", None)
    if source:
        env["DB2_INPUT_DIR"] = str(source)
    return subprocess.run(
        [sys.executable, "-B", script, *args],
        env=env,
        cwd=directory,
        capture_output=True,
        text=True,
        encoding="utf-8",
        timeout=60,
        check=False,
    )


def test_init_and_validate(tmp_path, capsys):
    output = tmp_path / "Новый домен"
    rules = tmp_path / "rules.toml"
    rules.write_text(
        '[[rules]]\nop="unique"\nkind="ext_cabinet"\nfields=["building","number"]\n',
        encoding="utf-8",
    )
    assert (
        main(
            [
                "new-project",
                str(DATA / "tables.toml"),
                "--rules",
                str(rules),
                "-o",
                str(output),
            ]
        )
        == 0
    )
    count = json.loads(capsys.readouterr().out)
    assert count["rows"] == 8 and count["rules"] == 1 and not count["copied_inputs"]
    assert not (output / "inputs").exists()
    missing = subprocess.run(
        [sys.executable, "-I", "-S", "test_domain.py"],
        cwd=output,
        capture_output=True,
        timeout=30,
        check=False,
    )
    assert missing.returncode and b"setup_env.py" in missing.stderr
    assert b"Traceback" not in missing.stderr
    for path in output.rglob("*"):
        if path.is_file():
            assert "Учебная коллекция" not in path.read_text(encoding="utf-8")
    assert run(output, "validate.py").returncode == 2
    environment = output / ".venv"
    environment.mkdir()
    assert run(output, "setup_env.py", None, PKG).returncode == 2
    assert not list(environment.iterdir())
    checks = run(output, "test_domain.py", DATA)
    assert checks.returncode == 0, checks.stderr
    result = run(output, "validate.py", DATA)
    assert result.returncode == 0, result.stderr
    report = json.loads(result.stdout)
    assert report["versions"] == count["versions"]
    assert report["missing"] == {"observation_id": 8, "decision_id": 8}
    assert "Учебная коллекция" not in result.stdout
    with pytest.raises(FileExistsError):
        project.init_project(DATA / "tables.toml", output, copy_inputs=True)
    assert not (output / "inputs").exists()


def test_explicit_copies_remain_stable_even_when_files_change(tmp_path, monkeypatch):
    source = tmp_path / "source"
    shutil.copytree(DATA, source)
    original = project.scaffold_bundle

    def change(*args, **kwargs):
        result = original(*args, **kwargs)
        (source / "cabinets.csv").write_text("bad", encoding="utf-8")
        return result

    monkeypatch.setattr(project, "scaffold_bundle", change)
    output = tmp_path / "output"
    project.init_project(
        DATA / "tables.toml", output, input_dir=source, copy_inputs=True
    )
    assert (output / "inputs/cabinets.csv").read_bytes() == (
        DATA / "cabinets.csv"
    ).read_bytes()
    checks = run(output, "test_domain.py")
    assert checks.returncode == 0, checks.stderr
    with pytest.raises(ContractError):
        project.preview_project(output, source)

    def reject(items):
        assert len(items) == 8 and all(row.observation_id is None for row in items)
        raise ContractError("extension check failed")

    with pytest.raises(ContractError, match="extension check failed"):
        project.preview_project(output, extra_check=reject)
    with pytest.raises(ContractError, match="return None"):
        project.preview_project(output, extra_check=lambda _: False)


def test_rejects_bad_rules_before_creating_output(tmp_path):
    rules = tmp_path / "rules.json"
    rules.write_text(
        '{"rules":[{"op":"unique","kind":"ext_cabinet","fields":["number"]}]}',
        encoding="utf-8",
    )
    output = tmp_path / "failed"
    with pytest.raises(ContractError):
        project.init_project(DATA / "tables.toml", output, rules=rules)
    assert not output.exists()


def test_setup_resumes_only_in_its_own_incomplete_environment(tmp_path, monkeypatch):
    folder = tmp_path / "project"
    project.init_project(DATA / "tables.toml", folder)
    setup = runpy.run_path(str(folder / "setup_env.py"))["main"]
    monkeypatch.setattr(sys, "argv", ["setup_env.py", str(PKG)])
    calls = []

    def install(command, *, check):
        calls.append(command)
        if len(calls) == 1:
            raise subprocess.CalledProcessError(1, command)

    monkeypatch.setattr(venv, "create", lambda *a, **kw: None)
    monkeypatch.setattr(subprocess, "run", install)
    with pytest.raises(subprocess.CalledProcessError):
        setup()
    setup()
    assert len(calls) == 3
    with pytest.raises(SystemExit):
        setup()
    assert len(calls) == 3


def test_unknown_columns_rejected_before_publication(tmp_path):
    source = tmp_path / "data"
    shutil.copytree(DATA, source)
    file = source / "cabinets.csv"
    file.write_text(
        "\n".join(
            line + ",modified" for line in file.read_text(encoding="utf-8").splitlines()
        )
        + "\n",
        encoding="utf-8",
    )
    output = tmp_path / "failed"
    with pytest.raises(ContractError, match="unmapped"):
        project.init_project(source / "tables.toml", output)
    assert not output.exists()
