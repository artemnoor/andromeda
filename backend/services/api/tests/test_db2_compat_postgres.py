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
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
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
    from andromeda_db2.bootstrap import create_test_login

    monkeypatch.syspath_prepend(str(ROOT / "db_v2" / "tests"))
    from helpers import GROUP_FOR_ROLE, LOGIN_ROLES, DisposableCluster, run_migrations

    for name in (
        "DATABASE_URL",
        "ACADEMIC_DATA_DATABASE_URL",
        "PGHOST",
        "PGHOSTADDR",
        "PGSERVICE",
    ):
        monkeypatch.delenv(name, raising=False)
    cluster = DisposableCluster(tmp_path / "compat")
    try:
        cluster.start()
        name = "andromeda_db2_test_compat"
        migration = cluster.bootstrap(name)
        result = run_migrations(migration["migrator_dsn"], name)
        if result.returncode:
            pytest.fail("isolated migration failed")
        roles = {
            k: create_test_login(
                cluster.admin_dsn("postgres"), name, LOGIN_ROLES[k], GROUP_FOR_ROLE[k]
            )[0]
            for k in ("importer", "reader", "editor")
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


def _result(key, item):
    return {
        "schemaVersion": 1,
        "releaseKey": key,
        "answers": {
            "interests": ["03"],
            "activity": "lecture_hours",
            "avoid": [],
            "comparisons": [],
        },
        "preferences": {"interests": [], "activity": None, "avoid": []},
        "recommendations": [],
        "otherPrograms": [
            {
                "programKey": item["program_key"],
                "code": "09",
                "name": "Test",
                "score": 10,
            }
        ],
        "rankedProgramCount": 127,
        "programCount": 152,
    }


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
    return item


def test_v1_real_release_and_profile_roundtrip(roles, monkeypatch, capsys):
    from andromeda_db2.compat import (
        CompatibilityUnavailable,
        install,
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
        item = _verify_pages(client, receipt)
        key = receipt["release_key"]
        endpoint = "/api/v1/prof-test/results"
        payload = _result(key, item)
        token = secrets.token_urlsafe(32)
        command = {"token": token, "snapshot": payload}
        with ThreadPoolExecutor(2) as pool:
            outcomes = list(
                pool.map(
                    lambda _: client.post(endpoint, json=command).json()["status"],
                    range(2),
                )
            )
        assert sorted(outcomes) == ["created", "existing"]
        payload["otherPrograms"][0]["score"] = 20
        assert client.post(endpoint, json=command).status_code == 409
        payload["otherPrograms"][0]["score"] = 10
        invalid = dict(command, snapshot=dict(payload, releaseKey="obsolete"))
        assert (
            client.post(endpoint, json=invalid).json()["error"]["code"]
            == "stale_release"
        )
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
        with ThreadPoolExecutor(1) as pool:
            with snapshot(roles["reader"]) as active:
                assert active.metadata["release_key"] == key
                future = pool.submit(withdraw, roles["editor"], key)
                time.sleep(0.1)
                assert not future.done()
            future.result(timeout=5)
        assert restarted.get("/api/v1/programs").status_code == 503
        assert restarted.get("/api/v2/prof-test/profiles").status_code == 503
        assert (
            restarted.post(endpoint + "/resolve", json={"token": token}).status_code
            == 503
        )
