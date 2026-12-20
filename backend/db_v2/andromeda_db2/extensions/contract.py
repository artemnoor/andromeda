"""Offline contract checks, deterministic migration rendering and typed metadata."""

from __future__ import annotations

import json
import re
import tomllib
from collections.abc import Mapping
from copy import deepcopy
from decimal import Decimal
from difflib import get_close_matches
from functools import cache
from importlib.resources import files
from pathlib import Path

from psycopg.types.json import Jsonb

from andromeda_db2._query import query_rows

from .client import describe, wire
from .codec import ContractError, decimal_text, parse_json, render_json
from .fields import TYPES, int64, nonempty

CHANNELS = {
    "academic",
    "ingestion",
    "publication",
    "governance",
    "administration",
    "identity",
    "core",
    "platform",
    "not_applicable",
    "unknown",
    "omitted",
    "unrestricted",
}
RESERVED = {
    "version_id",
    "schema_version",
    "kind",
    "tableoid",
    "xmin",
    "xmax",
    "cmin",
    "cmax",
    "ctid",
}


def _unknown(names, expected, path):
    for name in sorted(set(names) - set(expected), key=str):
        close = get_close_matches(str(name), expected, n=1)
        hint = f", did you mean {close[0]!r}?" if close else ""
        yield f"{path}.{name} is unknown{hint}"


def read_definition(path: str | Path):
    """JSON and TOML definitions use the same exact decimal representation."""
    path = Path(path)
    source = path.read_text(encoding="utf-8-sig")
    if path.suffix.lower() == ".toml":
        return tomllib.loads(source, parse_float=Decimal)
    return parse_json(source)


@cache
def builtin_kinds() -> tuple[str, ...]:
    """Identity targets present on a clean installation, even with no data."""
    source = files("andromeda_db2").joinpath("sql", "0012_identity_types.json")
    return tuple(sorted(set(json.loads(source.read_text(encoding="utf-8")).values())))


def valid_field_name(name):
    return (
        isinstance(name, str)
        and name not in RESERVED
        and re.fullmatch("[a-z][a-z0-9_]{0,47}", name) is not None
    )


def _field(name, field):
    path = f"fields.{name}"
    if not valid_field_name(name):
        raise ContractError(f"{path} is reserved or invalid")
    if (
        not isinstance(field, dict)
        or not isinstance(field.get("type"), str)
        or field["type"] not in TYPES
    ):
        raise ContractError(f"{path}.type must be one of {', '.join(sorted(TYPES))}")
    t = field["type"]
    allowed = {"type", "required", "evidence", "description"}
    if type(field.get("required", True)) is not bool:
        raise ContractError(f"{path}.required must be a boolean")
    if not isinstance(field.get("description", ""), str):
        raise ContractError(f"{path}.description must be a string")
    if field.get("evidence", "fact") not in ("fact", "row"):
        raise ContractError(f"{path}.evidence must be fact or row")
    descriptor = TYPES[t]
    allowed.update(descriptor.options)
    if descriptor.order is not None:
        allowed.add("after")
    if "target" in descriptor.options:
        target = field.get("target")
        if not isinstance(target, str) or not re.fullmatch(
            "[a-z][a-z0-9_]{0,47}", target
        ):
            raise ContractError(f"{path}.target requires a kind")
        if (
            not re.fullmatch("ext_[a-z][a-z0-9_]{0,39}", target)
            and target not in builtin_kinds()
        ):
            near = get_close_matches(target, builtin_kinds(), n=1)
            hint = (
                f" Did you mean {near[0]}?"
                if near
                else " New kinds must start with ext_."
            )
            raise ContractError(f"{path}.target unknown kind {target}.{hint}")
    if "values" in descriptor.options:
        choices = field.get("values")
        if (
            not isinstance(choices, list)
            or not choices
            or not all(nonempty(x) for x in choices)
        ):
            raise ContractError(f"{path}.values requires a nonempty string list")
        if len(set(choices)) != len(choices):
            raise ContractError(f"{path}.values contains duplicates")
    if "min" in descriptor.options:
        for option in ("min", "max"):
            if option not in field:
                continue
            value = field[option]
            if t == "integer" and not int64(value):
                raise ContractError(f"{path} requires int64 bounds")
            if isinstance(value, Decimal):
                decimal_text(value)
            elif type(value) is not int:
                raise ContractError(
                    f"{path} requires finite numeric bounds, use Decimal for fractions"
                )
        if "min" in field and "max" in field and field["min"] > field["max"]:
            raise ContractError(f"{path}.min exceeds max")
    if "max_length" in descriptor.options:
        length = field.get("max_length", 1)
        if type(length) is not int or not 1 <= length < 10**9:
            raise ContractError(
                f"{path}.max_length must be a positive integer below 1000000000"
            )
    problems = list(_unknown(field, allowed, path))
    if problems:
        raise ContractError(", ".join(problems))


class Contract:
    """One typed payload version. Input dictionaries are copied before validation."""

    __slots__ = ("_spec",)

    def __init__(self, spec: Mapping):
        if not isinstance(spec, Mapping):
            raise ContractError(
                "Expected an object with kind, channel, version and fields"
            )
        spec = deepcopy(dict(spec))
        problems = list(
            _unknown(spec, {"kind", "channel", "version", "fields"}, "contract")
        )
        if problems:
            raise ContractError(", ".join(problems))
        for key, pattern in (
            ("kind", "ext_[a-z][a-z0-9_]{0,39}"),
            ("channel", "[a-z][a-z0-9_]{0,39}"),
        ):
            if not isinstance(spec.get(key), str) or not re.fullmatch(
                pattern, spec[key]
            ):
                raise ContractError(f"{key} must match {pattern}")
        if spec["channel"] in CHANNELS:
            raise ContractError("channel is reserved by the platform")
        if type(spec.get("version")) is not int or not 1 <= spec["version"] < 10**9:
            raise ContractError("version must be a positive integer below 1000000000")
        if not isinstance(spec.get("fields"), dict) or not spec["fields"]:
            raise ContractError("fields requires at least one typed field")
        for name, field in spec["fields"].items():
            _field(name, field)
        for name in spec["fields"]:
            field = spec["fields"][name]
            seen = set()
            while "after" in field:
                other = field["after"]
                if (
                    not isinstance(other, str)
                    or spec["fields"].get(other, {}).get("type") != field["type"]
                ):
                    raise ContractError(
                        f"fields.{name}.after needs a field of the same type"
                    )
                if other in seen:
                    raise ContractError(f"fields.{name}.after contains a cycle")
                seen.add(other)
                field = spec["fields"][other]
        self._spec = spec

    @classmethod
    def load(cls, path: str | Path) -> Contract:
        return cls(read_definition(path))

    @classmethod
    def from_installed(
        cls, conn, token: str, organization_id, kind: str, version: int | None = None
    ) -> Contract:
        """Load a reviewed declaration from the authorized registry, including exact bounds."""
        spec = describe(conn, token, organization_id, kind, version)
        del spec["schema_digest"]
        return cls(spec)

    @property
    def kind(self) -> str:
        return self._spec["kind"]

    @property
    def channel(self) -> str:
        return self._spec["channel"]

    @property
    def version(self) -> int:
        return self._spec["version"]

    def spec(self) -> dict:
        return deepcopy(self._spec)

    def errors(self, record: Mapping) -> list[str]:
        """Collect all local field errors. The database checks links, evidence, scope and history."""
        if not isinstance(record, Mapping) or not record:
            return ["record requires a nonempty field object"]
        fields = self._spec["fields"]
        problems = list(_unknown(record, fields, "record"))
        for key, rule in fields.items():
            if key not in record:
                if rule.get("required", True):
                    problems.append(f"record.{key} is required")
                continue
            descriptor = TYPES[rule["type"]]
            try:
                valid = descriptor.valid(record[key], rule)
            except (TypeError, ValueError, OverflowError, ArithmeticError):
                valid = False
            if not valid:
                detail = (
                    f" from {rule['values']!r}" if "values" in rule else descriptor.hint
                )
                detail += "".join(
                    f", {limit}={rule[limit]}"
                    for limit in ("min", "max", "max_length")
                    if limit in rule
                )
                problems.append(f"record.{key} expects {rule['type']}{detail}")
        for name, rule in fields.items():
            if name not in record or "after" not in rule:
                continue
            anchor = rule["after"]
            if anchor not in record:
                problems.append(f"record.{name} requires record.{anchor}")
                continue
            convert = TYPES[rule["type"]].order
            try:
                if convert(wire(record[name])) <= convert(wire(record[anchor])):
                    problems.append(f"record.{name} must be after record.{anchor}")
            except (TypeError, ValueError, OverflowError, ArithmeticError):
                # Field validation already reports malformed values.
                continue
        return problems

    def validate(self, record: Mapping) -> dict:
        if problems := self.errors(record):
            raise ContractError(", ".join(problems))
        return wire(record)

    def install(self, owner_connection) -> str:
        """For a trusted migration. Never changes roles or commits the caller's transaction."""
        return query_rows(
            owner_connection,
            "SELECT ext.install(%s)",
            (Jsonb(self._spec, dumps=render_json),),
        ).fetchone()[0]

    def sql(self) -> str:
        """Render deterministic SQL independent of client string escaping and search path."""
        body = render_json(self._spec)
        tag = "domain"
        while f"${tag}$" in body:
            tag += "_"
        return f"SELECT ext.install(${tag}$\n{body}\n${tag}$::jsonb);\n"

    def prerequisites(self) -> set[tuple[str, int]]:
        required = {(self.kind, self.version - 1)} if self.version > 1 else set()
        for rule in self._spec["fields"].values():
            target = rule.get("target", "")
            if target.startswith("ext_") and target != self.kind:
                required.add((target, 1))
        return required

    def successor_fields(self, previous: Contract) -> list[str]:
        """Check that the next version is additive and return the new field names."""
        if (previous.kind, previous.channel, previous.version + 1) != (
            self.kind,
            self.channel,
            self.version,
        ):
            raise ContractError(
                "A successor must keep kind and channel and increment version by one"
            )
        current, former = self._spec["fields"], previous._spec["fields"]
        changed = sorted(k for k in former if current.get(k) != former[k])
        if changed:
            raise ContractError("Incompatible field changes: " + ", ".join(changed))
        return sorted(current.keys() - former.keys())

    def json_schema(self) -> dict:
        """A portable form/import schema. SQL remains authoritative for cross-record rules."""
        properties, required = {}, []
        for name, field in sorted(self._spec["fields"].items()):
            t = field["type"]
            if field.get("required", True):
                required.append(name)
            item = TYPES[t].schema(field)
            if "description" in field:
                item["description"] = field["description"]
            if "after" in field:
                item["x-after"] = field["after"]
            if "target" in field:
                item["x-target"] = field["target"]
            item["x-evidence"] = field.get("evidence", "fact")
            properties[name] = item
        return {
            "$schema": "https://json-schema.org/draft/2020-12/schema",
            "title": f"{self.kind} v{self.version}",
            "type": "object",
            "additionalProperties": False,
            "minProperties": 1,
            "required": required,
            "properties": properties,
        }

    def table(self, metadata):
        """Map one installed payload into a caller-owned copy of DB 2.0 metadata."""
        from sqlalchemy import (
            CheckConstraint,
            Column,
            ForeignKeyConstraint,
            Integer,
            Table,
            Text,
        )
        from sqlalchemy.dialects.postgresql import UUID as PG_UUID

        return Table(
            f"{self.kind}_v{self.version}",
            metadata,
            Column("version_id", PG_UUID(), primary_key=True),
            Column("kind", Text, nullable=False),
            Column("schema_version", Integer, nullable=False),
            *(
                Column(
                    key,
                    TYPES[rule["type"]].column(),
                    nullable=not rule.get("required", True),
                )
                for key, rule in sorted(self._spec["fields"].items())
            ),
            *(
                CheckConstraint(
                    f'"{key}" IS NULL OR ("{rule["after"]}" IS NOT NULL AND "{key}" > "{rule["after"]}")'
                )
                for key, rule in sorted(self._spec["fields"].items())
                if "after" in rule
            ),
            ForeignKeyConstraint(
                ["version_id", "kind", "schema_version"],
                [
                    "ext.revision.version_id",
                    "ext.revision.kind",
                    "ext.revision.schema_version",
                ],
            ),
            schema="ext",
        )


def install_order(contracts):
    """Stable dependency order within a bundle. External prerequisites are checked by install."""
    index = {}
    for contract in contracts:
        key = (contract.kind, contract.version)
        if key in index:
            raise ContractError(f"duplicate contract {key}")
        index[key] = contract
    ranges = {}
    for kind, version in index:
        ranges.setdefault(kind, []).append(version)
    for kind, numbers in ranges.items():
        if max(numbers) - min(numbers) + 1 != len(numbers):
            raise ContractError(f"nonconsecutive versions of {kind}")
    pending = {}
    for key, contract in index.items():
        parents = contract.prerequisites()
        previous = index.get((contract.kind, contract.version - 1))
        if previous:
            contract.successor_fields(previous)
        pending[key] = parents.intersection(index)
    result = []
    while pending:
        ready = sorted(k for k, dependencies in pending.items() if not dependencies)
        if not ready:
            raise ContractError(
                f"cyclic type prerequisites {sorted(pending)}, add a link in a successor version"
            )
        for key in ready:
            result.append(index[key])
            del pending[key]
        for dependencies in pending.values():
            dependencies.difference_update(ready)
    return result
