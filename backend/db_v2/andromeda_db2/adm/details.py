"""Explicit editorial supplements and versioned, read-only ADM calculations."""

from datetime import UTC, date, datetime
from uuid import UUID

from .engine import seats
from .reference.requirement_engine import _parse_date, evaluate_rule_set
from .service import Admission


def register_detail(
    reviewer: Admission, observation: str | UUID, *, rationale: str
) -> UUID:
    """Accept an exact observed revision, or replay the same reviewer decision."""
    return reviewer.connection.execute(
        "SELECT adm.register_detail(%s,%s::uuid,%s::uuid,%s::uuid,%s)",
        (reviewer.token, reviewer.owner, reviewer.campaign, observation, rationale),
    ).fetchone()[0]


def read_details(editor: Admission, *, historical_id: str | UUID | None = None) -> dict:
    """Select the active supplement, or one immutable historical revision by ID."""
    return editor.connection.execute(
        "SELECT adm.read_details(%s,%s::uuid,%s::uuid,%s::uuid)",
        (editor.token, editor.owner, editor.campaign, historical_id),
    ).fetchone()[0]


def _text(value):
    if not isinstance(value, str) or not value.strip() or value != value.strip():
        raise ValueError("invalid_reference")
    return value


def evaluate_requirements(rule_set, nodes, facts, *, subject_ref, as_of):
    """Evaluate explicit exam facts for one subject and one immutable rule version."""
    if type(as_of) is not date:
        raise ValueError("invalid_evaluation_date")
    if not isinstance(rule_set, dict) or not rule_set:
        raise ValueError("invalid_rule")
    rule = _text(rule_set.get("id"))
    version = _text(rule_set.get("version_label"))
    _text(subject_ref)
    _text(rule_set.get("root_node_ref"))
    if rule_set.get("rule_set_ref", rule) != rule:
        raise ValueError("conflicting_rule")
    start = _parse_date(rule_set.get("valid_from"))
    end = _parse_date(rule_set.get("valid_to"))
    if (
        start is None
        or end is None
        or not isinstance(rule_set["valid_from"], str)
        or not isinstance(rule_set["valid_to"], str)
        or rule_set.keys() & {"valid_period", "start", "end"}
        or rule_set.get("open_start", False) is not False
        or rule_set.get("open_end", False) is not False
    ):
        raise ValueError("invalid_rule_period")
    if not start <= as_of < end:
        raise ValueError("rule_outside_period")
    try:
        nodes = list(nodes)
        facts = iter(facts)
    except TypeError as exc:
        raise ValueError("invalid_requirement_inputs") from exc
    exams = set()
    for node in nodes:
        if not isinstance(node, dict) or not node:
            raise ValueError("invalid_condition")
        key = _text(node.get("id"))
        if node.get("node_id", key) != key or node.get("rule_set_ref") != rule:
            raise ValueError("foreign_condition")
        if node.get("node_kind") == "exam":
            exams.add(key)
        elif node.get("node_kind") != "operator":
            raise ValueError("unsupported_condition")
    inputs = {}
    refs = {}
    seen = set()
    for fact in facts:
        if not isinstance(fact, dict) or set(fact) != {
            "id",
            "subject_ref",
            "rule_set_ref",
            "version_label",
            "condition_node_ref",
            "fact_status",
        }:
            raise ValueError("invalid_fact_fields")
        key = _text(fact["condition_node_ref"])
        ref = _text(fact["id"])
        status = fact["fact_status"]
        if (
            fact["rule_set_ref"] != rule
            or fact["version_label"] != version
            or fact["subject_ref"] != subject_ref
            or key not in exams
        ):
            raise ValueError("foreign_fact")
        if ref in seen or key in refs:
            raise ValueError("duplicate_fact")
        if status not in ("met", "not_met", "unknown", "not_applicable"):
            raise ValueError("invalid_fact_status")
        inputs[key] = {"status": status}
        refs[key] = ref
        seen.add(ref)
    result = evaluate_rule_set(
        rule_set, nodes, {"facts": inputs}, as_of=as_of.isoformat()
    )
    used = {
        row["node"] for row in result["trace"] if row.get("reason") == "explicit_fact"
    }
    return {
        **result,
        "algorithm_version": "adm-explicit-exam-facts-v1",
        "computed_at": datetime.now(UTC).isoformat(),
        "as_of": as_of.isoformat(),
        "subject_ref": subject_ref,
        "rule_set_ref": rule,
        "version_label": version,
        "facts_refs": [refs[node] for node in sorted(used)],
        "fact_statuses": {refs[node]: inputs[node]["status"] for node in sorted(used)},
    }


def aggregate_seats(
    allocations, query, relations, *, query_scope, proof, corpus_checksum
):
    """Retain the question alongside the verified targets and the proof evaluation clock."""
    _text(query_scope)
    computed_at = datetime.now(UTC).isoformat()
    result = seats(
        allocations,
        query,
        relations,
        proof=proof,
        corpus_checksum=corpus_checksum,
        now=computed_at,
    )
    return {**result, "query_scope": query_scope, "computed_at": computed_at}
