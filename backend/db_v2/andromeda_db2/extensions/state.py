"""Reconstruct a typed snapshot from verified publication data, without source files."""

from collections.abc import Callable, Mapping, Sequence
from copy import deepcopy
from dataclasses import dataclass
from datetime import date
from uuid import UUID

from .batch import Item, _bind_previous, previous_for
from .bindings import _compact
from .bundle import Bundle
from .codec import ContractError
from .rules import validate_rules


def _uuid(value, field):
    try:
        return str(UUID(str(value)))
    except ValueError as exc:
        raise ContractError(f"invalid {field} in release") from exc


def _item(key, receipt, entry, bundle, org, channel):
    data = entry["canonical"]
    if data.get("owners") != [org]:
        raise ContractError("channel editing requires a single owner")
    kind = receipt["kind"]
    version = receipt["schema_version"]
    if (
        entry["component_kind"] != kind
        or data["kind"] != kind
        or data["channel"] != channel
        or _uuid(data["root_org"], "owner") != org
        or _uuid(data["version_id"], "version") != receipt["version_id"]
        or _uuid(data["entity_id"], "identity") != receipt["entity_id"]
        or _uuid(entry["entity_id"], "entry identity") != receipt["entity_id"]
        or type(data["schema_version"]) is not int
        or data["schema_version"] != version
    ):
        raise ContractError(
            f"{kind}: binding does not match published identity, owner or schema"
        )
    contract = bundle.lookup(kind, version)
    if contract is None or contract.channel != channel:
        raise ContractError(
            f"load the published declaration for {kind} v{version} in {channel}"
        )
    fields = deepcopy(data["fields"])
    contract.validate(fields)

    def boundary(name):
        return None if data[name] is None else date.fromisoformat(data[name])

    return Item(
        contract,
        key,
        fields,
        data["observation_id"],
        data["decision_id"],
        valid_from=boundary("valid_from"),
        valid_to=boundary("valid_to"),
        valid_from_open=data["valid_from_open"],
        valid_to_open=data["valid_to_open"],
        entity_id=receipt["entity_id"],
    )


def restore_state(bundle, release, bindings, *, organization_id, channel):
    """Use read_release(exact=True) and the original, private binding map.

    A complete single-owner typed channel is required. Never infer absence or
    source keys from a partial response. This checks correspondence, not trust
    in the caller's JSON. Use edit_channel for an authoritative read.
    """
    prior = _compact(bindings)
    org = _uuid(organization_id, "organization")
    if (
        not isinstance(release, Mapping)
        or release.get("coverage_kind") != "full"
        or release.get("channel") != channel
        or _uuid(release.get("scope_org_id"), "scope") != org
    ):
        raise ContractError(
            "expected a full release of the requested organization and channel"
        )
    try:
        entries = release["entries"]
        if not isinstance(entries, list):
            raise ContractError("expected a release entries list")
        by_version = {_uuid(e["row_version_ref"], "entry version"): e for e in entries}
        if (
            len(by_version) != len(entries)
            or len(prior) != len(entries)
            or len({b["entity_id"] for b in prior.values()}) != len(prior)
            or {b["version_id"] for b in prior.values()} != by_version.keys()
        ):
            raise ContractError(
                "incomplete or stale bindings: reload the exact map for this release"
            )
        rows = tuple(
            _item(k, b, by_version[b["version_id"]], bundle, org, channel)
            for k, b in prior.items()
        )
        validate_rules(rows, (), contracts=bundle.contracts)
        return rows
    except ContractError:
        raise
    except (ValueError, TypeError, KeyError, AttributeError) as exc:
        raise ContractError(
            "malformed typed release: use read_release(exact=True)"
        ) from exc


@dataclass(frozen=True)
class _Policy:
    bundle: Bundle
    channel: str
    rules: Sequence[Mapping]
    extra_check: Callable | None

    def validate(self, rows):
        validate_rules(
            rows,
            self.rules,
            contracts=self.bundle.contracts,
            extra_check=self.extra_check,
        )


def _overlay(policy, base, changes, bindings, additions):
    bundle, channel = policy.bundle, policy.channel
    selected = previous_for(changes, bindings, additions=additions)
    bound = _bind_previous(changes, selected)
    state = {row.key: row for row in base}
    for item in bound:
        if item.partners:
            raise ContractError("channel editing requires a single owner")
        c = item.contract
        declared = bundle.lookup(c.kind, c.version)
        if (
            c.channel != channel
            or declared is None
            or (declared is not c and declared.spec() != c.spec())
        ):
            raise ContractError(f"{c.kind}: use the reviewed bundle and channel")
        state[item.key] = item
    policy.validate(state.values())
    return selected, tuple(state.values())


def preview_patch(
    bundle,
    release,
    bindings,
    changes,
    *,
    organization_id,
    channel,
    additions=(),
    rules=(),
    extra_check=None,
):
    """Validate an overlay including retained rows. No database or file writes."""
    prior = _compact(bindings)
    base = restore_state(
        bundle, release, prior, organization_id=organization_id, channel=channel
    )
    _, rows = _overlay(
        _Policy(bundle, channel, rules, extra_check),
        base,
        list(changes),
        prior,
        additions,
    )
    return rows
