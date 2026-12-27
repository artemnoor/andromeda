import hashlib
import json
import re
from datetime import UTC, date, datetime, time, timedelta
from typing import Any

from .place_aggregation import CONTEXT_DIMS, known_context_ref

ALLOWED_QUERY_KINDS = {
    "pool_capacity",
    "accessible_competition_capacity",
    "dedicated_allocation",
    "sum_dedicated_allocations",
    "aggregate_capacity",
    "observed_enrollment",
    "single_allocation",
}
ALLOWED_AGGREGATE_STATUSES = {
    "exact",
    "partial_lower_bound",
    "indeterminate",
    "conflict",
    "unknown",
    "not_applicable",
    "invalid_context",
}
ALLOWED_RULE_VERSIONS = {"seat-aggregation-v2", "seat-aggregation-v3"}
COMPLETENESS_PROOF_STATUSES = {
    "complete",
    "partial",
    "unknown",
    "contradictory",
    "expired",
    "superseded",
    "not_applicable",
}


class GuardError(ValueError):
    def __init__(self, code: str, message: str = ""):
        self.code = code
        super().__init__(f"{code}: {message}" if message else code)


def _fail(code: str, message: str = ""):
    raise GuardError(code, message)


def _parse_date(v: Any, field: str = "date") -> date:
    if isinstance(v, datetime):
        return v.date()
    if isinstance(v, date):
        return v
    if isinstance(v, str):
        try:
            if len(v) > 10:
                if v[10] not in "Tt ":
                    raise ValueError
                return datetime.fromisoformat(v).date()
            return date.fromisoformat(v)
        except ValueError:
            _fail(f"invalid_{field}", f"{v!r} is not ISO date")
    _fail(f"invalid_{field}", repr(v))
    return None  # unreachable


def _parse_dt(v: Any, field: str = "datetime") -> datetime:
    if isinstance(v, datetime):
        dt = v
    elif isinstance(v, str):
        s = v.strip().replace("Z", "+00:00")
        try:
            if len(s) == 10 and s[4] == "-" and s[7] == "-":
                d = date.fromisoformat(s)
                dt = datetime.combine(d, time.min, tzinfo=UTC)
            else:
                dt = datetime.fromisoformat(s)
        except ValueError:
            _fail(f"invalid_{field}", f"{v!r} is not ISO datetime")
    else:
        _fail(f"invalid_{field}", repr(v))
        dt = None
    if dt is None or dt.tzinfo is None or dt.utcoffset() is None:
        _fail(f"naive_{field}", "timezone-aware datetime required")
    return dt.astimezone(UTC)


def _nonempty_str(v: Any) -> bool:
    return isinstance(v, str) and bool(v.strip())


def _is_sha256(v: Any) -> bool:
    return isinstance(v, str) and re.fullmatch(r"[0-9a-f]{64}", v.strip()) is not None


def _canonical_json(value: Any) -> str:
    def _norm(x: Any) -> Any:
        if isinstance(x, datetime):
            if x.tzinfo is None:
                _fail("naive_datetime_in_digest", repr(x))
            return {"$datetime": x.astimezone(UTC).isoformat()}
        if isinstance(x, date):
            return {"$date": x.isoformat()}
        if isinstance(x, dict):
            return {
                str(k): _norm(v)
                for k, v in sorted(x.items(), key=lambda kv: str(kv[0]))
            }
        if isinstance(x, (list, tuple)):
            return [_norm(v) for v in x]
        if isinstance(x, bool) or x is None or isinstance(x, (int, str)):
            return x
        if isinstance(x, float):
            return {"$decimal": format(x, ".15g")}
        return {"$opaque": str(x)}

    return json.dumps(
        _norm(value), ensure_ascii=False, sort_keys=True, separators=(",", ":")
    )


def canonical_value_digest(value: Any) -> str:
    return hashlib.sha256(_canonical_json(value).encode("utf-8")).hexdigest()


# --- Seat aggregation contract guards -------------------------------------
_CONTEXT_KEYS = {*CONTEXT_DIMS, "as_of"}
_SCOPE_KEYS = _CONTEXT_KEYS | {"target_refs"}


def _seat_context(data: dict) -> dict:
    nested = [data[k] for k in ("context", "query_context") if data.get(k) is not None]
    for ctx in nested:
        if not isinstance(ctx, dict):
            _fail("invalid_context", "context must be object")
        if ctx.keys() - _CONTEXT_KEYS:
            _fail("unsupported_query_context", "unknown context dimension")
    if len(nested) == 2 and nested[0].keys() != nested[1].keys():
        _fail("conflicting_query_context", "context aliases disagree")
    result = {}
    for key in (*CONTEXT_DIMS, "as_of"):
        values = [ctx[key] for ctx in nested if key in ctx]
        values.extend(data[k] for k in (key, f"query_{key}") if k in data)
        for value in values:
            if isinstance(value, dict) and value.get("status") == "known":
                value = value.get("value")
            if key != "as_of" and not known_context_ref(value):
                _fail(f"unknown_query_context:{key}", "known reference required")
            if key in result and result[key] != value:
                _fail(f"conflicting_query_context:{key}", "different filter values")
            result[key] = value
    return result


def _seat_targets(data: dict, names: tuple[str, ...]) -> list[str]:
    selected = None
    for name in names:
        refs = data.get(name)
        if refs is None:
            continue
        if not isinstance(refs, list) or not refs:
            _fail("missing_query_targets", "non-empty list required")
        if not all(known_context_ref(ref) for ref in refs):
            _fail("invalid_query_targets", "known targets required")
        if selected is not None and set(refs) != set(selected):
            _fail("conflicting_query_context:targets", "target aliases disagree")
        selected = refs
    if selected is None:
        _fail("missing_query_targets", "non-empty list required")
    return selected


def validate_seat_query(query: dict) -> dict:
    if not isinstance(query, dict):
        _fail("invalid_query", "query must be object")
    query_kind = query.get("query_kind")
    if (
        "query_kind" not in query
        or query_kind is None
        or (isinstance(query_kind, str) and not query_kind.strip())
    ):
        _fail("missing_query_kind", "query_kind is mandatory; no default allowed")
    if not isinstance(query_kind, str) or query_kind not in ALLOWED_QUERY_KINDS:
        _fail("unsupported_query_kind", repr(query_kind))
    targets = _seat_targets(query, ("target_ids", "query_targets"))
    ctx = _seat_context(query)
    campaign = ctx.get("campaign_ref")
    if campaign is None or (
        "unknown" in campaign.strip().lower() and len(campaign.strip()) < 16
    ):
        _fail("missing_query_context:campaign_ref", "known campaign_ref required")
    as_of = ctx.get("as_of")
    if as_of in (None, "", "unknown"):
        _fail("missing_query_context:as_of", "valid as_of required")
    _parse_date(as_of, "query_context:as_of")
    return {"query_kind": query_kind, "targets": targets, "context": ctx}


def _proof_eval_time(result: dict, now: Any) -> datetime:
    if now is not None:
        return _parse_dt(now, "now")
    if result.get("computed_at") is not None:
        return _parse_dt(result.get("computed_at"), "computed_at")
    as_of = _seat_context(result).get("as_of")
    d = _parse_date(as_of, "query_context:as_of")
    # validity date as_of includes the whole calendar day; proof confirmed during
    # that day is fresh, anything after the day is not.
    return datetime.combine(d + timedelta(days=1), time.min, tzinfo=UTC)


def validate_completeness_proof(
    proof: dict, *, now: Any = None, expected_scope: dict | None = None
) -> dict:
    if not isinstance(proof, dict):
        _fail("invalid_completeness_proof", "proof must be object")
    status = proof.get("proof_status")
    if not isinstance(status, str) or status not in COMPLETENESS_PROOF_STATUSES:
        _fail("invalid_proof_status", repr(status))
    for fld in (
        "id",
        "source_ref",
        "document_edition_ref",
        "corpus_ref",
        "method",
        "method_version",
        "review_ref",
        "decision_ref",
        "invalidation_policy",
    ):
        if not _nonempty_str(proof.get(fld)):
            _fail(f"missing_proof_{fld}", f"required {fld}")
    scope = proof.get("scope")
    if not isinstance(scope, dict) or not scope:
        _fail("missing_proof_scope", "scope object required")
    if scope.keys() - _SCOPE_KEYS:
        _fail("invalid_proof_scope", "unsupported scope dimension")
    for dim in CONTEXT_DIMS:
        if dim in scope and not known_context_ref(scope[dim]):
            _fail("invalid_proof_scope", f"known {dim} required")
    if not _nonempty_str(scope.get("campaign_ref")):
        _fail("missing_proof_scope", "scope.campaign_ref required")
    targets = scope.get("target_refs")
    if (
        not isinstance(targets, list)
        or not targets
        or not all(known_context_ref(t) for t in targets)
    ):
        _fail("missing_proof_scope", "scope.target_refs non-empty list required")
    if scope.get("as_of") is None:
        _fail("missing_proof_scope", "scope.as_of required")
    scope_date = _parse_date(scope.get("as_of"), "proof_scope:as_of")
    checksum = proof.get("corpus_checksum")
    if not _is_sha256(checksum):
        _fail(
            "missing_proof_corpus_checksum",
            "corpus_checksum must be lowercase sha256 hex",
        )
    exclusions = proof.get("exclusions")
    if not isinstance(exclusions, list):
        _fail(
            "missing_proof_exclusions",
            "exclusions must be an explicit list (empty means none)",
        )
    for i, ex in enumerate(exclusions):
        if not isinstance(ex, dict):
            _fail("invalid_proof_exclusion", f"exclusion {i} must be object")
        for fld in ("item_ref", "reason", "decision_ref"):
            if not _nonempty_str(ex.get(fld)):
                _fail("invalid_proof_exclusion", f"exclusion {i} missing {fld}")
        if ex.get("accepted") is False:
            _fail("invalid_proof_exclusion", f"exclusion {i} unaccepted")
    reviewed_at = _parse_dt(proof.get("reviewed_at"), "proof_reviewed_at")
    confirmed_at = _parse_dt(proof.get("confirmed_at"), "proof_confirmed_at")
    if confirmed_at < reviewed_at:
        _fail("proof_time_order", "confirmed_at must be >= reviewed_at")
    if now is not None:
        now_dt = _parse_dt(now, "now")
        if confirmed_at > now_dt:
            _fail(
                "proof_not_yet_confirmed",
                "confirmed_at is in the future relative to evaluation time",
            )
    valid_until = None
    if proof.get("valid_until") is not None:
        valid_until = _parse_dt(proof.get("valid_until"), "proof_valid_until")
        if valid_until <= confirmed_at:
            _fail("invalid_proof_validity", "valid_until must be after confirmed_at")
    invalidated_at = None
    if proof.get("invalidated_at") is not None:
        invalidated_at = _parse_dt(proof.get("invalidated_at"), "proof_invalidated_at")
    if expected_scope is not None:
        if (
            not isinstance(expected_scope, dict)
            or scope.keys() != expected_scope.keys()
        ):
            _fail("completeness_proof_scope_mismatch", "scope dimensions differ")
        for dim in CONTEXT_DIMS:
            if scope.get(dim) != expected_scope.get(dim):
                _fail("completeness_proof_scope_mismatch", f"{dim} mismatch")
        expected_targets = _seat_targets(expected_scope, ("target_refs",))
        if set(expected_targets) != set(targets):
            _fail("completeness_proof_scope_mismatch", "target_refs mismatch")
        if _parse_date(expected_scope["as_of"], "query_context:as_of") != scope_date:
            _fail("completeness_proof_scope_mismatch", "as_of mismatch")
    if status == "complete":
        if proof.get("superseded_by_ref"):
            _fail(
                "proof_status_conflict", "complete proof cannot carry superseded_by_ref"
            )
        if proof.get("contradiction_refs"):
            _fail(
                "proof_status_conflict",
                "complete proof cannot carry contradiction_refs",
            )
        if proof.get("missing_targets"):
            _fail(
                "proof_status_conflict", "complete proof cannot carry missing_targets"
            )
    elif status == "partial":
        mt = proof.get("missing_targets")
        if not isinstance(mt, list) or not mt:
            _fail(
                "missing_proof_missing_targets",
                "partial proof requires non-empty missing_targets",
            )
    elif status == "unknown":
        if not _nonempty_str(proof.get("reason")):
            _fail("missing_proof_reason", "unknown proof requires reason")
    elif status == "contradictory":
        cr = proof.get("contradiction_refs")
        if not isinstance(cr, list) or not cr:
            _fail(
                "missing_proof_contradictions",
                "contradictory proof requires contradiction_refs",
            )
    elif status == "superseded":
        if not _nonempty_str(proof.get("superseded_by_ref")):
            _fail(
                "missing_proof_superseded_by",
                "superseded proof requires superseded_by_ref",
            )
    elif status == "expired":
        if proof.get("valid_until") is None and proof.get("invalidated_at") is None:
            _fail(
                "missing_proof_expiry",
                "expired proof requires valid_until or invalidated_at",
            )
    elif status == "not_applicable":
        if not _nonempty_str(proof.get("reason")):
            _fail("missing_proof_reason", "not_applicable proof requires reason")
    proof = dict(proof)
    proof["_parsed_confirmed_at"] = confirmed_at
    if valid_until is not None:
        proof["_parsed_valid_until"] = valid_until
    if invalidated_at is not None:
        proof["_parsed_invalidated_at"] = invalidated_at
    return proof


def completeness_proof_digest(proof: dict) -> str:
    clean = {k: v for k, v in proof.items() if not str(k).startswith("_parsed_")}
    return hashlib.sha256(_canonical_json(clean).encode("utf-8")).hexdigest()


def completeness_proof_allows_exact(
    proof: dict, *, now: Any, expected_scope: dict | None = None
) -> bool:
    try:
        checked = validate_completeness_proof(
            proof, now=now, expected_scope=expected_scope
        )
    except GuardError:
        return False
    if checked.get("proof_status") != "complete":
        return False
    now_dt = _parse_dt(now, "now")
    if checked["_parsed_confirmed_at"] > now_dt:
        return False
    if (
        checked.get("invalidated_at") is not None
        and checked["_parsed_invalidated_at"] <= now_dt
    ):
        return False
    if (
        checked.get("valid_until") is not None
        and now_dt >= checked["_parsed_valid_until"]
    ):
        return False
    return not (checked.get("superseded_by_ref") or checked.get("contradiction_refs"))


def _validate_v3_coverage(result: dict, exact: bool) -> None:
    targets = set(_seat_targets(result, ("query_targets", "targets", "target_ids")))
    missing = result.get("missing_targets")
    if (
        not isinstance(missing, list)
        or not all(known_context_ref(ref) for ref in missing)
        or not set(missing) <= targets
        or bool(missing) == exact
        or (not exact and result.get("coverage_completeness") == "complete")
    ):
        _fail("invalid_target_coverage", "missing targets disagree with status")
    covered = result.get("covered_targets")
    if "covered_targets" in result and (
        not isinstance(covered, list)
        or not all(known_context_ref(ref) for ref in covered)
        or set(covered) != targets - set(missing)
    ):
        _fail("invalid_target_coverage", "covered targets disagree with scope")


def validate_seat_aggregate_result(
    result: dict, proofs: dict | None = None, *, now: Any = None
) -> dict:
    if not isinstance(result, dict):
        _fail("invalid_aggregate_result", "result must be object")
    query_kind = result.get("query_kind")
    if not query_kind:
        _fail("missing_query_kind", "stored aggregate must carry query_kind")
    if query_kind not in ALLOWED_QUERY_KINDS:
        _fail("unsupported_query_kind", repr(query_kind))
    rule_version = result.get("rule_version")
    if rule_version not in ALLOWED_RULE_VERSIONS:
        _fail("invalid_rule_version", repr(rule_version))
    status = result.get("aggregation_status")
    if status not in ALLOWED_AGGREGATE_STATUSES:
        _fail("invalid_aggregation_status", repr(status))
    if "status" in result and result["status"] != status:
        _fail("conflicting_aggregation_status", "status aliases disagree")
    ctx = result.get("context") or result.get("query_context") or {}
    if status == "invalid_context":
        # The diagnostic retains the original malformed input for the caller.
        ctx = {}
    elif status == "exact" and rule_version == "seat-aggregation-v3":
        ctx = _seat_context(result)
    if not isinstance(ctx, dict):
        _fail("invalid_context", "context must be object")
    campaign = ctx.get("campaign_ref") or result.get("campaign_ref")
    as_of = ctx.get("as_of") or result.get("as_of")
    if status == "exact":
        if campaign in (None, "", "unknown"):
            _fail("exact_without_context", "exact requires known campaign_ref")
        if as_of in (None, "", "unknown"):
            _fail("exact_without_context", "exact requires valid as_of")
        _parse_date(as_of, "query_context:as_of")
        if result.get("completeness") != "complete":
            _fail("exact_without_complete", "exact requires completeness=complete")
        if result.get("union_completeness") != "complete":
            _fail(
                "exact_without_union_completeness",
                "exact requires union_completeness=complete",
            )
        if result.get("coverage_completeness") != "complete":
            _fail(
                "exact_without_coverage_completeness",
                "exact requires coverage_completeness=complete",
            )
        if result.get("missing_targets"):
            _fail("exact_with_missing_targets", "exact cannot have missing_targets")
        value = result.get("value")
        if not isinstance(value, int) or isinstance(value, bool) or value < 0:
            _fail("exact_invalid_value", "exact value must be non-negative integer")
        if rule_version == "seat-aggregation-v3":
            if (
                result.get("uncertain_scope", []) != []
                or result.get("conflict_pairs", []) != []
            ):
                _fail("exact_with_uncertainty", "unresolved scope or conflicts")
            for key in ("lower_bound", "upper_bound"):
                bound = result.get(key)
                if bound is not None and (type(bound) is not int or bound != value):
                    _fail("exact_invalid_bound", "bound disagrees with exact value")
            proof_ref = result.get("completeness_proof_ref")
            if not _nonempty_str(proof_ref):
                _fail(
                    "exact_without_completeness_proof",
                    "v3 exact requires completeness_proof_ref",
                )
            proof = result.get("completeness_proof")
            if proofs is not None and proof_ref in proofs:
                # A stale embedded copy must not mask external invalidation.
                current = proofs[proof_ref]
                if proof is not None and (
                    not isinstance(proof, dict)
                    or not isinstance(current, dict)
                    or completeness_proof_digest(proof)
                    != completeness_proof_digest(current)
                ):
                    _fail("completeness_proof_digest_mismatch", "proof copies disagree")
                proof = current
            if not isinstance(proof, dict):
                _fail(
                    "completeness_proof_missing", "referenced proof object unavailable"
                )
            if proof.get("id") != proof_ref:
                _fail("completeness_proof_ref_mismatch", "result proof_ref != proof.id")
            digest = completeness_proof_digest(proof)
            if result.get("completeness_proof_digest") != digest:
                _fail(
                    "completeness_proof_digest_mismatch",
                    "completeness_proof_digest mismatch",
                )
            if not _is_sha256(result.get("corpus_checksum")):
                _fail("missing_corpus_checksum", "v3 exact requires corpus_checksum")
            if result.get("corpus_checksum") != proof.get("corpus_checksum"):
                _fail(
                    "completeness_proof_checksum_mismatch",
                    "result corpus_checksum != proof corpus_checksum",
                )
            targets = _seat_targets(result, ("query_targets", "targets", "target_ids"))
            expected_scope = {**ctx, "target_refs": targets}
            eval_now = _proof_eval_time(result, now)
            checked = validate_completeness_proof(
                proof, now=eval_now, expected_scope=expected_scope
            )
            if checked.get("proof_status") != "complete":
                _fail(
                    "exact_without_complete_proof",
                    f"proof_status={checked.get('proof_status')}",
                )
            if (
                checked.get("invalidated_at") is not None
                and checked["_parsed_invalidated_at"] <= eval_now
            ):
                _fail(
                    "completeness_proof_expired", "proof invalidated before evaluation"
                )
            if (
                checked.get("valid_until") is not None
                and eval_now >= checked["_parsed_valid_until"]
            ):
                _fail("completeness_proof_expired", "proof valid_until expired")
            if checked["_parsed_confirmed_at"] > eval_now:
                _fail(
                    "completeness_proof_not_yet_confirmed",
                    "proof confirmed after evaluation",
                )
            if checked.get("superseded_by_ref"):
                _fail("completeness_proof_superseded", "proof superseded")
            if checked.get("contradiction_refs"):
                _fail("completeness_proof_contradictory", "proof contradictory")
    else:
        if result.get("value") is not None:
            _fail(
                "value_not_allowed_for_status", f"status {status} must not carry value"
            )
        if status == "partial_lower_bound":
            lb = result.get("lower_bound")
            if not isinstance(lb, int) or isinstance(lb, bool) or lb < 0:
                _fail(
                    "missing_lower_bound",
                    "partial_lower_bound requires non-negative lower_bound",
                )
    if rule_version == "seat-aggregation-v3":
        _validate_v3_coverage(result, status == "exact")
    return result
