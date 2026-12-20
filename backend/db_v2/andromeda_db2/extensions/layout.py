"""Pin a source file to one schema and keep source-specific names outside the model."""

from __future__ import annotations

import csv
import re
from collections.abc import Mapping
from copy import deepcopy
from dataclasses import dataclass
from itertools import count
from pathlib import Path

from .codec import ContractError, parse_json, render_json
from .contract import Contract, valid_field_name
from .fields import nonempty
from .tabular import check_bindings, header_map, json_lines, records

SEPARATORS = {"comma": ",", "semicolon": ";", "tab": "\t"}


def default_separator(path):
    return "tab" if path and path.suffix.lower() == ".tsv" else "comma"


def _read_layout(value):
    if isinstance(value, (str, Path)):
        return parse_json(Path(value).read_text(encoding="utf-8-sig"))
    return value


def _namespace(value):
    if not isinstance(value, str) or not re.fullmatch("[a-z][a-z0-9_]{0,39}", value):
        raise ContractError("namespace must match [a-z][a-z0-9_]{0,39}")
    return value


def scoped_layout(layout, namespace):
    """Reuse a whole table mapping for another supplier without editing it."""
    name = _namespace(namespace)
    layout = _read_layout(layout)
    if not isinstance(layout, Mapping) or not layout:
        raise ContractError("a namespace requires a table layout")
    if any(not isinstance(s, Mapping) or "namespace" in s for s in layout.values()):
        raise ContractError("specify namespace on the layout or the input, not both")
    return {path: {**sheet, "namespace": name} for path, sheet in layout.items()}


def _source_key(namespace, kind, value):
    # A kind cannot contain a dot. The opaque source value never needs parsing.
    prefix = f"{namespace}." if namespace else ""
    return f"{prefix}{kind}:{value}"


def layouts(value, paths):
    """Treat filenames as labels only. The caller chooses all input files."""
    if value is None:
        return {}
    value = _read_layout(value)
    names = [p.name for p in paths]
    if (
        not isinstance(value, Mapping)
        or set(value) != set(names)
        or len(names) != len(set(names))
        or any(p.suffix.lower() not in (".csv", ".tsv") for p in paths)
    ):
        raise ContractError(
            "layout must name each distinct CSV or TSV input exactly once"
        )
    return value


class Sources:
    """Bind columns per input, or track one shared set of aliases across a bundle."""

    def __init__(self, paths, *, layout, delimiter, columns):
        self.paths = tuple(map(Path, paths))
        self.sheets = layouts(layout, self.paths)
        if self.sheets and (columns is not None or delimiter is not None):
            raise ContractError("choose a layout or global columns and separator")
        self.columns = header_map(columns)
        self.unused = set(self.columns)
        self.delimiter = delimiter

    def rows(self, path, stream, contracts, resolve):
        if self.sheets:
            sheet = Sheet.from_spec(path, self.sheets[path.name], resolve)
            return records(
                stream,
                (sheet.contract,),
                sheet.resolve,
                sheet.delimiter,
                sheet.columns,
                set(sheet.columns),
                sheet=sheet,
            )
        if path.suffix.lower() not in (".csv", ".tsv"):
            return json_lines(stream)
        sep = self.delimiter
        if sep is None:
            sep = SEPARATORS[default_separator(path)]
        return records(stream, contracts, resolve, sep, self.columns, self.unused)


@dataclass(frozen=True)
class Sheet:
    contract: Contract
    columns: dict
    delimiter: str
    local: frozenset[str]
    key_field: str | None
    namespace: str | None
    link_namespaces: dict[str, str | None]

    @classmethod
    def from_spec(cls, path, spec, resolve):
        if not isinstance(spec, Mapping) or not (
            {"version", "kind", "columns"}
            <= spec.keys()
            <= {
                "version",
                "kind",
                "columns",
                "separator",
                "local",
                "key_field",
                "namespace",
                "link_namespaces",
            }
        ):
            raise ContractError(
                "use kind, version and columns in layout, with optional separator, local, key_field, namespace and link_namespaces"
            )
        contract = resolve(spec)
        columns = header_map(spec["columns"])
        if not columns or "key" not in columns.values():
            raise ContractError("layout must map the source key")
        sep = spec.get("separator", default_separator(path))
        if not isinstance(sep, str) or sep not in SEPARATORS:
            raise ContractError("separator must be comma, semicolon or tab")
        links = spec.get("local", [])
        fields = contract.spec()["fields"]
        if (
            not isinstance(links, list)
            or not all(
                isinstance(k, str)
                and fields.get(k, {}).get("type") in ("reference", "references")
                and "fields." + k in columns.values()
                for k in links
            )
            or len(set(links)) != len(links)
        ):
            raise ContractError("local must list distinct mapped reference fields")
        key_field = spec.get("key_field")
        if "key_field" in spec and (
            not valid_field_name(key_field)
            or fields.get(key_field, {}).get("type") != "text"
            or "fields." + key_field in columns.values()
        ):
            raise ContractError("key_field requires an otherwise unmapped text field")
        check_bindings(columns, contract, key_field)
        name = _namespace(spec["namespace"]) if "namespace" in spec else None
        targets = spec.get("link_namespaces", {})
        if not isinstance(targets, Mapping) or not set(targets) <= set(links):
            raise ContractError(
                "link_namespaces must map local reference fields to namespaces"
            )
        overrides = {
            k: _namespace(v) if v is not None else None for k, v in targets.items()
        }
        return cls(
            contract,
            columns,
            SEPARATORS[sep],
            frozenset(links),
            key_field,
            name,
            overrides,
        )

    def resolve(self, data):
        if not nonempty(data.get("key")):
            raise ContractError("missing key")
        data["key"] = _source_key(self.namespace, self.contract.kind, data["key"])
        return self.contract

    def link(self, field, raw, rule):
        namespace = self.link_namespaces.get(field, self.namespace)

        def key(v):
            if not nonempty(v):
                raise ContractError("local reference requires a nonblank text key")
            return {"$ref": _source_key(namespace, rule["target"], v)}

        if rule["type"] == "reference":
            return key(raw)
        try:
            values = parse_json(raw)
        except (ValueError, ArithmeticError):
            raise ContractError("local references require a JSON array") from None
        if not isinstance(values, list):
            raise ContractError("local references require a JSON array")
        return [key(v) for v in values]


def _header(path, delimiter):
    if path.suffix.lower() not in (".csv", ".tsv"):
        raise ContractError("expected CSV or TSV input")
    with path.open(encoding="utf-8-sig", newline="") as src:
        try:
            header = next(csv.reader(src, delimiter=delimiter, strict=True), [])
        except csv.Error:
            raise ContractError("malformed header") from None
    if not header or not all(map(nonempty, header)) or len(set(header)) != len(header):
        raise ContractError("missing or duplicate column")
    return header


def _add_fields(header, columns, fields, *, optional):
    """Reuse the reviewed mapping, including generated names, through reordering."""
    reserved = set(header)
    generated = (f"column_{i}" for i in count(1))
    for label in header:
        if label in columns:
            continue
        name = label
        if not valid_field_name(name) or name in fields:
            name = next(k for k in generated if k not in fields and k not in reserved)
        fields[name] = {"type": "text", "description": label}
        if optional:
            fields[name]["required"] = False
        columns[label] = "fields." + name


def _write_draft(output, schemas, mapping):
    """Serialize exact numerics before creating a new output directory."""
    output = Path(output)
    files = {
        f"contracts/{name}.json": render_json(spec) for name, spec in schemas.items()
    }
    files["layout.json"] = render_json(mapping)
    output.mkdir()
    (output / "contracts").mkdir()
    for name, data in files.items():
        with (output / name).open("x", encoding="utf-8", newline="\n") as out:
            out.write(data + "\n")


def scaffold(
    path,
    kind,
    channel,
    key_column,
    output,
    separator=None,
    *,
    key_field=None,
    namespace=None,
):
    """Draft an editable schema using the header alone. Never infer types from data."""
    path = Path(path)
    separator = separator or default_separator(path)
    if separator not in SEPARATORS:
        raise ContractError("expected comma, semicolon or tab")
    header = _header(path, SEPARATORS[separator])
    if key_column not in header:
        raise ContractError("key column not found")
    columns = {key_column: "key"}
    fields = {}
    if key_field is not None:
        if not valid_field_name(key_field):
            raise ContractError("key_field requires a valid field name")
        fields[key_field] = {"type": "text", "description": key_column}
    _add_fields(header, columns, fields, optional=False)
    schema = {"kind": kind, "version": 1}
    contract = Contract({**schema, "channel": channel, "fields": fields})
    mapping = {path.name: {**schema, "columns": columns, "separator": separator}}
    if key_field is not None:
        mapping[path.name]["key_field"] = key_field
    if namespace is not None:
        mapping = scoped_layout(mapping, namespace)
    _write_draft(output, {contract.kind: contract.spec()}, mapping)


def _review_layout(layout, resolve):
    layout = _read_layout(layout)
    if not isinstance(layout, Mapping) or not all(isinstance(k, str) for k in layout):
        raise ContractError("a layout with named sources is required")
    paths = [Path(name) for name in layout]
    mapping = {name: deepcopy(sheet) for name, sheet in layouts(layout, paths).items()}
    sheets = {}
    for path in paths:
        sheet = Sheet.from_spec(path, mapping[path.name], resolve)
        sheets[path.name] = sheet
    return mapping, sheets


def select_tables(layout, paths, resolve):
    """Explicit opt-in to a subset. Check the original layout before selecting names."""
    mapping, _ = _review_layout(layout, resolve)
    names = {Path(p).name for p in paths}
    if not names <= mapping.keys():
        raise ContractError("layout is missing a requested input")
    return {name: mapping[name] for name in names}


def evolve(path, layout, output, contracts, resolve):
    """Publish a draft containing all supplied versions and one additive successor."""
    path = Path(path)
    mapping, sheets = _review_layout(layout, resolve)
    if path.name not in sheets:
        raise ContractError("the updated table must keep its source filename")
    target = sheets[path.name]
    parent = target.contract
    latest = max(c.version for c in contracts if c.kind == parent.kind)
    if any(
        s.contract.kind == parent.kind and s.contract.version != latest
        for s in sheets.values()
    ):
        raise ContractError(
            "all sheets of this type must use the latest version in the bundle"
        )
    header = _header(path, target.delimiter)
    if not target.columns.keys() <= set(header):
        raise ContractError("missing previous columns, review renames explicitly")
    if target.columns.keys() == set(header):
        raise ContractError("no new columns")
    spec = parent.spec()
    spec["version"] += 1
    columns = dict(target.columns)
    _add_fields(header, columns, spec["fields"], optional=True)
    successor = Contract(spec)
    successor.successor_fields(parent)
    for name, sheet in sheets.items():
        if sheet.contract.kind == parent.kind:
            mapping[name]["version"] = successor.version
    mapping[path.name]["columns"] = columns
    schemas = {f"{c.kind}.v{c.version}": c.spec() for c in (*contracts, successor)}
    _write_draft(output, schemas, mapping)
    return successor
