"""Read-only change reports. IDs and field paths are public to the requesting reader."""

from __future__ import annotations

import re
from collections import defaultdict
from decimal import Decimal
from pathlib import Path
from uuid import UUID

from .bundle import Bundle
from .codec import ContractError, decimal_text, parse_json, render_json


def _report():
    return {"added": [], "removed": [], "changed": [], "conflicts": []}


def _contracts(bundle):
    by_kind = defaultdict(dict)
    for contract in bundle.contracts:
        by_kind[contract.kind][contract.version] = contract
    return by_kind


def compare_schemas(before: Bundle, after: Bundle) -> dict:
    """Compare type inventory and preview installation against the earlier package."""
    left, right = _contracts(before), _contracts(after)
    report = _report()
    report["retained_versions"] = []
    report["prerequisites"] = [
        {"kind": k, "version": v}
        for k, v in after.prerequisites()
        if v not in left.get(k, {})
    ]

    def conflict(kind, version, code, action, **details):
        report["conflicts"].append(
            dict(kind=kind, version=version, code=code, action=action, **details)
        )

    for kind in sorted(left.keys() - right.keys()):
        report["removed"].append(kind)
        conflict(
            kind,
            max(left[kind]),
            "missing_kind",
            "Restore the type. Omission does not uninstall it.",
        )
    for kind in sorted(right):
        old = left.get(kind, {})
        new = right[kind]
        last = max(old, default=0)
        if not old:
            report["added"].append(kind)
        elif max(new) < last:
            conflict(
                kind,
                last,
                "downgrade",
                "Keep the latest version and issue a successor.",
            )
        for version in sorted(old.keys() - new.keys()):
            report["retained_versions"].append({"kind": kind, "version": version})
        for version, contract in sorted(new.items()):
            fields = contract.spec()["fields"]
            if version in old:
                previous = old[version]
                # ext.install compares a digest of the complete JSON declaration.
                if render_json(previous.spec()) != render_json(contract.spec()):
                    former = previous.spec()["fields"]
                    changed = sorted(
                        k
                        for k in fields.keys() | former.keys()
                        if render_json(fields.get(k)) != render_json(former.get(k))
                    )
                    conflict(
                        kind,
                        version,
                        "version_redefined",
                        "Restore the original definition and add a new version.",
                        fields=changed,
                        channel_changed=previous.channel != contract.channel,
                    )
                continue
            if version <= last:
                conflict(
                    kind,
                    version,
                    "unknown_history",
                    "Supply the earlier package including this version.",
                )
                continue
            if version == 1:
                continue
            previous = new.get(version - 1) or old.get(version - 1)
            if previous is None:
                conflict(kind, version, "version_gap", "Supply the preceding version.")
                continue
            try:
                additions = contract.successor_fields(previous)
            except ContractError as error:
                conflict(
                    kind,
                    version,
                    "incompatible_contract",
                    "Keep the channel and all earlier field rules. Use a new field or type.",
                    reason=str(error),
                )
                continue
            required = [k for k in additions if fields[k].get("required", True)]
            report["changed"].append(
                {
                    "kind": kind,
                    "version": version,
                    "fields": additions,
                    "required": required,
                    "action": "Update writers before sending this version."
                    if required
                    else "Check source mappings for the new version.",
                }
            )
    return report


def read_release_json(path: str | Path) -> dict:
    """Parse an exact release export without binary floating point or duplicate keys."""
    try:
        data = parse_json(Path(path).read_text(encoding="utf-8-sig"))
    except (ValueError, RecursionError) as exc:
        raise ContractError(
            "Expected exact release JSON with unique keys and finite numbers"
        ) from exc
    if not isinstance(data, dict):
        raise ContractError("Expected one release object")
    return data


def _id(value):
    if not isinstance(value, (str, UUID)):
        raise ContractError("Missing or invalid UUID in release")
    try:
        return str(UUID(str(value)))
    except ValueError as exc:
        raise ContractError(
            "Expected UUIDs for release, scope, entity and version identifiers"
        ) from exc


def _exact(value):
    """JSON equality keeps booleans distinct from 0/1 and objects independent of key order."""
    if value is None or isinstance(value, (bool, str)):
        return (type(value), value)
    if type(value) is int or isinstance(value, Decimal):
        decimal_text(Decimal(value))
        return (Decimal, value)
    if isinstance(value, list):
        return tuple(_exact(item) for item in value)
    if isinstance(value, dict) and all(isinstance(k, str) for k in value):
        return {k: _exact(v) for k, v in value.items()}
    raise ContractError(
        "Read releases with exact=True or read_release_json before comparing"
    )


def _manifest(release):
    if not isinstance(release, dict) or not isinstance(release.get("entries"), list):
        raise ContractError("Expected a complete release with entries")
    channel = release.get("channel")
    if not isinstance(channel, str) or not channel.strip():
        raise ContractError("Missing release channel")
    identity = (_id(release.get("scope_org_id")), channel)
    entries = defaultdict(dict)
    subjects = {}
    for entry in release["entries"]:
        if not isinstance(entry, dict) or not isinstance(entry.get("canonical"), dict):
            raise ContractError("Expected canonical release entries")
        kind = entry.get("component_kind")
        if not isinstance(kind, str) or not re.fullmatch("[a-z][a-z0-9_]*", kind):
            raise ContractError("Invalid component kind")
        subject = _id(entry.get("entity_id"))
        version = _id(entry.get("row_version_ref"))
        if (kind, version) in subjects:
            raise ContractError("Duplicate typed version in release")
        subjects[kind, version] = subject
        data = entry["canonical"]
        if "entity_id" in data and _id(data["entity_id"]) != subject:
            raise ContractError("Canonical entity differs from the release entry")
        if "version_id" in data and _id(data["version_id"]) != version:
            raise ContractError("Canonical version differs from the release entry")
        entries[kind, subject][version] = _exact(data)
    return identity, entries, subjects


def _different(a, b):
    return {k for k in a.keys() | b.keys() if a.get(k) != b.get(k)}


def _changed(old, new):
    # Multiple versions can coexist. Only compare new versions pairwise when unambiguous.
    removed = old.keys() - new.keys()
    added = new.keys() - old.keys()
    pairs = [(old[k], new[k]) for k in old.keys() & new.keys()]
    paired = len(removed) == len(added) == 1
    if paired:
        pairs.append((old[next(iter(removed))], new[next(iter(added))]))
    fields, metadata = set(), set()
    for a, b in pairs:
        if isinstance(a.get("fields"), dict) and isinstance(b.get("fields"), dict):
            fields.update(_different(a["fields"], b["fields"]))
            metadata.update(_different(a, b) - {"fields"})
        else:
            fields.update(_different(a, b))
    return {
        "before_versions": sorted(old),
        "after_versions": sorted(new),
        "fields": sorted(fields),
        "metadata": sorted(metadata),
        "unpaired": bool(removed or added) and not paired,
    }


def compare_releases(before: dict, after: dict) -> dict:
    """Compare exact reader payloads. Absence from the next scope is not a deletion."""
    scope, left, former = _manifest(before)
    other, right, current = _manifest(after)
    report = _report()
    report.update(before_id=_id(before.get("id")), after_id=_id(after.get("id")))
    if scope != other:
        report["conflicts"].append(
            {
                "code": "different_scope",
                "action": "Select releases for the same organization and channel.",
            }
        )
        return report
    report["coverage_changed"] = any(
        _exact(before.get(k)) != _exact(after.get(k))
        for k in ("coverage_kind", "coverage_criteria")
    )
    for key in sorted(former.keys() & current.keys()):
        if former[key] != current[key]:
            report["conflicts"].append(
                {
                    "kind": key[0],
                    "version": key[1],
                    "code": "version_moved",
                    "action": "Compare the entity identifiers with the original manifests.",
                }
            )
    for kind, subject in sorted(left.keys() | right.keys()):
        old, new = left.get((kind, subject)), right.get((kind, subject))
        key = {"kind": kind, "entity_id": subject}
        if old is None:
            report["added"].append(dict(**key, versions=sorted(new)))
        elif new is None:
            report["removed"].append(dict(**key, versions=sorted(old)))
        elif old != new:
            report["changed"].append(dict(**key, **_changed(old, new)))
            if any(old[k] != new[k] for k in old.keys() & new.keys()):
                report["conflicts"].append(
                    dict(
                        **key,
                        code="same_version_different_content",
                        action="Check canonicalization versions, source exports and pub.verify_release.",
                    )
                )
    if report["before_id"] == report["after_id"] and (
        left != right or report["coverage_changed"]
    ):
        report["conflicts"].append(
            {
                "code": "same_release_different_manifest",
                "action": "Export both releases again and verify the saved release.",
            }
        )
    return report
