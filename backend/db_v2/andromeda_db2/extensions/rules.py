"""Cross-row invariants for one complete, reviewed candidate state."""

from __future__ import annotations

import re
from collections import defaultdict
from collections.abc import Callable, Iterable, Mapping, Sequence
from copy import deepcopy
from dataclasses import dataclass
from decimal import Decimal
from fractions import Fraction
from itertools import chain, pairwise
from pathlib import Path
from uuid import UUID

from .batch import Item, Ref, _ordered
from .client import wire
from .codec import ContractError
from .contract import Contract, _unknown, read_definition, valid_field_name
from .fields import TYPES, nonempty

_NUMBER = {"integer", "decimal"}
_TIME = {"instant", "date"}
_SCALAR = set(TYPES) - {"texts", "references"}


def _checked(rules):
    if not isinstance(rules, (list, tuple)):
        raise ContractError("rules must be an array")
    for number, rule in enumerate(rules, 1):
        path = f"rules[{number}]"
        if not isinstance(rule, Mapping):
            raise ContractError(f"{path} must be an object")
        if "name" in rule:
            if not nonempty(rule["name"]):
                raise ContractError(f"{path}.name must be nonempty")
            path += f" ({rule['name']})"
        op, kind = rule.get("op"), rule.get("kind")
        if not nonempty(op) or op not in _OPERATIONS:
            raise ContractError(f"{path}.op must be one of {', '.join(_OPERATIONS)}")
        if not nonempty(kind) or not re.fullmatch("ext_[a-z][a-z0-9_]{0,39}", kind):
            raise ContractError(f"{path}.kind must name an extension type")
        params = _OPERATIONS[op].parameters(rule)
        errors = list(_unknown(rule, params | {"op", "kind", "name"}, path))
        if errors:
            raise ContractError(", ".join(errors))
        for key in sorted(params):
            names = rule.get(key)
            if key not in {"group", "fields"}:
                names = [names]
            if (
                not isinstance(names, list)
                or not names
                or not all(valid_field_name(n) for n in names)
                or len(set(names)) != len(names)
            ):
                raise ContractError(f"{path}.{key} requires distinct field names")
        if "start" in params and rule["start"] == rule["end"]:
            raise ContractError(f"{path} requires different start and end fields")
        yield f"{path} {kind}.{op}", rule


def read_rules(path: str | Path) -> list[dict]:
    """Parse a TOML or JSON document. Field types are checked by validate_rules."""
    if Path(path).suffix.lower() not in {".json", ".toml"}:
        raise ContractError("expected rules in TOML or JSON")
    try:
        doc = read_definition(path)
    except ValueError as exc:
        raise ContractError(f"invalid rules document: {exc}") from exc
    if not isinstance(doc, dict) or set(doc) != {"rules"}:
        raise ContractError("expected a document with only a rules array")
    return [dict(rule) for _, rule in _checked(doc["rules"])]


def _check_types(schema, rule):
    kind = rule["kind"]

    def field(subject, name, accepted):
        spec = schema.get(subject, {}).get(name)
        if not spec:
            raise ContractError(f"unknown field {subject}.{name}")
        if spec["type"] not in accepted:
            raise ContractError(
                f"{subject}.{name} requires {' or '.join(sorted(accepted))}"
            )
        return spec

    for name in rule.get("fields", rule.get("group", [])):
        field(kind, name, _SCALAR)
    owner = kind
    if "via" in rule:
        owner = field(kind, rule["via"], {"reference"})["target"]
    if "start" in rule:
        temporal = field(owner, rule["start"], _TIME)["type"]
        field(owner, rule["end"], {temporal})
    check = _OPERATIONS[rule["op"]].check
    if check is not None:
        check(field, kind, owner, rule)


def _membership_fields(field, kind, owner, rule):
    ref = field(kind, rule["value"], {"reference"})
    allowed = field(owner, rule["allowed"], {"references"})
    if ref["target"] != allowed["target"]:
        raise ContractError("value and allowed must reference the same type")


def _budget_fields(field, kind, owner, rule):
    field(kind, rule["amount"], _NUMBER)
    if "limit" in rule:
        field(owner, rule["limit"], _NUMBER)


def _schemas(contracts, items):
    versions = {}
    for contract in chain(contracts, (item.contract for item in items)):
        if not isinstance(contract, Contract):
            raise ContractError("expected Contract declarations")
        key = (contract.kind, contract.version)
        prior = versions.setdefault(key, contract)
        if prior is not contract and prior.spec() != contract.spec():
            raise ContractError(f"conflicting declarations for {contract.kind}")
    latest = {}
    for (kind, _), contract in sorted(versions.items()):
        fields = contract.spec()["fields"]
        if any(fields.get(k) != v for k, v in latest.get(kind, {}).items()):
            raise ContractError(f"incompatible versions of {kind}")
        latest[kind] = fields
    return latest


class _State:
    def __init__(self, items, contracts):
        self.by_kind = defaultdict(list)
        self.schema = {}
        self.ids = {}
        self.rows = {}
        self.positions = {}
        items = list(items)
        # Reuse the SDK's type, duplicate, local target and cycle checks.
        if items:
            _ordered(items, preview=True)
        for pos, item in enumerate(items, 1):
            self.positions[item.key] = pos
            self.rows[item.key] = item
            self.by_kind[item.contract.kind].append(item)
            if item.entity_id is not None:
                key = UUID(str(item.entity_id))
                if key in self.ids:
                    raise ContractError(f"row {pos} repeats an entity in this state")
                self.ids[key] = Ref(item.key)
        self.schema = _schemas(contracts, items)

    def ref(self, value, target):
        if isinstance(value, Ref):
            return value
        uid = UUID(str(value))
        ref = self.ids.get(uid)
        if ref and self.rows[ref.key].contract.kind != target:
            raise ContractError(f"expected a {target} reference")
        return ref or uid

    def get(self, row, name):
        if name not in row.fields:
            raise ContractError(f"row {self.positions[row.key]} requires {name}")
        value = row.fields[name]
        field = self.schema[row.contract.kind][name]
        typ = field["type"]
        if typ == "reference":
            return self.ref(value, field["target"])
        if typ == "references":
            return frozenset(self.ref(x, field["target"]) for x in value)
        if typ == "uuid":
            return UUID(str(value))
        if typ in _TIME:
            return TYPES[typ].order(wire(value))
        if typ in _NUMBER:
            # Decimal addition would round to the caller's decimal context.
            return Fraction(Decimal(value))
        return value

    def parent(self, row, name):
        target = self.get(row, name)
        if not isinstance(target, Ref):
            raise ContractError(
                f"row {self.positions[row.key]} requires {name} in the candidate state"
            )
        return self.rows[target.key]

    def interval(self, row, rule):
        start, end = self.get(row, rule["start"]), self.get(row, rule["end"])
        if start >= end:
            raise ContractError(
                f"row {self.positions[row.key]} requires {rule['end']} after {rule['start']}"
            )
        return start, end


def _unique(state, rows, rule):
    seen = {}
    for row in rows:
        key = tuple(state.get(row, f) for f in rule["fields"])
        pos = state.positions[row.key]
        if key in seen:
            raise ContractError(
                f"duplicate {', '.join(rule['fields'])} in rows {seen[key]} and {pos}"
            )
        seen[key] = pos


def _no_overlap(state, rows, rule):
    groups = defaultdict(list)
    for row in rows:
        key = tuple(state.get(row, f) for f in rule["group"])
        groups[key].append((*state.interval(row, rule), state.positions[row.key]))
    for intervals in groups.values():
        for left, right in pairwise(sorted(intervals)):
            if left[1] > right[0]:
                raise ContractError(
                    f"rows {left[2]} and {right[2]} overlap by {', '.join(rule['group'])}"
                )


def _member(state, rows, rule):
    allowed = {}
    for row in rows:
        parent = state.parent(row, rule["via"])
        if parent.key not in allowed:
            allowed[parent.key] = state.get(parent, rule["allowed"])
        if state.get(row, rule["value"]) not in allowed[parent.key]:
            raise ContractError(
                f"row {state.positions[row.key]} {rule['value']} not in {rule['via']}.{rule['allowed']}"
            )


def _budget(state, rows, rule):
    remaining = {}
    for row in rows:
        parent = state.parent(row, rule["via"])
        if parent.key not in remaining:
            if "limit" in rule:
                limit = state.get(parent, rule["limit"])
            else:
                start, end = state.interval(parent, rule)
                span = end - start
                limit = (
                    span.days * 86400
                    + span.seconds
                    + Fraction(span.microseconds, 1000000)
                )
            remaining[parent.key] = limit
        amount = state.get(row, rule["amount"])
        if amount < 0:
            raise ContractError(
                f"row {state.positions[row.key]} {rule['amount']} must be nonnegative"
            )
        remaining[parent.key] -= amount
        if remaining[parent.key] < 0:
            raise ContractError(
                f"row {state.positions[row.key]} exceeds budget for {rule['via']} at row {state.positions[parent.key]}"
            )


@dataclass(frozen=True)
class _Operation:
    parameters: Callable
    apply: Callable
    check: Callable | None = None


_OPERATIONS = {
    "unique": _Operation(lambda _: {"fields"}, _unique),
    "no_overlap": _Operation(lambda _: {"group", "start", "end"}, _no_overlap),
    "member": _Operation(
        lambda _: {"via", "value", "allowed"}, _member, _membership_fields
    ),
    "budget": _Operation(
        lambda rule: (
            {"via", "amount"} | ({"limit"} if "limit" in rule else {"start", "end"})
        ),
        _budget,
        _budget_fields,
    ),
}


def validate_rules(
    items: Iterable[Item],
    rules: Sequence[Mapping],
    *,
    contracts: Iterable[Contract] = (),
    extra_check=None,
) -> None:
    """Check one complete candidate snapshot without writing or creating evidence.

    Rule row numbers refer to the supplied sequence before dependency sorting.
    Provide all contracts if a declared type may have no rows.
    """
    state = _State(items, contracts)
    for path, rule in _checked(rules):
        try:
            _check_types(state.schema, rule)
            _OPERATIONS[rule["op"]].apply(state, state.by_kind[rule["kind"]], rule)
        except ContractError as exc:
            raise ContractError(f"{path}: {exc}") from exc
    # A domain callback sees all rows but cannot mutate what gets written.
    if (
        extra_check is not None
        and extra_check(deepcopy(tuple(state.rows.values()))) is not None
    ):
        raise ContractError("extra_check must raise on failure and return None")
