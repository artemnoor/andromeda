"""Lossless numbers at the PostgreSQL and CLI boundaries."""

from __future__ import annotations

import json
from decimal import Decimal

from andromeda_db2.json_codec import (
    MAX_FRACTION_DIGITS,
    MAX_INTEGER_DIGITS,
    loads_exact,
)


class ContractError(ValueError):
    """Diagnostic includes a field path without echoing the observed record."""


def decimal_text(value: Decimal) -> str:
    """Check PostgreSQL numeric bounds before expanding an exponent."""
    if (
        not value.is_finite()
        or value.adjusted() >= MAX_INTEGER_DIGITS
        or value.as_tuple().exponent < -MAX_FRACTION_DIGITS
    ):
        raise ContractError("expected a finite PostgreSQL numeric")
    return format(value, "f")


def _pairs(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ContractError(f"duplicate key {key!r}")
        result[key] = value
    return result


def _invalid_constant(_):
    raise ContractError("JSON numbers must be finite")


def parse_json(source: str):
    return loads_exact(
        source, object_pairs_hook=_pairs, parse_constant=_invalid_constant
    )


def render_json(value) -> str:
    """Emit exact decimal constraints as JSON numbers, including in generated SQL.

    The standard encoder handles keys, escaping and all other scalar types.
    It cannot encode Decimal without transforming it to a float or a string.
    """

    def encode(v, spaces):
        if type(v) is int and v.bit_length() > 63:
            return decimal_text(Decimal(v))
        if isinstance(v, Decimal):
            return decimal_text(v)
        if isinstance(v, dict) and v:
            if not all(isinstance(k, str) for k in v):
                raise TypeError("expected JSON string keys")
            left, right = "{", "}"
            items = (
                json.dumps(k, ensure_ascii=False) + ": " + encode(v[k], spaces + 2)
                for k in sorted(v)
            )
        elif isinstance(v, list) and v:
            left, right = "[", "]"
            items = (encode(x, spaces + 2) for x in v)
        else:
            return json.dumps(v, ensure_ascii=False, allow_nan=False)
        indent = "\n" + " " * spaces
        return left + indent + "  " + ("," + indent + "  ").join(items) + indent + right

    return encode(value, 0)
