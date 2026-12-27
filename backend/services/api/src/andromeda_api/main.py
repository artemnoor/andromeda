"""FastAPI composition root for the academic data and shareable-result API."""

from __future__ import annotations

import asyncio
import logging
import os
import re
import uuid
from contextlib import asynccontextmanager
from time import monotonic_ns, perf_counter_ns
from typing import Any

import anyio
from andromeda_contracts.api.v1.models import ApiErrorEnvelope
from andromeda_ontology.ports import InvalidCursorError
from fastapi import FastAPI, Request
from fastapi.exceptions import RequestValidationError
from fastapi.responses import JSONResponse
from sqlalchemy.exc import SQLAlchemyError
from starlette.datastructures import MutableHeaders
from starlette.exceptions import HTTPException as StarletteHTTPException
from starlette.types import ASGIApp, Message, Receive, Scope, Send

from andromeda_api.application.errors import (
    DB2_UNAVAILABLE,
    INVALID_IDENTITY,
    RESULT_NOT_FOUND,
)
from andromeda_api.application.queries import ApiReadError
from andromeda_api.profiling import (
    new_request_profile,
    profiling_enabled,
    server_timing_header,
)
from andromeda_api.routers.prof_test_results import (
    RESULT_PRIVATE_HEADERS,
)
from andromeda_api.routers.prof_test_results import (
    router as prof_test_results_router,
)
from andromeda_api.routers.v1 import router as v1_router

REQUEST_ID_PATTERN = re.compile(r"^[A-Za-z0-9._:-]{1,128}$")
logger = logging.getLogger("andromeda.api")


class _BeforeDelivery(Exception):
    """Abort the transaction before replacing an unsent response."""

    def __init__(self, status: int):
        super().__init__("delivery_closed")
        # Only known expiration responses may cross the SDK/API boundary.
        # Unknown codes and a lost transaction return a generic failure.
        self.failure = {
            INVALID_IDENTITY.status: INVALID_IDENTITY,
            RESULT_NOT_FOUND.status: RESULT_NOT_FOUND,
        }.get(status, DB2_UNAVAILABLE)


async def _check_delivery(request: Request, started: bool) -> None:
    # Each check uses the transaction holding the actual resource and role
    # locks. Its worker must remain runnable even if the request pool is full.
    deadlines = []
    for window in request.state.delivery_checks:
        cutoff = await anyio.to_thread.run_sync(
            window.cutoff_ns, limiter=request.app.state.db2_closers
        )
        deadlines.append((cutoff, window.expired_status))
    now = monotonic_ns()
    for cutoff, status in deadlines:
        if cutoff is not None and now < cutoff:
            continue
        if not started:
            raise _BeforeDelivery(status if cutoff is not None else 503)
        # HTTP status/Content-Length can no longer be replaced. Abort the
        # stream without passing this chunk (or a substitute body) to ASGI.
        logger.warning("db2_delivery_closed request_id=%s", request.state.request_id)
        raise RuntimeError("delivery_closed")


class _RequestContext:
    """Attach request and publication metadata once, before the response body."""

    def __init__(self, app: ASGIApp, mode: str):
        self.app = app
        self.mode = mode

    async def __call__(self, scope: Scope, receive: Receive, send: Send) -> None:
        if scope["type"] != "http":
            await self.app(scope, receive, send)
            return
        request = Request(scope, receive=receive)
        incoming = request.headers.get("x-request-id", "")
        request_id = incoming if REQUEST_ID_PATTERN.fullmatch(incoming) else str(uuid.uuid4())
        request.state.request_id = request_id
        profile = new_request_profile() if profiling_enabled() else None
        if profile is not None:
            request.state.api_profile = profile
        started_at = perf_counter_ns()
        path = scope["path"]

        if self.mode == "db2":
            request.state.delivery_checks = []
        guarded = False

        async def traced(message: Message) -> None:
            nonlocal guarded
            starting = message["type"] == "http.response.start"
            if starting:
                guarded = (
                    self.mode == "db2"
                    and 200 <= message["status"] < 300
                    and bool(request.state.delivery_checks)
                )
                headers = MutableHeaders(scope=message)
                headers["X-Request-ID"] = request_id
                if self.mode == "db2":
                    headers["X-DB-Mode"] = "db2"
                    headers["Cache-Control"] = "private, no-store"
                    if hasattr(request.state, "release"):
                        headers["X-Release-Id"] = request.state.release
                        headers["X-Source-Id"] = request.state.source
                if profile is not None:
                    headers["Server-Timing"] = server_timing_header(
                        profile, perf_counter_ns() - started_at
                    )
                if path.startswith("/api/v1/prof-test/"):
                    for name, value in RESULT_PRIVATE_HEADERS.items():
                        headers[name] = value
            if guarded:
                await _check_delivery(request, started=not starting)
            # Do not place logging, callbacks or other blocking work between
            # the last authorization check and handoff to the ASGI server.
            await send(message)
            if starting and self.mode == "db2":
                logger.info(
                    "db2_response request_id=%s release=%s status=%s elapsed_ms=%.3f",
                    request_id, getattr(request.state, "release", "-"),
                    message["status"], (perf_counter_ns() - started_at) / 1e6,
                )

        if self.mode == "db2" and request.method == "POST":
            allowed = await request.app.state.result_quota.allows(path)
            if allowed is not True:
                if allowed is None:
                    response = _error_response(request, *DB2_UNAVAILABLE)
                else:
                    response = _error_response(
                        request, 429, "result_quota", "Please retry later."
                    )
                    response.headers["Retry-After"] = "60"
                await response(scope, receive, traced)
                return
        try:
            await self.app(scope, receive, traced)
        except _BeforeDelivery as denied:
            for field in ("release", "source"):
                if hasattr(request.state, field):
                    delattr(request.state, field)
            await _error_response(request, *denied.failure)(scope, receive, traced)


async def _expire_shares(pool, stopped: asyncio.Event) -> None:
    from andromeda_db2.compat import CompatibilityUnavailable, expire_results
    from andromeda_db2.portal import PortalError

    # PostgreSQL applies the deadline to every lookup, even if a collector
    # is offline. Workers can share cleanup via SKIP LOCKED.
    while not stopped.is_set():
        try:
            count = await asyncio.to_thread(expire_results, pool)
        except (CompatibilityUnavailable, PortalError):
            logger.warning("db2_result_expiry_unavailable")
            count = 0
        if count:
            logger.info("db2_results_expired count=%s", count)
        try:
            await asyncio.wait_for(stopped.wait(), timeout=1 if count == 100 else 30)
        except TimeoutError:
            continue


@asynccontextmanager
async def _lifespan(app: FastAPI):
    pools = getattr(app.state, "db2_dsns", {})
    editor = pools.get("ANDROMEDA_DB2_EDITOR_DSN")
    stopped = asyncio.Event()
    cleanup = asyncio.create_task(_expire_shares(editor, stopped)) if editor else None
    try:
        startup_slots = getattr(app.state, "db2_startup_slots", 0)
        reader = pools.get("ANDROMEDA_DB2_DSN")
        if startup_slots and reader is not None:
            from andromeda_api.dependencies.db2 import prepare_readers

            start = perf_counter_ns()
            prepared = await asyncio.to_thread(prepare_readers, reader, startup_slots)
            logger.log(
                logging.INFO if prepared else logging.WARNING,
                "db2_reader_startup slots=%d prepared=%s elapsed_ms=%.3f",
                startup_slots, prepared, (perf_counter_ns() - start) / 1e6,
            )
        yield
    finally:
        if cleanup:
            stopped.set()
            await cleanup
        for pool in pools.values():
            pool.close()
        if app.state.owns_engine and app.state.engine is not None:
            app.state.engine.dispose()


def create_app(*, settings: Any | None = None, engine: Any | None = None) -> FastAPI:
    """Create the read-only HTTP application; DB settings are loaded on first request."""
    mode = os.getenv("ANDROMEDA_DATA_MODE", "db1")
    if mode not in {"db1", "db2"}:
        raise ValueError("Invalid ANDROMEDA_DATA_MODE")
    if mode == "db2" and (settings is not None or engine is not None):
        raise ValueError("DB 2.0 cannot share a legacy database configuration")
    app = FastAPI(
        title="Andromeda Academic Data API",
        summary="Read-only view of one active, immutable academic data release.",
        version="1.0.0",
        description=(
            "All academic reads are scoped to one PostgreSQL active release per request. "
            "This API has no proposal, review, or publication write endpoints. "
            "The opt-in career-test result endpoints store only opaque-token snapshots."
        ),
        openapi_url="/openapi.json",
        docs_url="/docs",
        redoc_url="/redoc",
        lifespan=_lifespan,
    )
    app.state.settings = settings
    app.state.engine = engine
    app.state.owns_engine = False
    app.include_router(v1_router)
    app.include_router(prof_test_results_router)
    if mode == "db2":
        from andromeda_api.dependencies.db2 import configure

        app.summary = "Versioned DB 2.0 catalog, publication workflow and BMSTU compatibility API."
        app.description = (
            "DB 2.0. The v1 BMSTU compatibility publication and v2 university catalog "
            "have separate immutable releases. Archive reads and writes require authorization."
        )
        configure(app)

    app.add_middleware(_RequestContext, mode=mode)

    @app.exception_handler(ApiReadError)
    async def query_error(request: Request, error: ApiReadError):
        return _error_response(request, error.status_code, error.code, error.public_message)

    @app.exception_handler(InvalidCursorError)
    async def invalid_cursor_error(request: Request, error: InvalidCursorError):
        return _error_response(request, 422, "invalid_cursor", "The page cursor is invalid.")

    @app.exception_handler(RequestValidationError)
    async def validation_error(request: Request, error: RequestValidationError):
        envelope = ApiErrorEnvelope(
            error={
                "code": "request_validation_failed",
                "message": "One or more request parameters are invalid.",
                "request_id": _request_id(request),
                "field_issues": [
                    {
                        "path": list(issue.get("loc", ())),
                        "code": str(issue.get("type", "invalid")),
                        "message": str(issue.get("msg", "Invalid value.")),
                    }
                    for issue in error.errors()
                ],
            }
        )
        return JSONResponse(status_code=422, content=envelope.model_dump(mode="json"))

    @app.exception_handler(StarletteHTTPException)
    async def http_error(request: Request, error: StarletteHTTPException):
        if error.status_code == 404:
            code, message = "route_not_found", "The requested route was not found."
        elif error.status_code == 405:
            code, message = "method_not_allowed", "The requested method is not allowed."
        else:
            code, message = "http_error", "The request could not be completed."
        return _error_response(request, error.status_code, code, message)

    @app.exception_handler(SQLAlchemyError)
    async def database_error(request: Request, error: SQLAlchemyError):
        logger.warning("database_read_failed request_id=%s error_type=%s", _request_id(request), type(error).__name__)
        return _error_response(
            request,
            503,
            "database_unavailable",
            "Academic data is temporarily unavailable.",
        )

    @app.exception_handler(Exception)
    async def unexpected_error(request: Request, error: Exception):
        logger.error(
            "request_failed request_id=%s error_type=%s",
            _request_id(request),
            type(error).__name__,
        )
        return _error_response(
            request, 500, "internal_error", "The request could not be completed."
        )

    return app


def _request_id(request: Request) -> str:
    value = getattr(request.state, "request_id", None)
    return value if isinstance(value, str) else str(uuid.uuid4())


def _error_response(request: Request, status_code: int, code: str, message: str) -> JSONResponse:
    body = ApiErrorEnvelope(
        error={"code": code, "message": message, "request_id": _request_id(request)}
    )
    return JSONResponse(status_code=status_code, content=body.model_dump(mode="json"))


app = create_app()
