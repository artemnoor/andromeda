"""Exercise the installed service over loopback HTTP on a new PostgreSQL 16.12 cluster.

No external DSN is used. The cluster helper creates a new data directory and
new scoped logins and removes the entire cluster on fixture teardown.
"""

from __future__ import annotations

import hashlib
import json
import os
import secrets
import socket
import subprocess
import tempfile
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
from copy import deepcopy
from pathlib import Path
from urllib.parse import quote

import httpx
import pytest
import uvicorn
from andromeda_api.main import create_app

ROOT = Path(__file__).resolve().parents[3]
pytestmark = pytest.mark.skipif(
    not os.environ.get("ANDROMEDA_DB2_PG_BIN"),
    reason="set ANDROMEDA_DB2_PG_BIN to PostgreSQL 16.12 to create an isolated cluster",
)


@pytest.fixture()
def roles(tmp_path, monkeypatch):
    from andromeda_db2.sandbox import Sandbox

    for name in (
        "DATABASE_URL",
        "ACADEMIC_DATA_DATABASE_URL",
        "PGHOST",
        "PGHOSTADDR",
        "PGSERVICE",
    ):
        monkeypatch.delenv(name, raising=False)
    with tempfile.TemporaryDirectory(dir=tmp_path) as scratch:
        cluster = Sandbox(Path(scratch) / "compat", creating=True)
        try:
            cluster.init_cluster()
            cluster.prepare_roles()
            cluster.migrate()
            roles = {
                k: cluster.dsn(k) for k in ("importer", "reader", "editor", "reviewer")
            }
            monkeypatch.setenv("ANDROMEDA_DATA_MODE", "db2")
            monkeypatch.setenv("ANDROMEDA_DB2_DSN", roles["reader"])
            monkeypatch.setenv("ANDROMEDA_DB2_EDITOR_DSN", roles["editor"])
            yield roles
        finally:
            cluster.stop()


@contextmanager
def http():
    app = create_app()
    server = uvicorn.Server(
        uvicorn.Config(app, access_log=False, log_level="error", ws="none")
    )
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
        thread = threading.Thread(
            target=server.run, kwargs={"sockets": [sock]}, daemon=True
        )
        thread.start()
        try:
            deadline = time.monotonic() + 10
            while not server.started and time.monotonic() < deadline:
                time.sleep(0.02)
            assert server.started
            with httpx.Client(
                base_url=f"http://127.0.0.1:{port}", trust_env=False, timeout=15
            ) as client:
                yield client
            assert app.state.engine is None
        finally:
            server.should_exit = True
            thread.join(timeout=10)
            assert not thread.is_alive()


def _results(client, key):
    """Run the actual DB2 frontend against this test's server for two answer sets."""
    from andromeda_db2.sandbox.runtime import local_env, node

    script = r"""
const origin = new URL(process.argv[1]).origin;
const fetchLocal = global.fetch;
global.Request = class extends Request {
  constructor(input, options) {
    super(typeof input === "string" ? new URL(input, origin) : input, options);
    if (new URL(this.url).origin !== origin) throw Error("non-local request");
  }
};
global.fetch = (input, options) =>
  fetchLocal(new Request(input, {...options, redirect: "error"}));
const bundle = require("esbuild").buildSync({
  stdin: {
    contents: ["api", "model", "result-share"].map(
      name => 'export * from "./src/features/prof-test/' + name + '"'
    ).join("\n"),
    resolveDir: process.cwd(),
  },
  alias: {"@": process.cwd() + "/src"},
  define: {"import.meta.env": '{"VITE_ANDROMEDA_DB2":"1"}'},
  bundle: true, format: "cjs", write: false, platform: "node", jsx: "automatic",
  outfile: "profiles.cjs",
});
const mod = {exports: {}};
new Function("module", "require", bundle.outputFiles[0].text)(mod, require);
const {loadProfTestData, buildResultSnapshot, rankPrograms} = mod.exports;
loadProfTestData().then(data => {
  const categories = new Map(data.categories.map(x => [x.code, x]));
  const results = ["01", "03"].map(code => {
    const answers = {interests: [code], activity: "lecture_hours", avoid: ["02"], comparisons: []};
    return buildResultSnapshot({data, answers, categories, ranked: rankPrograms(data.profiles, answers)});
  });
  process.stdout.write(JSON.stringify(results));
});
"""
    completed = subprocess.run(
        [node(), "-e", script, str(client.base_url)],
        cwd=ROOT.parent / "frontend",
        env=local_env(),
        capture_output=True,
        check=False,
        timeout=45,
    )
    if completed.returncode:
        pytest.fail("Could not compute profiles using the installed frontend")
    first, second = json.loads(completed.stdout)
    for result in (first, second):
        assert result["releaseKey"] == key
        assert result["programCount"] == 152 and result["rankedProgramCount"] == 127
        assert result["recommendations"] and result["otherPrograms"]
    assert first["answers"] != second["answers"]
    return first, second


def _verify_pages(client, receipt):
    release = receipt["release_key"]
    paths = set()

    def get(path, pattern=None, **params):
        paths.add("/api/v1/" + (pattern or path))
        response = client.get("/api/v1/" + path, params=params)
        assert response.status_code == 200, path
        assert response.headers["x-db-mode"] == "db2"
        assert response.headers["x-release-id"] == release
        assert response.headers["x-source-id"] == receipt["source_bundle_sha256"]
        assert response.headers["x-request-id"]
        assert "no-store" in response.headers["cache-control"]
        return response.json()

    assert (
        get("health")["active_release_key"] == get("release")["release_key"] == release
    )
    tax = get(
        "subject-taxonomies/bmstu-subject-domain-16/v1",
        "subject-taxonomies/{taxonomy_key}/{taxonomy_version}",
    )
    assert len(tax["categories"]) == 16
    for kind, count in {
        "programs": 152,
        "study-plans": 152,
        "directions": 53,
        "departments": 77,
        "campaigns": 1,
        "requirements": 81,
        "exams": 11,
        "individual-achievements": 31,
        "competition-pools": 940,
        "statistics": 889,
        "tuition": 340,
        "place-quotas": 0,
        "data-gaps": 560,
    }.items():
        page = get(kind, limit=1)
        assert page["page"]["total_count"] == count
        if count > 1:
            cursor = page["page"]["next_cursor"]
            assert cursor and get(kind, cursor=cursor)["items"][0] != page["items"][0]
            assert (
                client.get("/api/v1/campaigns", params={"cursor": cursor}).status_code
                == 422
            )
        if kind in {
            "directions",
            "programs",
            "departments",
            "study-plans",
            "campaigns",
            "requirements",
            "exams",
        }:
            row = page["items"][0]
            path = kind + "/" + quote(row["external_key"], safe="")
            assert get(path, kind + "/{key}") == row
            if kind == "programs":
                assert get(path + "/study-plans", "programs/{key}/study-plans")["items"]
                matches = get("programs", direction_key=row["direction_key"])
                assert all(
                    item["direction_key"] == row["direction_key"]
                    for item in matches["items"]
                )
            if kind == "campaigns":
                for collection in ("offerings", "calendar"):
                    assert get(
                        f"{path}/{collection}", f"campaigns/{{key}}/{collection}"
                    )["items"]
    assert get("statistics", kind="admission")["page"]["total_count"] == 318
    profiles = client.get("/api/v2/prof-test/profiles").json()
    assert profiles["release"] == get("release")
    assert (
        profiles["program_count"],
        profiles["selected_plan_count"],
        profiles["total_curriculum_rows"],
    ) == (152, 127, 14165)
    assert profiles["assigned_rows"] == profiles["review_rows"] == 6452
    assert profiles["classified_rows"] == 0 and profiles["unmapped_rows"] == 7461
    item = profiles["profiles"][0]
    plan = "study-plans/" + quote(item["plan_key"], safe="") + "/items"
    rows = get(plan, "study-plans/{key}/items")
    assert rows["page"]["total_count"] == item["plan_item_count"]
    assert all(r["study_plan_key"] == item["plan_key"] for r in rows["items"])
    assert any(r["sources"] and r["evidence"] for r in rows["items"])
    assert client.get("/api/v1/study-plans/missing/items").status_code == 404
    schema = client.get("/openapi.json").json()["paths"]
    assert paths == {
        p for p, verbs in schema.items() if p.startswith("/api/v1/") and "get" in verbs
    }


def test_v1_real_release_and_profile_roundtrip(roles, monkeypatch, capsys):
    import psycopg
    from andromeda_db2.compat import (
        CompatibilityUnavailable,
        install,
        publication_history,
        snapshot,
        withdraw,
    )
    from andromeda_ingestion_cli.cli import main

    with http() as client:
        assert client.get("/api/v1/health").status_code == 503
        with monkeypatch.context() as context:
            context.setenv("ANDROMEDA_DB2_IMPORTER_DSN", roles["importer"])
            assert (
                main(["db2-publish", "--input", str(ROOT / "data" / "bmstu-2026")]) == 0
            )
            receipt = json.loads(capsys.readouterr().out)
        assert (
            receipt["projection_sha256"]
            == "ebc7570133ec00da4f559c562dc185d517c91d5cc8e808419c4f26f719bde0ad"
        )
        assert receipt["row_count"] == 17936
        _verify_pages(client, receipt)
        key = receipt["release_key"]
        endpoint = "/api/v1/prof-test/results"
        payload, alternate = _results(client, key)
        token = secrets.token_urlsafe(32)
        command = {"token": token, "snapshot": payload}

        def submit(_):
            response = client.post(endpoint, json=command)
            assert response.status_code == 200
            return response.json()["status"]

        with ThreadPoolExecutor(2) as pool:
            outcomes = list(pool.map(submit, range(2)))
        assert sorted(outcomes) == ["created", "existing"]
        conflict = client.post(endpoint, json=dict(command, snapshot=alternate))
        assert conflict.status_code == 409
        assert conflict.json()["error"]["code"] == "result_token_conflict"
        assert client.post(
            endpoint, json={"token": secrets.token_urlsafe(32), "snapshot": alternate}
        ).json() == {"status": "created"}
        for field in ("recommendations", "otherPrograms"):
            corrupted = deepcopy(payload)
            item = corrupted[field][0]
            item["score"] = 20 if item["score"] != 20 else 10
            invalid = client.post(endpoint, json=dict(command, snapshot=corrupted))
            assert invalid.status_code == 422
            assert invalid.json()["error"]["code"] == "invalid_result_snapshot"
        outdated = dict(command, snapshot=dict(payload, releaseKey="obsolete"))
        stale = client.post(endpoint, json=outdated)
        assert stale.status_code == 409
        assert stale.json()["error"]["code"] == "stale_release"
        assert (
            client.post(
                endpoint + "/resolve", json={"token": secrets.token_urlsafe(32)}
            ).status_code
            == 404
        )
        with pytest.raises(CompatibilityUnavailable):
            install(roles["importer"], receipt["source_bundle_sha256"], [])

    with http() as restarted:
        response = restarted.post(endpoint + "/resolve", json={"token": token})
        assert response.json()["snapshot"] == payload
        assert (
            response.headers["x-release-id"] == key
            and response.headers["cache-control"] == "no-store"
        )
        assert (
            token not in response.text
            and hashlib.sha256(token.encode()).hexdigest() not in response.text
        )
        (issued,) = publication_history(roles["reviewer"], key)
        assert issued["action"] == "publish"
        assert issued["source_bundle_sha256"] == receipt["source_bundle_sha256"]
        assert issued["projection_sha256"] == receipt["projection_sha256"]
        reason = "Verify revocation during an active comparison"
        with (
            ThreadPoolExecutor(1) as pool,
            psycopg.connect(roles["reader"], autocommit=True) as observer,
        ):
            with snapshot(roles["reader"]) as active:
                assert active.metadata["release_key"] == key
                future = pool.submit(withdraw, roles["editor"], key, reason)
                # Observe the actual writer waiting on the snapshot lock. A
                # dispatch error or a slow thread cannot satisfy this check.
                limit = time.monotonic() + 5
                while True:
                    if future.done():
                        future.result()
                        pytest.fail(
                            "Withdrawal finished while its reader held the lock"
                        )
                    waiting = observer.execute(
                        """SELECT EXISTS (
                           SELECT FROM pg_locks WHERE locktype='advisory'
                             AND classid=260026 AND objid=1 AND objsubid=2
                             AND mode='ExclusiveLock' AND NOT granted
                             AND database=(SELECT oid FROM pg_database
                                           WHERE datname=current_database()))"""
                    ).fetchone()[0]
                    if waiting:
                        break
                    assert time.monotonic() < limit, "No withdrawal waiting"
                    time.sleep(0.02)
                assert not future.done()
            decision = future.result(timeout=5)
        assert not decision["replayed"]
        assert withdraw(roles["editor"], key, reason) == dict(decision, replayed=True)
        prior, event = publication_history(roles["reviewer"], key)
        assert prior == issued
        assert event["action"] == "withdraw"
        assert event["reason"] == reason
        assert event["decision_id"] == decision["decision_id"]
        assert event["occurred_at"] == decision["withdrawn_at"]
        assert restarted.get("/api/v1/programs").status_code == 503
        assert restarted.get("/api/v2/prof-test/profiles").status_code == 503
        assert (
            restarted.post(endpoint + "/resolve", json={"token": token}).status_code
            == 503
        )
