"""Lossless delimited inputs. Names are mapped explicitly, never guessed from cell values."""

from __future__ import annotations

import csv
from collections.abc import Mapping
from io import StringIO

from .codec import ContractError, parse_json
from .fields import TYPES

COLUMNS = {
    "kind": "text",
    "version": "integer",
    "key": "text",
    "observation_id": "uuid",
    "decision_id": "uuid",
    "entity_id": "uuid",
    "supersedes_version_id": "uuid",
    "partners": "texts",
    "valid_from": "date",
    "valid_to": "date",
    "valid_from_open": "boolean",
    "valid_to_open": "boolean",
}


def _delimiter(value):
    if value not in (",", ";", "\t"):
        raise ContractError("choose a comma, semicolon or tab separator")
    return value


def template(contract, delimiter=",") -> str:
    """One header and the kind/version for the first row. No mock identifiers."""
    dest = StringIO(newline="")
    writer = csv.writer(dest, delimiter=_delimiter(delimiter), lineterminator="\n")
    header = [*COLUMNS, *("fields." + k for k in sorted(contract.spec()["fields"]))]
    writer.writerow(header)
    writer.writerow([contract.kind, contract.version, *([""] * (len(header) - 2))])
    return dest.getvalue()


def header_map(columns):
    if columns is None:
        columns = {}
    if not isinstance(columns, Mapping) or not all(
        isinstance(k, str) and isinstance(v, str) for k, v in columns.items()
    ):
        raise ContractError("columns must map input names to header names")
    return dict(columns)


def _names(header, columns, allowed, unused, *, composite=False):
    unused.difference_update(header)
    names = [columns.get(name, name) for name in header]
    if not header or not all(header) or len(set(names)) != len(header):
        raise ContractError("missing or duplicate column")
    if unknown := set(names) - allowed:
        raise ContractError("unknown columns: " + ", ".join(sorted(unknown)))
    if not composite and "key" not in names:
        raise ContractError("missing key column")
    return names


def _allowed(schema, pinned):
    allowed = set(COLUMNS)
    if pinned:
        allowed.difference_update({"kind", "version"})
    for fields in schema.values():
        allowed.update("fields." + field for field in fields)
    return allowed


def check_bindings(columns, contract, key_field, keys):
    """Check a pinned layout without opening or reading any data rows."""
    fields = contract.spec()["fields"]
    names = _names(
        list(columns),
        columns,
        _allowed({contract: fields}, True),
        set(),
        composite=bool(keys.primary),
    )
    missing = [
        k
        for k, rule in fields.items()
        if rule.get("required", True)
        and k != key_field
        and k not in keys.groups
        and "fields." + k not in names
    ]
    if missing:
        raise ContractError("unmapped required fields: " + ", ".join(sorted(missing)))


def _cell(value, name, typ):
    try:
        return TYPES[typ].cell(value)
    except (ValueError, TypeError, ArithmeticError):
        raise ContractError(f"invalid {typ} in column {name}") from None


def records(stream, contracts, resolve, delimiter, columns, unused, *, sheet=None):
    """Yield data or a row error. Never echo the original data in diagnostics."""
    schema = {c: c.spec()["fields"] for c in contracts}
    allowed = _allowed(schema, sheet is not None)
    reader = csv.reader(stream, delimiter=_delimiter(delimiter), strict=True)
    try:
        header = next(reader, [])
        if sheet is None:
            names = _names(header, columns, allowed, unused)
        elif len(set(header)) != len(header) or set(header) != sheet.headers:
            raise ContractError("layout must bind every input column exactly once")
        for row in reader:
            if not row:
                continue
            if len(row) != len(header):
                yield ContractError(f"expected {len(header)} columns, got {len(row)}")
                continue
            try:
                if sheet is not None:
                    cells = dict(zip(header, row, strict=True))
                    raw = {
                        dest: cells[src]
                        for src, dest in columns.items()
                        if cells[src] != ""
                    }
                else:
                    raw = {k: v for k, v in zip(names, row, strict=True) if v != ""}
                data = {
                    k: _cell(v, k, COLUMNS[k]) for k, v in raw.items() if k in COLUMNS
                }
                contract = (
                    sheet.resolve(data, cells) if sheet is not None else resolve(data)
                )
                rules = schema[contract]
                data["kind"] = contract.kind
                data["version"] = contract.version
                fields = {}
                for name, value in raw.items():
                    if name in COLUMNS:
                        continue
                    key = name.removeprefix("fields.")
                    if key not in rules:
                        raise ContractError(
                            f"column {name} is absent from {contract.kind} v{contract.version}"
                        )
                    if sheet is not None and key in sheet.local:
                        fields[key] = sheet.link(key, value, rules[key])
                    else:
                        fields[key] = _cell(value, name, rules[key]["type"])
                if sheet is not None and sheet.keys.groups:
                    fields.update(sheet.grouped_links(cells, rules))
                if sheet is not None and sheet.key_field is not None:
                    fields[sheet.key_field] = raw["key"]
                if sheet is not None and not fields:
                    raise ContractError(
                        "record requires a nonempty field object. Supply a field or "
                        "keep the source key as a text field with --key-field or "
                        "key_field in the table definition."
                    )
                data["fields"] = fields
                yield data
            except ContractError as exc:
                yield exc
    except csv.Error:
        raise ContractError(f"malformed table at line {reader.line_num}") from None


def json_lines(stream):
    for line in stream:
        if line.strip():
            try:
                yield parse_json(line)
            except ValueError as exc:
                yield ContractError(str(exc))
