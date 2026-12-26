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
    from andromeda_api.dependencies import db2

    monkeypatch.setenv("ANDROMEDA_DATA_MODE", "db2")
    monkeypatch.delenv("ANDROMEDA_DB2_DSN", raising=False)
    monkeypatch.setattr(db2, "monotonic", lambda: 10.0)
    path = "/api/v1/prof-test/results"
    with TestClient(create_app()) as client:
        for _ in range(60):
            assert client.app.state.result_quota.allows(path)
        limited = client.post(path, json={})
        assert limited.status_code == 429
        assert limited.headers["cache-control"] == "no-store"
        assert limited.headers["retry-after"] == "60"
        assert client.app.state.result_quota.allows(path + "/resolve")
        monkeypatch.setattr(db2, "monotonic", lambda: 70.0)
        assert client.app.state.result_quota.allows(path)
