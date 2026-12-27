"""Build the SDK twice from the same source, verify all resources and emit one wheel."""

from __future__ import annotations

import argparse
import json
import os
import tempfile
from hashlib import sha256
from importlib.metadata import version
from pathlib import Path
from zipfile import ZipFile, ZipInfo

ROOT = Path(__file__).resolve().parent
PROJECT = "andromeda_db2"
EPOCH = (2025, 7, 1, 0, 0, 0)
BUILD = {"setuptools": "80.9.0", "wheel": "0.46.3", "packaging": "26.3"}


def inputs():
    source = ROOT / PROJECT
    for path in sorted(source.rglob("*")):
        if path.is_file() and "__pycache__" not in path.parts and path.suffix != ".pyc":
            if path.suffix not in {".json", ".sql", ".py", ".mako", ".toml", ".mjs"}:
                raise RuntimeError(f"Unclassified input {path.name}")
            yield (
                path.relative_to(ROOT).as_posix(),
                path.read_bytes().replace(b"\r\n", b"\n"),
            )


def build(parent, payload):
    from setuptools.build_meta import build_wheel

    previous = Path.cwd()
    project = parent / "src"
    project.mkdir(parents=True)
    for name, content in payload.items():
        dest = project / name
        dest.parent.mkdir(exist_ok=True, parents=True)
        dest.write_bytes(content)
    (project / "pyproject.toml").write_bytes(
        (ROOT / "pyproject.toml").read_bytes().replace(b"\r\n", b"\n")
    )
    os.chdir(project)
    try:
        name = build_wheel(str(parent))
    finally:
        os.chdir(previous)
    # Pin member metadata as well as payloads. STORE avoids host zlib differences.
    target = parent / "normalized.whl"
    with ZipFile(parent / name) as archive, ZipFile(target, "x") as stable:
        members = archive.namelist()
        packages = {n for n in members if n.startswith(PROJECT + "/")}
        if set(payload) != packages or len(members) != len(set(members)):
            raise RuntimeError(f"Wheel resources differ {packages ^ set(payload)}")
        for key in sorted(members, key=lambda n: (n.endswith(".dist-info/RECORD"), n)):
            content = archive.read(key)
            if key in payload and payload[key] != content:
                raise RuntimeError(f"Resource mismatch {key}")
            member = ZipInfo(key, date_time=EPOCH)
            member.create_system = 3
            member.external_attr = 0o100644 << 16
            stable.writestr(member, content)
    return name, target.read_bytes()


def release(out):
    installed = {key: version(key) for key in BUILD}
    if installed != BUILD:
        raise RuntimeError(f"Use the locked db2 build group. Found {installed}")
    os.environ["SOURCE_DATE_EPOCH"] = "1751328000"
    payload = dict(inputs())
    with tempfile.TemporaryDirectory(prefix="db2-build-") as directory:
        root = Path(directory)
        first = build(root / "one", payload)
        second = build(root / "two", payload)
    if first != second:
        raise RuntimeError("Independent wheel builds differ")
    name, data = first
    out.mkdir(parents=True, exist_ok=True)
    wheel = out / name
    with wheel.open("xb") as stream:
        stream.write(data)
    result = {
        "wheel": name,
        "sha256": sha256(data).hexdigest(),
        "bytes": len(data),
        "package_files": len(payload),
        "builds": 2,
        "tooling": installed,
    }
    with (out / (name + ".json")).open("x", encoding="utf-8", newline="\n") as stream:
        json.dump(result, stream, sort_keys=True, indent=2)
        stream.write("\n")
    return result


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, required=True)
    opts = parser.parse_args()
    print(json.dumps(release(opts.out.resolve()), sort_keys=True))
