"""Compile explicit field choices and source links without reading sample rows."""

from __future__ import annotations

from collections.abc import Mapping
from copy import deepcopy
from dataclasses import dataclass
from itertools import count

from .codec import ContractError
from .contract import valid_field_name
from .keys import key_columns
from .tabular import COLUMNS


@dataclass(frozen=True)
class Column:
    """Map one input heading to a named typed field in the new contract."""

    name: str
    rule: Mapping
    source: str | None = None

    @classmethod
    def link(cls, name: str, table: str, *, many: bool = False, **options) -> Column:
        """Resolve keys in the kind and namespace of the specified input sheet."""
        if not isinstance(table, str) or not table or type(many) is not bool:
            raise ContractError("a local link needs a table name and a boolean many")
        return cls(
            name, {**options, "type": "references" if many else "reference"}, table
        )


def _reference(sheet, targets, binding, rule, label):
    name, source = binding.name, binding.source
    if not isinstance(source, str) or source not in targets:
        raise ContractError(f"unknown source table {source!r} for {name}")
    target = targets[source]
    if rule.get("type") not in ("reference", "references"):
        raise ContractError(f"{name} must be a reference to link to a table")
    if rule.setdefault("target", target.contract.kind) != target.contract.kind:
        raise ContractError(f"{name} target does not match {source!r}")
    width = len(target.keys.primary) or 1
    if isinstance(label, tuple):
        if rule["type"] != "reference" or len(label) != width:
            raise ContractError(
                f"{name} requires a single reference to {width} key columns"
            )
        sheet.setdefault("link_columns", {})[name] = list(label)
    elif width > 1:
        sheet.setdefault("link_widths", {})[name] = width
    sheet.setdefault("local", []).append(name)
    if target.namespace != sheet.get("namespace"):
        sheet.setdefault("link_namespaces", {})[name] = target.namespace


def bind_columns(header, sheet, fields, targets, bindings, *, additive):
    """Keep earlier mappings stable and reserve explicit names before generating any."""
    columns = sheet["columns"]
    if bindings is None:
        bindings = {}
    if not isinstance(bindings, Mapping):
        raise ContractError("bindings must map new headings to columns")

    def define(label, name, rule, choice=None):
        if additive and rule.setdefault("required", False) is not False:
            raise ContractError(f"new field {name} must be optional")
        if choice is not None and choice.source is not None:
            _reference(sheet, targets, choice, rule, label)
        if isinstance(label, tuple):
            rule.setdefault("description", ", ".join(label))
        else:
            rule.setdefault("description", label)
            columns[label] = "fields." + name
        fields[name] = rule

    for label, choice in bindings.items():
        if isinstance(label, tuple):
            key_columns(label)
            if (
                not set(label) <= set(header)
                or not isinstance(choice, Column)
                or choice.source is None
            ):
                raise ContractError(
                    "a column group must link existing headings to a source table"
                )
        elif label not in header or label in columns:
            raise ContractError(f"expected a new, unmapped column {label!r}")
        if isinstance(choice, str):
            if (
                additive
                or choice not in COLUMNS
                or choice in ("key", "kind", "version")
            ):
                raise ContractError(f"invalid metadata column {choice!r}")
            if choice in columns.values():
                raise ContractError(f"duplicate metadata column {choice!r}")
            columns[label] = choice
            continue
        if not isinstance(choice, Column) or not isinstance(choice.rule, Mapping):
            raise ContractError(f"expected a Column for {label!r}")
        name = choice.name
        if not valid_field_name(name) or name in fields:
            raise ContractError(f"invalid or duplicate field name {name!r}")
        define(label, name, deepcopy(dict(choice.rule)), choice)

    reserved = set(header)
    generated = (f"column_{i}" for i in count(1))
    link_only = set().union(*sheet.get("link_columns", {}).values()) - set(
        sheet.get("key_columns", ())
    )
    for label in header:
        if label in columns or label in link_only:
            continue
        name = label
        if not valid_field_name(name) or name in fields:
            name = next(k for k in generated if k not in fields and k not in reserved)
        define(label, name, {"type": "text"})
