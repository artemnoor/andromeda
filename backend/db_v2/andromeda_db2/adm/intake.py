"""Preflight for approved external identifiers and partial application updates.

The adapter produces proposals. The registrar must still record the canonical
document and decision through the governed observation and command APIs.
"""

from collections import defaultdict
from copy import deepcopy
from dataclasses import dataclass
from datetime import datetime
from uuid import UUID


@dataclass(frozen=True)
class Binding:
    owner: UUID
    namespace: str
    epoch: UUID
    kind: str
    raw: str
    start: datetime
    end: datetime | None
    target: UUID
    decision: UUID


def resolve_binding(bindings, *, owner, namespace, epoch, kind, raw, at):
    """Use a trusted set of current approvals, matching raw IDs byte for byte."""
    if not isinstance(raw, str) or not raw or at.utcoffset() is None or not namespace:
        raise ValueError("invalid_binding")
    candidates = []
    for b in bindings:
        if (b.owner, b.namespace, b.epoch, b.kind, b.raw) != (
            owner,
            namespace,
            epoch,
            kind,
            raw,
        ):
            continue
        if b.start.utcoffset() is None or (
            b.end is not None and (b.end.utcoffset() is None or b.end <= b.start)
        ):
            raise ValueError("invalid_interval")
        if b.start <= at and (b.end is None or at < b.end):
            candidates.append(b)
    if len(candidates) != 1 or not candidates[0].decision or not candidates[0].target:
        raise ValueError("binding_review")
    return candidates[0]


@dataclass(frozen=True)
class Change:
    event: UUID
    application: UUID
    occurred: datetime
    parents: tuple[UUID, ...]
    # Field -> (observed field version or None, replacement value or explicit unknown)
    patch: dict


def materialize(application, changes, *, decisions):
    """Return one version per field after verifying all supplied base versions.

    decisions is a separately authenticated map of merge event to decision ID.
    Concurrent disjoint writes commute. Preference order is replaced as a unit.
    """
    fields = {"consent", "preferences", "scores"}
    events = {}
    for x in changes:
        if (
            x.application != application
            or x.occurred.utcoffset() is None
            or not x.patch
            or set(x.patch) - fields
            or len(set(x.parents)) != len(x.parents)
        ):
            raise ValueError("invalid_change")
        x = Change(x.event, application, x.occurred, tuple(sorted(x.parents)), x.patch)
        if events.setdefault(x.event, x) != x:
            raise ValueError("mirror_conflict")
    if not events or any(p not in events for x in events.values() for p in x.parents):
        raise ValueError("parent_gap")
    done = {}
    ancestors = {}

    def join(keys):
        state = defaultdict(set)
        for key in keys:
            for field, head in done[key].items():
                state[field].add(head)
        return {
            f: {v for v in heads if not any(v in ancestors[h] for h in heads)}
            for f, heads in state.items()
        }

    while len(done) < len(events):
        ready = [
            v
            for v in events.keys() - done.keys()
            if set(events[v].parents) <= done.keys()
        ]
        if not ready:
            raise ValueError("cycle")
        for key in ready:
            x = events[key]
            if any(events[p].occurred > x.occurred for p in x.parents):
                raise ValueError("parent_time")
            ancestors[key] = set(x.parents).union(*(ancestors[p] for p in x.parents))
            state = join(x.parents)
            if len(x.parents) > 1 and (
                not decisions.get(key)
                or set(x.patch) != fields
                or any(p in ancestors[q] for p in x.parents for q in x.parents)
            ):
                raise ValueError("merge_denied")
            for f, (base, value) in x.patch.items():
                expected = state.get(f, set())
                bases = (
                    set(base)
                    if isinstance(base, tuple)
                    else set()
                    if base is None
                    else {base}
                )
                if bases != expected:
                    raise ValueError("stale_field")
                if value is not None and (
                    type(value) is not bool
                    if f == "consent"
                    else not isinstance(value, list)
                ):
                    raise ValueError("invalid_field")
                state[f] = {key}
            if set(state) != fields or any(len(heads) != 1 for heads in state.values()):
                raise ValueError("incomplete_change")
            done[key] = {f: next(iter(heads)) for f, heads in state.items()}
    current = join(events.keys() - {p for x in events.values() for p in x.parents})
    if any(len(heads) != 1 for heads in current.values()):
        raise ValueError("dispute")
    versions = {f: next(iter(heads)) for f, heads in current.items()}
    return {f: deepcopy(events[v].patch[f][1]) for f, v in versions.items()}, versions
