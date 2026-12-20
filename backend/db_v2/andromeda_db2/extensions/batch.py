"""Preflight mixed typed data, resolve local references and replay three durable phases."""

from __future__ import annotations

import hashlib
import json
from collections.abc import Iterable, Mapping
from contextlib import contextmanager
from dataclasses import dataclass, field, replace
from datetime import date
from uuid import UUID

from psycopg.pq import TransactionStatus

from andromeda_db2.intake import RunWriter

from .client import accept_fields, put_revision, record_fields
from .contract import Contract, ContractError
from .fields import TYPES, nonempty
from .period import BusinessPeriod


@dataclass(frozen=True)
class Ref:
    """Reference an object's local key in this input, independent of row order."""

    key: str


@dataclass(frozen=True)
class Item:
    """One full assertion. A missing business boundary is unknown unless explicitly open."""

    contract: Contract
    key: str
    fields: Mapping = field(repr=False)
    observation_id: str | UUID
    decision_id: str | UUID
    valid_from: date | None = None
    valid_to: date | None = None
    valid_from_open: bool = False
    valid_to_open: bool = False
    partners: tuple = ()
    entity_id: str | UUID | None = None
    supersedes_version_id: str | UUID | None = None


def _resolve(item, index, ids):
    result, parents = {}, set()
    rules = item.contract.spec()["fields"]

    def convert(key, value, many):
        if not isinstance(value, Ref):
            return value
        rule = rules.get(key, {})
        typ = "references" if many else "reference"
        if (
            rule.get("type") != typ
            or not isinstance(value.key, str)
            or value.key not in index
        ):
            raise ContractError(f"record.{key} has an unresolved local reference")
        if rule["target"] != index[value.key].contract.kind:
            raise ContractError(f"record.{key} requires a {rule['target']} reference")
        parents.add(value.key)
        return ids[value.key]

    for name, value in item.fields.items():
        if isinstance(value, (tuple, list)):
            result[name] = [convert(name, x, True) for x in value]
        else:
            result[name] = convert(name, value, False)
    return item.contract.validate(result), parents


def _check_envelope(item, *, preview):
    if not isinstance(item, Item) or not isinstance(item.contract, Contract):
        raise ContractError("expected an Item with a Contract")
    if not nonempty(item.key):
        raise ContractError("a nonempty key is required")
    if not isinstance(item.fields, Mapping):
        raise ContractError("fields must be a mapping")
    if item.supersedes_version_id is not None and item.entity_id is None:
        raise ContractError("corrections require entity_id")
    if not isinstance(item.partners, (tuple, list)):
        raise ContractError("partners must be a sequence")
    ids = list(item.partners)
    for value in (item.observation_id, item.decision_id):
        if value is not None or not preview:
            ids.append(value)
    ids += [x for x in (item.entity_id, item.supersedes_version_id) if x is not None]
    try:
        if not all(TYPES["uuid"].valid(value, {}) for value in ids):
            raise ContractError("invalid UUID in item metadata")
        if len({UUID(str(v)) for v in item.partners}) != len(item.partners):
            raise ContractError("duplicate partner")
    except ContractError:
        raise
    except ValueError as exc:
        raise ContractError("invalid UUID in item metadata") from exc
    BusinessPeriod.from_item(item)


def _preview_ids(index):
    """Distinguish future subjects from literal UUIDs during local preflight."""
    known = {}
    reserved = set()
    for key, item in index.items():
        if item.entity_id is not None:
            known[key] = UUID(str(item.entity_id))
            reserved.add(str(known[key]))
        for raw in item.fields.values():
            for value in raw if isinstance(raw, (list, tuple)) else (raw,):
                if isinstance(value, (str, UUID)) and (
                    isinstance(value, UUID) or len(value) == 36
                ):
                    reserved.add(str(value).lower())
    number = 0
    for key in index:
        if key in known:
            continue
        number += 1
        while str(UUID(int=number)) in reserved:
            number += 1
        known[key] = UUID(int=number)
    return known


def _check_receipt(key, prior, loc):
    """Check the adapter's typed binding. The database checks the target itself."""
    if isinstance(prior, Mapping) and prior.get("source_key") != key:
        raise ContractError(f"{loc} requires its original source key")
    try:
        valid = (
            nonempty(key)
            and isinstance(prior, Mapping)
            and nonempty(prior.get("kind"))
            and type(prior.get("schema_version")) is int
            and 1 <= prior["schema_version"] < 10**9
            and all(
                TYPES["uuid"].valid(prior.get(k), {})
                for k in ("entity_id", "version_id")
            )
        )
    except ValueError:
        valid = False
    if not valid:
        raise ContractError(f"{loc} requires a matching typed receipt")


def _bind_known(item, known):
    """Turn previously reviewed links into literal subject IDs. Leave new links local."""
    if item.key in known:
        raise ContractError("a known subject is also an input, choose one binding")
    rules = item.contract.spec()["fields"]

    def convert(name, value, typ):
        if (
            not isinstance(value, Ref)
            or not isinstance(value.key, str)
            or value.key not in known
        ):
            return value
        prior = known[value.key]
        rule = rules.get(name, {})
        if rule.get("type") != typ or rule["target"] != prior["kind"]:
            raise ContractError(f"record.{name} has a different reference type")
        return prior["entity_id"]

    fields = {
        name: [convert(name, v, "references") for v in raw]
        if isinstance(raw, (tuple, list))
        else convert(name, raw, "reference")
        for name, raw in item.fields.items()
    }
    return replace(item, fields=fields)


def prepare(items: Iterable[Item], *, known: Mapping | None = None) -> list[Item]:
    """Resolve links to earlier batches and check local shapes before any write."""
    return _ordered(items, known=known)


def _ordered(items, *, preview=False, locations=None, known=None):
    """Only a count-only preview may have an unbound observation or decision."""
    index, errors, positions = {}, [], {}
    declarations = {}
    if known is not None:
        if not isinstance(known, Mapping):
            raise ContractError("known must map source keys to typed receipts")
        for number, (key, prior) in enumerate(known.items(), 1):
            _check_receipt(key, prior, f"known entry {number}")
    for number, item in enumerate(items, 1):
        loc = locations[number - 1] if locations else f"row {number}"
        try:
            _check_envelope(item, preview=preview)
            if known:
                item = _bind_known(item, known)
            if item.key in index:
                raise ContractError(
                    f"duplicate key, first seen at {positions[item.key]}"
                )
            contract_key = item.contract.kind, item.contract.version
            first = declarations.setdefault(contract_key, item.contract)
            if first is not item.contract and first.spec() != item.contract.spec():
                raise ContractError(f"conflicting declarations for {contract_key}")
            positions[item.key] = loc
            index[item.key] = item
        except ContractError as exc:
            errors.append(f"{loc} {exc}")
    if not index and not errors:
        raise ContractError("empty input")
    dependencies = {}
    placeholders = _preview_ids(index)
    for key, item in index.items():
        try:
            _, dependencies[key] = _resolve(item, index, placeholders)
        except ContractError as exc:
            errors.append(f"{positions[key]} {exc}")
    if errors:
        raise ContractError("\n".join(errors))
    children = {}
    for key, parents in dependencies.items():
        for parent in parents:
            children.setdefault(parent, []).append(key)
    ready = [key for key, parents in dependencies.items() if not parents]
    for key in ready:
        for child in children.get(key, ()):
            dependencies[child].remove(key)
            if not dependencies[child]:
                ready.append(child)
    if len(ready) != len(index):
        blocked = [positions[k] for k, deps in dependencies.items() if deps]
        raise ContractError(f"cyclic or blocked local references at rows {blocked}")
    return [index[key] for key in ready]


@contextmanager
def _phase(endpoint):
    if isinstance(endpoint, RunWriter):
        with endpoint.transaction() as conn:
            yield conn
    else:
        with endpoint.transaction():
            yield endpoint


def _edition_key(edition, key):
    """Bound the database key. The tuple keeps source labels unambiguous."""
    label = json.dumps([edition, key], ensure_ascii=False, separators=(",", ":"))
    return "revision-v1:" + hashlib.sha256(label.encode("utf-8")).hexdigest()


def _bind_previous(items, previous):
    if not isinstance(previous, Mapping):
        raise ContractError("previous must map every input key to a receipt or None")
    bound = []
    for number, item in enumerate(items, 1):
        if (
            not isinstance(item, Item)
            or not nonempty(item.key)
            or item.key not in previous
        ):
            raise ContractError(f"row {number} requires an explicit previous binding")
        if item.entity_id is not None or item.supersedes_version_id is not None:
            raise ContractError(f"row {number} already specifies a target")
        prior = previous[item.key]
        if prior is not None:
            _check_receipt(item.key, prior, f"row {number}")
            if (
                not isinstance(item.contract, Contract)
                or prior["kind"] != item.contract.kind
                or prior["schema_version"] > item.contract.version
            ):
                raise ContractError(f"row {number} requires a matching typed receipt")
            item = replace(
                item,
                entity_id=prior["entity_id"],
                supersedes_version_id=prior["version_id"],
            )
        bound.append(item)
    if {item.key for item in bound} != set(previous):
        raise ContractError("previous contains keys absent from the input")
    return prepare(bound)


@dataclass(frozen=True, repr=False)
class Writer:
    """Use independent application connections or two writers from one bound import.

    Each phase commits once. If a later phase fails the previous phase stays
    durable. Retrying the identical batch recovers the exact version, claim
    and receipt IDs. Publication validates the completed evidence separately.
    """

    organization_id: str | UUID
    editor: object
    editor_token: str
    importer: object
    importer_token: str

    def write(self, items: Iterable[Item]) -> dict[str, dict]:
        return self._write(prepare(items), None)

    def revise(
        self, items: Iterable[Item], *, previous: Mapping, edition: str
    ) -> dict[str, dict]:
        """Apply reviewed corrections while preserving business keys and local references.

        Supply the prior result at each corrected key and explicit None at
        each new key. Reuse edition and previous unchanged to retry this request.
        This operation never infers deletion, equality or permission.
        """
        if not nonempty(edition):
            raise ContractError("a stable edition label is required")
        return self._write(_bind_previous(items, previous), edition)

    def _write(self, ordered, edition):
        org = self.organization_id
        for endpoint, operation in ((self.editor, "edit"), (self.importer, "ingest")):
            conn = endpoint.connection if isinstance(endpoint, RunWriter) else endpoint
            if (
                not conn.autocommit
                or conn.info.transaction_status != TransactionStatus.IDLE
            ):
                raise ValueError("batch needs idle autocommit connections")
            if isinstance(endpoint, RunWriter) and (
                str(endpoint.organization_id) != str(org)
                or endpoint.operation != operation
            ):
                raise ValueError("run writer must match the organization and operation")
        if isinstance(self.editor, RunWriter) != isinstance(
            self.importer, RunWriter
        ) or (
            isinstance(self.editor, RunWriter)
            and self.editor.run_id != self.importer.run_id
        ):
            raise ValueError("both writers must belong to the same run")

        index = {x.key: x for x in ordered}
        result, ids, fields = {}, {}, {}
        # Registry rows are immutable. Bind the declaration once per
        # (kind, version) within this transaction, not once per input row.
        checked = set()
        phase = "revision"
        try:
            with _phase(self.editor) as conn:
                for item in ordered:
                    fields[item.key], _ = _resolve(item, index, ids)
                    contract_key = item.contract.kind, item.contract.version
                    row = put_revision(
                        conn,
                        self.editor_token,
                        org,
                        item.contract.kind,
                        fields[item.key],
                        observation_id=item.observation_id,
                        decision_id=item.decision_id,
                        schema_version=item.contract.version,
                        key=_edition_key(edition, item.key)
                        if edition is not None
                        and item.supersedes_version_id is not None
                        else item.key,
                        entity_id=item.entity_id,
                        supersedes_version_id=item.supersedes_version_id,
                        period=BusinessPeriod.from_item(item),
                        partners=item.partners,
                        expected_spec=None
                        if contract_key in checked
                        else item.contract.spec(),
                    )
                    checked.add(contract_key)
                    # Bind the adapter label too. A whole prior receipt can then be
                    # checked for an accidental swap before any correction is sent.
                    row["source_key"] = item.key
                    ids[item.key], result[item.key] = row["entity_id"], row
            phase = "observation"
            with _phase(self.importer) as conn:
                for item in ordered:
                    row = result[item.key]
                    row["claims"] = record_fields(
                        conn,
                        self.importer_token,
                        org,
                        row["version_id"],
                        item.observation_id,
                        fields[item.key],
                    )
            phase = "acceptance"
            with _phase(self.editor) as conn:
                for item in ordered:
                    row = result[item.key]
                    row["receipts"] = accept_fields(
                        conn,
                        self.editor_token,
                        org,
                        row["version_id"],
                        item.decision_id,
                        row["claims"],
                    )
        except Exception as exc:
            exc.add_note(
                f"Typed import phase {phase}. Resolve the error and replay the identical input."
            )
            raise
        return result
