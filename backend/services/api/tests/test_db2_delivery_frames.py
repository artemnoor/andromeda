"""Frame boundaries and partial stream failure on a synthetic ASGI transport."""

import asyncio
import json
from types import SimpleNamespace

import anyio
import pytest
from andromeda_api.main import _RequestContext
from starlette.requests import Request


class Guard:
    def __init__(self, checks, status=401):
        self.checks = iter(checks)
        self.expired_status = status

    def cutoff_ns(self):
        return next(self.checks)


async def exercise(guards, sent):
    async def stream(scope, receive, send):
        state = Request(scope).state
        state.delivery_checks.extend(guards)
        state.source = "synthetic-source"
        state.release = "synthetic-release"
        await send({"type": "http.response.start", "status": 200, "headers": []})
        for i in range(3):
            await send(
                {"type": "http.response.body", "body": bytes([i]), "more_body": i < 2}
            )

    async def receive():
        raise AssertionError("Unexpected input")

    async def send(message):
        sent.append(message)

    scope = {
        "type": "http",
        "method": "GET",
        "app": SimpleNamespace(
            state=SimpleNamespace(db2_closers=anyio.CapacityLimiter(2))
        ),
        "path": "/api/v2/programs",
        "headers": [],
    }
    await _RequestContext(stream, "db2")(scope, receive, send)


LIVE = 10**25


@pytest.mark.parametrize("cutoff,status", [(0, 401), (0, 404), (None, 503)])
def test_before_headers_fail_closed_without_release_metadata(cutoff, status):
    sent = []
    asyncio.run(
        exercise([Guard([LIVE]), Guard([cutoff], 404 if status == 404 else 401)], sent)
    )
    start, body = sent
    assert start["status"] == status
    headers = dict(start["headers"])
    assert b"x-release-id" not in headers and b"x-source-id" not in headers
    assert b"no-store" in headers[b"cache-control"]
    assert headers[b"x-db-mode"] == b"db2"
    assert set(json.loads(body["body"])) == {"error"}


@pytest.mark.parametrize("allowed", [0, 1, 2])
@pytest.mark.parametrize("cutoff", [0, None])
def test_no_later_chunk_after_expiry_or_lost_transaction(allowed, cutoff):
    sent = []
    guards = [Guard([LIVE] * 4), Guard([LIVE] * (allowed + 1) + [cutoff])]
    with pytest.raises(RuntimeError, match="^delivery_closed$"):
        asyncio.run(exercise(guards, sent))
    assert sent[0]["status"] == 200
    assert [m["body"] for m in sent[1:]] == [bytes([i]) for i in range(allowed)]


def test_each_live_frame_reaches_the_transport():
    sent = []
    asyncio.run(exercise([Guard([LIVE] * 4)], sent))
    assert len(sent) == 4 and sent[0]["status"] == 200
    assert dict(sent[0]["headers"])[b"x-release-id"] == b"synthetic-release"
    assert [m["body"] for m in sent[1:]] == [bytes([i]) for i in range(3)]
    assert not sent[-1]["more_body"]


def test_logging_cannot_delay_the_checked_start(monkeypatch):
    # A slow synchronous handler must only run after the server has received
    # the headers. If the deadline passes during logging, withhold the body.
    sent = []
    observed = []

    def log_start(*args):
        observed.append([frame["type"] for frame in sent])

    monkeypatch.setattr("andromeda_api.main.logger.info", log_start)
    with pytest.raises(RuntimeError, match="^delivery_closed$"):
        asyncio.run(exercise([Guard([LIVE, 0])], sent))
    assert observed == [["http.response.start"]]
    assert len(sent) == 1 and sent[0]["status"] == 200


@pytest.mark.parametrize("unsupported", [200, 418])
def test_unrecognized_delivery_status_is_unavailable_without_trace(unsupported):
    sent = []
    asyncio.run(exercise([Guard([0], unsupported)], sent))
    start, body = sent
    assert start["status"] == 503
    headers = dict(start["headers"])
    assert b"x-release-id" not in headers and b"x-source-id" not in headers
    assert json.loads(body["body"])["error"]["code"] == "database_unavailable"
