"""Lossless source keys for a scalar code or an ordered group of columns."""

from __future__ import annotations

import json
from collections.abc import Mapping
from dataclasses import dataclass

from .codec import ContractError, parse_json
from .fields import nonempty


def key_columns(headings):
    """Check headings before opening any records or writing a draft."""
    if (
        not isinstance(headings, (list, tuple))
        or len(headings) < 2
        or not all(map(nonempty, headings))
        or len(set(headings)) != len(headings)
    ):
        raise ContractError("a composite key needs at least two distinct column names")
    return tuple(headings)


def link_columns(headings):
    """A link may reuse just one previously mapped heading."""
    if (
        isinstance(headings, (tuple, list))
        and len(headings) == 1
        and nonempty(headings[0])
    ):
        return tuple(headings)
    return key_columns(headings)


def source_key(namespace, kind, value, width=1):
    """Keep scalar bindings byte-for-byte, even for JSON-looking codes.

    The kind cannot contain ':' or '#'. A distinct delimiter before the
    ordered JSON tuple prevents collisions with any previous scalar key.
    """
    prefix = f"{namespace}." if namespace else ""
    if width == 1:
        if not nonempty(value):
            raise ContractError("local reference requires a nonblank text key")
        return f"{prefix}{kind}:{value}"
    if (
        not isinstance(value, (tuple, list))
        or len(value) != width
        or not all(map(nonempty, value))
    ):
        raise ContractError(f"composite key requires {width} nonblank text parts")
    data = json.dumps(value, ensure_ascii=False, separators=(",", ":"))
    return f"{prefix}{kind}#{data}"


def link_value(namespace, kind, raw, *, many, width):
    """A single code stays literal. Groups and lists in one cell use JSON."""
    if many or width > 1:
        try:
            raw = parse_json(raw)
        except (ValueError, ArithmeticError):
            raise ContractError("local references require a JSON array") from None
        if not isinstance(raw, list):
            raise ContractError("local references require a JSON array")

    def link(key):
        return {"$ref": source_key(namespace, kind, key, width)}

    return [link(key) for key in raw] if many else link(raw)


@dataclass(frozen=True)
class KeyLayout:
    """Physical columns may participate both in a row key and in its links."""

    primary: tuple[str, ...]
    groups: dict[str, tuple[str, ...]]
    widths: dict[str, int]

    @classmethod
    def from_spec(cls, spec, columns, fields, links):
        primary = key_columns(spec["key_columns"]) if "key_columns" in spec else ()
        if primary:
            if "key" in columns.values() or "key_field" in spec:
                raise ContractError("choose a single key or key_columns, not both")
            if not set(primary) <= columns.keys():
                raise ContractError("key_columns must name mapped source columns")
        elif "key" not in columns.values():
            raise ContractError("layout must map the source key")

        groups = spec.get("link_columns", {})
        widths = spec.get("link_widths", {})
        if (
            not isinstance(groups, Mapping)
            or not isinstance(widths, Mapping)
            or not groups.keys() | widths.keys() <= set(links)
            or groups.keys() & widths.keys()
        ):
            raise ContractError("use one key mapping per local reference")
        if any(type(w) is not int or w < 2 for w in widths.values()):
            raise ContractError("link_widths must specify at least two parts")
        for field in groups:
            if (
                fields[field]["type"] != "reference"
                or "fields." + field in columns.values()
            ):
                raise ContractError(
                    "link_columns requires an otherwise unmapped single reference"
                )
        return cls(
            primary,
            {f: link_columns(labels) for f, labels in groups.items()},
            dict(widths),
        )

    def grouped(self, cells):
        for name, headings in self.groups.items():
            parts = [cells[label] for label in headings]
            if all(value == "" for value in parts):
                continue
            if not all(map(nonempty, parts)):
                raise ContractError(
                    f"incomplete reference {name}, provide every key column"
                )
            yield name, parts
