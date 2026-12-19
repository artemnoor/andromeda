"""The offline field vocabulary. PostgreSQL independently enforces the same rules."""

from __future__ import annotations

import re
from collections.abc import Callable
from dataclasses import dataclass
from datetime import date, datetime
from decimal import Decimal
from uuid import UUID

from sqlalchemy import BigInteger, Boolean, Date, DateTime, Numeric, Text
from sqlalchemy.dialects.postgresql import ARRAY
from sqlalchemy.dialects.postgresql import UUID as PG_UUID

from .client import wire
from .codec import decimal_text, parse_json

_INSTANT = re.compile(
    r"[0-9]{4}-[0-9]{2}-[0-9]{2}T(?:[01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9]"
    r"(?:\.[0-9]{1,6})?(?:Z|[+-](?:0[0-9]|1[0-5]):[0-5][0-9])"
)
_DECIMAL = re.compile(r"-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?")


def nonempty(value) -> bool:
    return isinstance(value, str) and bool(value.strip()) and "\x00" not in value


def int64(value) -> bool:
    return type(value) is int and -(2**63) <= value < 2**63


def _text(v, rule):
    return nonempty(v) and len(v) <= rule.get("max_length", len(v))


def _text_schema(field):
    item = {"type": "string", "minLength": 1, "pattern": r"\S"}
    if "max_length" in field:
        item["maxLength"] = field["max_length"]
    return item


def _references(v, rule):
    return (
        isinstance(v, (list, tuple))
        and bool(v)
        and all(_uuid(i, rule) for i in v)
        and len({str(i).lower() for i in v}) == len(v)
    )


def _uuid(v, _):
    return isinstance(v, UUID) or (nonempty(v) and str(UUID(v)) == v.lower())


def _uuid_schema(_):
    return {"type": "string", "format": "uuid"}


def _within(v, rule):
    return ("min" not in rule or v >= rule["min"]) and (
        "max" not in rule or v <= rule["max"]
    )


def _decimal(v, rule):
    if isinstance(v, Decimal):
        decimal_text(v)
        return _within(v, rule)
    if type(v) is int or (isinstance(v, str) and _DECIMAL.fullmatch(v)):
        number = Decimal(v)
        decimal_text(number)
        return _within(number, rule)
    return False


def _decimal_schema(rule):
    item = {
        "oneOf": [
            {"type": "number"},
            {"type": "string", "pattern": "^" + _DECIMAL.pattern + "$"},
        ]
    }
    for key in ("min", "max"):
        if key in rule:
            item["oneOf"][0][key + "imum"] = rule[key]
            item["x-" + key] = rule[key]
    return item


def _date(value, _):
    if type(value) is date:
        return True
    return nonempty(value) and date.fromisoformat(value).isoformat() == value


def _instant(value, _):
    if isinstance(value, datetime):
        value = wire(value)
    return bool(
        nonempty(value)
        and _INSTANT.fullmatch(value)
        and datetime.fromisoformat(value).utcoffset() is not None
    )


def _literal(cell):
    if cell not in ("true", "false") and not re.fullmatch(r"-?(?:0|[1-9][0-9]*)", cell):
        raise ValueError()
    return parse_json(cell)


def _array(cell):
    values = parse_json(cell)
    if not isinstance(values, list):
        raise TypeError()
    return values


def _reference(cell):
    return (
        {"$ref": cell[1:]} if isinstance(cell, str) and cell.startswith("@") else cell
    )


@dataclass(frozen=True)
class FieldType:
    column: Callable
    valid: Callable
    schema: Callable
    order: Callable | None = None
    options: tuple[str, ...] = ()
    hint: str = ""
    cell: Callable = str


TYPES = {
    "text": FieldType(Text, _text, _text_schema, options=("max_length",)),
    "texts": FieldType(
        lambda: ARRAY(Text()),
        lambda v, r: (
            isinstance(v, (list, tuple)) and bool(v) and all(_text(x, r) for x in v)
        ),
        lambda r: {
            "type": "array",
            "items": _text_schema(r),
            "minItems": 1,
            "uniqueItems": False,
        },
        options=("max_length",),
        cell=_array,
    ),
    "enum": FieldType(
        Text,
        lambda v, r: nonempty(v) and v in r["values"],
        lambda r: {"type": "string", "enum": r["values"].copy()},
        options=("values",),
    ),
    "integer": FieldType(
        BigInteger,
        lambda v, r: int64(v) and _within(v, r),
        lambda r: {
            "type": "integer",
            "minimum": r.get("min", -(2**63)),
            "maximum": r.get("max", 2**63 - 1),
        },
        int,
        ("min", "max"),
        cell=_literal,
    ),
    "decimal": FieldType(
        Numeric,
        _decimal,
        _decimal_schema,
        Decimal,
        ("min", "max"),
        " as Decimal, integer or exact decimal string",
    ),
    "boolean": FieldType(
        Boolean,
        lambda v, _: type(v) is bool,
        lambda _: {"type": "boolean"},
        cell=_literal,
    ),
    "date": FieldType(
        Date, _date, lambda _: {"type": "string", "format": "date"}, date.fromisoformat
    ),
    "instant": FieldType(
        lambda: DateTime(timezone=True),
        _instant,
        lambda _: {
            "type": "string",
            "format": "date-time",
            "pattern": "^" + _INSTANT.pattern + "$",
        },
        datetime.fromisoformat,
        hint=" with UTC offset",
    ),
    "uuid": FieldType(PG_UUID, _uuid, _uuid_schema),
    "reference": FieldType(
        PG_UUID, _uuid, _uuid_schema, options=("target",), cell=_reference
    ),
    "references": FieldType(
        lambda: ARRAY(PG_UUID()),
        _references,
        lambda r: {
            "type": "array",
            "items": _uuid_schema(r),
            "minItems": 1,
            "uniqueItems": True,
        },
        options=("target",),
        cell=lambda cell: [_reference(value) for value in _array(cell)],
    ),
}
