"""Confirm DB2 profile scores and presentation against the active release."""

from __future__ import annotations

import json
import subprocess
from datetime import UTC, datetime
from pathlib import Path
from typing import TYPE_CHECKING

from .prof_test_results import ProfTestResultError, ProfTestResultStoreUnavailable

if TYPE_CHECKING:
    from andromeda_db2.compat import ReplayReceipt, Snapshot


def verify_result(reader: Snapshot, payload: dict) -> ReplayReceipt:
    """A saved client document is never evidence of a computed score on its own."""
    from andromeda_db2.compat import ReplayReceipt
    from andromeda_db2.sandbox.runtime import local_env, node

    if payload.get("releaseKey") != reader.metadata["release_key"]:
        raise ProfTestResultError(
            409, "stale_release", "The profile publication is no longer current."
        )
    inputs = reader.replay_inputs()
    inputs["snapshot"] = payload
    # This application runs from a Product checkout. Missing frontend, changed
    # calculation code and unavailable Node all keep the public response closed.
    web = Path(__file__).resolve().parents[6] / "frontend"
    try:
        proc = subprocess.run(
            [node(), "scripts/verify-db2-result.mjs", "--receipt"],
            cwd=web,
            env=local_env(),
            input=json.dumps(
                inputs, allow_nan=False, ensure_ascii=False, separators=(",", ":")
            ).encode(),
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            timeout=5,
            check=False,
        )
    except (OSError, RuntimeError, ValueError, subprocess.TimeoutExpired):
        raise ProfTestResultStoreUnavailable from None
    if proc.returncode == 10:
        raise ProfTestResultError(
            422,
            "invalid_result_snapshot",
            "The saved result does not match the answers and active profiles.",
        )
    if proc.returncode:
        raise ProfTestResultStoreUnavailable
    try:
        receipt = json.loads(proc.stdout)
        if receipt["version"] != inputs["questionnaire"]["version"]:
            raise ProfTestResultStoreUnavailable
        computed = datetime.fromisoformat(receipt["computed"])
        formed = datetime.fromisoformat(receipt["formed"])
        if computed.tzinfo != UTC or formed.tzinfo != UTC or formed < computed:
            raise ProfTestResultStoreUnavailable
        return ReplayReceipt(receipt["version"], computed, formed)
    except (TypeError, KeyError, ValueError):
        raise ProfTestResultStoreUnavailable from None
