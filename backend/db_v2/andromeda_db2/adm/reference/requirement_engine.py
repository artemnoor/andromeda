"""Reference evaluator for ADM-012/013/014/016 requirement trees.

Terms:
* ``eligible`` means the evaluated conditions are satisfied by the supplied
  facts.  It is not a legal guarantee of admission.
* Exceptions are composed per target operation.  Priority resolves a concrete
  conflict; it never discards unrelated compatible exceptions.
* Unknown applicability of an exception that could change the result yields
  ``indeterminate`` rather than being treated as false.
"""

from __future__ import annotations

import json
from datetime import date, datetime
from decimal import Decimal, InvalidOperation
from typing import Any


class RuleTreeError(ValueError):
    def __init__(self, code: str, message: str):
        self.code = code
        super().__init__(f"{code}: {message}")


def _node_id(n: dict) -> str:
    return n.get("node_id") or n.get("id")


def _reference(value: Any) -> bool:
    return isinstance(value, str) and bool(value) and value == value.strip()


def _parse_date(value: Any) -> date | None:
    if isinstance(value, datetime):
        return value.date()
    if isinstance(value, date):
        return value
    if isinstance(value, str):
        try:
            d = date.fromisoformat(value)
            if value == d.isoformat():
                return d
        except ValueError:
            pass
    return None


_PERIOD_FIELDS = {"valid_from", "valid_to", "start", "end", "open_start", "open_end"}


def _period_active(row: dict, as_of: Any, *, preselected: bool = False) -> bool | None:
    """Check one half-open period. Legacy callers can supply a preselected rule."""
    fields = row.keys() & _PERIOD_FIELDS
    if "valid_period" in row:
        period = row["valid_period"]
        if (
            fields
            or not isinstance(period, dict)
            or period.keys() - (_PERIOD_FIELDS | {"status", "unknown"})
        ):
            return None
        if (
            period.get("status", "known") != "known"
            or period.get("unknown", False) is not False
        ):
            return None
    elif fields:
        period = row
    else:
        return True
    if {"start", "end"} & period.keys() and {"valid_from", "valid_to"} & period.keys():
        return None
    raw_start = period.get("valid_from", period.get("start"))
    raw_end = period.get("valid_to", period.get("end"))
    start = _parse_date(raw_start)
    end = _parse_date(raw_end)
    for name, bound, raw in (
        ("open_start", start, raw_start),
        ("open_end", end, raw_end),
    ):
        if period.get(name, False) is not (raw is None) or (
            raw is not None and bound is None
        ):
            return None
    if start is not None and end is not None and start >= end:
        return None
    if preselected and as_of is None:
        return True
    d = _parse_date(as_of)
    if d is None:
        return None
    return (start is None or start <= d) and (end is None or d < end)


def validate_tree(rule_set: dict, nodes: list[dict]) -> str:
    """Validate a single requirement tree; returns root node id."""
    by_id = {}
    for n in nodes:
        if not isinstance(n, dict):
            raise RuleTreeError("TREE_NODE_SHAPE", "node must be a mapping")
        nid = _node_id(n)
        if (
            not _reference(nid)
            or n.get("id", nid) != nid
            or n.get("node_id", nid) != nid
        ):
            raise RuleTreeError("TREE_NODE_NO_ID", "node without id")
        if "ordinal" in n and (type(n["ordinal"]) is not int or n["ordinal"] < 0):
            raise RuleTreeError("TREE_SIBLING_ORDINAL", f"{nid}: invalid ordinal")
        if n.get("choice_group") is not None and not _reference(n["choice_group"]):
            raise RuleTreeError("TREE_NODE_SHAPE", f"{nid}: invalid choice_group")
        if "is_choice" in n and type(n["is_choice"]) is not bool:
            raise RuleTreeError("TREE_NODE_SHAPE", f"{nid}: invalid choice flag")
        if n.keys() & {
            "children",
            "constant",
            "condition",
            "replacement",
            "parent_node_refs",
            "parents",
        }:
            raise RuleTreeError("TREE_NODE_SHAPE", f"{nid}: mixed rule syntax")
        if nid in by_id:
            raise RuleTreeError("TREE_DUPLICATE_NODE", f"{nid}")
        by_id[nid] = n
    children: dict[str, list[dict]] = {nid: [] for nid in by_id}
    roots = []
    for nid, n in by_id.items():
        parent = n.get("parent_node_ref")
        if parent is not None:
            if not _reference(parent) or parent not in by_id:
                raise RuleTreeError("TREE_UNKNOWN_PARENT", f"{nid} -> {parent}")
            children[parent].append(n)
        else:
            roots.append(nid)
    if len(roots) != 1:
        raise RuleTreeError(
            "TREE_ROOT_COUNT", f"expected 1 root, got {len(roots)}: {roots}"
        )
    root = roots[0]
    if rule_set.get("root_node_ref", root) != root:
        raise RuleTreeError(
            "TREE_ROOT_MISMATCH", f"rule set root {rule_set['root_node_ref']} != {root}"
        )
    for nid in by_id:
        seen = set()
        cur = nid
        while cur:
            if cur in seen:
                raise RuleTreeError("TREE_CYCLE", f"cycle at {cur}")
            seen.add(cur)
            cur = by_id[cur].get("parent_node_ref")
    for nid, n in by_id.items():
        kids = children.get(nid, [])
        if any("ordinal" not in k for k in kids):
            raise RuleTreeError("TREE_SIBLING_ORDINAL", f"missing ordinal under {nid}")
        ordinals = [k["ordinal"] for k in kids]
        if len(ordinals) != len(set(ordinals)):
            raise RuleTreeError(
                "TREE_SIBLING_ORDINAL", f"duplicate sibling ordinal under {nid}"
            )
        kind = n.get("node_kind")
        if kind != "achievement" and n.get("achievement_rule_ref") is not None:
            raise RuleTreeError("TREE_NODE_SHAPE", f"{nid}: unexpected achievement")
        if kind == "operator":
            # The published BMSTU tree encodes OR explicitly as one-of.
            count = n.get("min_count")
            if (
                n.get("operator") != "AT_LEAST"
                and count is not None
                and not (
                    n.get("operator") == "OR" and type(count) is int and count == 1
                )
            ):
                raise RuleTreeError("TREE_NODE_SHAPE", f"{nid}: unexpected min_count")
            if n.get("operator") not in ("AND", "OR", "AT_LEAST"):
                raise RuleTreeError(
                    "TREE_OPERATOR_KIND", f"{nid}: bad operator {n.get('operator')}"
                )
            if n.get("exam_ref") is not None or n.get("minimum_score") is not None:
                raise RuleTreeError(
                    "TREE_NODE_SHAPE",
                    f"{nid}: operator cannot carry exam/minimum_score",
                )
            if not kids:
                raise RuleTreeError(
                    "TREE_EMPTY_OPERATOR", f"{nid}: operator without children"
                )
            if n.get("operator") == "AT_LEAST":
                mc = n.get("min_count")
                if (
                    not isinstance(mc, int)
                    or isinstance(mc, bool)
                    or mc < 1
                    or mc > len(kids)
                ):
                    raise RuleTreeError(
                        "TREE_AT_LEAST_RANGE",
                        f"{nid}: min_count {mc} not in 1..{len(kids)}",
                    )
        elif kind == "exam":
            if not _reference(n.get("exam_ref")):
                raise RuleTreeError("TREE_EXAM_REF", f"{nid}: missing exam_ref")
            if (
                n.get("minimum_score") is not None
                and _score_number(n["minimum_score"]) is None
            ):
                raise RuleTreeError("TREE_MINIMUM_SCORE", f"{nid}: invalid minimum")
            if n.get("operator") is not None or n.get("min_count") is not None:
                raise RuleTreeError(
                    "TREE_NODE_SHAPE", f"{nid}: exam cannot carry operator/min_count"
                )
            if kids:
                raise RuleTreeError(
                    "TREE_EXAM_CHILDREN", f"{nid}: exam cannot have children"
                )
        elif kind == "achievement":
            if not _reference(n.get("achievement_rule_ref")):
                raise RuleTreeError(
                    "TREE_ACHIEVEMENT_REF", f"{nid}: missing achievement_rule_ref"
                )
            if (
                n.get("operator") is not None
                or n.get("min_count") is not None
                or n.get("exam_ref") is not None
                or n.get("minimum_score") is not None
            ):
                raise RuleTreeError(
                    "TREE_NODE_SHAPE",
                    f"{nid}: achievement cannot carry operator/exam/min_count",
                )
            if kids:
                raise RuleTreeError(
                    "TREE_ACHIEVEMENT_CHILDREN",
                    f"{nid}: achievement cannot have children",
                )
        else:
            raise RuleTreeError("TREE_NODE_KIND", f"{nid}: unknown node_kind {kind}")
    return root


def _valid_condition(condition: Any, seen: set[int] | None = None) -> bool:
    """Check the whole expression before OR/AND may hide malformed siblings."""
    if isinstance(condition, bool):
        return True
    if isinstance(condition, str):
        return _reference(condition)
    if not isinstance(condition, dict):
        return False
    if seen is None:
        seen = set()
    if id(condition) in seen:
        return False
    seen.add(id(condition))
    if "fact" in condition:
        name = condition["fact"]
        return (
            _reference(name)
            and condition.keys() <= {"fact", "equals"}
            and (
                "equals" not in condition
                or isinstance(condition["equals"], (str, bool, int, float))
            )
        )
    if len(condition) != 1:
        return False
    if "not" in condition:
        return _valid_condition(condition["not"], seen)
    values = condition.get("all", condition.get("any"))
    return (
        isinstance(values, list)
        and bool(values)
        and all(_valid_condition(c, seen) for c in values)
    )


def _condition_met(condition: Any, ctx: dict) -> bool | None:
    if condition is None:
        return True
    if isinstance(condition, bool):
        return condition
    if isinstance(condition, str):
        if isinstance(ctx.get("conditions"), dict) and condition in ctx["conditions"]:
            val = ctx["conditions"][condition]
            # Strict tri-state: only real booleans are truth values.  Strings
            # such as "false"/"unknown" are not coerced with bool(value).
            return val if isinstance(val, bool) else None
        return None
    if isinstance(condition, dict):
        if "fact" in condition:
            facts = ctx.get("conditions", {})
            fname = condition["fact"]
            if not isinstance(facts, dict) or fname not in facts:
                return None
            val = facts.get(fname)
            if val is None:
                return None
            if "equals" in condition:
                expected = condition["equals"]
                if isinstance(val, bool) != isinstance(expected, bool):
                    return None
                return val == expected
            return val if isinstance(val, bool) else None
        if "all" in condition:
            vals = [_condition_met(c, ctx) for c in condition["all"]]
            if any(v is False for v in vals):
                return False
            return True if all(v is True for v in vals) else None
        if "any" in condition:
            vals = [_condition_met(c, ctx) for c in condition["any"]]
            if any(v is True for v in vals):
                return True
            return False if all(v is False for v in vals) else None
        if "not" in condition:
            v = _condition_met(condition["not"], ctx)
            return None if v is None else not v
    return None


def _effect_signature(ex: dict, root: str) -> dict:
    kind = ex.get("exception_kind")
    target = ex.get("target_node_ref")
    scope = ex.get("target_scope") or (
        "rule_set" if kind in {"waive", "replace"} and not target else "node"
    )
    return {
        "id": ex.get("id"),
        "kind": kind,
        "target": root if scope == "rule_set" else target,
        "priority": ex.get("priority", 0),
        "new_min": _score_number(ex.get("new_minimum_score", ex.get("minimum_score"))),
        "replacement": ex.get("replacement"),
        "added_condition": ex.get(
            "added_condition_expression", ex.get("condition_expression")
        )
        if kind == "add_condition"
        else None,
    }


def _effects_conflict(a: dict, b: dict) -> bool:
    """Concrete conflict basis between two exception effects.

    Only effects addressing the same target can conflict.  add_condition is an
    independent global AND-condition and never conflicts with a waiver/etc.
    """
    if a["kind"] == "add_condition" or b["kind"] == "add_condition":
        return False
    if a["target"] != b["target"]:
        return False
    ka, kb = a["kind"], b["kind"]
    if ka == "waive" and kb == "waive":
        return False
    if ka == "lower_minimum" and kb == "lower_minimum":
        return a["new_min"] != b["new_min"]
    if ka == "replace" and kb == "replace":
        # Typed equality matters in conditions, e.g. True versus 1.
        return json.dumps(a["replacement"], sort_keys=True, default=str) != json.dumps(
            b["replacement"], sort_keys=True, default=str
        )
    # replace/lower/waive mixed on one target are conflicting operations;
    # without an explicit composition basis we refuse to guess.
    return True


def _entitlement_check(ex_list: list[dict], ctx: dict, as_of: Any) -> dict:
    """Evaluate exception entitlement, applicability and conflicts.

    Returns {"ok": bool, "reasons": [...], "effects": [...], "dropped": [...],
             "unknown": [...]}.
    """
    effects: list[dict] = []
    unresolved: list[tuple[dict, str]] = []
    skipped: list[dict] = []
    for ex in ex_list:
        # Category-specific exceptions: an unknown applicant category cannot be
        # assumed to be outside the target category.
        ex_cat = ex.get("applicant_category_ref")
        if ex_cat not in (None, "", "*"):
            if ctx.get("category") in (None, ""):
                unresolved.append((ex, "applicant_category_unknown"))
                continue
            if ex_cat != ctx.get("category"):
                skipped.append(
                    {"id": ex.get("id"), "reason": "applicant_category_mismatch"}
                )
                continue
        # Validity period of the exception.  Absent period is campaign-local
        # (rule_set_ref already ties it to one campaign).
        pa = _period_active(ex, as_of)
        if pa is False:
            skipped.append({"id": ex.get("id"), "reason": "outside_valid_period"})
            continue
        if pa is None:
            unresolved.append((ex, "exception_period_unknown"))
            continue
        kind = ex.get("exception_kind")
        # Applicability condition: new explicit field, legacy condition_expression
        # for non-add_condition.  For add_condition the added condition is stored
        # separately; condition_expression is only legacy added-condition syntax.
        if kind == "add_condition":
            added = ex.get("added_condition_expression", ex.get("condition_expression"))
            if not _valid_condition(added):
                unresolved.append((ex, "add_condition_missing_expression"))
                continue
            cond_spec = ex.get("applicability_condition")
        else:
            cond_spec = ex.get(
                "applicability_condition", ex.get("condition_expression")
            )
        if cond_spec is not None and not _valid_condition(cond_spec):
            unresolved.append((ex, "invalid_condition"))
            continue
        cond = _condition_met(cond_spec, ctx)
        if cond is None:
            unresolved.append((ex, "exception_condition_unknown"))
            continue
        if cond is False:
            skipped.append({"id": ex.get("id"), "reason": "condition_false"})
            continue
        effects.append(ctx["_effect_by_id"][ex["id"]])

    # Resolve concrete conflict components.  Priority only acts inside a
    # component of mutually conflicting effects; compatible effects coexist.
    n = len(effects)
    conflict_adj: list[set[int]] = [set() for _ in range(n)]
    for i in range(n):
        for j in range(i + 1, n):
            if _effects_conflict(effects[i], effects[j]):
                conflict_adj[i].add(j)
                conflict_adj[j].add(i)
    # Build connected components of the conflict graph.
    seen: set[int] = set()
    components: list[list[int]] = []
    for i in range(n):
        if i in seen:
            continue
        comp = []
        stack = [i]
        while stack:
            cur = stack.pop()
            if cur in seen:
                continue
            seen.add(cur)
            comp.append(cur)
            stack.extend(conflict_adj[cur] - seen)
        components.append(sorted(comp))

    applied: list[dict] = []
    dropped: list[dict] = []
    reasons: list[str] = []
    for comp in components:
        # Unresolved effects are not in `effects`; we handle them after by
        # comparing priorities against definite winners for their target-key.
        if len(comp) == 1:
            applied.append(effects[comp[0]])
            continue
        max_prio = max(effects[i]["priority"] for i in comp)
        top = [effects[i] for i in comp if effects[i]["priority"] == max_prio]
        # If top-level effects still conflict among themselves, tie is unresolved.
        top_conflict = any(
            _effects_conflict(top[a], top[b])
            for a in range(len(top))
            for b in range(a + 1, len(top))
        )
        if top_conflict:
            return {
                "ok": False,
                "reasons": ["exception_priority_tie"],
                "effects": [],
                "dropped": dropped,
                "unknown": [e["id"] for e in top],
            }
        for i in comp:
            if effects[i]["priority"] < max_prio:
                dropped.append(
                    {"id": effects[i]["id"], "reason": "lower_priority_conflict"}
                )
        applied.extend(top)

    # Now inspect unresolved effects.  A lower-priority unresolved exception
    # that conflicts with a definitely applicable higher-priority winner is
    # resolved by priority; any other unresolved effect can change the result.
    for ex, reason in unresolved:
        eff = ctx["_effect_by_id"][ex["id"]]
        winner = None
        for cand in applied:
            if (
                cand["kind"] != "add_condition"
                and _effects_conflict(cand, eff)
                and cand["priority"] > eff["priority"]
            ):
                winner = cand
                break
        if winner is not None:
            dropped.append(
                {
                    "id": ex.get("id"),
                    "reason": f"lower_priority_unresolved_conflict:{winner['id']}",
                }
            )
            continue
        return {
            "ok": False,
            "reasons": [f"{reason}:{ex.get('id')}"],
            "effects": applied,
            "dropped": dropped,
            "unknown": [ex.get("id")],
        }

    return {
        "ok": True,
        "reasons": reasons,
        "effects": applied,
        "dropped": dropped,
        "unknown": [],
    }


_FACT_STATUSES = ("met", "not_met", "unknown", "not_applicable")


def _valid_inputs(ctx: dict, by_id: dict) -> bool:
    for name in ("exam_scores", "facts", "conditions", "achievements"):
        values = ctx[name]
        if not isinstance(values, dict) or not all(_reference(key) for key in values):
            return False
    if ctx["category"] is not None and not _reference(ctx["category"]):
        return False
    for value in ctx["exam_scores"].values():
        if value is not None and _score_number(value) is None:
            return False
    for value in ctx["achievements"].values():
        if isinstance(value, dict):
            if value.get("status") not in _FACT_STATUSES:
                return False
            if (
                value.get("points") is not None
                and _score_number(value["points"]) is None
            ):
                return False
        elif (
            value is not None
            and not isinstance(value, bool)
            and (type(value) not in (int, float) or _score_number(value) is None)
        ):
            return False
    for nid, fact in ctx["facts"].items():
        node = by_id.get(nid)
        if not node or node["node_kind"] != "exam" or not isinstance(fact, dict):
            return False
        status = fact.get("status")
        if status not in _FACT_STATUSES or fact.keys() - {"status", "score"}:
            return False
        score = fact.get("score")
        external = ctx["exam_scores"].get(node["exam_ref"])
        if score is not None and _score_number(score) is None:
            return False
        if status in ("met", "not_met"):
            if (
                score is not None
                and external is not None
                and _score_number(score) != _score_number(external)
            ):
                return False
            actual = score if score is not None else external
            if (
                actual is not None
                and _compare_score(actual, node.get("minimum_score")) != status
            ):
                return False
    return True


def _invalid(reason: str) -> dict:
    return {
        "status": "indeterminate",
        "eligible": None,
        "base_status": None,
        "applied_exceptions": [],
        "trace": [],
        "reasons": [reason],
    }


def _exception_error(ex: dict, by_id: dict) -> str | None:
    kind = ex.get("exception_kind")
    target = ex.get("target_node_ref")
    scope = ex.get("target_scope")
    if (
        kind not in ("waive", "replace", "add_condition", "lower_minimum")
        or type(ex.get("priority", 0)) is not int
        or (target is not None and not _reference(target))
        or scope not in (None, "rule_set", "node", "subtree")
        or (target is not None and (scope == "rule_set" or target not in by_id))
        or (target is None and scope in ("node", "subtree"))
        or (
            ex.get("applicant_category_ref") is not None
            and not _reference(ex["applicant_category_ref"])
        )
    ):
        return "invalid_exception"
    if kind == "replace":
        if not _valid_replacement(ex.get("replacement")):
            return "invalid_replacement"
    elif ex.get("replacement") is not None:
        return "invalid_exception"
    if kind == "lower_minimum":
        if by_id.get(target, {}).get("node_kind") != "exam" or scope in (
            "rule_set",
            "subtree",
        ):
            return "lower_minimum_requires_exam_target"
        new = _score_number(ex.get("new_minimum_score", ex.get("minimum_score")))
        if ("minimum_score" in ex and "new_minimum_score" in ex) or new is None:
            return "lower_minimum_missing_value"
        current = _score_number(by_id[target].get("minimum_score"))
        if current is None or new > current:
            return "invalid_lower_minimum"
    elif ex.get("minimum_score") is not None or ex.get("new_minimum_score") is not None:
        return "invalid_exception"
    if kind == "add_condition":
        if (
            target is not None
            or scope not in (None, "rule_set")
            or ("added_condition_expression" in ex and "condition_expression" in ex)
        ):
            return "invalid_condition"
    elif ex.get("added_condition_expression") is not None or (
        "applicability_condition" in ex and "condition_expression" in ex
    ):
        return "invalid_condition"
    return None


def evaluate_rule_set(
    rule_set: dict,
    nodes: list[dict],
    applicant: dict | None = None,
    exceptions: list[dict] | None = None,
    as_of: str | None = None,
) -> dict:
    """Evaluate a rule set against an applicant.

    applicant keys: category, exam_scores {exam_ref: score}, facts
    {node_id: {"status","score"}}, conditions {name: bool|False|True}, achievements
    {rule_ref: ...}, as_of (optional).
    Returns dict with status eligible|not_eligible|exception_applied|indeterminate,
    eligible bool|None, base_status, applied_exceptions, trace, reasons.
    """
    if applicant is None:
        applicant = {}
    if not isinstance(rule_set, dict) or not isinstance(applicant, dict):
        return _invalid("invalid_context")
    if rule_set.get("status") not in ("published", "active"):
        return _invalid(f"rule_set_not_published:{rule_set.get('status')}")
    rs_key = rule_set.get("rule_set_ref", rule_set.get("id"))
    if not _reference(rs_key) or rule_set.get("id", rs_key) != rs_key:
        return _invalid("invalid_rule_reference")
    if "version_label" in rule_set and not _reference(rule_set["version_label"]):
        return _invalid("invalid_rule_reference")
    if as_of is None:
        as_of = applicant.get("as_of")
    if as_of is not None and (
        _parse_date(as_of) is None
        or _parse_date(applicant.get("as_of", as_of)) != _parse_date(as_of)
    ):
        return _invalid("invalid_evaluation_date")
    if _period_active(rule_set, as_of, preselected=True) is not True:
        return _invalid("invalid_rule_period")
    if exceptions is None:
        exceptions = []
    if isinstance(exceptions, (dict, str, bytes)):
        return _invalid("invalid_context")
    try:
        nodes = list(nodes)
        exceptions = iter(exceptions)
    except TypeError:
        return _invalid("invalid_context")
    if any(
        not isinstance(n, dict) or not _reference(n.get("rule_set_ref", rs_key))
        for n in nodes
    ):
        return _invalid("invalid_node_reference")
    nodes = [n for n in nodes if n.get("rule_set_ref", rs_key) == rs_key]
    if any(
        "version_label" in n
        and (
            not _reference(n["version_label"])
            or n["version_label"] != rule_set.get("version_label")
        )
        for n in nodes
    ):
        return _invalid("invalid_node_version")
    if any(_period_active(n, as_of, preselected=True) is not True for n in nodes):
        return _invalid("invalid_node_period")
    try:
        root = validate_tree(rule_set, nodes)
    except RuleTreeError as e:
        return _invalid(e.code)

    ctx = {
        "category": applicant.get("category"),
        "exam_scores": applicant.get("exam_scores", {}),
        "facts": applicant.get("facts", {}),
        "conditions": applicant.get("conditions", {}),
        "achievements": applicant.get("achievements", {}),
    }
    by_id = {_node_id(n): n for n in nodes}
    if not _valid_inputs(ctx, by_id):
        return _invalid("invalid_applicant")
    ctx["_by_id"] = by_id
    signatures = {}
    ctx["_effect_by_id"] = signatures
    applicable = []
    for ex in exceptions:
        if not isinstance(ex, dict) or not _reference(ex.get("rule_set_ref")):
            return _invalid("invalid_exception")
        if ex["rule_set_ref"] != rs_key or ex.get("status") in (
            "draft",
            "rejected",
            "revoked",
            "inactive",
            "withdrawn",
            "superseded",
        ):
            continue
        if (
            ex.get("status", "accepted") not in ("accepted", "active")
            or not _reference(ex.get("id"))
            or ex["id"] in signatures
            or (
                "version_label" in ex
                and (
                    not _reference(ex["version_label"])
                    or ex["version_label"] != rule_set.get("version_label")
                )
            )
        ):
            return _invalid("invalid_exception")
        error = _exception_error(ex, by_id)
        if error:
            return _invalid(error)
        signatures[ex["id"]] = _effect_signature(ex, root)
        applicable.append(ex)
    children: dict[str, list[dict]] = {nid: [] for nid in by_id}
    for n in nodes:
        if n.get("parent_node_ref"):
            children[n["parent_node_ref"]].append(n)
    for subnodes in children.values():
        subnodes.sort(key=lambda x: x["ordinal"])

    ex_res = _entitlement_check(applicable, ctx, as_of)
    if not ex_res["ok"]:
        return {
            "status": "indeterminate",
            "eligible": None,
            "base_status": None,
            "applied_exceptions": sorted(
                x["id"] for x in ex_res["effects"] if x.get("id")
            ),
            "trace": [],
            "reasons": ex_res["reasons"],
            "dropped_exceptions": ex_res["dropped"],
        }
    applied_effects = ex_res["effects"]

    waived: set[str] = set()
    min_override: dict[str, Decimal] = {}
    replacements: dict[str, Any] = {}
    added_conditions: list[tuple[str, Any]] = []
    notes: list[str] = []
    for eff in sorted(applied_effects, key=lambda x: str(x.get("id"))):
        kind = eff["kind"]
        ex_id = eff.get("id")
        target = eff["target"]
        notes.append(f"{ex_id}:{kind}")
        if kind == "waive":
            waived.add(target)
        elif kind == "lower_minimum":
            min_override[target] = eff["new_min"]
        elif kind == "replace":
            replacements[target] = eff["replacement"]
        elif kind == "add_condition":
            added_conditions.append((ex_id, eff["added_condition"]))

    trace: list[dict] = []

    def eval_node(nid: str) -> str:
        n = by_id[nid]
        if nid in waived:
            trace.append({"node": nid, "result": "met", "reason": "waived"})
            return "met"
        if nid in replacements:
            res = _eval_replacement(replacements[nid], ctx, trace, nid)
            trace.append({"node": nid, "result": res, "reason": "replaced"})
            return res
        if n.get("node_kind") == "achievement":
            rule = n.get("achievement_rule_ref")
            v = ctx.get("achievements", {}).get(rule)
            if isinstance(v, dict):
                st = v.get("status")
                res = (
                    "met"
                    if st == "met"
                    else ("not_met" if st == "not_met" else "unknown")
                )
            elif isinstance(v, bool):
                res = "met" if v else "not_met"
            elif isinstance(v, (int, float)) and not isinstance(v, bool):
                res = "met" if v > 0 else "not_met"
            else:
                res = "unknown"
            trace.append(
                {"node": nid, "result": res, "reason": "achievement", "rule": rule}
            )
            return res
        if n.get("node_kind") == "exam":
            if nid in ctx["facts"]:
                f = ctx["facts"][nid]
                res = f["status"] if f["status"] != "not_applicable" else "unknown"
                trace.append({"node": nid, "result": res, "reason": "explicit_fact"})
                return res
            exam = n.get("exam_ref")
            scores = ctx["exam_scores"]
            if not isinstance(scores, dict) or exam not in scores:
                trace.append(
                    {"node": nid, "result": "unknown", "reason": "score_missing"}
                )
                return "unknown"
            res = _compare_score(
                scores[exam], min_override.get(nid, n.get("minimum_score"))
            )
            trace.append(
                {
                    "node": nid,
                    "result": res,
                    "reason": "score",
                    "exam": exam,
                    "score": scores[exam],
                }
            )
            return res
        kids = children[nid]
        results = [eval_node(_node_id(k)) for k in kids]
        op = n.get("operator")
        if op == "AND":
            if "not_met" in results:
                res = "not_met"
            elif all(r == "met" for r in results):
                res = "met"
            else:
                res = "unknown"
        elif op == "OR":
            if any(r == "met" for r in results):
                res = "met"
            elif all(r == "not_met" for r in results):
                res = "not_met"
            else:
                res = "unknown"
        elif op == "AT_LEAST":
            mc = int(n.get("min_count"))
            met = results.count("met")
            unknown = results.count("unknown")
            if met >= mc:
                res = "met"
            elif met + unknown < mc:
                res = "not_met"
            else:
                res = "unknown"
        else:
            res = "unknown"
        trace.append({"node": nid, "result": res, "operator": op})
        return res

    base = eval_node(root)
    final = base
    for ex_id, cond in sorted(added_conditions, key=lambda x: str(x[0])):
        c = _condition_met(cond, ctx)
        trace.append(
            {
                "node": None,
                "exception": ex_id,
                "condition": cond,
                "result": "met"
                if c is True
                else ("not_met" if c is False else "unknown"),
            }
        )
        if final == "met" and c is not True:
            final = "unknown" if c is None else "not_met"
        elif final == "unknown" and c is False:
            final = "not_met"
        elif final == "not_met":
            pass

    if final == "met":
        status = "exception_applied" if applied_effects else "eligible"
        eligible = True
    elif final == "not_met":
        status = "not_eligible"
        eligible = False
    else:
        status = "indeterminate"
        eligible = None
    return {
        "status": status,
        "eligible": eligible,
        "base_status": base,
        "applied_exceptions": sorted(
            x.get("id") for x in applied_effects if x.get("id")
        ),
        "trace": trace,
        "reasons": notes if applied_effects else [],
    }


def _score_number(value) -> Decimal | None:
    # Preserve published decimal precision. A missing threshold permits a
    # documented result without a numeric minimum, never a nonnumeric mark.
    if type(value) not in (int, float, str, Decimal):
        return None
    if isinstance(value, str) and (
        "_" in value or not value.isascii() or not _reference(value)
    ):
        return None
    try:
        number = Decimal(str(value))
    except (InvalidOperation, ValueError):
        return None
    return number if number.is_finite() and number >= 0 else None


def _compare_score(score, minimum) -> str:
    actual = _score_number(score)
    if actual is None:
        return "unknown"
    if minimum is None:
        return "met"
    threshold = _score_number(minimum)
    if threshold is None:
        return "unknown"
    return "met" if actual >= threshold else "not_met"


def _valid_replacement(rep: Any, seen: set[int] | None = None) -> bool:
    """A missing exam result is unknown. A malformed rule invalidates the effect."""
    if not isinstance(rep, dict):
        return False
    if seen is None:
        seen = set()
    if id(rep) in seen:
        return False
    seen.add(id(rep))
    shape = rep.keys()
    if "constant" in rep:
        return shape == {"constant"} and isinstance(rep["constant"], bool)
    if "condition" in rep:
        return shape == {"condition"} and _valid_condition(rep["condition"])
    if rep.get("node_kind") == "exam":
        ref = rep.get("exam_ref")
        minimum = rep.get("minimum_score")
        return (
            shape <= {"node_kind", "exam_ref", "minimum_score"}
            and _reference(ref)
            and (minimum is None or _score_number(minimum) is not None)
        )
    if rep.get("node_kind") != "operator" or shape - {
        "node_kind",
        "operator",
        "children",
        "min_count",
    }:
        return False
    children = rep.get("children")
    if not isinstance(children, list) or not children:
        return False
    op = rep.get("operator")
    if op == "AT_LEAST":
        minimum = rep.get("min_count")
        if type(minimum) is not int or not 1 <= minimum <= len(children):
            return False
    elif op == "OR" and "min_count" in rep:
        if type(rep["min_count"]) is not int or rep["min_count"] != 1:
            return False
    elif op not in ("AND", "OR") or "min_count" in rep:
        return False
    return all(_valid_replacement(child, seen) for child in children)


def _eval_replacement(rep: Any, ctx: dict, trace: list[dict], parent: str) -> str:
    if rep is None:
        return "unknown"
    if isinstance(rep, dict) and rep.get("node_kind") == "exam":
        exam = rep.get("exam_ref")
        if (
            not isinstance(ctx.get("exam_scores"), dict)
            or exam not in ctx["exam_scores"]
        ):
            return "unknown"
        return _compare_score(ctx["exam_scores"][exam], rep.get("minimum_score"))
    if isinstance(rep, dict) and "constant" in rep:
        return (
            "met"
            if rep["constant"] is True
            else ("not_met" if rep["constant"] is False else "unknown")
        )
    if isinstance(rep, dict) and rep.get("node_kind") == "operator":
        vals = [
            _eval_replacement(child, ctx, trace, parent)
            for child in rep.get("children", [])
        ]
        op = rep.get("operator")
        if op == "AND":
            if "not_met" in vals:
                return "not_met"
            return "met" if all(v == "met" for v in vals) else "unknown"
        if op == "OR":
            if "met" in vals:
                return "met"
            return "not_met" if all(v == "not_met" for v in vals) else "unknown"
        if op == "AT_LEAST":
            mc = rep["min_count"]
            met = vals.count("met")
            unk = vals.count("unknown")
            if met >= mc:
                return "met"
            if met + unk < mc:
                return "not_met"
            return "unknown"
    if isinstance(rep, dict) and "condition" in rep:
        v = _condition_met(rep["condition"], ctx)
        return "unknown" if v is None else ("met" if v is True else "not_met")
    return "unknown"


def select_applicable_rule_sets(
    rule_sets: list[dict],
    campaign_ref: str,
    category: str | None,
    target_refs: list[str],
    as_of: str | None = None,
) -> dict:
    """Select published rule sets for a campaign/category/target.

    Returns {"rule_sets": [...], "status": "unique"|"none"|"ambiguous"}.
    Category-specific rules take precedence over wildcard rules; if two rules
    have the same specificity and are active/overlap, result is ambiguous.
    """

    def active(rs: dict) -> bool:
        return (
            rs.get("status") in ("published", "active")
            and _period_active(rs, as_of, preselected=True) is True
        )

    cands = []
    for rs in rule_sets:
        if rs.get("campaign_ref") != campaign_ref or not active(rs):
            continue
        cat = rs.get("applicant_category_ref")
        if cat not in (None, category, "*"):
            continue
        scopes = rs.get("scope_refs") or rs.get("targets") or []
        if scopes and target_refs and not (set(scopes) & set(target_refs)):
            continue
        specificity = (1 if cat == category and cat not in (None, "*") else 0) + (
            1 if scopes else 0
        )
        cands.append((specificity, rs))
    if not cands:
        return {"rule_sets": [], "status": "none"}
    maxs = max(s for s, _ in cands)
    top = [rs for s, rs in cands if s == maxs]
    if len(top) > 1:
        return {"rule_sets": top, "status": "ambiguous"}
    return {"rule_sets": top, "status": "unique"}
