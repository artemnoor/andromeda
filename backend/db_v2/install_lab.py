"""Install the local test contour into a fresh Product checkout. No deployment steps."""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import shutil
import subprocess
import tempfile
from pathlib import Path
from time import perf_counter

DB2 = Path(__file__).resolve().parent
SERVER = DB2.parent
ROOT = SERVER.parent
WEB = ROOT / "frontend"
PY = SERVER / ".venv" / ("Scripts/python.exe" if os.name == "nt" else "bin/python")


def need(condition, reason):
    if not condition:
        raise RuntimeError(reason)


def digest(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def checkout(root):
    # Both tracked inputs and new, untracked resources can affect the build.
    need((root / ".git").exists(), "Expected an independent checkout")
    need(
        not subprocess.check_output(
            [
                "git",
                "-C",
                str(root),
                "status",
                "--porcelain",
                "--untracked-files=normal",
            ]
        ).strip(),
        "Use a clean checkout before and after installation",
    )
    return subprocess.check_output(
        ["git", "-C", str(root), "rev-parse", "HEAD"], encoding="ascii"
    ).strip()


def setup(out, research, resume=False):
    started = perf_counter()
    pins = {
        "product": checkout(ROOT),
        "research": checkout(research) if research else None,
    }
    need(
        not any((d / ".git").exists() for d in (out, *out.parents)),
        "Use a private output directory outside both repositories",
    )
    if not resume:
        need(
            not out.exists()
            and not (WEB / "node_modules").exists()
            and not PY.parent.parent.exists(),
            "Use fresh clones and output directory, or --resume for this setup",
        )
        out.mkdir(mode=0o700, parents=True)
        (out / "installing").write_text("andromeda-test-lab-v1\n", encoding="ascii")
    need(
        (out / "installing").read_text(encoding="ascii").strip()
        == "andromeda-test-lab-v1",
        "Missing operator marker",
    )
    pg = Path(os.environ["ANDROMEDA_DB2_PG_BIN"]).resolve(strict=True)
    env = {
        k: v
        for k, v in os.environ.items()
        if not k.upper().startswith(
            (
                "ANDROMEDA_",
                "PG",
                "PYTHON",
                "VITE_",
                "UV_PROJECT_",
                "VIRTUAL_ENV",
                "DATABASE_URL",
                "API_PROXY_",
            )
        )
    }
    env.update(
        PYTHONDONTWRITEBYTECODE="1",
        PYTHONUTF8="1",
        UV_NO_PROGRESS="1",
        UV_PYTHON_DOWNLOADS="never",
        VITE_ANDROMEDA_DB2="1",
        API_PROXY_TARGET="http://127.0.0.1:8181",
        SEO_API_ORIGIN="http://127.0.0.1:8181",
    )
    durations = {}

    def run(name, *args, cwd=SERVER):
        exe = shutil.which(str(args[0]))
        need(exe is not None, "Missing prerequisite for " + name)
        print(name, flush=True)
        t = perf_counter()
        log = out / (name + ".log")
        with log.open("ab") as stream:
            process = subprocess.run(
                [exe, *map(str, args[1:])],
                cwd=cwd,
                env=env,
                stdin=subprocess.DEVNULL,
                stdout=stream,
                stderr=subprocess.STDOUT,
                check=False,
                timeout=1800,
            )
        need(not process.returncode, "See private " + log.name)
        durations[name] = round(perf_counter() - t, 3)
        lines = log.read_text(encoding="utf-8", errors="replace").strip().splitlines()
        return lines[-1] if lines else ""

    result = {
        "product": run("product", "git", "rev-parse", "HEAD"),
        "postgres": run(
            "postgres",
            pg / ("postgres.exe" if os.name == "nt" else "postgres"),
            "--version",
        ),
        "uv": run("uv", "uv", "--version"),
        "node": run("node", "node", "--version"),
        "npm": run("npm", "npm", "--version"),
        "uv_lock_sha256": digest(SERVER / "uv.lock"),
        "npm_lock_sha256": digest(WEB / "package-lock.json"),
    }
    need(result["product"] == pins["product"], "Product changed during setup")
    pin = out / "checkouts.json"
    if pin.exists():
        need(
            json.loads(pin.read_bytes()) == pins,
            "Resume requires the same clean Git pair",
        )
    else:
        staged = out / "checkouts.tmp"
        staged.write_text(json.dumps(pins, sort_keys=True), encoding="ascii")
        staged.replace(pin)
    need("16.12" in result["postgres"].split(), "PostgreSQL 16.12 required")
    need(
        tuple(map(int, result["node"].removeprefix("v").split(".")[:2])) >= (22, 12),
        "Node 22.12+ required",
    )
    run(
        "server",
        "uv",
        "sync",
        "--locked",
        "--all-packages",
        "--group",
        "db2",
        "--python",
        "3.11",
    )
    dest = out / "distribution"
    # Resume also rebuilds. An interrupted write of either file cannot be
    # mistaken for a verified artifact from the current input pair.
    dest.mkdir(exist_ok=True)
    need(dest.resolve() == dest, "Expected a private distribution directory")
    with tempfile.TemporaryDirectory(dir=out, prefix="wheel-") as work:
        run("wheel", PY, "-I", DB2 / "release.py", "--out", work)
        (candidate,) = Path(work).glob("*.whl")
        manifest = candidate.with_suffix(".whl.json")
        result["wheel"] = json.loads(manifest.read_bytes())
        need(
            result["wheel"]["builds"] == 2
            and result["wheel"]["wheel"] == candidate.name
            and result["wheel"]["sha256"] == digest(candidate),
            "Unexpected wheel checksum",
        )
        wheel = dest / candidate.name
        candidate.replace(wheel)
        manifest.replace(dest / manifest.name)
    run(
        "install",
        "uv",
        "pip",
        "install",
        "--python",
        PY,
        "--no-deps",
        "--force-reinstall",
        wheel,
    )
    run("check", "uv", "pip", "check", "--python", PY)
    result["sdk"] = run(
        "installed",
        PY,
        "-I",
        "-c",
        "import pathlib,andromeda_db2 as a\n"
        "if 'site-packages' not in pathlib.Path(a.__file__).parts:raise SystemExit(1)\n"
        "print(a.__version__)",
    )
    need(result["sdk"] == "0.4.0rc13", "Incorrect SDK version")
    run(
        "web",
        "npm",
        "ci",
        "--ignore-scripts",
        "--no-audit",
        "--no-fund",
        "--prefer-offline",
        cwd=WEB,
    )
    run(
        "chromium",
        "node",
        "node_modules/@playwright/test/cli.js",
        "install",
        "chromium",
        cwd=WEB,
    )
    run("contracts", "npm", "run", "api:db2:check", cwd=WEB)
    if research:
        tests = research / "docs/db-v2/stage-05/integration-rc"
        requirements = tests / "requirements.txt"
        result["research"] = run("research", "git", "rev-parse", "HEAD", cwd=research)
        result["research_lock_sha256"] = digest(requirements)
        lab = out / "lab"
        oracle = lab / ("Scripts/python.exe" if os.name == "nt" else "bin/python")
        if not oracle.exists():
            run("lab", "uv", "venv", "--allow-existing", "--python", "3.11", lab)
        run(
            "oracle",
            "uv",
            "pip",
            "install",
            "--python",
            oracle,
            "--require-hashes",
            "-r",
            requirements,
        )
        run(
            "oracle-sdk",
            "uv",
            "pip",
            "install",
            "--python",
            oracle,
            "--no-deps",
            "--force-reinstall",
            wheel,
        )
        run("oracle-check", "uv", "pip", "check", "--python", oracle)
    need(checkout(ROOT) == pins["product"], "Product changed during installation")
    if research:
        need(
            checkout(research) == pins["research"] == result["research"],
            "Research changed during installation",
        )
    result.update(seconds=round(perf_counter() - started, 3), steps=durations)
    staged = out / "installation.tmp"
    staged.write_text(
        json.dumps(result, sort_keys=True, indent=2) + "\n",
        encoding="utf-8",
        newline="\n",
    )
    staged.replace(out / "installation.json")
    print("Installed and checked", wheel.name, result["wheel"]["sha256"])


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--out", type=Path, required=True)
    cli.add_argument(
        "--research", type=Path, help="Also install the pinned historical oracle"
    )
    cli.add_argument(
        "--resume",
        action="store_true",
        help="Retry an interrupted install on unchanged inputs",
    )
    args = cli.parse_args()
    setup(
        args.out.resolve(),
        args.research.resolve(strict=True) if args.research else None,
        args.resume,
    )
