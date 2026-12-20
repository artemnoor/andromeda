"""One package of declarations, source records and local links for a trusted adapter."""

from __future__ import annotations

from collections import Counter
from collections.abc import Iterable, Mapping
from dataclasses import dataclass
from datetime import date
from functools import partial
from pathlib import Path
from uuid import UUID

from ..sources import CapturedFile, FileEvidence, delivery_inputs
from .batch import Item, Ref, _ordered, _partition
from .codec import render_json
from .columns import Column
from .contract import Contract, ContractError, _unknown, install_order
from .layout import NewTable, Sources, add_table, evolve, scoped_layout, select_tables
from .tabular import COLUMNS


def _input(value):
    """Keep the label and reader together even if the original path has changed."""
    if isinstance(value, CapturedFile):
        return Path(value.name), value.open_text
    path = Path(value)
    return path, partial(path.open, encoding="utf-8-sig", newline="")


_ENVELOPE = frozenset(COLUMNS) | {"fields"}


_EVIDENCE = ("observation_id", "decision_id")


@dataclass(frozen=True, repr=False)
class _Evidence:
    observation_id: str | UUID | None = None
    decision_id: str | UUID | None = None
    evidence: Mapping | None = None
    by_file: Mapping | None = None

    def __post_init__(self):
        if self.by_file is not None and any(
            x is not None
            for x in (self.observation_id, self.decision_id, self.evidence)
        ):
            raise ContractError(
                "file evidence cannot be combined with row or default evidence"
            )
        if self.evidence is not None and (
            not isinstance(self.evidence, Mapping)
            or self.observation_id is not None
            or self.decision_id is not None
        ):
            raise ContractError("use an evidence mapping by key without default IDs")

    def bind(self, data, preview, source):
        if self.evidence is not None or self.by_file is not None:
            if self.by_file is not None:
                pair = self.by_file[source]
            else:
                key = data.get("key")
                if not isinstance(key, str) or key not in self.evidence:
                    raise ContractError("missing evidence for input key")
                pair = self.evidence[key]
            if not isinstance(pair, (list, tuple)) or len(pair) != 2:
                raise ContractError("expected an observation and decision pair")
            if any(name in data for name in _EVIDENCE):
                raise ContractError("evidence conflicts with identifiers in input")
            data.update(zip(_EVIDENCE, pair, strict=True))
        for name in _EVIDENCE:
            if name in data and data[name] is None:
                raise ContractError(f"{name} cannot be null")
            value = getattr(self, name)
            if preview or value is not None:
                data.setdefault(name, value)

    def verify(self, rows):
        if self.evidence is not None and set(self.evidence) != {
            item.key for item in rows
        }:
            raise ContractError("evidence must match the input keys exactly")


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

    def lookup(self, kind: str, version: int) -> Contract | None:
        """Find the exact reviewed declaration, without falling back to latest."""
        if not isinstance(kind, str) or type(version) is not int:
            return None
        return self._index.get((kind, version))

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

    def add_table(
        self,
        path: str | Path,
        *,
        layout,
        output: str | Path,
        kind: str,
        channel: str,
        key_column: str | tuple[str, ...] | list[str],
        separator: str | None = None,
        key_field: str | None = None,
        namespace: str | None = None,
        bindings: Mapping[str | tuple[str, ...], Column | str] | None = None,
    ) -> Contract:
        """Draft a linked type alongside every prior contract, preserving all inputs."""
        table = NewTable(
            kind=kind,
            channel=channel,
            key_column=key_column,
            key_field=key_field,
            separator=separator,
            namespace=namespace,
            bindings=bindings,
        )
        return add_table(path, layout, output, self.contracts, self._resolve, table)

    def evolve(
        self,
        path: str | Path,
        *,
        layout,
        output: str | Path,
        bindings: Mapping[str | tuple[str, ...], Column] | None = None,
    ) -> Contract:
        """Draft a successor with optional fields for newly supplied columns."""
        return evolve(
            path, layout, output, self.contracts, self._resolve, bindings=bindings
        )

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
        contract = self.lookup(kind, version)
        if contract is None:
            raise ContractError(f"unknown version of {kind}")
        return contract

    def _table_contract(self, data):
        if "kind" not in data and len(self._latest) == 1:
            data["kind"] = next(iter(self._latest))
        return self._resolve(data)

    def _scan(
        self,
        paths,
        *,
        preview,
        delimiter=None,
        columns=None,
        layout=None,
        partial=False,
        namespace=None,
        known=None,
        prior=None,
        **bindings,
    ):
        if type(partial) is not bool:
            raise ContractError("partial must be a boolean")
        if namespace is not None:
            layout = scoped_layout(layout, namespace)
        inputs = tuple(_input(value) for value in paths)
        names = tuple(path for path, _ in inputs)
        if partial:
            layout = select_tables(layout, names, self._resolve)
        sources = Sources(names, layout=layout, delimiter=delimiter, columns=columns)
        evidence = _Evidence(**bindings)
        errors, items, locations = [], [], []
        for source, open_text in inputs:
            count = 0
            try:
                with open_text() as src:
                    rows = sources.rows(
                        source, src, self.contracts, self._table_contract
                    )
                    for count, data in enumerate(rows, 1):
                        loc = f"{source.name} row {count}"
                        try:
                            if isinstance(data, ContractError):
                                raise data
                            if isinstance(data, dict):
                                evidence.bind(data, preview, source.name)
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
        if errors:
            raise ContractError("\n".join(errors))
        if prior is not None:
            if known is not None:
                raise ContractError("choose known external targets or prior bindings")
            _, known = _partition(items, prior)
        ordered = _ordered(items, preview=preview, locations=locations, known=known)
        evidence.verify(ordered)
        return ordered

    def read(
        self,
        path: str | Path | CapturedFile,
        *more,
        observation_id=None,
        decision_id=None,
        evidence=None,
        delimiter: str | None = None,
        columns=None,
        layout=None,
        partial: bool = False,
        namespace: str | None = None,
        known: Mapping | None = None,
        prior: Mapping | None = None,
    ) -> list[Item]:
        """Resolve input rows and bind all evidence before any writes.

        evidence maps the exact input keys to pairs (observation_id, decision_id).
        A layout pins each table to a kind and a version and namespaces its keys.
        A namespace distinguishes multiple suppliers using the same layout.
        With partial=True only the named input tables are required. Supply previously
        reviewed receipts in known to link existing subjects without writing them.
        Alternatively supply prior to separate incoming keys from external links.
        Corrections still need previous_for and an explicit call to Writer.revise.
        """
        return self._scan(
            (path, *more),
            preview=False,
            layout=layout,
            partial=partial,
            namespace=namespace,
            known=known,
            prior=prior,
            evidence=evidence,
            observation_id=observation_id,
            decision_id=decision_id,
            delimiter=delimiter,
            columns=columns,
        )

    def read_delivery(
        self,
        files: Mapping[str, CapturedFile],
        *,
        evidence: Mapping[str, FileEvidence],
        decisions: Mapping[str, str | UUID],
        layout=None,
        partial=False,
        namespace=None,
        known=None,
        prior=None,
    ) -> list[Item]:
        """Attach one reviewed observation per file, keyed by claim_files labels.

        Recheck the whole delivery before parsing. This path is appropriate
        only when the reviewer approved each full file. Use read(evidence=...)
        for individual rows or documents requiring separate decisions.
        """
        try:
            ordered, digest = delivery_inputs(files)
        except (ValueError, TypeError) as exc:
            raise ContractError(str(exc)) from exc
        if any(
            not isinstance(m, Mapping) or m.keys() != ordered.keys()
            for m in (evidence, decisions)
        ):
            raise ContractError("match every file label to an observation and decision")
        by_file = {}
        run_ids = set()
        for label, file in ordered.items():
            ref = evidence[label]
            if (
                not isinstance(ref, FileEvidence)
                or not ref.run_id
                or ref.label != label
                or ref.delivery_digest != digest
            ):
                raise ContractError(
                    "file evidence does not match the captured delivery"
                )
            if file.name in by_file:
                raise ContractError("each delivery table needs a distinct filename")
            run_ids.add(ref.run_id)
            by_file[file.name] = (ref.observation_id, decisions[label])
        if len(run_ids) != 1:
            raise ContractError("file evidence must belong to one run")
        return self._scan(
            tuple(ordered.values()),
            preview=False,
            layout=layout,
            partial=partial,
            namespace=namespace,
            known=known,
            prior=prior,
            by_file=by_file,
        )

    def plan(
        self,
        path: str | Path | CapturedFile,
        *more,
        preview=False,
        evidence_template=None,
        **options,
    ) -> dict:
        """Check shapes and links and return counts only.

        Opt in to a new local file of unbound source keys with evidence_template.
        A template cannot discard or invent evidence for any input row.
        """
        if evidence_template is not None and not preview:
            raise ContractError("generating an evidence template requires preview=True")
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
        prior = options.get("prior")
        if prior is not None:
            matched = sum(item.key in prior for item in rows)
            result["bindings"] = {
                "matched": matched,
                "new": len(rows) - matched,
                "outside_input": len(prior) - matched,
            }
        if preview:
            result["preview"] = True
            result["missing"] = {
                name: sum(getattr(item, name) is None for item in rows)
                for name in _EVIDENCE
            }
            if evidence_template is not None:
                if any(count != len(rows) for count in result["missing"].values()):
                    raise ContractError(
                        "an evidence template needs entirely unbound inputs"
                    )
                keys = {item.key: [None, None] for item in rows}
                data = render_json(keys) + "\n"
                with Path(evidence_template).open(
                    "x", encoding="utf-8", newline="\n"
                ) as out:
                    out.write(data)
        return result
