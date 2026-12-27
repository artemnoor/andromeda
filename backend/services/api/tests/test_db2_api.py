"""Exercise the existing application and its v2 route guards with no DB 1.0 engine."""

from __future__ import annotations

import logging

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
            (f"history/{release}/withdrawal", None),
            (f"history/{release}/evaluate", {"choices": {}}),
            ("revoke", {**command, "reason": "incorrect source"}),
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


def test_withdrawal_contract_and_privacy(monkeypatch, caplog):
    from unittest.mock import Mock
    from uuid import uuid4

    from andromeda_api.routers import v2
    from andromeda_db2.portal import PortalError

    caplog.set_level(logging.INFO)
    monkeypatch.setenv("ANDROMEDA_DATA_MODE", "db2")
    monkeypatch.delenv("ANDROMEDA_DB2_DSN", raising=False)
    monkeypatch.delenv("ANDROMEDA_DB2_EDITOR_DSN", raising=False)
    admin = Mock(spec=["revoke", "withdrawal"])
    factory = Mock(return_value=admin)
    monkeypatch.setattr(v2, "portal", factory)
    release = str(uuid4())
    command = {"expected_release_id": str(uuid4()), "command_id": str(uuid4())}
    path = "/api/v2/programs/test/"
    history = path + f"history/{release}/withdrawal"
    reason = "private-" + "я" * 492
    credential = uuid4().hex
    with TestClient(create_app()) as client:
        assert client.get(history).status_code == 401
        factory.assert_not_called()
        client.headers["Authorization"] = "Bearer " + credential
        for fields in (
            {},
            {"reason": None},
            {"reason": 1},
            {"reason": " \t\n"},
            {"reason": "  PoRtAl ReVoKe  "},
            {"reason": reason + "x"},
            {"reason": reason, "extra": True},
            {"reason": "private-\x00"},
        ):
            response = client.post(path + "revoke", json={**command, **fields})
            assert response.status_code == 422
            assert "private-" not in response.text
        admin.revoke.assert_not_called()
        mutation = {
            "release_id": release,
            "id": "test",
            "action": "revoke",
            "replayed": False,
        }
        admin.revoke.return_value = {**mutation, "manifest_sha256": "a" * 64}
        response = client.post(
            path + "revoke", json={**command, "reason": f" {reason}\n"}
        )
        assert response.status_code == 200
        assert response.json() == mutation
        admin.revoke.assert_called_once_with("test", **command, reason=reason)
        for status in (403, 404):
            admin.withdrawal.side_effect = PortalError(status, "unavailable")
            response = client.get(history)
            assert response.status_code == status
            assert "private-" not in response.text
            assert "x-release-id" not in response.headers
            assert "x-source-id" not in response.headers
            assert "no-store" in response.headers["cache-control"]
        admin.withdrawal.side_effect = None
        for status, value in (("recorded", reason), ("legacy_unknown", None)):
            decision = {
                "id": "test",
                "release_id": release,
                "previous_release_id": command["expected_release_id"],
                "decision_id": str(uuid4()),
                "recorded_at": "2026-01-01T10:00:00Z",
                "reason": value,
                "reason_status": status,
                "source_sha256": "b" * 64,
            }
            admin.withdrawal.return_value = decision
            response = client.get(history)
            assert response.status_code == 200
            assert response.json() == decision
            assert response.headers["x-release-id"] == release
            assert response.headers["x-source-id"] == "b" * 64
            assert response.headers["x-request-id"]
            assert "no-store" in response.headers["cache-control"]
            admin.withdrawal.assert_called_with("test", release)
            assert factory.call_args.args[1] == credential
    assert "private-" not in caplog.text
    assert credential not in caplog.text


def test_openapi_switch_is_reversible(monkeypatch):
    monkeypatch.setenv("ANDROMEDA_DATA_MODE", "db2")
    document = create_app().openapi()
    current = document["paths"]
    schemas = document["components"]["schemas"]
    command = schemas["RevokeCommand"]
    assert set(command["required"]) == {"command_id", "expected_release_id", "reason"}
    assert command["additionalProperties"] is False
    reason = command["properties"]["reason"]
    assert reason["type"] == "string"
    assert (reason["minLength"], reason["maxLength"]) == (1, 500)
    assert "reason" not in schemas["Card"]["properties"]
    assert "reason" not in schemas["Mutation"]["properties"]
    assert "reason" in schemas["Withdrawal"]["required"]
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
        "/api/v2/programs/{id}/history/{release_id}/withdrawal",
        "/api/v2/prof-test/profiles",
        "/api/v2/programs/{id}/history/{release_id}/evaluate",
    }
    for suffix in (
        "history/{release_id}",
        "history/{release_id}/withdrawal",
        "history/{release_id}/evaluate",
        "publish",
        "revoke",
    ):
        verb = "get" if suffix.endswith(("{release_id}", "/withdrawal")) else "post"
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


@pytest.mark.parametrize(("workers", "slots"), [(1, 0), (2, 12), (4, 6)])
def test_reader_startup_binds_each_local_slot_once(monkeypatch, workers, slots):
    from contextlib import contextmanager

    from andromeda_db2 import transport
    from andromeda_db2.config import ROLE_READER

    monkeypatch.setenv("ANDROMEDA_DATA_MODE", "db2")
    monkeypatch.setenv("ANDROMEDA_DB2_DSN", "unused")
    monkeypatch.delenv("ANDROMEDA_DB2_EDITOR_DSN", raising=False)
    monkeypatch.setenv("ANDROMEDA_DB2_API_WORKERS", str(workers))
    active = []
    observed = []

    @contextmanager
    def checkout(pool, role):
        assert role == ROLE_READER
        active.append(pool)
        observed.append(len(active))
        try:
            yield
        finally:
            assert active.pop() is pool

    monkeypatch.setattr(transport, "transaction", checkout)
    with TestClient(create_app()) as client:
        assert client.app.state.engine is None
        assert observed == list(range(1, slots + 1))
        assert not active


def test_partial_pool_startup_releases_every_slot_and_keeps_db1_off(monkeypatch, caplog):
    from contextlib import contextmanager

    import psycopg
    from andromeda_db2 import transport

    monkeypatch.setenv("ANDROMEDA_DATA_MODE", "db2")
    monkeypatch.setenv("ANDROMEDA_DB2_DSN", "unused")
    monkeypatch.delenv("ANDROMEDA_DB2_EDITOR_DSN", raising=False)
    monkeypatch.setenv("ANDROMEDA_DB2_API_WORKERS", "4")
    active = []

    @contextmanager
    def unavailable(pool, role):
        if len(active) == 2:
            raise psycopg.OperationalError("isolated diagnostic detail")
        active.append(pool)
        try:
            yield
        finally:
            active.pop()

    monkeypatch.setattr(transport, "transaction", unavailable)
    caplog.set_level(logging.WARNING, logger="andromeda.api")
    with TestClient(create_app()) as client:
        assert not active
        assert client.app.state.engine is None
        assert [
            (r.name, r.levelno, r.getMessage().split(" elapsed_ms=")[0])
            for r in caplog.records
            if r.name == "andromeda.api"
        ] == [("andromeda.api", logging.WARNING, "db2_reader_startup slots=6 prepared=False")]
        assert "isolated diagnostic detail" not in caplog.text
