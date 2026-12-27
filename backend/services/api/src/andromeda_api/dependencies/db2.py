"""DB 2.0 dependencies. No DB 1.0 settings or engine are resolved here."""

from __future__ import annotations

import os
import re
import sys
from collections.abc import AsyncIterator, Iterator
from contextlib import ExitStack
from datetime import datetime
from typing import Any

import anyio
from fastapi import Request

from andromeda_api.application.errors import DB2_INCOMPLETE_MESSAGE
from andromeda_api.application.prof_test_results import (
    ProfTestResultError,
    ProfTestResultStoreUnavailable,
)
from andromeda_api.application.queries import ApiReadError


class ResultQuota:
    """All local workers share one DB window for these anonymous endpoints."""

    def __init__(self, pool) -> None:
        self.pool = pool
        self.routes = {
            "/api/v1/prof-test/results": "save",
            "/api/v1/prof-test/results/resolve": "resolve",
        }

    async def allows(self, path: str) -> bool | None:
        endpoint = self.routes.get(path)
        if endpoint is None:
            return True
        if self.pool is None:
            return None
        from andromeda_db2.compat import CompatibilityUnavailable, take_result_slot

        try:
            return await anyio.to_thread.run_sync(take_result_slot, self.pool, endpoint)
        except CompatibilityUnavailable:
            return None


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
                    "message": DB2_INCOMPLETE_MESSAGE,
                }
            },
        )

    @app.exception_handler(psycopg.Error)
    async def unavailable(request: Request, error):
        return safe_error(request, 503, "database_unavailable")

    from andromeda_db2.portal import PortalError
    from andromeda_db2.transport import LocalPool

    @app.exception_handler(PortalError)
    async def portal_error(request: Request, error: PortalError):
        return safe_error(request, error.status_code, error.code)

    workers = int(os.environ.get("ANDROMEDA_DB2_API_WORKERS", "1"))
    if workers not in (1, 2, 4):
        raise ValueError("The isolated API supports one, two or four local workers")
    readers = 24 // workers
    app.state.db2_startup_slots = readers if workers > 1 else 0
    app.state.db2_dsns = {
        name: LocalPool(value, size)
        for name, size in (("ANDROMEDA_DB2_DSN", readers), ("ANDROMEDA_DB2_EDITOR_DSN", 4 // workers))
        if (value := os.environ.get(name))
    }
    app.state.result_quota = ResultQuota(app.state.db2_dsns.get("ANDROMEDA_DB2_DSN"))
    app.state.db2_closers = anyio.CapacityLimiter(28)
    app.dependency_overrides[get_queries] = queries
    app.dependency_overrides[get_prof_test_result_repository] = result_store
    app.include_router(router)


def prepare_readers(pool, count: int) -> bool:
    """Check independent connections without reading or caching any catalogue data."""
    import psycopg
    from andromeda_db2.config import ROLE_READER
    from andromeda_db2.portal import PortalError
    from andromeda_db2.transport import transaction

    try:
        # Keep earlier slots checked out while opening the next one. Always
        # release them, including on a failed role check or partial startup.
        with ExitStack() as held:
            for _ in range(count):
                held.enter_context(transaction(pool, ROLE_READER))
    except (psycopg.Error, PortalError):
        # The API can still return 503 and retry on the next live request.
        return False
    return True


async def emission(request: Request) -> AsyncIterator[None]:
    # The request lifetime ends after the final ASGI body, including a failed
    # or cancelled send. Only read operations register a transaction here.
    stack = ExitStack()
    request.state.read_lifetime = stack
    try:
        yield
    finally:
        # Cleanup must still run when every general worker waits for a slot.
        with anyio.CancelScope(shield=True):
            await anyio.to_thread.run_sync(
                stack.__exit__, *sys.exc_info(), limiter=request.app.state.db2_closers
            )


def portal(request: Request, credential: str | None = None):
    dsn = _dsn(request, credential is not None)
    from andromeda_db2.portal import Portal

    return Portal(
        dsn,
        credential,
        read_lifetime=request.state.read_lifetime,
        on_delivery=request.state.delivery_checks.append,
    )


def trace(request: Request, data: dict) -> Any:
    request.state.release = str(data["release_id"])
    request.state.source = (
        data.get("source", {}).get("sha256")
        or data.get("source_sha256")
        or data["manifest_sha256"]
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
    from andromeda_db2.compat import (
        CompatibilityUnavailable,
        ResultStore,
        StaleResult,
        snapshot,
    )

    from andromeda_api.application.verified_result import verify_result

    def on_release(metadata: dict) -> None:
        request.state.release = metadata["release_key"]
        request.state.source = metadata["source_bundle_sha256"]

    class GuardedResults(ResultStore):
        def save(self, **payload):
            versions = request.headers.getlist("X-Andromeda-Profile-Version")
            starts = request.headers.getlist("X-Andromeda-Started-At")
            invalid = ProfTestResultError(
                422, "invalid_attempt", "The test version or start time is invalid."
            )
            if len(versions) > 1 or len(starts) > 1 or (starts and not versions):
                raise invalid
            if versions and not re.fullmatch(r"[a-z0-9-]{1,48}", versions[0]):
                raise invalid
            started = None
            if starts:
                if not re.fullmatch(
                    r"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{3}Z",
                    starts[0],
                ):
                    raise invalid
                try:
                    started = datetime.fromisoformat(starts[0])
                except ValueError:
                    raise invalid from None
            try:
                return super().save(
                    **payload,
                    started=started,
                    declared_version=versions[0] if versions else None,
                    require_replay=True,
                )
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
                reader = stack.enter_context(snapshot(dsn))
                on_release(reader.metadata)
                return reader.results(verify=verify_result).resolve(
                    **query, on_delivery=request.state.delivery_checks.append
                )
            except CompatibilityUnavailable as error:
                raise ProfTestResultStoreUnavailable from error

    with ExitStack() as stack:
        yield GuardedResults(dsn, on_release, verify=verify_result)
