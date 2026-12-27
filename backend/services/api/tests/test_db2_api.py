"""Exercise the existing application and its v2 route guards with no DB 1.0 engine."""

from __future__ import annotations

import pytest
from andromeda_api.main import create_app
from fastapi.testclient import TestClient


def test_unknown_mode_is_not_a_legacy_request(monkeypatch):
    monkeypatch.setenv("ANDROMEDA_DATA_MODE", "db-2")
    with pytest.raises(ValueError):
        create_app()


def test_db2_cannot_share_a_legacy_engine(monkeypatch):
    monkeypatch.setenv("ANDROMEDA_DATA_MODE", "db2")
    with pytest.raises(ValueError):
        create_app(engine=object())


def test_unconfigured_db2_fails_closed(monkeypatch):
    monkeypatch.setenv("ANDROMEDA_DATA_MODE", "db2")
    monkeypatch.delenv("ANDROMEDA_DB2_DSN", raising=False)
    monkeypatch.delenv("ANDROMEDA_DB2_EDITOR_DSN", raising=False)
    with TestClient(create_app()) as client:
        for path in (
            "/api/v1/health",
            "/api/v1/programs",
            "/api/v2/programs",
            "/api/v2/prof-test/profiles",
        ):
            response = client.get(path)
            assert response.status_code == 503
            assert response.headers["x-db-mode"] == "db2"
            assert "no-store" in response.headers["cache-control"]
            assert (
                response.headers["x-request-id"]
                == response.json()["error"]["request_id"]
            )
        assert client.app.state.engine is None


@pytest.mark.parametrize(
    ("postgres_time", "wire_time"),
    [
        ("2026-12-27T05:55:54.15466+03:00", "2026-12-27T05:55:54.154660+03:00"),
        ("2026-12-27T02:55:54.1+00:00", "2026-12-27T02:55:54.100000Z"),
        ("2026-12-27T02:55:54+00:00", "2026-12-27T02:55:54Z"),
    ],
)
def test_profile_release_matches_v1_wire_format(monkeypatch, postgres_time, wire_time):
    from types import SimpleNamespace

    from andromeda_api.application.compat_queries import CompatQueries
    from andromeda_api.dependencies.db2 import compat_reader
    from andromeda_api.dependencies.queries import get_queries

    monkeypatch.setenv("ANDROMEDA_DATA_MODE", "db2")
    monkeypatch.delenv("ANDROMEDA_DB2_DSN", raising=False)
    monkeypatch.delenv("ANDROMEDA_DB2_EDITOR_DSN", raising=False)
    metadata = {
        "release_key": "fixture",
        "source_bundle_sha256": "a" * 64,
        "mapper_version": "fixture",
        "activated_at": postgres_time,
        "reconciliation_status": "passed",
        "schema_revision": "fixture",
    }
    profile = {
        "schema_version": 2,
        "method": "fixture",
        "taxonomy": {},
        "source_curriculum_sha256": "b" * 64,
        "program_count": 0,
        "selected_plan_count": 0,
        "unavailable_program_count": 0,
        "total_curriculum_rows": 0,
        "classified_rows": 0,
        "assigned_rows": 0,
        "review_rows": 0,
        "unmapped_rows": 0,
        "profiles": [],
    }
    reader = SimpleNamespace(metadata=metadata, get=lambda kind, key: profile)
    app = create_app()
    app.dependency_overrides[get_queries] = lambda: CompatQueries(reader)
    app.dependency_overrides[compat_reader] = lambda: reader
    with TestClient(app) as client:
        release = client.get("/api/v1/release")
        profiles = client.get("/api/v2/prof-test/profiles")
        assert release.status_code == profiles.status_code == 200
        assert release.json() == {**metadata, "activated_at": wire_time}
        assert profiles.json()["release"] == release.json()


def test_historical_and_editor_commands_require_one_credential(monkeypatch):
    from uuid import uuid4

    monkeypatch.setenv("ANDROMEDA_DATA_MODE", "db2")
    monkeypatch.delenv("ANDROMEDA_DB2_EDITOR_DSN", raising=False)
    release = str(uuid4())
    base = "/api/v2/programs/test/"
    command = {"expected_release_id": release, "command_id": str(uuid4())}
    with TestClient(create_app()) as client:
        for endpoint, body in (
            (f"history/{release}", None),
            (f"history/{release}/evaluate", {"choices": {}}),
            ("revoke", command),
            (
                "publish",
                {
                    **command,
                    "correction": {
                        "note": "note",
                        "locator": "p. 7",
                        "source_sha256": "1" * 64,
                    },
                },
            ),
        ):
            for count, status in ((0, 401), (1, 503), (2, 401)):
                response = client.request(
                    "GET" if body is None else "POST",
                    base + endpoint,
                    json=body,
                    headers=[
                        ("Authorization", "Bearer " + uuid4().hex) for _ in range(count)
                    ],
                )
                assert response.status_code == status
                assert "x-release-id" not in response.headers
                assert "x-source-id" not in response.headers
                assert response.headers["x-db-mode"] == "db2"
                assert "no-store" in response.headers["cache-control"]
                assert (
                    response.headers["x-request-id"]
                    == response.json()["error"]["request_id"]
                )


@pytest.mark.parametrize("status", [401, 403, 404, 409, 422, 503])
def test_portal_status_and_error_envelope(monkeypatch, status):
    from andromeda_db2.portal import Portal, PortalError

    def reject(self, id):
        raise PortalError(status, "portal_error")

    monkeypatch.setenv("ANDROMEDA_DATA_MODE", "db2")
    monkeypatch.setenv("ANDROMEDA_DB2_DSN", "unused")
    monkeypatch.setattr(Portal, "program", reject)
    with TestClient(create_app()) as client:
        response = client.get("/api/v2/programs/test")
        documented = client.app.openapi()["paths"]["/api/v2/programs/{id}"]["get"][
            "responses"
        ]
        assert str(status) in documented
        assert response.status_code == status
        assert response.json()["error"]["code"] == "portal_error"
        assert (
            response.headers["x-request-id"] == response.json()["error"]["request_id"]
        )
        assert response.headers["x-db-mode"] == "db2"
        assert "no-store" in response.headers["cache-control"]


def test_openapi_switch_is_reversible(monkeypatch):
    monkeypatch.setenv("ANDROMEDA_DATA_MODE", "db2")
    current = create_app().openapi()["paths"]
    monkeypatch.setenv("ANDROMEDA_DATA_MODE", "db1")
    previous = create_app().openapi()["paths"]
    assert {k: v for k, v in current.items() if k.startswith("/api/v1/")} == previous
    assert set(current) - set(previous) == {
        "/api/v2/admissions/seats",
        "/api/v2/programs",
        "/api/v2/programs/{id}",
        "/api/v2/programs/{id}/evaluate",
        "/api/v2/programs/{id}/publish",
        "/api/v2/programs/{id}/revoke",
        "/api/v2/programs/{id}/history/{release_id}",
        "/api/v2/prof-test/profiles",
        "/api/v2/programs/{id}/history/{release_id}/evaluate",
    }
    for suffix in (
        "history/{release_id}",
        "history/{release_id}/evaluate",
        "publish",
        "revoke",
    ):
        verb = "get" if suffix == "history/{release_id}" else "post"
        assert current["/api/v2/programs/{id}/" + suffix][verb]["security"]


def test_result_ceiling_is_local_bounded_and_resets(monkeypatch):
    from andromeda_db2 import compat

    monkeypatch.setenv("ANDROMEDA_DATA_MODE", "db2")
    monkeypatch.delenv("ANDROMEDA_DB2_DSN", raising=False)
    path = "/api/v1/prof-test/results"
    # The SDK tests exercise PostgreSQL time, concurrent allocation and expiry.
    # Here two app instances must forward each request, including after a denial.
    slots = {"save": 60, "resolve": 180}
    pools = (object(), object())
    calls = []

    def reserve(pool, endpoint):
        calls.append((pool, endpoint))
        if not slots[endpoint]:
            return False
        slots[endpoint] -= 1
        return True

    monkeypatch.setattr(compat, "take_result_slot", reserve)
    with TestClient(create_app()) as client, TestClient(create_app()) as peer:
        assert client.post(path, json={}).status_code == 503
        assert not calls
        workers = (client, peer)
        for worker, pool in zip(workers, pools, strict=True):
            worker.app.state.result_quota.pool = pool
        for n in range(60):
            worker = workers[n % 2]
            assert worker.portal.call(worker.app.state.result_quota.allows, path) is True
        assert calls == [(pools[n % 2], "save") for n in range(60)]
        limited = client.post(path, json={})
        assert limited.status_code == 429
        assert limited.headers["cache-control"] == "no-store"
        assert limited.headers["retry-after"] == "60"
        assert peer.portal.call(peer.app.state.result_quota.allows, path + "/resolve") is True
        slots["save"] = 1  # PostgreSQL expired one slot in the shared window.
        assert client.portal.call(client.app.state.result_quota.allows, path) is True
        assert peer.post(path, json={}).status_code == 429
        assert calls[-4:] == [
            (pools[0], "save"),
            (pools[1], "resolve"),
            (pools[0], "save"),
            (pools[1], "save"),
        ]

        def unavailable(pool, endpoint):
            raise compat.CompatibilityUnavailable

        monkeypatch.setattr(compat, "take_result_slot", unavailable)
        assert peer.post(path, json={}).status_code == 503
