"""Reference oracle for admission seat semantics (ADM-008/009/010).

The oracle deliberately separates five questions that used to be conflated:

* ``pool_capacity`` -- declared capacity of one or more competition pools;
* ``accessible_competition_capacity`` -- union of pool seats reachable by an
  offering/program through common competitions;
* ``dedicated_allocation`` -- seats expressly earmarked to a target; absence of
  a dedicated allocation is ``unknown``, never the capacity of a shared pool;
* ``aggregate_capacity`` -- union of all pool and dedicated seat sets available
  to the queried target(s);
* ``observed_enrollment`` -- observed occupied seats, never capacity.

The set algebra is intentionally conservative.  Two different allocation
assertions are never merged merely because their target/scope keys match, and
they are never added unless disjointness (or a covering superset) is explicitly
established.  Relations are order-independent; contradictory relation evidence
produces ``conflict``.

Time intervals are half-open ``[valid_from, valid_to)``.  A missing bound is
unknown unless explicitly marked by ``open_start`` / ``open_end``.  Unknown
applicability never enters an exact result.
"""

from __future__ import annotations

import json
from collections import defaultdict
from collections.abc import Iterable
from datetime import date, datetime
from typing import Any

ALLOWED_SEAT_SEMANTICS = {
    "pool_capacity",
    "dedicated_allocation",
    "quota_component",
    "observed_enrollment",
    "aggregate_total",
    "unknown",
}
QUERY_KINDS = {
    "pool_capacity",
    "accessible_competition_capacity",
    "dedicated_allocation",
    "sum_dedicated_allocations",
    "aggregate_capacity",
    "observed_enrollment",
    "single_allocation",
}
UNKNOWN_STATES = {
    "unknown",
    "not_stated",
    "not_applicable",
    "contradictory",
    "unverified",
    "extraction_failed",
    "withheld",
}
CONTEXT_DIMS = (
    "campaign_ref",
    "stage_ref",
    "organization_ref",
    "level_ref",
    "study_form",
    "funding_type_ref",
    "quota_type_ref",
    "basis_ref",
)


class AllocationInputError(ValueError):
    """Malformed allocation/relation input (not a domain uncertainty)."""


def _parse_date(value: Any) -> date | None:
    if value in (None, ""):
        return None
    if isinstance(value, datetime):
        return value.date()
    if isinstance(value, date):
        return value
    return date.fromisoformat(str(value)[:10])


def _quantity(a: dict) -> tuple[str, int | None]:
    """Return ("known", int) or (epistemic-status, None)."""
    q = a.get("quantity")
    if isinstance(q, dict):
        status = q.get("status")
        if status == "known":
            val = q.get("value")
            if isinstance(val, bool) or not isinstance(val, int) or val < 0:
                raise AllocationInputError(
                    "known quantity must be a non-negative integer"
                )
            return "known", val
        if status in UNKNOWN_STATES:
            return status, None
        raise AllocationInputError(f"unsupported quantity status: {status!r}")
    if isinstance(q, int) and not isinstance(q, bool):
        if q < 0:
            raise AllocationInputError("quantity cannot be negative")
        return "known", q
    if q is None:
        return "not_stated", None
    raise AllocationInputError(f"unsupported quantity shape: {q!r}")


def _context_value(obj: dict, key: str) -> Any:
    value = obj.get(key)
    if isinstance(value, dict) and "status" in value:
        if value.get("status") == "known":
            return value.get("value")
        return None
    return value


def _context_unknown(obj: dict, key: str) -> bool:
    value = obj.get(key)
    if isinstance(value, dict) and "status" in value:
        return value.get("status") != "known"
    return False


def _canonical_payload(a: dict) -> str:
    """Canonical representation of an allocation assertion for duplicate IDs."""
    normalized: dict[str, Any] = {}
    list_fields = {
        "target_refs",
        "beneficiary_refs",
        "source_refs",
        "evidence_refs",
        "served_offering_refs",
    }
    for k, v in a.items():
        if k.startswith("_") or k in {"note", "comment"}:
            continue
        if k in list_fields and isinstance(v, list):
            normalized[k] = sorted({str(x) for x in v})
        else:
            normalized[k] = v
    return json.dumps(
        normalized, ensure_ascii=False, sort_keys=True, separators=(",", ":")
    )


def _seat_semantics(a: dict) -> str:
    explicit = a.get("seat_semantics")
    if explicit:
        if explicit not in ALLOWED_SEAT_SEMANTICS:
            raise AllocationInputError(f"unsupported seat_semantics: {explicit!r}")
        return explicit
    # Backward-compatible inference only for legacy records.  New fixtures and
    # the conceptual model require the explicit attribute.
    kind = a.get("distribution_kind")
    if kind == "shared_pool":
        return "pool_capacity"
    if kind == "observed_enrollment":
        return "observed_enrollment"
    if (
        kind in {"child_allocation", "quota_component"}
        or a.get("quantity_semantics") == "quota_component"
    ):
        return "quota_component"
    if kind == "aggregate":
        return "aggregate_total"
    if kind == "independent":
        return "dedicated_allocation"
    return "unknown"


def _beneficiaries(a: dict) -> set[str]:
    if "beneficiary_refs" in a and a.get("beneficiary_refs") is not None:
        v = a.get("beneficiary_refs")
    else:
        v = a.get("target_refs", [])
    if isinstance(v, str):
        return {v}
    return {str(x) for x in (v or [])}


def _targets(a: dict) -> set[str]:
    v = a.get("target_refs", [])
    if isinstance(v, str):
        return {v}
    return {str(x) for x in (v or [])}


def _period_status(obj: dict, as_of: date | None) -> str:
    """Return active|inactive|unknown for a validity period.

    Half-open interval [valid_from, valid_to).  Unknown is distinct from an
    explicitly open boundary.  A completely absent period is unknown.
    """
    if (
        obj.get("period_status") in UNKNOWN_STATES
        or obj.get("validity_unknown") is True
    ):
        return "unknown"
    has_vf_key = "valid_from" in obj
    has_vt_key = "valid_to" in obj
    raw_vf = obj.get("valid_from")
    raw_vt = obj.get("valid_to")
    open_start = obj.get("open_start") is True
    open_end = obj.get("open_end") is True

    vf = _parse_date(raw_vf)
    vt = _parse_date(raw_vt)
    if raw_vf not in (None, "") and vf is None:
        return "unknown"
    if raw_vt not in (None, "") and vt is None:
        return "unknown"

    start_known = vf is not None
    end_known = vt is not None
    if not start_known:
        # Explicit open_start=True means -infinity only when no contradictory
        # concrete start is present.  A null/missing start without it is unknown.
        if not open_start:
            return "unknown"
        if has_vf_key and raw_vf is not None and raw_vf != "":
            return "unknown"
    if not end_known:
        if not open_end:
            return "unknown"
        if has_vt_key and raw_vt is not None and raw_vt != "":
            return "unknown"
    if start_known and end_known and vf > vt:
        raise AllocationInputError(f"invalid validity interval: {vf} > {vt}")
    if as_of is None:
        return "active"
    if start_known and as_of < vf:
        return "inactive"
    if end_known and as_of >= vt:
        return "inactive"
    return "active"


def _overlap_period_status(rel: dict, as_of: date | None) -> str:
    # Relations may be asserted as atemporal evidence in synthetic tests.  For
    # exactness we still require an explicit validity period in the model; the
    # oracle treats a completely absent period as unknown, just like allocations.
    return _period_status(rel, as_of)


def _is_accepted(obj: dict) -> bool:
    return obj.get("status", "accepted") == "accepted"


def _match_semantics(a: dict, query_kind: str, targets: set[str]) -> tuple[bool, str]:
    sem = _seat_semantics(a)
    tgt = _targets(a)
    ben = _beneficiaries(a)
    if query_kind == "pool_capacity":
        if sem != "pool_capacity":
            return False, "semantics_mismatch"
        if not (targets & tgt):
            return False, "target_mismatch"
        return True, ""
    if query_kind == "accessible_competition_capacity":
        if sem != "pool_capacity":
            return False, "semantics_mismatch"
        if not (targets & ben):
            return False, "target_mismatch"
        return True, ""
    if query_kind in {"dedicated_allocation", "sum_dedicated_allocations"}:
        if sem != "dedicated_allocation":
            return False, "semantics_mismatch"
        if not (targets & (tgt | ben)):
            return False, "target_mismatch"
        return True, ""
    if query_kind == "aggregate_capacity":
        if sem == "pool_capacity":
            if not (targets & ben):
                return False, "target_mismatch"
            return True, ""
        if sem == "dedicated_allocation":
            if not (targets & (tgt | ben)):
                return False, "target_mismatch"
            return True, ""
        if sem in {
            "quota_component",
            "observed_enrollment",
            "aggregate_total",
            "unknown",
        }:
            return False, "semantics_mismatch"
        return False, "semantics_mismatch"
    if query_kind == "observed_enrollment":
        if sem != "observed_enrollment":
            return False, "semantics_mismatch"
        if not (targets & (tgt | ben)):
            return False, "target_mismatch"
        return True, ""
    if query_kind == "single_allocation":
        if not (targets & (tgt | ben)):
            return False, "target_mismatch"
        return True, ""
    raise AllocationInputError(f"unsupported query_kind: {query_kind!r}")


def _normalise_relation(rel: dict) -> tuple[str, str, str, str | None, str | None]:
    a = rel.get("allocation_a_ref") or rel.get("a")
    b = rel.get("allocation_b_ref") or rel.get("b")
    if not a or not b:
        raise AllocationInputError(
            "overlap relation requires allocation_a_ref and allocation_b_ref"
        )
    kind = rel.get("overlap_kind") or rel.get("relation_kind") or "unknown"
    mapping = {
        "disjoint": "disjoint",
        "equal": "equal",
        "subset": "subset",
        "partial": "partial_overlap",
        "partial_overlap": "partial_overlap",
        "intersects": "partial_overlap",
        "overlap": "partial_overlap",
        "unknown": "unknown",
    }
    if kind not in mapping:
        raise AllocationInputError(f"unsupported relation kind: {kind!r}")
    kind = mapping[kind]
    direction = rel.get("subset_direction")
    if direction and direction not in {"a_subset_b", "b_subset_a"}:
        raise AllocationInputError(f"unsupported subset_direction: {direction!r}")
    return str(a), str(b), kind, direction, rel.get("id")


def _compare_context(
    allocated: dict[str, dict], query_ctx: dict
) -> tuple[str | None, list[dict], list[dict]]:
    """Resolve query context and identify mismatching/uncertain allocations.

    Returns (fatal_reason, exclusions, uncertain_scope).  Context dimensions not
    supplied by the query are checked for unambiguous values across the
    otherwise matching candidate records; mixing two campaigns/stages without
    an explicit query context is rejected instead of silently summed.
    """
    exclusions: list[dict] = []
    uncertain: list[dict] = []
    # Detect a query that tries to select from more than one value of a
    # context dimension without naming the dimension.
    for dim in (
        "campaign_ref",
        "stage_ref",
        "organization_ref",
        "level_ref",
        "study_form",
    ):
        if query_ctx.get(dim) in (None, "") and allocated:
            vals = {
                _context_value(a, dim)
                for a in allocated.values()
                if _context_value(a, dim) not in (None, "")
            }
            if len(vals) > 1:
                return f"ambiguous_context:{dim}", exclusions, uncertain
    return None, exclusions, uncertain


def _filter_candidates(
    by_id: dict[str, dict],
    query_kind: str,
    query: dict,
    q_targets: set[str],
    query_ctx: dict,
    as_of: date | None,
) -> tuple[dict[str, dict], list[dict], list[dict], set[str]]:
    excluded: list[dict] = []
    uncertain: list[dict] = []
    matched_any: set[str] = set()
    candidates: dict[str, dict] = {}
    # First pass: semantic/target matching, then context filters.
    for aid, a in sorted(by_id.items()):
        if (
            query_kind
            in {
                "pool_capacity",
                "accessible_competition_capacity",
                "dedicated_allocation",
                "aggregate_capacity",
                "observed_enrollment",
                "single_allocation",
            }
            and query.get("target_scope_type")
            and a.get("target_scope_type") != query.get("target_scope_type")
        ):
            excluded.append({"id": aid, "reason": "scope_type_mismatch"})
            continue
        ok, why = _match_semantics(a, query_kind, q_targets)
        if not ok:
            excluded.append({"id": aid, "reason": why})
            continue
        matched_any.add(aid)
        if not _is_accepted(a):
            excluded.append({"id": aid, "reason": "status_not_accepted"})
            continue
        st = _period_status(a, as_of)
        if st == "inactive":
            excluded.append({"id": aid, "reason": "outside_valid_period"})
            continue
        if st == "unknown":
            uncertain.append({"id": aid, "reason": "valid_period_unknown"})
            continue
        # Context filters: absent value in allocation is uncertain, not a match.
        ctx_mismatch = False
        ctx_unknown = None
        for dim in CONTEXT_DIMS:
            qv = query_ctx.get(dim)
            if qv in (None, ""):
                continue
            av = _context_value(a, dim)
            if _context_unknown(a, dim) or av in (None, ""):
                ctx_unknown = f"context_unknown:{dim}"
                break
            if str(av) != str(qv):
                excluded.append({"id": aid, "reason": f"context_mismatch:{dim}"})
                ctx_mismatch = True
                break
        if ctx_mismatch:
            continue
        if ctx_unknown:
            uncertain.append({"id": aid, "reason": ctx_unknown})
            continue
        candidates[aid] = a
    return candidates, excluded, uncertain, matched_any


def _build_pair_relations(
    included_ids: set[str],
    allocations: dict[str, dict],
    overlaps: Iterable[dict],
    as_of: date | None,
    qty: dict[str, tuple[str, int | None]],
) -> tuple[dict[tuple[str, str], str], set[tuple[str, str, str]], list[str], dict]:
    """Resolve all accepted pair relations among included allocations.

    Returns (resolved_pairs, conflicts, reasons, relation_meta).  A resolved pair
    maps canonical (i,j), i<j, to disjoint|equal|subset|partial_overlap|unknown.
    Subset direction is stored in relation_meta[(i,j,"subset")] = "i_subset_j" |
    "j_subset_i" when applicable.
    """
    defaultdict(list)
    dedup_keys: set[str] = set()
    relation_meta: dict[str, Any] = {}
    excluded_relations: list[dict] = []

    # Implicit parent -> child subset edges are added later so they can
    # participate in the same conflict/closure checks.
    pair_records: list[dict] = []
    for idx, rel in enumerate(overlaps or []):
        if not isinstance(rel, dict):
            raise AllocationInputError("overlap relation must be an object")
        rid = rel.get("id") or f"relation#{idx}"
        a, b, kind, direction, _ = _normalise_relation(rel)
        if a == b:
            if kind not in {"equal", "subset", "unknown"}:
                pair_records.append(
                    {
                        "id": rid,
                        "a": a,
                        "b": b,
                        "i": a,
                        "j": b,
                        "kind": kind,
                        "direction": direction,
                        "self_conflict": True,
                    }
                )
            continue
        if a not in included_ids or b not in included_ids:
            continue
        if not _is_accepted(rel):
            excluded_relations.append({"id": rid, "reason": "relation_not_accepted"})
            continue
        pst = _overlap_period_status(rel, as_of)
        if pst == "inactive":
            excluded_relations.append({"id": rid, "reason": "relation_outside_period"})
            continue
        # Make orientation canonical for pair identity, preserve direction.
        if a < b:
            i, j = a, b
            dir_ij = (
                {"a_subset_b": "i_subset_j", "b_subset_a": "j_subset_i"}.get(
                    direction, direction
                )
                if direction
                else None
            )
        else:
            i, j = b, a
            dir_ij = (
                {"a_subset_b": "j_subset_i", "b_subset_a": "i_subset_j"}.get(
                    direction, direction
                )
                if direction
                else None
            )
        payload = json.dumps(
            {
                "a": i,
                "b": j,
                "kind": kind,
                "direction": dir_ij,
                "period": [
                    rel.get("valid_from"),
                    rel.get("valid_to"),
                    rel.get("open_start"),
                    rel.get("open_end"),
                ],
                "status": rel.get("status", "accepted"),
            },
            sort_keys=True,
            ensure_ascii=False,
        )
        key = f"{rid}|{payload}"
        if key in dedup_keys:
            continue
        dedup_keys.add(key)
        rec = {
            "id": rid,
            "i": i,
            "j": j,
            "kind": kind,
            "direction": dir_ij,
            "period_unknown": pst == "unknown",
        }
        # Duplicate relation id with incompatible payload => conflict.
        if any(
            r["id"] == rid
            and (r["i"], r["j"], r["kind"], r["direction"]) != (i, j, kind, dir_ij)
            for r in pair_records
        ):
            return (
                {},
                {(i, j, "duplicate_relation_id_conflicting")},
                ["duplicate_relation_id_conflicting"],
                {"excluded_relations": excluded_relations},
            )
        pair_records.append(rec)

    # Explicit parent references are child subset parent.
    parent_conflicts: set[tuple[str, str, str]] = set()
    for aid in sorted(included_ids):
        p = allocations[aid].get("parent_allocation_ref") or allocations[aid].get(
            "parent"
        )
        if p and p in included_ids and p != aid:
            i, j = (aid, p) if aid < p else (p, aid)
            direction = "i_subset_j" if aid == i else "j_subset_i"
            pair_records.append(
                {
                    "id": f"implicit-parent:{aid}->{p}",
                    "i": i,
                    "j": j,
                    "kind": "subset",
                    "direction": direction,
                    "period_unknown": False,
                }
            )

    resolved: dict[tuple[str, str], str] = {}
    conflicts: set[tuple[str, str, str]] = set(parent_conflicts)
    reasons: list[str] = []
    subset_dirs: dict[tuple[str, str], set[str]] = defaultdict(set)

    # Group records by unordered pair, including self-loop handling.
    by_pair: dict[tuple[str, str], list[dict]] = defaultdict(list)
    for rec in pair_records:
        if rec.get("self_conflict"):
            conflicts.add((rec["i"], rec["j"], "self_relation_conflict"))
            reasons.append("relation_self_conflict")
            continue
        by_pair[(rec["i"], rec["j"])].append(rec)

    for (i, j), recs in sorted(by_pair.items()):
        uncertain_recs = [r for r in recs if r["period_unknown"]]
        decisive = [
            r for r in recs if r["kind"] != "unknown" and not r["period_unknown"]
        ]
        # Unknown-period relation evidence is not ignored: it makes an otherwise
        # unproven pair uncertain; if there is a decisive relation too we still
        # need conflict if the decisive relation + unknown could contradict.
        if uncertain_recs and not decisive:
            resolved[(i, j)] = "unknown"
            relation_meta[f"{i}|{j}|uncertain_relation"] = True
            continue
        kinds = {r["kind"] for r in decisive}
        has_disjoint = "disjoint" in kinds
        has_equal = "equal" in kinds
        has_partial = "partial_overlap" in kinds
        has_subset = "subset" in kinds
        dir_set = set()
        dir_missing = False
        for r in decisive:
            if r["kind"] == "subset":
                if r["direction"] == "i_subset_j":
                    dir_set.add("i_subset_j")
                elif r["direction"] == "j_subset_i":
                    dir_set.add("j_subset_i")
                else:
                    dir_missing = True
        if dir_missing:
            reasons.append(f"subset_direction_unknown:{i}:{j}")
            resolved[(i, j)] = "unknown"
            relation_meta[f"{i}|{j}|subset_direction_unknown"] = True
            continue
        both_dirs = {"i_subset_j", "j_subset_i"} <= dir_set
        effective_equal = has_equal or both_dirs
        effective_subset = has_subset and not effective_equal
        conflict = False
        if has_disjoint and (effective_equal or effective_subset or has_partial):
            conflict = True
        if has_partial and (effective_equal or effective_subset):
            conflict = True
        if has_equal and effective_subset:
            # equal + one-way subset are logically compatible; equal wins.
            effective_subset = False
        definite_kind = (
            "disjoint"
            if has_disjoint
            else "equal"
            if effective_equal
            else "subset"
            if effective_subset
            else "partial_overlap"
            if has_partial
            else None
        )
        # Unknown-period relation evidence cannot be ignored if it asserts a
        # different, logically incompatible kind than the decisive evidence.
        uncertain_kinds = {r["kind"] for r in uncertain_recs if r["kind"] != "unknown"}
        if definite_kind and uncertain_kinds:
            incompatible = {
                "disjoint": {"equal", "subset", "partial_overlap"},
                "equal": {"disjoint", "partial_overlap"},
                "subset": {"disjoint", "partial_overlap"},
                "partial_overlap": {"disjoint", "equal", "subset"},
            }[definite_kind]
            if uncertain_kinds & incompatible:
                conflict = True
        if conflict:
            conflicts.add((i, j, "contradictory_relation_evidence"))
            reasons.append(f"contradictory_relation_evidence:{i}:{j}")
            resolved[(i, j)] = "conflict"
            continue
        if has_disjoint:
            resolved[(i, j)] = "disjoint"
        elif effective_equal:
            resolved[(i, j)] = "equal"
        elif effective_subset:
            resolved[(i, j)] = "subset"
            subset_dirs[(i, j)] = (
                dir_set - {"j_subset_i"} if "i_subset_j" in dir_set else {"j_subset_i"}
            )
            relation_meta[f"{i}|{j}|subset_direction"] = (
                "i_subset_j" if "i_subset_j" in dir_set else "j_subset_i"
            )
        elif has_partial:
            resolved[(i, j)] = "partial_overlap"
        else:
            resolved[(i, j)] = "unknown"
    metadata = {
        "excluded_relations": excluded_relations,
        "relation_meta": relation_meta,
    }
    return resolved, conflicts, reasons, metadata


def _compute_union(
    included_ids: list[str],
    allocations: dict[str, dict],
    qty: dict[str, tuple[str, int | None]],
    overlaps: list[dict],
    as_of: date | None,
) -> dict:
    """Compute union cardinality for included assertions.

    Returns status exact|partial_lower_bound|indeterminate|conflict plus
    value/lower_bound/upper_bound, excluded (suppressed) and reasons.
    """
    ids = sorted(included_ids)
    set(ids)
    excluded_components: list[dict] = []
    if not ids:
        return {
            "status": "not_applicable",
            "value": None,
            "lower_bound": None,
            "upper_bound": None,
            "included": [],
            "excluded": excluded_components,
            "reasons": ["no_matching_allocation"],
            "completeness": "not_applicable",
        }
    resolved, conflicts, rel_reasons, meta = _build_pair_relations(
        ids, allocations, overlaps, as_of, qty
    )
    unresolved_rel_notes = [
        x for x in rel_reasons if "subset_direction_unknown" in x and ":" in x
    ]
    if conflicts:
        # Deterministic conflict report; never depends on input relation order.
        conflict_pairs = sorted({(a, b) for a, b, _ in conflicts})
        return {
            "status": "conflict",
            "value": None,
            "lower_bound": None,
            "upper_bound": None,
            "included": ids,
            "excluded": excluded_components,
            "reasons": sorted(set(rel_reasons + ["contradictory_relation_evidence"])),
            "conflict_pairs": [list(p) for p in conflict_pairs],
            "completeness": "conflict",
        }

    # Build directed subset graph: child -> superset parent.
    parent_of: dict[str, set[str]] = {i: set() for i in ids}
    for (i, j), kind in resolved.items():
        if kind == "equal":
            parent_of[i].add(j)
            parent_of[j].add(i)
        elif kind == "subset":
            direction = meta["relation_meta"].get(f"{i}|{j}|subset_direction")
            if direction == "i_subset_j":
                parent_of[i].add(j)
            elif direction == "j_subset_i":
                parent_of[j].add(i)

    # Transitive reachability (BFS from each node; sparse in practice).
    reach: dict[str, set[str]] = {}
    for src in ids:
        seen: set[str] = set()
        queue = list(parent_of[src])
        while queue:
            cur = queue.pop()
            if cur in seen:
                continue
            seen.add(cur)
            queue.extend(parent_of.get(cur, ()))
        reach[src] = seen

    # Equality classes via mutual reachability (also catches subset cycles).
    comp_id: dict[str, int] = {}
    components: list[list[str]] = []
    assigned: set[str] = set()
    for src in ids:
        if src in assigned:
            continue
        members = [x for x in ids if x == src or (x in reach[src] and src in reach[x])]
        # Note: x == src reach may be empty; mutual reach requires actual paths.
        members = sorted(
            {src} | {x for x in ids if x != src and x in reach[src] and src in reach[x]}
        )
        cid = len(components)
        for m in members:
            comp_id[m] = cid
            assigned.add(m)
        components.append(members)

    # Resolve equality-class quantities; conflicts if unequal known values.
    comp_qty: dict[int, tuple[str, int | None]] = {}
    for cid, members in enumerate(components):
        known_vals = [qty[m][1] for m in members if qty[m][0] == "known"]
        if len(set(known_vals)) > 1:
            return {
                "status": "conflict",
                "value": None,
                "lower_bound": None,
                "upper_bound": None,
                "included": ids,
                "excluded": excluded_components,
                "reasons": ["equal_sets_different_quantities"],
                "completeness": "conflict",
            }
        if known_vals:
            comp_qty[cid] = ("known", known_vals[0])
        else:
            statuses = [qty[m][0] for m in members if qty[m][0] != "known"]
            comp_qty[cid] = (statuses[0] if statuses else "unknown", None)

    # Validate subset monotonicity over reachability: if A reaches B and they
    # are not equal, |A| <= |B|. Contradiction is never resolved by size order.
    for a in ids:
        for b in reach[a]:
            if comp_id[a] == comp_id[b]:
                continue
            qa, qb = qty[a], qty[b]
            if qa[0] == "known" and qb[0] == "known" and qa[1] > qb[1]:
                return {
                    "status": "conflict",
                    "value": None,
                    "lower_bound": None,
                    "upper_bound": None,
                    "included": ids,
                    "excluded": excluded_components,
                    "reasons": ["subset_quantity_exceeds_superset"],
                    "completeness": "conflict",
                }

    # Map class reachability and determine maximal classes.
    class_reach: dict[int, set[int]] = {cid: set() for cid in range(len(components))}
    for a in ids:
        for b in reach[a]:
            if comp_id[a] != comp_id[b]:
                class_reach[comp_id[a]].add(comp_id[b])
    # Transitive closure on classes via BFS.
    for cid in range(len(components)):
        seen: set[int] = set()
        queue = list(class_reach[cid])
        while queue:
            cur = queue.pop()
            if cur in seen:
                continue
            seen.add(cur)
            queue.extend(class_reach.get(cur, ()))
        class_reach[cid] = seen

    # class_reach maps a class to its strict supersets (transitive).  Maximal
    # classes are those with no strict superset.
    maximal_cids = [cid for cid in range(len(components)) if not class_reach[cid]]
    maximal_cids.sort()

    # Check explicit equal/subset relations across class pairs for contradictions
    # (e.g. equality A=B plus disjoint A=B' where B=B' should conflict).
    # Aggregate pair statuses per class pair.
    pair_status: dict[tuple[int, int], set[str]] = defaultdict(set)
    for (i, j), kind in resolved.items():
        ci, cj = comp_id[i], comp_id[j]
        if ci == cj:
            if kind == "partial_overlap":
                return {
                    "status": "conflict",
                    "value": None,
                    "lower_bound": None,
                    "upper_bound": None,
                    "included": ids,
                    "excluded": excluded_components,
                    "reasons": ["contradictory_relation_evidence"],
                    "completeness": "conflict",
                }
            continue
        key = (ci, cj) if ci < cj else (cj, ci)
        pair_status[key].add(
            "disjoint"
            if kind == "disjoint"
            else "partial_overlap"
            if kind == "partial_overlap"
            else "subset_or_equal"
        )
    for key, st in pair_status.items():
        if "disjoint" in st and "partial_overlap" in st:
            return {
                "status": "conflict",
                "value": None,
                "lower_bound": None,
                "upper_bound": None,
                "included": ids,
                "excluded": excluded_components,
                "reasons": ["contradictory_relation_evidence"],
                "completeness": "conflict",
            }
        if "disjoint" in st:
            # Ensure disjoint assertion between equal classes hasn't been
            # collapsed into two different maximal sets.
            for cid in key:
                if cid not in maximal_cids:
                    break
            else:
                if (key[0] in class_reach[key[1]]) or (key[1] in class_reach[key[0]]):
                    return {
                        "status": "conflict",
                        "value": None,
                        "lower_bound": None,
                        "upper_bound": None,
                        "included": ids,
                        "excluded": excluded_components,
                        "reasons": ["contradictory_relation_evidence"],
                        "completeness": "conflict",
                    }

    # Determine disjointness between maximal classes from any resolved pair
    # between their members.  Since equal members represent the same set, a
    # single explicit disjoint assertion applies to the whole class pair.
    max_disjoint: dict[tuple[int, int], bool] = {}
    max_partial: dict[tuple[int, int], bool] = {}
    for x_idx, cx in enumerate(maximal_cids):
        for cy in maximal_cids[x_idx + 1 :]:
            key = (cx, cy) if cx < cy else (cy, cx)
            disjoint = False
            partial = False
            has_conflict = False
            for i in components[cx]:
                for j in components[cy]:
                    pair_key = (i, j) if i < j else (j, i)
                    kind = resolved.get(pair_key, "unknown")
                    if kind == "conflict":
                        has_conflict = True
                    elif kind == "disjoint":
                        disjoint = True
                    elif kind == "partial_overlap":
                        partial = True
                    elif kind in {"equal", "subset"}:
                        # Should have been collapsed by closure; reaching here
                        # means inconsistent relation graph.
                        has_conflict = True
            if has_conflict or (disjoint and partial):
                return {
                    "status": "conflict",
                    "value": None,
                    "lower_bound": None,
                    "upper_bound": None,
                    "included": ids,
                    "excluded": excluded_components,
                    "reasons": ["contradictory_relation_evidence"],
                    "completeness": "conflict",
                }
            max_disjoint[key] = disjoint
            max_partial[key] = partial

    all_pairwise_disjoint = (
        all(max_disjoint.values()) if len(maximal_cids) > 1 else True
    )
    any(
        not max_disjoint[
            (
                (maximal_cids[x], maximal_cids[y])
                if maximal_cids[x] < maximal_cids[y]
                else (maximal_cids[y], maximal_cids[x])
            )
        ]
        for x in range(len(maximal_cids))
        for y in range(x + 1, len(maximal_cids))
    )

    # Suppress non-maximal/equal duplicate components in the reported included
    # set.  Maximal class representatives remain.
    effective: list[str] = []
    for cid in maximal_cids:
        members = components[cid]
        # Prefer the lexicographically first member as representative; if any
        # member has a known quantity, still report all members in evidence but
        # only representative contributes to the cardinality.
        rep = members[0]
        effective.append(rep)
        for m in members[1:]:
            excluded_components.append({"id": m, "reason": "equal_set_duplicate"})
    for cid, members in enumerate(components):
        if cid in maximal_cids:
            continue
        # Find a maximal class that is a superset, if any.
        supersets = [
            mx
            for mx in maximal_cids
            if cid in class_reach[mx] or any(cid in class_reach[mx] for _ in [0])
        ]
        # class_reach is child->parents, so check if child cid reaches maximal mx.
        supersets = [mx for mx in maximal_cids if mx in class_reach[cid]]
        sup_rep = components[supersets[0]][0] if supersets else None
        for m in members:
            excluded_components.append(
                {
                    "id": m,
                    "reason": "subset_of_included_superset",
                    **({"superset": sup_rep} if sup_rep else {}),
                }
            )

    # Children-sum-exceeds-parent check for explicit disjoint decomposition.
    for mx in maximal_cids:
        for rep in components[mx]:
            child_ids = [
                cid
                for cid in ids
                if (
                    allocations[cid].get("parent_allocation_ref")
                    or allocations[cid].get("parent")
                )
                == rep
            ]
            if len(child_ids) < 2 or comp_qty[mx][0] != "known":
                continue
            distinct_children = sorted({comp_id[c] for c in child_ids})
            known_child_vals = [
                comp_qty[cc][1]
                for cc in distinct_children
                if comp_qty[cc][0] == "known"
            ]
            if len(known_child_vals) != len(distinct_children):
                continue
            children_pairwise_disjoint = True
            for x_idx, c1 in enumerate(distinct_children):
                for c2 in distinct_children[x_idx + 1 :]:
                    key = (c1, c2) if c1 < c2 else (c2, c1)
                    if not max_disjoint.get(key, False):
                        # Child classes may be non-maximal so max_disjoint lacks
                        # their pair; inspect member pairs directly.
                        found = False
                        for m1 in components[c1]:
                            for m2 in components[c2]:
                                pk = (m1, m2) if m1 < m2 else (m2, m1)
                                if resolved.get(pk) == "disjoint":
                                    found = True
                        if not found:
                            children_pairwise_disjoint = False
                            break
                if not children_pairwise_disjoint:
                    break
            if children_pairwise_disjoint and sum(known_child_vals) > comp_qty[mx][1]:
                return {
                    "status": "conflict",
                    "value": None,
                    "lower_bound": None,
                    "upper_bound": None,
                    "included": ids,
                    "excluded": excluded_components,
                    "reasons": ["children_sum_exceeds_parent_total"],
                    "completeness": "conflict",
                }

    # Cardinality result for maximal classes.
    max_quantities = [comp_qty[cid] for cid in maximal_cids]
    known_values = [q for st, q in max_quantities if st == "known"]
    unknown_classes = [
        cid for cid, (st, _) in zip(maximal_cids, max_quantities) if st != "known"
    ]

    if all_pairwise_disjoint:
        if not unknown_classes:
            value = sum(int(q) for q in known_values)
            return {
                "status": "exact",
                "value": value,
                "lower_bound": value,
                "upper_bound": value,
                "included": effective,
                "excluded": excluded_components,
                "reasons": [],
                "completeness": "complete",
            }
        if known_values:
            return {
                "status": "partial_lower_bound",
                "value": None,
                "lower_bound": int(sum(int(q) for q in known_values)),
                "upper_bound": None,
                "included": effective,
                "excluded": excluded_components,
                "reasons": ["some_included_allocations_have_unknown_quantity"],
                "completeness": "known_subset",
            }
        return {
            "status": "indeterminate",
            "value": None,
            "lower_bound": None,
            "upper_bound": None,
            "included": effective,
            "excluded": excluded_components,
            "reasons": ["all_included_allocations_have_unknown_quantity"],
            "completeness": "unknown",
        }

    # Not all maximal sets are proven disjoint.  We cannot return exact.
    reason = "unresolved_overlap_between_maximal_allocations"
    if any(
        max_partial[
            (
                (maximal_cids[x], maximal_cids[y])
                if maximal_cids[x] < maximal_cids[y]
                else (maximal_cids[y], maximal_cids[x])
            )
        ]
        for x in range(len(maximal_cids))
        for y in range(x + 1, len(maximal_cids))
    ):
        reason = "partial_overlap_does_not_determine_union"
    lower = max(known_values) if known_values else None
    upper = int(sum(known_values)) if (len(known_values) == len(maximal_cids)) else None
    return {
        "status": "indeterminate",
        "value": None,
        "lower_bound": lower,
        "upper_bound": upper,
        "included": effective,
        "excluded": excluded_components,
        "reasons": [reason] + unresolved_rel_notes,
        "completeness": "unknown",
    }


def _invalid_context_result(
    qkind: str, q_ctx: dict, reasons: list[str], q_targets: set[str]
) -> dict:
    return {
        "status": "invalid_context",
        "query_kind": qkind,
        "value": None,
        "lower_bound": None,
        "upper_bound": None,
        "included": [],
        "excluded": [],
        "uncertain_scope": [],
        "reasons": reasons,
        "completeness": "invalid_context",
        "union_completeness": "invalid_context",
        "coverage_completeness": "invalid_context",
        "covered_targets": [],
        "missing_targets": sorted(q_targets),
        "context": q_ctx,
    }


def _target_coverage(
    candidates: dict[str, dict], query_kind: str, q_targets: set[str]
) -> tuple[list[str], list[str]]:
    covered: set[str] = set()
    for a in candidates.values():
        for target in q_targets:
            if _match_semantics(a, query_kind, {target})[0]:
                covered.add(target)
    return sorted(covered), sorted(q_targets - covered)


def aggregate_places(
    allocations: list[dict], query: dict, overlaps: list[dict] | None = None
) -> dict:
    """Answer a seat-capacity query using the explicit query kind and context.

    See module docstring for semantic distinctions.  ``query_kind`` is mandatory:
    there is no implicit default.  ``exact`` requires explicit campaign_ref and
    as_of in query context, complete coverage of every requested target, and a
    proof of disjointness/covering for every included maximal set.
    """
    overlaps = overlaps or []
    if not isinstance(query, dict):
        raise AllocationInputError("query must be an object")
    if "query_kind" not in query or query.get("query_kind") in (None, ""):
        raise AllocationInputError("query_kind is required (no implicit default)")
    qkind = query.get("query_kind")
    if not isinstance(qkind, str) or qkind not in QUERY_KINDS:
        raise AllocationInputError(f"unsupported query_kind: {qkind!r}")
    raw_targets = query.get("target_ids", [])
    if raw_targets is None:
        raw_targets = []
    if not isinstance(raw_targets, (list, tuple, set)):
        raise AllocationInputError("query target_ids must be a collection")
    q_targets = {str(x) for x in raw_targets if str(x).strip()}
    if not q_targets:
        raise AllocationInputError("query requires target_ids")

    raw_ctx = query.get("context")
    if raw_ctx is None:
        raw_ctx = {}
    if not isinstance(raw_ctx, dict):
        raise AllocationInputError("query context must be an object")
    q_ctx = dict(raw_ctx)
    for key in CONTEXT_DIMS:
        if key in query and key not in q_ctx:
            q_ctx[key] = query.get(key)
    if "as_of" in query and "as_of" not in q_ctx:
        q_ctx["as_of"] = query.get("as_of")

    # Unwrap explicit known wrappers; an unknown wrapper in query context is
    # not a valid filter/context value.  A required context field whose wrapper
    # is explicitly unknown is reported as unknown, not merely missing.
    ctx_unknown: list[str] = []
    for key in list(q_ctx):
        val = q_ctx[key]
        if isinstance(val, dict) and "status" in val:
            if val.get("status") == "known" and "value" in val:
                q_ctx[key] = val.get("value")
            else:
                ctx_unknown.append(key)
    unknown_ctx = list(dict.fromkeys(ctx_unknown))

    invalid_reasons: list[str] = []
    missing_required: list[str] = []
    campaign_value = q_ctx.get("campaign_ref")
    if "campaign_ref" not in unknown_ctx and (
        not isinstance(campaign_value, str) or not campaign_value.strip()
    ):
        missing_required.append("campaign_ref")
    if "as_of" not in unknown_ctx and q_ctx.get("as_of") in (None, ""):
        missing_required.append("as_of")
    invalid_reasons.extend(f"missing_query_context:{d}" for d in missing_required)
    invalid_reasons.extend(f"unknown_query_context:{d}" for d in unknown_ctx)
    if invalid_reasons:
        return _invalid_context_result(qkind, q_ctx, invalid_reasons, q_targets)
    as_of = q_ctx.get("as_of")
    try:
        as_of_date = _parse_date(as_of)
    except (TypeError, ValueError):
        as_of_date = None
    if as_of_date is None:
        return _invalid_context_result(
            qkind, q_ctx, ["invalid_query_context:as_of"], q_targets
        )
    q_ctx["as_of"] = as_of

    # Deduplicate allocation representations by ID using a canonical payload
    # covering every semantic field, not just quantity/distribution_kind.
    by_id: dict[str, dict] = {}
    payload_for: dict[str, str] = {}
    for idx, a in enumerate(allocations):
        if not isinstance(a, dict):
            raise AllocationInputError("allocation must be an object")
        aid = a.get("id") or a.get("allocation_id")
        if not aid:
            raise AllocationInputError("allocation requires id")
        aid = str(aid)
        payload = _canonical_payload(a)
        if aid in by_id:
            if payload_for[aid] != payload:
                return {
                    "status": "conflict",
                    "query_kind": qkind,
                    "value": None,
                    "lower_bound": None,
                    "upper_bound": None,
                    "included": [aid],
                    "excluded": [],
                    "uncertain_scope": [],
                    "reasons": ["duplicate_allocation_id_conflicting"],
                    "completeness": "conflict",
                    "union_completeness": "conflict",
                    "coverage_completeness": "unknown",
                    "covered_targets": [],
                    "missing_targets": [],
                    "context": q_ctx,
                }
            # Identical repeated representation is idempotent.
            continue
        by_id[aid] = a
        payload_for[aid] = payload

    # Validate quantities and seat semantics for all records up front; malformed
    # records must not silently become valid accepted values.
    qty_all: dict[str, tuple[str, int | None]] = {}
    for aid, a in by_id.items():
        qty_all[aid] = _quantity(a)
        _seat_semantics(a)  # validates explicit value or legacy inference

    # Resolve query context ambiguities on the records that match semantics and
    # target before status filtering; repository tightly constrains context.
    matching_sem: dict[str, dict] = {}
    for aid, a in sorted(by_id.items()):
        ok, _ = _match_semantics(a, qkind, q_targets)
        if ok:
            matching_sem[aid] = a
    fatal_ctx, _, _ = _compare_context(matching_sem, q_ctx)
    if fatal_ctx:
        return _invalid_context_result(qkind, q_ctx, [fatal_ctx], q_targets)

    candidates, excluded, uncertain, matched_any = _filter_candidates(
        by_id, qkind, query, q_targets, q_ctx, as_of_date
    )

    # Dedicated/allocation absence is unknown, never shared-pool capacity.
    if (
        qkind in {"dedicated_allocation", "sum_dedicated_allocations"}
        and not candidates
        and not uncertain
        and not matched_any
    ):
        # Still report excluded pool assertions so the caller can see why.
        pool_present = any(
            _seat_semantics(a) == "pool_capacity" for a in by_id.values()
        )
        return {
            "status": "unknown",
            "query_kind": qkind,
            "value": None,
            "lower_bound": None,
            "upper_bound": None,
            "included": [],
            "excluded": sorted(excluded, key=lambda x: (x["id"], x["reason"])),
            "uncertain_scope": [],
            "reasons": ["dedicated_distribution_not_stated"],
            "completeness": "unknown",
            "union_completeness": "unknown",
            "coverage_completeness": "unknown",
            "covered_targets": [],
            "missing_targets": sorted(q_targets),
            "context": q_ctx,
            "shared_pool_separate": pool_present,
        }

    if not candidates and not uncertain:
        return {
            "status": "not_applicable",
            "query_kind": qkind,
            "value": None,
            "lower_bound": None,
            "upper_bound": None,
            "included": [],
            "excluded": sorted(excluded, key=lambda x: (x["id"], x["reason"])),
            "uncertain_scope": [],
            "reasons": ["no_matching_allocation"],
            "completeness": "not_applicable",
            "union_completeness": "not_applicable",
            "coverage_completeness": "not_applicable",
            "covered_targets": [],
            "missing_targets": sorted(q_targets),
            "context": q_ctx,
        }

    uncertain_sorted = sorted(uncertain, key=lambda x: (x["id"], x["reason"]))
    excluded_sorted = sorted(excluded, key=lambda x: (x["id"], x["reason"]))
    if not candidates:
        # Only uncertain-applicability assertions matched: nothing can be exact.
        return {
            "status": "indeterminate",
            "query_kind": qkind,
            "value": None,
            "lower_bound": None,
            "upper_bound": None,
            "included": [],
            "excluded": excluded_sorted,
            "uncertain_scope": uncertain_sorted,
            "reasons": ["no_definite_applicable_allocation"],
            "completeness": "unknown",
            "union_completeness": "unknown",
            "coverage_completeness": "unknown",
            "covered_targets": [],
            "missing_targets": sorted(q_targets),
            "context": q_ctx,
        }

    covered_targets, missing_targets = _target_coverage(candidates, qkind, q_targets)
    base = _compute_union(
        list(candidates.keys()),
        {**by_id, **candidates},
        {**qty_all, **{k: qty_all[k] for k in candidates}},
        overlaps,
        as_of_date,
    )
    union_completeness = base.get("completeness", "unknown")
    if missing_targets or uncertain_sorted:
        coverage_completeness = "partial" if covered_targets else "unknown"
    else:
        coverage_completeness = "complete"
    result = {
        "status": base["status"],
        "query_kind": qkind,
        "value": base.get("value"),
        "lower_bound": base.get("lower_bound"),
        "upper_bound": base.get("upper_bound"),
        "included": sorted(base.get("included", [])),
        "excluded": sorted(
            (base.get("excluded", []) + excluded_sorted),
            key=lambda x: (x["id"], x["reason"]),
        ),
        "uncertain_scope": uncertain_sorted,
        "reasons": list(base.get("reasons", [])),
        "completeness": union_completeness,
        "union_completeness": union_completeness,
        "coverage_completeness": coverage_completeness,
        "covered_targets": covered_targets,
        "missing_targets": missing_targets,
        "context": q_ctx,
    }
    if base.get("conflict_pairs"):
        result["conflict_pairs"] = base["conflict_pairs"]

    # Unknown applicability and missing coverage of requested targets cannot be
    # ignored for a complete answer.  Union completeness of known assertions
    # and coverage completeness of the requested target set remain separate.
    if uncertain_sorted or missing_targets:
        if missing_targets:
            result["reasons"].append("incomplete_target_coverage")
        if uncertain_sorted:
            result["reasons"].append("unknown_applicability_component")
        if result["status"] == "exact":
            result["status"] = "partial_lower_bound"
            result["lower_bound"] = result["value"]
            result["upper_bound"] = None
            result["value"] = None
            result["completeness"] = "known_subset"
        elif result["status"] == "partial_lower_bound":
            result["completeness"] = "known_subset"
        elif result["status"] == "conflict":
            # Conflict remains authoritative; union completeness stays conflict.
            pass
        else:
            result["completeness"] = "unknown"
        result["reasons"] = sorted(set(result["reasons"]))
    return result
