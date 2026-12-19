"""Pin a source file to one schema and keep source-specific names outside the model."""

from __future__ import annotations

import csv
import json
from collections.abc import Mapping
from dataclasses import dataclass
from itertools import count
from pathlib import Path

from .codec import ContractError, parse_json
from .contract import Contract, valid_field_name
from .fields import nonempty
from .tabular import header_map, json_lines, records

SEPARATORS = {"comma": ",", "semicolon": ";", "tab": "\t"}


def default_separator(path):
    return "tab" if path and path.suffix.lower() == ".tsv" else "comma"


def layouts(value, paths):
    """Treat filenames as labels only. The caller chooses all input files."""
    if value is None:
        return {}
    if isinstance(value, (str, Path)):
        value = parse_json(Path(value).read_text(encoding="utf-8-sig"))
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

    @classmethod
    def from_spec(cls, path, spec, resolve):
        if not isinstance(spec, Mapping) or not (
            {"version", "kind", "columns"}
            <= spec.keys()
            <= {"version", "kind", "columns", "separator", "local", "key_field"}
        ):
            raise ContractError(
                "use kind, version and columns in layout, with optional separator, local and key_field"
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
        return cls(contract, columns, SEPARATORS[sep], frozenset(links), key_field)

    def resolve(self, data):
        if not nonempty(data.get("key")):
            raise ContractError("missing key")
        data["key"] = f"{self.contract.kind}:{data['key']}"
        return self.contract

    @staticmethod
    def link(raw, rule):
        def key(v):
            if not nonempty(v):
                raise ContractError("local reference requires a nonblank text key")
            return {"$ref": f"{rule['target']}:{v}"}

        if rule["type"] == "reference":
            return key(raw)
        try:
            values = parse_json(raw)
        except (ValueError, ArithmeticError):
            raise ContractError("local references require a JSON array") from None
        if not isinstance(values, list):
            raise ContractError("local references require a JSON array")
        return [key(v) for v in values]


def scaffold(
    path, kind, channel, key_column, output, separator=None, *, key_field=None
):
    """Draft an editable schema using the header alone. Never infer types from data."""
    path, output = Path(path), Path(output)
    if path.suffix.lower() not in (".csv", ".tsv"):
        raise ContractError("expected CSV or TSV input")
    separator = separator or default_separator(path)
    with path.open(encoding="utf-8-sig", newline="") as src:
        try:
            header = next(
                csv.reader(src, delimiter=SEPARATORS[separator], strict=True), []
            )
        except csv.Error:
            raise ContractError("malformed header") from None
    if not all(map(nonempty, header)) or len(set(header)) != len(header):
        raise ContractError("missing or duplicate column")
    if key_column not in header:
        raise ContractError("key column not found")
    columns = {key_column: "key"}
    fields = {}
    if key_field is not None:
        if not valid_field_name(key_field):
            raise ContractError("key_field requires a valid field name")
        fields[key_field] = {"type": "text", "description": key_column}
    reserved = set(header)
    generated = (f"column_{i}" for i in count(1))
    for label in header:
        if label == key_column:
            continue
        name = label
        if not valid_field_name(name) or name in fields:
            name = next(k for k in generated if k not in fields and k not in reserved)
        fields[name] = {"type": "text", "description": label}
        columns[label] = "fields." + name
    schema = {"kind": kind, "version": 1}
    contract = Contract({**schema, "channel": channel, "fields": fields})
    mapping = {path.name: {**schema, "columns": columns, "separator": separator}}
    if key_field is not None:
        mapping[path.name]["key_field"] = key_field
    output.mkdir()
    folder = output / "contracts"
    folder.mkdir()
    for dest, data in (
        (folder / f"{contract.kind}.json", contract.spec()),
        (output / "layout.json", mapping),
    ):
        with dest.open("x", encoding="utf-8", newline="\n") as out:
            json.dump(data, out, ensure_ascii=False, indent=2)
            out.write("\n")
