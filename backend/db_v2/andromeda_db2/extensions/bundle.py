"""One package of declarations, source records and local links for a trusted adapter."""

from __future__ import annotations

from collections import Counter
from collections.abc import Iterable, Mapping
from datetime import date
from pathlib import Path

from .batch import Item, Ref, _ordered
from .contract import Contract, ContractError, _unknown, install_order
from .layout import Sources
from .tabular import COLUMNS

_ENVELOPE = frozenset(COLUMNS) | {"fields"}


_EVIDENCE = ("observation_id", "decision_id")


def _bind(data, evidence, defaults, preview):
    if evidence is not None:
        key = data.get("key")
        if not isinstance(key, str) or key not in evidence:
            raise ContractError("missing evidence for input key")
        pair = evidence[key]
        if not isinstance(pair, (list, tuple)) or len(pair) != 2:
            raise ContractError("expected an observation and decision pair")
        if any(name in data for name in _EVIDENCE):
            raise ContractError("evidence conflicts with identifiers in input")
        data.update(zip(_EVIDENCE, pair, strict=True))
    for name, value in zip(_EVIDENCE, defaults, strict=True):
        if name in data and data[name] is None:
            raise ContractError(f"{name} cannot be null")
        if preview or value is not None:
            data.setdefault(name, value)


def _unpack(value):
    if isinstance(value, dict) and value.keys() == {"$ref"}:
        if not isinstance(value["$ref"], str) or not value["$ref"].strip():
            raise ContractError("a local reference needs a nonempty key")
        return Ref(value["$ref"])
    if isinstance(value, list):
        return [_unpack(v) for v in value]
    return value


class Bundle:
    """Ordered and reusable. A partial bundle may depend on previously installed contracts."""

    def __init__(self, contracts: Iterable[Contract]):
        self.contracts = tuple(install_order(contracts))
        if not self.contracts:
            raise ContractError("a bundle needs at least one contract")
        self._index = {(c.kind, c.version): c for c in self.contracts}
        self._latest = {c.kind: c.version for c in self.contracts}

    @classmethod
    def load(cls, *paths: str | Path) -> Bundle:
        """Load individual files or the TOML and JSON files in a schema directory."""

        def sources():
            for path in map(Path, paths):
                if path.is_dir():
                    yield from sorted(
                        p
                        for p in path.iterdir()
                        if p.is_file() and p.suffix.lower() in (".toml", ".json")
                    )
                else:
                    yield path

        return cls(Contract.load(p) for p in sources())

    def prerequisites(self) -> list[tuple[str, int]]:
        """Minimum installed prerequisites missing from the package itself."""
        required = {
            dep for contract in self.contracts for dep in contract.prerequisites()
        }
        return sorted(required - self._index.keys())

    def install(self, owner_connection) -> dict[tuple[str, int], str]:
        """Install every contract in one transaction or savepoint. Never switch roles."""
        with owner_connection.transaction():
            return {
                (c.kind, c.version): c.install(owner_connection) for c in self.contracts
            }

    def _item(self, data) -> Item:
        if not isinstance(data, dict):
            raise ContractError("expected an object")
        extra = list(_unknown(data, _ENVELOPE, "item"))
        if extra:
            raise ContractError(", ".join(extra))
        missing = sorted(
            {"key", "kind", "fields", "observation_id", "decision_id"} - data.keys()
        )
        if missing:
            raise ContractError("missing " + ", ".join(missing))
        contract = self._resolve(data)
        del data["kind"]
        data.pop("version", None)
        fields = data.pop("fields")
        if not isinstance(fields, dict):
            raise ContractError("fields must be an object")
        for bound in ("valid_from", "valid_to"):
            if data.get(bound) is not None:
                value = data[bound]
                try:
                    parsed = date.fromisoformat(value)
                    if parsed.isoformat() != value:
                        raise ValueError()
                except (TypeError, ValueError) as exc:
                    raise ContractError(f"{bound} must use YYYY-MM-DD") from exc
                data[bound] = parsed
        if "partners" in data:
            if not isinstance(data["partners"], list):
                raise ContractError("partners must be a list of UUIDs")
            data["partners"] = tuple(data["partners"])
        return Item(
            contract,
            fields={k: _unpack(v) for k, v in fields.items()},
            **data,
        )

    def _resolve(self, data):
        kind = data.get("kind")
        if not isinstance(kind, str) or kind not in self._latest:
            raise ContractError("kind is missing from this bundle")
        version = data.get("version", self._latest[kind])
        if type(version) is not int or (kind, version) not in self._index:
            raise ContractError(f"unknown version of {kind}")
        return self._index[kind, version]

    def _table_contract(self, data):
        if "kind" not in data and len(self._latest) == 1:
            data["kind"] = next(iter(self._latest))
        return self._resolve(data)

    def _scan(
        self,
        paths,
        *,
        preview,
        observation_id=None,
        decision_id=None,
        evidence=None,
        delimiter=None,
        columns=None,
        layout=None,
    ):
        sources = Sources(paths, layout=layout, delimiter=delimiter, columns=columns)
        if evidence is not None and (
            not isinstance(evidence, Mapping)
            or observation_id is not None
            or decision_id is not None
        ):
            raise ContractError("use an evidence mapping by key without default IDs")
        errors, items, locations = [], [], []
        for source in sources.paths:
            count = 0
            try:
                with source.open(encoding="utf-8-sig", newline="") as src:
                    rows = sources.rows(
                        source, src, self.contracts, self._table_contract
                    )
                    for count, data in enumerate(rows, 1):
                        loc = f"{source.name} row {count}"
                        try:
                            if isinstance(data, ContractError):
                                raise data
                            if isinstance(data, dict):
                                _bind(
                                    data,
                                    evidence,
                                    (observation_id, decision_id),
                                    preview,
                                )
                            items.append(self._item(data))
                            locations.append(loc)
                        except (ValueError, TypeError) as exc:
                            errors.append(f"{loc} {exc}")
                    if not count:
                        errors.append(f"{source.name} empty input")
            except ContractError as exc:
                errors.append(f"{source.name} {exc}")
        if sources.unused:
            errors.append("column mapping mentions a missing input column")
        if (
            evidence is not None
            and not errors
            and set(evidence)
            != {item.key for item in items if isinstance(item.key, str)}
        ):
            errors.append("evidence must match the input keys exactly")
        if errors:
            raise ContractError("\n".join(errors))
        return _ordered(items, preview=preview, locations=locations)

    def read(
        self,
        path: str | Path,
        *more,
        observation_id=None,
        decision_id=None,
        evidence=None,
        delimiter: str | None = None,
        columns=None,
        layout=None,
    ) -> list[Item]:
        """Resolve input rows and bind all evidence before any writes.

        evidence maps the exact input keys to pairs (observation_id, decision_id).
        A layout pins each table to a kind and a version and namespaces its keys.
        """
        return self._scan(
            (path, *more),
            preview=False,
            layout=layout,
            evidence=evidence,
            observation_id=observation_id,
            decision_id=decision_id,
            delimiter=delimiter,
            columns=columns,
        )

    def plan(self, path: str | Path, *more, preview=False, **options) -> dict:
        """Check shapes and links. Only a preview permits absent evidence and never returns rows."""
        rows = self._scan((path, *more), preview=preview, **options)
        versions = Counter(
            f"{item.contract.kind}@{item.contract.version}" for item in rows
        )
        result = {
            "rows": len(rows),
            "versions": dict(sorted(versions.items())),
            "channels": sorted({item.contract.channel for item in rows}),
            "prerequisites": self.prerequisites(),
        }
        if preview:
            result["preview"] = True
            result["missing"] = {
                name: sum(getattr(item, name) is None for item in rows)
                for name in _EVIDENCE
            }
        return result
