"""Compile explicit field choices and source links without reading sample rows."""

from __future__ import annotations

from collections.abc import Mapping
from copy import deepcopy
from dataclasses import dataclass
from itertools import count

from .codec import ContractError
from .contract import valid_field_name
from .keys import link_columns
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


def _reference(sheet, targets, binding, rule, headings, *, grouped):
    name, source = binding.name, binding.source
    if not isinstance(source, str) or source not in targets:
        raise ContractError(f"unknown source table {source!r} for {name}")
    target = targets[source]
    if rule.get("type") not in ("reference", "references"):
        raise ContractError(f"{name} must be a reference to link to a table")
    if rule.setdefault("target", target.kind) != target.kind:
        raise ContractError(f"{name} target does not match {source!r}")
    width = target.key_width
    if grouped:
        if rule["type"] != "reference" or len(headings) != width:
            raise ContractError(
                f"{name} requires a single reference to {width} key columns"
            )
        sheet.setdefault("link_columns", {})[name] = list(headings)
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

    def define(headings, name, rule, choice=None, *, grouped=False):
        if additive and rule.setdefault("required", False) is not False:
            raise ContractError(f"new field {name} must be optional")
        if choice is not None and choice.source is not None:
            _reference(sheet, targets, choice, rule, headings, grouped=grouped)
        rule.setdefault("description", ", ".join(headings))
        if not grouped:
            columns[headings[0]] = "fields." + name
        fields[name] = rule

    for label, choice in bindings.items():
        grouped = isinstance(label, tuple)
        if grouped:
            headings = link_columns(label)
            if (
                not set(headings) <= set(header)
                or not isinstance(choice, Column)
                or choice.source is None
            ):
                raise ContractError(
                    "a column group must link existing headings to a source table"
                )
        else:
            # A scalar foreign key can also be the primary key or a field
            # that already exists in the previous schema. Preserve its mapping.
            grouped = label in columns
            if label not in header or (
                grouped
                and not (isinstance(choice, Column) and choice.source is not None)
            ):
                raise ContractError(f"expected a new, unmapped column {label!r}")
            headings = (label,)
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
        define(headings, name, deepcopy(dict(choice.rule)), choice, grouped=grouped)

    implicit = {}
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
        define((label,), name, {"type": "text"})
        implicit[label] = name
    return implicit
