"""Small, reviewable source maps between deliveries. Never infer a new subject."""

from __future__ import annotations

import os
from collections.abc import Mapping
from pathlib import Path
from tempfile import NamedTemporaryFile
from uuid import UUID

from .codec import ContractError, parse_json, render_json
from .fields import TYPES, nonempty


def _check_receipt(key, prior, loc):
    """Check the adapter's typed binding. The database checks the target itself."""
    if isinstance(prior, Mapping) and prior.get("source_key") != key:
        raise ContractError(f"{loc} requires its original source key")
    try:
        valid = (
            nonempty(key)
            and isinstance(prior, Mapping)
            and nonempty(prior.get("kind"))
            and type(prior.get("schema_version")) is int
            and 1 <= prior["schema_version"] < 10**9
            and all(
                TYPES["uuid"].valid(prior.get(k), {})
                for k in ("entity_id", "version_id")
            )
        )
    except ValueError:
        valid = False
    if not valid:
        raise ContractError(f"{loc} requires a matching typed receipt")


def _require_compatible_binding(prior, kind, version, loc):
    if prior["kind"] != kind or prior["schema_version"] > version:
        raise ContractError(f"{loc} requires a matching typed receipt")


def _compact(receipts):
    if not isinstance(receipts, Mapping):
        raise ContractError("bindings must map source keys to typed receipts")
    result = {}
    for number, (key, value) in enumerate(receipts.items(), 1):
        _check_receipt(key, value, f"binding {number}")
        result[key] = {
            "source_key": key,
            "kind": value["kind"],
            "schema_version": value["schema_version"],
            "entity_id": str(UUID(str(value["entity_id"]))),
            "version_id": str(UUID(str(value["version_id"]))),
        }
    return result


def load_bindings(path: str | Path) -> dict:
    """Read a private UTF-8 map, checking every key, UUID and version."""
    return _compact(parse_json(Path(path).read_text(encoding="utf-8-sig")))


def save_bindings(path: str | Path, written: Mapping, *, prior=None) -> dict:
    """Publish a new, compact local map. An identical retry is a no-op.

    Use a different filename per delivery, and one map per owner and source
    namespace. A partial batch must not discard the untouched bindings.
    """
    result = {} if prior is None else _compact(prior)
    updates = _compact(written)
    if not updates:
        raise ContractError("no written bindings")
    for number, (key, row) in enumerate(updates.items(), 1):
        if key in result:
            old = result[key]
            _require_compatible_binding(
                old, row["kind"], row["schema_version"], f"update {number}"
            )
            if row["entity_id"] != old["entity_id"]:
                raise ContractError(f"update {number} would reassign an existing key")
        result[key] = row
    target = Path(path)
    data = (render_json(result) + "\n").encode("utf-8")
    # Readers must never see a partially written map. A same-directory hard
    # link either installs the completed file or leaves an existing one alone.
    tmp = None
    try:
        with NamedTemporaryFile(dir=target.parent, delete=False) as stream:
            tmp = Path(stream.name)
            stream.write(data)
            stream.flush()
            os.fsync(stream.fileno())
        try:
            os.link(tmp, target)
        except FileExistsError:
            if target.read_bytes() != data:
                raise
    finally:
        if tmp is not None:
            tmp.unlink(missing_ok=True)
    return result
