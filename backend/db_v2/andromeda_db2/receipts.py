"""Verify the value of an accepted fact against its versioned JSON digest.

Pass the UTF-8 bytes from PostgreSQL's prv.canonical_value(...)::text.
This validates the value only. Permission, provenance, applicable dates and
the status of a receipt are checked by the database when reading a fact.
"""

from __future__ import annotations

import hashlib
import json
from decimal import Decimal, InvalidOperation
from typing import Any


def _pairs(items: list[tuple[str, Any]]) -> dict[str, Any]:
    value = dict(items)
    if len(value) != len(items):
        raise ValueError("Repeated JSON key")
    return value


def _quote(s: str) -> str:
    if "\x00" in s:
        raise ValueError("Nul in JSON string")
    return json.dumps(s, ensure_ascii=False)


def _wire(value: Any) -> str:
    if isinstance(value, dict):
        return (
            "{"
            + ",".join(_quote(k) + ":" + _wire(value[k]) for k in sorted(value))
            + "}"
        )
    if isinstance(value, list):
        return "[" + ",".join(map(_wire, value)) + "]"
    if isinstance(value, Decimal):
        if (
            not value.is_finite()
            or value.adjusted() > 131071
            or value.as_tuple().exponent < -16383
        ):
            raise ValueError("Invalid PostgreSQL numeric")
        if not value:
            return "0"
        text = format(value, "f")
        return text.rstrip("0").rstrip(".") if "." in text else text
    if isinstance(value, str):
        return _quote(value)
    return json.dumps(value, allow_nan=False)


def receipt_value_bytes(raw_json: bytes, *, canonicalization_version: str) -> bytes:
    """Version 1 requires the original jsonb::text bytes. Version 2 is portable."""
    if canonicalization_version not in ("1", "2"):
        raise ValueError("Unknown canonicalization version")
    try:
        value = json.loads(
            raw_json.decode("utf-8"),
            parse_int=Decimal,
            parse_float=Decimal,
            parse_constant=Decimal,
            object_pairs_hook=_pairs,
        )
    except InvalidOperation as exc:
        raise ValueError("Invalid PostgreSQL numeric") from exc
    wire = _wire(value).encode("utf-8")
    return raw_json if canonicalization_version == "1" else wire


def receipt_value_digest(raw_json: bytes, *, canonicalization_version: str) -> str:
    """Recompute value_digest using the stored receipt version."""
    data = receipt_value_bytes(
        raw_json, canonicalization_version=canonicalization_version
    )
    return hashlib.sha256(data).hexdigest()
