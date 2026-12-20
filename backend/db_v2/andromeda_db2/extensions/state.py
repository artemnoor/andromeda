"""Reconstruct a typed snapshot from verified publication data, without source files."""

from collections.abc import Callable, Mapping, Sequence
from copy import deepcopy
from dataclasses import dataclass, replace
from datetime import date
from uuid import UUID

from .batch import Item, Ref, _bind_known, _bind_previous, previous_for
from .bindings import _compact
from .bundle import Bundle
from .codec import ContractError
from .rules import validate_rules


def _uuid(value, field):
    try:
        return str(UUID(str(value)))
    except ValueError as exc:
        raise ContractError(f"invalid {field} in release") from exc


def _partners(partner_ids, org):
    if not isinstance(partner_ids, (list, tuple, set, frozenset)):
        raise ContractError("partner_ids must list the approved partner organizations")
    approved = frozenset(_uuid(v, "partner") for v in partner_ids)
    if len(approved) != len(partner_ids) or org in approved:
        raise ContractError(
            "partner_ids must be distinct and exclude the root organization"
        )
    return approved


def _check_scope(owners, approved):
    if not owners <= approved:
        if not approved:
            raise ContractError(
                "channel editing requires a single owner unless partner_ids are approved"
            )
        raise ContractError("partner outside the approved organization scope")


def _item(key, receipt, entry, bundle, org, channel, approved):
    data = entry["canonical"]
    owners = data.get("owners")
    if not isinstance(owners, list):
        raise ContractError("expected the published owner list")
    ids = {_uuid(v, "owner") for v in owners}
    if org not in ids or len(ids) != len(owners):
        raise ContractError("invalid published owners")
    partners = ids - {org}
    _check_scope(partners, approved)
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
        partners=tuple(sorted(partners)),
    )


def restore_state(
    bundle, release, bindings, *, organization_id, channel, partner_ids=()
):
    """Use read_release(exact=True) and the original, private binding map.

    A complete typed channel for one root organization is required. Never infer absence or
    source keys from a partial response. This checks correspondence, not trust
    in the caller's JSON. Use edit_channel for an authoritative read.
    """
    prior = _compact(bindings)
    org = _uuid(organization_id, "organization")
    approved = _partners(partner_ids, org)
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
            _item(k, b, by_version[b["version_id"]], bundle, org, channel, approved)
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
    partner_ids: frozenset[str]

    def validate(self, rows):
        validate_rules(
            rows,
            self.rules,
            contracts=self.bundle.contracts,
            extra_check=self.extra_check,
        )


def _linked_partners(item, state, known):
    # Local Ref targets have already been visited in dependency order.
    # An external UUID can have further historical owners only SQL knows.
    for name, spec in item.contract.spec()["fields"].items():
        if spec["type"] not in ("reference", "references") or name not in item.fields:
            continue
        value = item.fields[name]
        for target in value if spec["type"] == "references" else [value]:
            key = (
                target.key
                if isinstance(target, Ref)
                else known.get(str(target).lower())
            )
            if key in state:
                yield from state[key].partners


def _overlay(policy, base, changes, bindings, additions, *, preview=False):
    bundle, channel = policy.bundle, policy.channel
    selected = previous_for(changes, bindings, additions=additions)
    retained = {k: v for k, v in bindings.items() if k not in selected}
    if retained:
        changes = [
            _bind_known(row, retained) if isinstance(row.fields, Mapping) else row
            for row in changes
        ]
    bound = _bind_previous(changes, selected, preview=preview)
    known = {row.entity_id: row.key for row in base}
    declared_partners = {}
    state = {row.key: row for row in base}
    for item in bound:
        prior = state.get(item.key)
        previous = set(prior.partners) if prior else set()
        # The default empty tuple means inherit. A nonempty assignment is
        # explicit and must retain every previous owner, including linked ones.
        partners = (
            {_uuid(v, "partner") for v in item.partners} if item.partners else previous
        )
        _check_scope(partners, policy.partner_ids)
        if not previous <= partners:
            raise ContractError("cannot remove a published partner")
        declared_partners[item.key] = tuple(sorted(partners))
        effective = partners.union(_linked_partners(item, state, known))
        item = replace(item, partners=tuple(sorted(effective)))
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
    prepared = [replace(row, partners=declared_partners[row.key]) for row in changes]
    return selected, tuple(state.values()), prepared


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
    partner_ids=(),
):
    """Validate an overlay including retained rows. No database or file writes."""
    prior = _compact(bindings)
    approved = _partners(partner_ids, _uuid(organization_id, "organization"))
    base = restore_state(
        bundle,
        release,
        prior,
        organization_id=organization_id,
        channel=channel,
        partner_ids=approved,
    )
    _, rows, _ = _overlay(
        _Policy(bundle, channel, rules, extra_check, approved),
        base,
        list(changes),
        prior,
        additions,
        preview=True,
    )
    return rows
