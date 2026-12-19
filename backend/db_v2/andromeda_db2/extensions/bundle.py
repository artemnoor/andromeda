"""One package of declarations, source records and local links for a trusted adapter."""

from __future__ import annotations

from collections import Counter
from collections.abc import Iterable
from datetime import date
from pathlib import Path

from .batch import Item, Ref, prepare
from .contract import Contract, ContractError, _unknown, install_order
from .tabular import COLUMNS, header_map, json_lines, records

_ENVELOPE = frozenset(COLUMNS) | {"fields"}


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

    def _item(self, data, observation_id, decision_id) -> Item:
        if not isinstance(data, dict):
            raise ContractError("expected an object")
        extra = list(_unknown(data, _ENVELOPE, "item"))
        if extra:
            raise ContractError(", ".join(extra))
        for name, value in (
            ("observation_id", observation_id),
            ("decision_id", decision_id),
        ):
            if value is not None:
                data.setdefault(name, value)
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

    def read(
        self,
        path: str | Path,
        *more,
        observation_id=None,
        decision_id=None,
        delimiter: str | None = None,
        columns=None,
    ) -> list[Item]:
        """Resolve local references across JSONL, CSV and TSV files before any writes."""
        errors, items = [], []
        columns = header_map(columns)
        unused = set(columns)
        for source in map(Path, (path, *more)):
            tabular = source.suffix.lower() in (".csv", ".tsv")
            with source.open(encoding="utf-8-sig", newline="") as src:
                if tabular:
                    sep = (
                        delimiter
                        if delimiter is not None
                        else ("\t" if source.suffix.lower() == ".tsv" else ",")
                    )
                    rows = records(
                        src, self.contracts, self._table_contract, sep, columns, unused
                    )
                else:
                    rows = json_lines(src)
                count = 0
                for count, data in enumerate(rows, 1):
                    try:
                        if isinstance(data, ContractError):
                            raise data
                        items.append(self._item(data, observation_id, decision_id))
                    except (ValueError, TypeError) as exc:
                        errors.append(f"{source.name} row {count} {exc}")
                if not count:
                    errors.append(f"{source.name} empty input")
        if unused:
            errors.append("column mapping mentions a missing input column")
        if errors:
            raise ContractError("\n".join(errors))
        return prepare(items)

    def plan(self, path: str | Path, *more, **options) -> dict:
        """Return counts only. Avoid copying any observed values or object IDs to logs."""
        rows = self.read(path, *more, **options)
        versions = Counter(
            f"{item.contract.kind}@{item.contract.version}" for item in rows
        )
        return {
            "rows": len(rows),
            "versions": dict(sorted(versions.items())),
            "channels": sorted({item.contract.channel for item in rows}),
            "prerequisites": self.prerequisites(),
        }
