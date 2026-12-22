"""Executable fragments of the ADM contract. No database or product dependencies."""

import json
from hashlib import sha256
from pathlib import Path
from uuid import UUID

from jsonschema import Draft202012Validator

SCHEMA = json.loads(
    Path(__file__).with_name("outcome.schema.json").read_text(encoding="utf8")
)
Draft202012Validator.check_schema(SCHEMA)
OUTCOME = Draft202012Validator(SCHEMA)


def checksum(fields):
    payload = {k: v for k, v in fields.items() if k != "checksum"}
    return sha256(
        json.dumps(payload, sort_keys=True, separators=(",", ":")).encode()
    ).hexdigest()


def validate_event(row):
    if (
        not OUTCOME.is_valid(row)
        or type(row["seats"]) is not int
        or UUID(row["university"]).int == 0
        or checksum(row) != row["checksum"]
        or row["predecessor"] == row["release_code"]
    ):
        raise ValueError("invalid_event")


def terminal(rows, owner, expected_codes):
    """One trusted complete SDK manifest, possibly delivered out of order."""
    expected_codes = frozenset(expected_codes)
    seen, following = {}, {}
    for row in rows:
        validate_event(row)
        code, parent = row["release_code"], row["predecessor"]
        if row["university"] != owner or code not in expected_codes:
            raise ValueError("wrong_scope")
        if seen.setdefault(code, row) != row:
            raise ValueError("key_conflict")
        if parent != "root":
            if parent not in expected_codes:
                raise ValueError("unbound_parent")
            if following.setdefault(parent, code) != code:
                raise ValueError("fork")
    if seen.keys() != expected_codes:
        return "pending", {}
    reached, heads = set(), {}
    for root, row in seen.items():
        if row["predecessor"] == "root":
            code = root
            while True:
                reached.add(code)
                if code not in following:
                    heads[code] = seen[code]["seats"]
                    break
                code = following[code]
    if not reached or reached != set(seen):
        raise ValueError("incomplete_chain_or_cycle")
    return "ready", heads
