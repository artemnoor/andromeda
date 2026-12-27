"""Policy queries over independently approved versioned inputs."""

import re
from collections import defaultdict
from datetime import date, datetime, timedelta
from decimal import Decimal, InvalidOperation
from functools import cmp_to_key
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

from .assessment import compare
from .engine import deadline


def achievement_points(rules, facts, *, cap):
    """Evaluate validated merit evidence with one maximum per approved group."""
    if type(cap) is not int or cap < 0:
        raise ValueError("invalid_bonus")
    groups = defaultdict(list)
    codes = set()
    for rule in rules:
        code, group, points = rule["code"], rule["group"], rule["points"]
        if (
            not isinstance(code, str)
            or not code
            or code in codes
            or group is not None
            and (not isinstance(group, str) or not group)
            or type(points) is not int
            or points < 0
        ):
            raise ValueError("invalid_achievement_rule")
        codes.add(code)
        groups[(group is None, code if group is None else group)].append((code, points))
    if set(facts) - codes or any(
        flag is not None and type(flag) is not bool for flag in facts.values()
    ):
        raise ValueError("invalid_achievement_evidence")
    lower = upper = 0
    details = []
    for group, items in sorted(groups.items()):
        certain = max(
            (points for code, points in items if facts.get(code) is True), default=0
        )
        possible = max(
            (points for code, points in items if facts.get(code) is not False),
            default=0,
        )
        lower += certain
        upper += possible
        details.append(
            {
                "mode": "single" if group[0] else "maximum",
                "key": group[1],
                "lower_bound": certain,
                "upper_bound": possible,
                "winning_codes": sorted(
                    code
                    for code, points in items
                    if facts.get(code) is True and points == certain
                ),
            }
        )
    lower, upper = min(cap, lower), min(cap, upper)
    return {
        "status": "known" if lower == upper else "indeterminate",
        "value": lower if lower == upper else None,
        "lower_bound": lower,
        "upper_bound": upper,
        "groups": details,
    }


def quote(rows, *, scope, valid_on, known_at):
    """Match the entire tuition scope and retain a decimal at published precision."""
    required = {
        "course",
        "year",
        "payer",
        "form",
        "campus",
        "period",
        "currency",
        "pool",
        "discount",
        "indexation",
        "bound",
    }

    def valid_scope(fields):
        if not isinstance(fields, dict) or set(fields) != required:
            return False
        for key, value in fields.items():
            if key in {"course", "year"} and type(value) is int and value > 0:
                continue
            if not isinstance(value, str) or not value.strip():
                return False
            if key == "year" and not re.fullmatch(r"[1-9][0-9]{3}", value):
                return False
        return bool(re.fullmatch(r"[A-Z]{3}", fields["currency"]))

    if (
        not valid_scope(scope)
        or type(valid_on) is not date
        or not isinstance(known_at, datetime)
        or known_at.utcoffset() is None
    ):
        return {"status": "invalid_context"}
    candidates = [
        r
        for r in rows
        if r["scope"] == scope
        and valid_scope(r["scope"])
        and r["from"] <= valid_on < r["to"]
        and r["recorded"] <= known_at
        and (r["retired"] is None or known_at < r["retired"])
    ]
    if not candidates:
        return {"status": "unknown", "reason": "missing_statement"}
    if len(candidates) > 1:
        return {"status": "conflict", "reason": "overlapping_statements"}
    row = candidates[0]
    if not row.get("evidence") or not row.get("decision"):
        return {"status": "unverified"}
    # Legacy rows carry prior approval as a precondition. An explicit
    # contrary review must win even if the source quotes a precise amount.
    review = row.get("review_status", row.get("status", "accepted"))
    if (
        not isinstance(review, str)
        or review not in {"accepted", "unverified", "disputed", "retracted"}
        or ("status" in row and row["status"] != review)
    ):
        raise ValueError("invalid_price_review")
    if review != "accepted":
        return {
            "status": review,
            "reason": "statement_review",
            "evidence": row["evidence"],
            "decision": row["decision"],
        }
    if row["state"] != "known":
        if row.get("amount") is not None or row["state"] not in {
            "not_stated",
            "unknown",
            "withheld",
            "not_applicable",
        }:
            raise ValueError("invalid_price")
        return {"status": row["state"], "reason": "statement_state"}
    if not isinstance(row["amount"], (str, Decimal)):
        raise TypeError("invalid_price")
    if isinstance(row["amount"],str) and ("_" in row["amount"] or not row["amount"].isascii()):
        raise ValueError("invalid_price")
    try:
        value = Decimal(row["amount"])
    except InvalidOperation as exc:
        raise ValueError("invalid_price") from exc
    if not value.is_finite() or value < 0:
        raise ValueError("invalid_price")
    return {
        "status": "known",
        "amount": value,
        "scope": scope,
        "evidence": row["evidence"],
        "decision": row["decision"],
    }


def relative_deadline(
    moment,
    *,
    anchor,
    offset,
    zone,
    local_time,
    inclusive,
    working_days=None,
    calendar_version=None,
    fold=None,
):
    """Count from the day after/before the anchor using an explicit work calendar."""
    if (
        anchor is None
        or anchor.utcoffset() is None
        or local_time is None
        or local_time.tzinfo is not None
        or type(offset) is not int
        or not zone
        or (working_days is not None and not calendar_version)
    ):
        return "deadline_unknown"
    try:
        local = anchor.astimezone(ZoneInfo(zone)).replace(
            tzinfo=None,
            hour=local_time.hour,
            minute=local_time.minute,
            second=local_time.second,
            microsecond=local_time.microsecond,
        )
        if working_days is None:
            local += timedelta(days=offset)
        else:
            remaining = abs(offset)
            while remaining:
                local += timedelta(days=1 if offset > 0 else -1)
                flag = working_days.get(local.date())
                if type(flag) is not bool:
                    return "deadline_unknown"
                remaining -= int(flag)
    except (ZoneInfoNotFoundError, ValueError, OverflowError):
        return "deadline_unknown"
    return deadline(moment, local, zone, inclusive, fold=fold)


def rank(rows, criteria, *, scope, version):
    """Preserve tie blocks and stop if a needed comparison is unresolved."""
    if (
        not scope
        or not version
        or not criteria
        or any(row["scope"] != scope for row in rows)
    ):
        raise ValueError("incomparable")
    if len({r["key"] for r in rows}) != len(rows):
        raise ValueError("duplicate_choice")

    def order(a, b):
        result = compare(a, b, criteria)
        if result == "indeterminate":
            raise ValueError("missing_criterion")
        return {"tie": 0, "left": -1, "right": 1}[result]

    blocks = []
    try:
        ordered = sorted(rows, key=cmp_to_key(order))
        for i, row in enumerate(ordered):
            if not i or order(ordered[i - 1], row):
                blocks.append({"from": i + 1, "keys": []})
            blocks[-1]["keys"].append(row["key"])
            blocks[-1]["to"] = i + 1
    except ValueError as exc:
        if str(exc) != "missing_criterion":
            raise
        return {"status": "indeterminate", "reason": "missing_criterion"}
    return {
        "status": "ready",
        "scope": scope,
        "version": version,
        "criteria": criteria,
        "blocks": blocks,
    }


def choose_route(routes, facts):
    """Never splice successful slots from alternative routes."""
    from .assessment import assess

    answers = {}
    for route in routes:
        key = route["id"]
        if key in answers:
            raise ValueError("duplicate_route")
        if not route.get("decision") or route.get("applicable") is None:
            answers[key] = {"status": "indeterminate", "reason": "incomplete_rule"}
        elif route["applicable"] is False:
            answers[key] = {"status": "not_applicable"}
        elif route["applicable"] is True:
            answers[key] = assess(
                route["slots"],
                facts,
                route["bonus"],
                route["cap"],
                effect=route.get("effect"),
            )
        else:
            raise ValueError("invalid_applicability")
    states = {item["status"] for item in answers.values()}
    return {
        "routes": answers,
        "status": "eligible"
        if "eligible" in states
        else "indeterminate"
        if not states or "indeterminate" in states
        else "not_eligible",
    }
