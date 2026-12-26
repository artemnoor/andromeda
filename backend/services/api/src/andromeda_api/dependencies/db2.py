"""DB 2.0 dependencies. No DB 1.0 settings or engine are resolved here."""

from __future__ import annotations

import os
from collections import deque
from collections.abc import Iterator
from threading import Lock
from time import monotonic
from typing import Any

from fastapi import Request

from andromeda_api.application.prof_test_results import (
    ProfTestResultError,
    ProfTestResultStoreUnavailable,
)
from andromeda_api.application.queries import ApiReadError


class ResultQuota:
    """Local per-process ceiling. No forwarded IP or user token is stored."""

    def __init__(self) -> None:
        self._lock = Lock()
        self._calls = {
            "/api/v1/prof-test/results": deque(maxlen=60),
            "/api/v1/prof-test/results/resolve": deque(maxlen=180),
        }

    def allows(self, path: str) -> bool:
        calls = self._calls.get(path)
        if calls is None:
            return True
        with self._lock:
            now = monotonic()
            while calls and calls[0] <= now - 60:
                calls.popleft()
            if len(calls) == calls.maxlen:
                return False
            calls.append(now)
            return True


def _dsn(request: Request, editor: bool = False):
    name = "ANDROMEDA_DB2_EDITOR_DSN" if editor else "ANDROMEDA_DB2_DSN"
    value = request.app.state.db2_dsns.get(name)
    if not value:
        raise ApiReadError(
            503, "database_unavailable", "DB 2.0 configuration is incomplete."
        )
    return value


def configure(app) -> None:
    import psycopg
    from fastapi.responses import JSONResponse

    from andromeda_api.dependencies.prof_test_results import (
        get_prof_test_result_repository,
    )
    from andromeda_api.dependencies.queries import get_queries
    from andromeda_api.routers.v2 import router

    def safe_error(request: Request, status: int, code: str):
        return JSONResponse(
            status_code=status,
            content={
                "error": {
                    "code": code,
                    "request_id": request.state.request_id,
                    "message": "The DB 2.0 operation was not completed.",
                }
            },
        )

    @app.exception_handler(psycopg.Error)
    async def unavailable(request: Request, error):
        return safe_error(request, 503, "database_unavailable")

    from andromeda_db2.transport import LocalPool

    workers = int(os.environ.get("ANDROMEDA_DB2_API_WORKERS", "1"))
    if workers not in (1, 2):
        raise ValueError("The isolated API supports one or two local workers")
    app.state.db2_dsns = {
        name: LocalPool(value, size // workers)
        for name, size in (("ANDROMEDA_DB2_DSN", 24), ("ANDROMEDA_DB2_EDITOR_DSN", 4))
        if (value := os.environ.get(name))
    }
    app.state.result_quota = ResultQuota()
    app.dependency_overrides[get_queries] = queries
    app.dependency_overrides[get_prof_test_result_repository] = result_store
    app.include_router(router)


def portal(request: Request, credential: str | None = None):
    dsn = _dsn(request, credential is not None)
    from andromeda_db2.portal import Portal

    return Portal(dsn, credential)


def portal_errors() -> Iterator[None]:
    try:
        from andromeda_db2.portal import PortalError
    except ImportError as error:
        raise ApiReadError(
            503, "portal_unavailable", "DB 2.0 SDK unavailable."
        ) from error
    try:
        yield
    except PortalError as error:
        raise ApiReadError(
            error.status_code, error.code, "The DB 2.0 operation was not completed."
        ) from error


def trace(request: Request, data: dict) -> Any:
    request.state.release = str(data["release_id"])
    request.state.source = (
        data.get("source", {}).get("sha256") or data["manifest_sha256"]
    )
    return data


def compat_reader(request: Request) -> Iterator[Any]:
    dsn = _dsn(request)
    from andromeda_db2.compat import CompatibilityUnavailable, snapshot

    try:
        with snapshot(dsn) as reader:
            request.state.release = reader.metadata["release_key"]
            request.state.source = reader.metadata["source_bundle_sha256"]
            yield reader
    except CompatibilityUnavailable as error:
        raise ApiReadError(
            503, "active_release_unavailable", "No current DB 2.0 publication."
        ) from error


def queries(request: Request) -> Iterator[Any]:
    from andromeda_api.application.compat_queries import CompatQueries

    for reader in compat_reader(request):
        yield CompatQueries(reader)


def result_store(request: Request):
    dsn = _dsn(request)
    from andromeda_db2.compat import CompatibilityUnavailable, ResultStore, StaleResult

    def on_release(metadata: dict) -> None:
        request.state.release = metadata["release_key"]
        request.state.source = metadata["source_bundle_sha256"]

    class GuardedResults(ResultStore):
        def save(self, **payload):
            try:
                return super().save(**payload)
            except CompatibilityUnavailable as error:
                raise ProfTestResultStoreUnavailable from error
            except StaleResult as error:
                raise ProfTestResultError(
                    409,
                    "stale_release",
                    "The profile publication is no longer current.",
                ) from error

        def resolve(self, **query):
            try:
                return super().resolve(**query)
            except CompatibilityUnavailable as error:
                raise ProfTestResultStoreUnavailable from error

    return GuardedResults(dsn, on_release)
