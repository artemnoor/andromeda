"""Create independent projects using the typed SDK. No database or credentials."""

from __future__ import annotations

import shutil
from collections import Counter
from pathlib import Path
from tempfile import TemporaryDirectory

from .bundle import Bundle
from .codec import ContractError, render_json
from .contract import read_definition
from .draft import _tables, scaffold_bundle
from .rules import read_rules, validate_rules

_VALIDATOR = '''"""Offline preview of a full delivery against the reviewed package."""

import argparse
import json
import os
from pathlib import Path

try:
    from andromeda_db2.extensions import Delivery, preview_project
except ModuleNotFoundError as exc:
    if exc.name != "andromeda_db2":
        raise
    raise SystemExit(
        "SDK missing. Run python setup_env.py PATH_TO_WHEEL_OR_BACKEND_DB_V2 "
        "in the project folder, then use the Python in .venv."
    ) from None

ROOT = Path(__file__).resolve().parent


def extra_check(items):
    """Add domain checks here. Raise ContractError if any check fails."""


def open_delivery(journal, **options):
    """Reuse this same check during managed publication with application roles."""
    return Delivery.from_project(ROOT, journal, extra_check=extra_check, **options)


def check(folder=None):
    if folder is None:
        folder = os.environ.get("DB2_INPUT_DIR") or None
    return preview_project(ROOT, folder, extra_check=extra_check)


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("folder", nargs="?", type=Path)
    try:
        print(json.dumps(check(cli.parse_args().folder), ensure_ascii=False))
    except (ValueError, OSError) as exc:
        cli.error(str(exc))
'''

_TEST = '''"""Run as a script in a venv with this SDK installed."""

import runpy
import unittest
from pathlib import Path

check = runpy.run_path(str(Path(__file__).with_name("validate.py")))["check"]


class DomainTest(unittest.TestCase):
    def test_delivery(self):
        report = check()
        self.assertTrue(report["preview"])
        self.assertGreater(report["rows"], 0)
        self.assertEqual(sum(report["versions"].values()), report["rows"])

    def test_missing_folder(self):
        with self.assertRaises((ValueError, OSError)):
            check(Path(__file__) / "missing")


if __name__ == "__main__":
    unittest.main()
'''

_SETUP = '''"""Create an isolated Python environment and install a local SDK wheel or source."""

import argparse
import os
import subprocess
import venv
from pathlib import Path


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("sdk", type=Path, help="Local wheel file or backend/db_v2 directory")
    args = cli.parse_args()
    sdk = args.sdk.resolve()
    if not ((sdk.is_file() and sdk.suffix == ".whl") or (sdk / "pyproject.toml").is_file()):
        cli.error("supply a local SDK wheel or Python package directory")
    root = Path(__file__).resolve().parent / ".venv"
    marker = root / ".andromeda-setup-incomplete"
    try:
        root.mkdir()
    except FileExistsError:
        if root.resolve() != root or not marker.is_file() or marker.read_text(encoding="utf-8") != str(root):
            cli.error(".venv already exists. Use its Python or choose a fresh project")
    else:
        marker.write_text(str(root), encoding="utf-8")
    venv.create(root, with_pip=True)
    python = root / ("Scripts/python.exe" if os.name == "nt" else "bin/python")
    subprocess.run([python, "-I", "-m", "pip", "install", str(sdk)], check=True)
    subprocess.run([python, "-I", "-m", "pip", "check"], check=True)
    marker.unlink()
    print(python)


if __name__ == "__main__":
    main()
'''

_GUIDE = """# Проверка нового домена

Нужны Python 3.11+ и та же версия SDK, которой сгенерирован проект.
В PowerShell из каталога проекта укажите абсолютные пути к пакету и данным.

```powershell
python setup_env.py 'D:/andromeda/backend/db_v2'
$py = (Resolve-Path .venv/Scripts/python.exe).Path
$env:DB2_INPUT_DIR = 'D:/deliveries/first'
& $py validate.py
& $py test_domain.py
```

Можно также передать каталог полных данных первым аргументом validate.py.
Без этого аргумента и переменной DB2_INPUT_DIR используется папка inputs,
если копирование было явно разрешено при создании.

Правьте rules.json для общих правил и extra_check в validate.py для
особых условий. Добавьте свои проверки в test_domain.py. При повторном
чтении используются contracts и layout.json. Начальное описание tables
служит только для воспроизведения генерации. Изменения в нём не меняют
установленную схему. Создавайте следующий проект в новой папке.

Этот проект проверяет полную поставку без сервера БД. Проверка не создаёт
основания для записи. При реальном импорте проверьте те же правила и
используйте open_delivery из validate.py. Она подключит extra_check
и настройки проекта к журналу поставок. См. DELIVERY.ru.md в SDK.
Храните журнал и архив входов в отдельном закрытом каталоге вне Git.
"""


def _inputs(folder, names):
    root = Path(folder).resolve(strict=True)
    for name in names:
        if (
            not name
            or any(ch in name for ch in "/\\:")
            or Path(name).suffix.lower() not in (".csv", ".tsv")
        ):
            raise ContractError("expected a CSV or TSV filename without directories")
        source = root / name
        if not source.is_file() or source.resolve().parent != root:
            raise ContractError(f"expected a file in the input directory: {name}")
        yield source


def preview_project(project, input_dir=None, *, extra_check=None):
    """Validate a full delivery against its frozen layout without inventing evidence."""
    root = Path(project)
    folder = Path(input_dir) if input_dir is not None else root / "inputs"
    if not folder.is_dir():
        raise ContractError(
            "provide a delivery folder, DB2_INPUT_DIR, or initialize with --copy-inputs"
        )
    layout = read_definition(root / "layout.json")
    if not isinstance(layout, dict) or not layout:
        raise ContractError("expected a nonempty layout")
    package = Bundle.load(root / "contracts")
    items = tuple(
        package._scan(tuple(_inputs(folder, layout)), layout=layout, preview=True)
    )
    rules = read_rules(root / "rules.json")
    validate_rules(items, rules, contracts=package.contracts, extra_check=extra_check)
    return {
        "preview": True,
        "rows": len(items),
        "versions": dict(
            sorted(
                Counter(
                    f"{item.contract.kind}@{item.contract.version}" for item in items
                ).items()
            )
        ),
        "missing": {
            name: sum(getattr(t, name) is None for t in items)
            for name in ("observation_id", "decision_id")
        },
        "rules": len(rules),
    }


def init_project(definition, output, *, input_dir=None, rules=None, copy_inputs=False):
    """Strictly scaffold declarations, rules and a test kit from one snapshot."""
    definition, output = Path(definition), Path(output)
    if type(copy_inputs) is not bool:
        raise ContractError("copy_inputs must be a boolean")
    if output.exists() or output.is_symlink():
        raise FileExistsError(output)
    suffix = definition.suffix.lower()
    if suffix not in (".toml", ".json"):
        raise ContractError("expected a TOML or JSON package definition")
    source = definition.parent if input_dir is None else Path(input_dir)
    with TemporaryDirectory() as work:
        temp = Path(work)
        spec = temp / ("tables" + suffix)
        shutil.copyfile(definition, spec)
        names = _tables(read_definition(spec))
        # Read each original only once even if it changes during compilation.
        for path in _inputs(source, names):
            shutil.copyfile(path, temp / path.name)
        draft = temp / "project"
        summary = scaffold_bundle(spec, draft, input_dir=temp, strict=True)
        rule_data = [] if rules is None else read_rules(rules)
        rendered = render_json({"rules": rule_data})
        (draft / "rules.json").write_text(
            rendered + "\n", encoding="utf-8", newline="\n"
        )
        report = preview_project(draft, temp)
        shutil.copyfile(spec, draft / spec.name)
        for file, text in {
            ".gitignore": "/inputs/\n/.venv/\n__pycache__/\n*.sqlite*\n*.zip\n",
            "README.md": _GUIDE,
            "validate.py": _VALIDATOR,
            "setup_env.py": _SETUP,
            "test_domain.py": _TEST,
        }.items():
            (draft / file).write_text(text, encoding="utf-8", newline="\n")
        if copy_inputs:
            (draft / "inputs").mkdir()
            for name in names:
                shutil.copyfile(temp / name, draft / "inputs" / name)
        # copytree's exclusive mkdir also protects concurrent initializers.
        shutil.copytree(draft, output)
        return {**summary, "rules": report["rules"], "copied_inputs": copy_inputs}
