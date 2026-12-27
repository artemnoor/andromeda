"""Start only child processes on loopback. Keep browser credentials out of the web server."""

from __future__ import annotations

import contextlib
import json
import os
import shutil
import socket
import subprocess
import sys
import time
from pathlib import Path
from urllib import error, request

from . import Sandbox, need, reserve_port


def local_env():
    allow = {
        "SYSTEMROOT",
        "WINDIR",
        "COMSPEC",
        "TEMP",
        "TMP",
        "TMPDIR",
        "PATH",
        "PATHEXT",
        "USERPROFILE",
        "APPDATA",
        "LOCALAPPDATA",
        "HOMEDRIVE",
        "HOMEPATH",
        "HOME",
        "LANG",
        "LC_ALL",
        "PLAYWRIGHT_BROWSERS_PATH",
        "PROGRAMFILES",
        "PROGRAMFILES(X86)",
        "SYSTEMDRIVE",
    }
    return {
        **{k: v for k, v in os.environ.items() if k.upper() in allow},
        "PYTHONUTF8": "1",
        "PYTHONDONTWRITEBYTECODE": "1",
        "NO_PROXY": "127.0.0.1,localhost",
    }


def web_env(api):
    return {
        **local_env(),
        "VITE_ANDROMEDA_DB2": "1",
        "API_PROXY_TARGET": api,
        "SEO_API_ORIGIN": api,
    }


def node():
    program = shutil.which("node")
    need(program, "Install Node.js and add it to PATH")
    return program


def check_port(port):
    need(1024 <= port <= 65535, "Invalid local port")
    with socket.socket() as test:
        test.bind(("127.0.0.1", port))


def origin(port):
    return "http://127.0.0.1:" + str(port)


def wait_port_release(port: int, *, timeout: float = 10.0) -> None:
    """Verify that the next launch can bind before reporting shutdown."""
    deadline = time.monotonic() + timeout
    while True:
        try:
            check_port(port)
            return
        except OSError as exc:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise RuntimeError(
                    f"Local port {port} is still occupied after shutdown"
                ) from exc
            time.sleep(min(0.02, remaining))


@contextlib.contextmanager
def child(cmd, cwd, env, log, *, listener: int | None = None):
    flags = getattr(subprocess, "CREATE_NO_WINDOW", 0)
    with log.open("ab") as dest:
        proc = subprocess.Popen(
            cmd,
            cwd=cwd,
            env=env,
            stdin=subprocess.DEVNULL,
            stdout=dest,
            stderr=subprocess.STDOUT,
            creationflags=flags,
        )
        try:
            yield proc
        finally:
            if proc.poll() is None:
                proc.terminate()
                try:
                    proc.wait(10)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait()
            # A Windows venv launcher may exit before its Python service has
            # closed the listening socket. Never signal unrelated processes.
            if listener is not None:
                wait_port_release(listener)


def ready(proc, base, expected):
    until = time.monotonic() + 60
    client = request.build_opener(request.ProxyHandler({}))
    while time.monotonic() < until:
        need(
            proc.poll() is None,
            "A service failed to start. Inspect the private sandbox logs",
        )
        try:
            with client.open(base + "/api/v2/programs", timeout=4) as response:
                need(
                    response.headers.get("x-db-mode") == "db2"
                    and json.load(response)["release_id"] == expected,
                    "Unexpected service release",
                )
                return
        except (error.URLError, TimeoutError, ConnectionError):
            time.sleep(0.2)
    raise RuntimeError("The service is not ready. Inspect the private sandbox logs")


@contextlib.contextmanager
def serve_api(
    s: Sandbox, port: int, expected: str, *, workers=1, reserved=(), quiet=False
):
    """Run the actual app, with a single TCP listener for multiple workers.

    Keep each Windows selector's accept queue private. A shared, inherited
    listener can block the other selectors on nearly simultaneous connects.
    The relay sees neither the DSN nor application environment variables.
    """
    s.verify()
    need(type(workers) is int and workers in (1, 2, 4), "Invalid worker count")
    check_port(port)
    if workers == 1:
        ports = [port]
    else:
        ports = []
        forbidden = {port, *reserved}
        while len(ports) < workers:
            separate = reserve_port()
            if separate not in forbidden:
                ports.append(separate)
                forbidden.add(separate)
    env = {
        **local_env(),
        **s.api_environment(),
        "ANDROMEDA_DB2_API_WORKERS": str(workers),
    }
    with contextlib.ExitStack() as stack:
        servers = []
        for index, target in enumerate(ports):
            cmd = [
                sys.executable,
                "-m",
                "uvicorn",
                "andromeda_api.main:app",
                "--host",
                "127.0.0.1",
                "--port",
                str(target),
                "--no-proxy-headers",
                "--no-access-log",
            ]
            if workers > 1 and os.name == "nt":
                cmd.extend(["--loop", "asyncio:SelectorEventLoop"])
            if quiet:
                cmd.extend(["--log-level", "warning"])
            name = "api.log" if workers == 1 else f"api-{index}.log"
            servers.append(
                stack.enter_context(
                    child(cmd, s.home, env, s.home / name, listener=target)
                )
            )
        for server, target in zip(servers, ports, strict=True):
            ready(server, origin(target), expected)
        if workers > 1:
            relay = Path(__file__).with_name("relay.mjs")
            cmd = [node(), str(relay), str(port), *map(str, ports)]
            listener = stack.enter_context(
                child(cmd, s.home, local_env(), s.home / "relay.log", listener=port)
            )
            ready(listener, origin(port), expected)
            servers.append(listener)
        yield tuple(servers)


@contextlib.contextmanager
def application(
    s: Sandbox,
    product: Path,
    api_port=8181,
    web_port=4181,
    *,
    build=False,
    studio_port: int | None = None,
    workers: int = 1,
):
    """Run the same installed API and production React build used by acceptance."""
    s.start()
    s.verify()
    product = product.resolve(strict=True)
    web = product / "frontend"
    vite = web / "node_modules/vite/bin/vite.js"
    need(vite.is_file(), "Run npm ci in frontend")
    need(api_port != web_port, "Use distinct ports")
    for port in api_port, web_port:
        check_port(port)
    expected = s.portal().catalog()["release_id"]
    api, site = origin(api_port), origin(web_port)
    serving = web_env(api)
    if studio_port is not None:
        need(
            type(studio_port) is int
            and 1024 <= studio_port <= 65535
            and studio_port not in (web_port, api_port),
            "Use a separate local Studio port",
        )
        serving["ANDROMEDA_DB2_STUDIO_PORT"] = str(studio_port)
    with serve_api(
        s, api_port, expected, workers=workers, reserved=(web_port, studio_port)
    ) as servers:
        if build:
            npm = shutil.which("npm.cmd" if os.name == "nt" else "npm")
            need(npm, "Install npm")
            with (s.home / "build.log").open("ab") as out:
                rc = subprocess.run(
                    [npm, "run", "build"],
                    cwd=web,
                    env=web_env(api),
                    check=False,
                    stdout=out,
                    stderr=subprocess.STDOUT,
                    timeout=600,
                ).returncode
                need(rc == 0, "Web build failed. Inspect the private build log")
        need(
            (web / "build/client/index.html").is_file(),
            "Build the frontend in DB2 mode first",
        )
        cmd = [
            node(),
            str(vite),
            "preview",
            "--host",
            "127.0.0.1",
            "--port",
            str(web_port),
            "--strictPort",
        ]
        with child(
            cmd, web, serving, s.home / "web.log", listener=web_port
        ) as frontend:
            ready(frontend, site, expected)
            yield api, site, (*servers, frontend)


def browser(
    s: Sandbox, product: Path, port: int, report: Path, *, modes=(), check_pdf=False
):
    flags = {
        "readonly": "DB2_READ_ONLY",
        "after": "DB2_AFTER_REVOKE",
        "spb": "DB2_SPB_ONLY",
        "full": "DB2_FULL",
        "profile": "DB2_PROFILE_ONLY",
    }
    s.verify()
    need(1024 <= port <= 65535, "Invalid web port")
    report = report.resolve()
    need(
        not report.exists() and report.parent.is_dir(),
        "Use a fresh browser report path",
    )
    env = {
        **local_env(),
        "WEB_ORIGIN": origin(port),
        "DB2_WEB_REPORT": str(report),
        **{flags[m]: "1" for m in modes},
    }
    if check_pdf:
        need(not (s.home / "applicant.pdf").exists(), "Use a fresh download directory")
        env["DB2_TEST_PDF"] = str(s.home / "applicant.pdf")
    if not set(modes).intersection(("readonly", "spb", "profile")):
        env.update(s.browser_environment())
    subprocess.run(
        [node(), "scripts/accept-db2.mjs"],
        env=env,
        cwd=product.resolve() / "frontend",
        check=True,
        timeout=360,
    )
    need(report.is_file(), "No browser report")
    return json.loads(report.read_bytes())
