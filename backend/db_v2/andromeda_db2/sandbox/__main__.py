"""Local operator commands. No command accepts a target DSN or an external server."""

from __future__ import annotations

import argparse
import json
import sys
import time
from pathlib import Path
from uuid import UUID

from . import Sandbox, need
from .integrity import diagnostics, snapshot
from .runtime import application, browser


def inputs(parser):
    parser.add_argument("--product", type=Path, required=True)
    parser.add_argument("--research", type=Path, required=True)
    parser.add_argument("--raw", type=Path)
    parser.add_argument("--holdout", type=Path)


def services(parser):
    parser.add_argument("--product", type=Path, required=True)
    parser.add_argument("--api-port", type=int, default=8181)
    parser.add_argument("--workers", type=int, choices=(1, 2, 4), default=1)
    parser.add_argument("--web-port", type=int, default=4181)
    parser.add_argument(
        "--build",
        action="store_true",
        help="Rebuild the application in explicit DB2 mode",
    )


def arguments(argv):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--home",
        type=Path,
        required=True,
        help="Private directory outside both Git checkouts",
    )
    sub = parser.add_subparsers(dest="command", required=True)
    for name in ("init", "load"):
        inputs(sub.add_parser(name))
    for name in ("serve", "accept"):
        child = sub.add_parser(name)
        services(child)
        if name == "serve":
            child.add_argument(
                "--studio-port",
                type=int,
                help="Local test Studio for published site text",
            )
        if name == "accept":
            child.add_argument("--out", type=Path, required=True)
            child.add_argument("--full", action="store_true")
    for name in ("start", "stop", "status", "rotate", "verify", "migrate"):
        sub.add_parser(name)
    for name in ("backup", "restore"):
        sub.add_parser(name).add_argument("--archive", required=True, type=Path)
    sub.add_parser("reconcile-results").add_argument(
        "--source-home", required=True, type=Path
    )
    rollback = sub.add_parser(
        "rollback", help="Publish an earlier correction as a new release"
    )
    rollback.add_argument("--program", required=True)
    rollback.add_argument("--expected", type=UUID, required=True)
    rollback.add_argument("--from-release", type=UUID, required=True)
    rollback.add_argument("--command-id", type=UUID, required=True)
    return parser.parse_args(argv)


def intake(s, args):
    root = args.research.resolve(strict=True) / "docs/db-v2/stage-05/integration-rc"
    need((root / "load.py").is_file(), "Missing Research integration loader")
    sys.path.insert(0, str(root))
    try:
        from load import load

        result = load(s, args.product.resolve(strict=True), args.raw, args.holdout)
    finally:
        sys.path.remove(str(root))
    return {
        "mode": result["mode"],
        "manifest": result["manifest"],
        "imported": result["cards"],
        "visible": result["visible"],
        "replay": all(o["replayed"] for o in result["v2"].values()),
        "release": result["release_id"],
    }


def operate(args):
    command = args.command
    s = Sandbox(args.home, creating=command in {"init", "restore"})
    if command == "stop":
        s.stop()
        return {"stopped": True}
    if command == "restore":
        result = s.restore(args.archive)
        # Revoke the archive's sandbox sessions without granting any new organization.
        s.provision([])
        return {"restored": result, "status": diagnostics(s)}
    if command == "init":
        s.init_cluster()
        s.prepare_roles()
        s.migrate()
    else:
        s.start()
        s.verify()
    if command == "start":
        return {"schema": s.schema()}
    if command == "migrate":
        return {"schema": s.migrate()}
    if command in {"init", "load"}:
        return intake(s, args)
    if command == "backup":
        return s.backup(args.archive)
    if command == "reconcile-results":
        return s.reconcile_results(Sandbox(args.source_home))
    if command == "rotate":
        s.provision([])
        return {"rotated": True}
    if command == "status":
        return diagnostics(s)
    if command == "verify":
        info = snapshot(s)
        return {
            "content_sha256": info["sha256"],
            "tables": info["count"],
            "status": diagnostics(s),
        }
    if command == "rollback":
        return s.portal("curator").rollback(
            args.program, args.expected, args.command_id, args.from_release
        )
    if command == "accept":
        need(not args.out.exists(), "Use a fresh report directory")
        args.out.mkdir(parents=True)
    with application(
        s,
        args.product,
        args.api_port,
        args.web_port,
        build=args.build,
        studio_port=getattr(args, "studio_port", None),
        workers=args.workers,
    ) as (api, site, processes):
        print(f"API {api}   Andromeda {site}", flush=True)
        if command == "serve":
            try:
                while all(p.poll() is None for p in processes):
                    time.sleep(0.5)
            except KeyboardInterrupt:
                return {"services": "stopped"}
            raise RuntimeError("One of the application processes exited")
        steps = {}
        for report, modes in (
            ("sources", ("spb", "full") if args.full else ("spb",)),
            ("applicant", ("readonly", "full") if args.full else ("readonly",)),
            ("editor", ("full",) if args.full else ()),
            (
                "after",
                ("readonly", "after", "full") if args.full else ("readonly", "after"),
            ),
        ):
            evidence = browser(
                s,
                args.product,
                args.web_port,
                args.out / (report + ".json"),
                modes=modes,
            )
            need(
                evidence["result"] == "PASS"
                and evidence["forbidden"] == evidence["pageErrors"] == 0,
                "Browser scenario failed",
            )
            steps[report] = len(evidence["checks"])
        return {"browser_steps": steps, "verification": diagnostics(s)}


def main(argv=None):
    args = arguments(argv)
    try:
        print(json.dumps(operate(args), ensure_ascii=False, default=str), flush=True)
        return 0
    except Exception as error:  # noqa: BLE001 - prevent driver details leaking to terminal
        # Logs and operator state remain private. Never echo connection strings.
        message = str(error) if type(error) is RuntimeError else type(error).__name__
        print("Operation failed. " + message, file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
