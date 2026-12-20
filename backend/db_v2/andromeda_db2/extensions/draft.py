"""Draft several related tables at once, using the existing source and type rules."""

from __future__ import annotations

from pathlib import Path

from .bundle import Bundle
from .codec import ContractError
from .columns import Column
from .contract import _unknown, read_definition
from .fields import nonempty
from .keys import link_columns
from .layout import NewTable, _write_draft

_TABLE = {
    "kind",
    "file",
    "key",
    "fields",
    "metadata",
    "channel",
    "key_field",
    "namespace",
    "separator",
}


def _mapping(value, name, allowed=None):
    if not isinstance(value, dict):
        raise ContractError(f"{name} must be an object")
    if allowed is not None and (errors := list(_unknown(value, allowed, name))):
        raise ContractError(", ".join(errors))
    return value


def _bindings(spec):
    choices = dict(_mapping(spec.get("metadata", {}), "metadata"))
    if not all(nonempty(v) for v in choices.values()):
        raise ContractError("metadata must map column names to attribute names")
    for name, raw in _mapping(spec.get("fields", {}), "fields").items():
        rule = dict(_mapping(raw, f"fields.{name}"))
        column = rule.pop("column", None)
        if isinstance(column, list):
            column = link_columns(column)
        elif not nonempty(column):
            raise ContractError(f"fields.{name}.column needs a source heading")
        if column in choices:
            raise ContractError(f"repeated mapping of column {column!r}")
        if "source" in rule:
            if not nonempty(rule["source"]):
                raise ContractError(f"fields.{name}.source needs a table name")
            rule.setdefault("type", "reference")
        source = rule.pop("source", None)
        choices[column] = Column(name, rule, source)
    return choices


def _tables(spec):
    _mapping(spec, "bundle", {"channel", "tables"})
    tables = spec.get("tables")
    if not isinstance(tables, list) or not tables:
        raise ContractError("provide a nonempty tables list")
    known = set()
    result = {}
    for number, item in enumerate(tables, 1):
        label = f"tables[{number}]"
        _mapping(item, label, _TABLE)
        name = item.get("file")
        if (
            not nonempty(name)
            or any(c in name for c in "/\\:")
            or Path(name).suffix.lower() not in (".csv", ".tsv")
        ):
            raise ContractError(
                f"{label}.file must be a CSV or TSV filename without directories"
            )
        if name.casefold() in known:
            raise ContractError(f"duplicate table filename {name!r}")
        known.add(name.casefold())
        if not nonempty(item.get("kind")) or "key" not in item:
            raise ContractError(f"{label} needs kind and key")
        try:
            result[name] = NewTable(
                kind=item["kind"],
                channel=item.get("channel", spec.get("channel")),
                key_column=item["key"],
                key_field=item.get("key_field"),
                separator=item.get("separator"),
                namespace=item.get("namespace"),
                bindings=_bindings(item),
            )
        except ContractError as exc:
            raise ContractError(f"{name} {exc}") from exc
    return result


def scaffold_bundle(
    definition: str | Path,
    output: str | Path,
    *,
    input_dir: str | Path | None = None,
    strict: bool = False,
) -> dict:
    """Check links in any table order before writing a fresh draft.

    The definition describes the first version of each type. It only names
    sibling CSV/TSV files. Use the reviewed package for subsequent loads.
    No data rows, approvals or SQL are written to the draft.
    """
    definition = Path(definition)
    if type(strict) is not bool:
        raise ContractError("strict must be a boolean")
    if definition.suffix.lower() not in (".toml", ".json"):
        raise ContractError("expected a TOML or JSON package definition")
    tables = _tables(read_definition(definition))
    root = (definition.parent if input_dir is None else Path(input_dir)).resolve(
        strict=True
    )
    paths, contracts, layout, generated = [], [], {}, {}
    for name, table in sorted(tables.items()):
        path = root / name
        if not path.is_file() or path.resolve().parent != root:
            raise ContractError(f"expected a file in the input directory: {name}")
        try:
            contract, sheet = table.draft(path, tables)
        except ContractError as exc:
            raise ContractError(f"{name} {exc}") from exc
        named = {v.name for v in table.bindings.values() if isinstance(v, Column)}
        extra = set(contract.spec()["fields"]) - named - {table.key_field}
        if extra:
            if strict:
                unmapped = [
                    src
                    for src, dest in sheet["columns"].items()
                    if dest.removeprefix("fields.") in extra
                    and dest.startswith("fields.")
                ]
                raise ContractError(f"{name} unmapped columns: {', '.join(unmapped)}")
            generated[name] = sorted(extra)
        contracts.append(contract)
        layout[name] = sheet
        paths.append(path)
    package = Bundle(contracts)
    summary = package.plan(*paths, layout=layout, preview=True)
    summary["generated_fields"] = generated
    schemas = {f"{c.kind}.v{c.version}": c.spec() for c in package.contracts}
    _write_draft(output, schemas, layout)
    return summary
