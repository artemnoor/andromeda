"""Lossless PostgreSQL JSON numbers without changing interpreter or connection settings."""

import json
from decimal import Decimal, InvalidOperation

MAX_INTEGER_DIGITS = 131072
MAX_FRACTION_DIGITS = 16383


def _integer(text):
    digits = len(text) - int(text.startswith("-"))
    if digits <= 19:
        return int(text)
    if digits > MAX_INTEGER_DIGITS:
        raise ValueError("number exceeds PostgreSQL numeric bounds")
    # PostgreSQL renders integral numeric values without a decimal point.
    # No bigint has this many digits. Keep the exact decimal representation.
    return Decimal(text)


def loads_exact(source, **options):
    try:
        return json.loads(source, parse_int=_integer, parse_float=Decimal, **options)
    except InvalidOperation as exc:
        raise ValueError("invalid numeric exponent") from exc
