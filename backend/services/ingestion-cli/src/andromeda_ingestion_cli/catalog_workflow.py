"""DB 2.0 catalogue updates from reviewed source extracts. No DB 1.0 adapter."""

from __future__ import annotations

import argparse
import json
import os
import re
from datetime import datetime
from pathlib import Path
from uuid import UUID

from andromeda_db2.config import ROLE_EDITOR, ROLE_IMPORTER, ROLE_READER, ROLE_REVIEWER
from andromeda_db2.portal import Portal, PortalError, check_local_dsn
from andromeda_db2.transport import transaction


class _Rejected(Exception):
    """Only fixed, non-sensitive codes may cross the command boundary."""


class _Parser(argparse.ArgumentParser):
    def error(self, message):
        # argparse normally echoes arguments, including malformed ones.
        raise _Rejected("invalid_arguments")


def _arguments(argv):
    parser = _Parser(prog="andromeda-bmstu db2-catalog", allow_abbrev=False)
    actions = parser.add_subparsers(dest="action", required=True)
    actions.add_parser("head", allow_abbrev=False)
    for action in ("stage", "diff", "review", "commit"):
        sub = actions.add_parser(action, allow_abbrev=False)
        if action == "commit":
            for key in ("organization", "delivery", "command"):
                sub.add_argument("--" + key, type=UUID, required=True)
        else:
            sub.add_argument("--packet", type=Path, required=True)
        if action != "stage":
            sub.add_argument("--expected", type=UUID, required=True)
        if action in ("diff", "review"):
            sub.add_argument("--sha256", required=True)
        if action == "review":
            sub.add_argument("--rationale", required=True)
    return parser.parse_args(argv)


def _unique(pairs):
    result = dict(pairs)
    if len(result) != len(pairs):
        raise _Rejected("invalid_packet")
    return result


def _reject_constant(_):
    raise _Rejected("invalid_packet")


def _packet(path):
    try:
        if path.is_symlink() or not path.is_file():
            raise _Rejected("invalid_packet")
        raw = path.read_text(encoding="utf-8")
        data = json.loads(
            raw, object_pairs_hook=_unique, parse_constant=_reject_constant
        )
        if (
            not isinstance(data, dict)
            or data.keys() != {"organization_id", "delivery_id", "cards"}
            or not isinstance(data["cards"], list)
            or not isinstance(data["organization_id"], str)
            or not isinstance(data["delivery_id"], str)
        ):
            raise _Rejected("invalid_packet")
        return (
            raw,
            UUID(data["organization_id"]),
            UUID(data["delivery_id"]),
            data["cards"],
        )
    except (ValueError, OSError, RecursionError):
        raise _Rejected("invalid_packet") from None


def _credentials(role):
    group, dsn_name, token_name = {
        "reader": (ROLE_READER, "DSN", "PUBLIC_TOKEN"),
        "importer": (ROLE_IMPORTER, "IMPORTER_DSN", "IMPORTER_TOKEN"),
        "reviewer": (ROLE_REVIEWER, "REVIEWER_DSN", "REVIEWER_TOKEN"),
        "editor": (ROLE_EDITOR, "EDITOR_DSN", "EDITOR_TOKEN"),
    }[role]
    dsn = os.getenv("ANDROMEDA_DB2_" + dsn_name)
    token = os.getenv("ANDROMEDA_DB2_" + token_name)
    if not dsn or not token or not token.strip():
        raise _Rejected("credentials_required")
    check_local_dsn(dsn)
    return dsn, group, token


def _digest(conn, raw):
    # cur.hash(cards) on the original JSON, independent of Python's key order,
    # whitespace, numeric conversions and the encoding of the outer envelope.
    return conn.execute(
        """SELECT pg_catalog.encode(pg_catalog.sha256(pg_catalog.convert_to(
            (%s::jsonb -> 'cards')::text, 'UTF8')), 'hex')""",
        (raw,),
    ).fetchone()[0]


def _server(conn):
    return conn.execute(
        "SELECT inet_server_addr(), inet_server_port(), current_database(), session_user"
    ).fetchone()


_FIELDS = (
    "organization",
    "program",
    "university",
    "code",
    "name",
    "campus",
    "level",
    "direction",
    "cohort",
    "coverage",
    "route",
    "admission",
    "source",
    "editorial",
    "program_version_id",
    "direction_version_id",
    "implementation_version_id",
    "curriculum_release",
    "edition_id",
)


def _normalized(value):
    if isinstance(value, list):
        return [_normalized(item) for item in value]
    if isinstance(value, dict):
        result = {key: _normalized(child) for key, child in value.items()}
        if isinstance(result.get("observed_at"), str):
            result["observed_at"] = datetime.fromisoformat(result["observed_at"])
        return result
    return value


def _compare(reader, proposed, release):
    key = proposed.get("id") if isinstance(proposed, dict) else None
    if not isinstance(key, str) or not re.fullmatch(r"[a-zA-Z0-9_-]{1,160}", key):
        raise _Rejected("invalid_packet")
    try:
        current = reader.program(key)
    except PortalError as error:
        if error.status_code == 409 and error.code == "stale_release":
            # The base is locked. The plan, not the catalogue cursor, is stale.
            return {"id": key, "status": "stale_curriculum", "changed_fields": None}
        if error.status_code != 404:
            raise
        return {"id": key, "status": "not_visible", "changed_fields": None}
    if current["release_id"] != release or current["id"] != key:
        raise _Rejected("stale_release")
    current["edition_id"] = (current.get("plan") or {}).get("id")
    changed = [
        field
        for field in _FIELDS
        if _normalized(current.get(field)) != _normalized(proposed.get(field))
    ]
    return {
        "id": key,
        "status": "changed" if changed else "unchanged",
        "changed_fields": changed,
    }


def _run(args):
    if args.action == "head":
        dsn, group, token = _credentials("reader")
        with transaction(dsn, group) as db:
            return Portal(db, token).publication_base()
    if args.action == "commit":
        dsn, group, token = _credentials("editor")
        with transaction(dsn, group) as db:
            return Portal(db, token).install(
                args.organization, args.delivery, args.expected, args.command
            )

    raw, org, delivery, cards = _packet(args.packet)
    if args.action == "stage":
        dsn, group, token = _credentials("importer")
        with transaction(dsn, group) as db:
            expected_digest = _digest(db, raw)
            receipt = Portal(db, token).stage(org, delivery, cards)
            if receipt["sha256"] != expected_digest:
                raise _Rejected("digest_mismatch")
            return receipt

    # Check every target before the first connection. The reader's outer
    # transaction keeps portal.head locked until the reviewer has committed.
    if args.action == "review":
        review_dsn, review_group, review_token = _credentials("reviewer")
    dsn, group, token = _credentials("reader")
    with transaction(dsn, group) as db:
        digest = _digest(db, raw)
        if digest != args.sha256:
            raise _Rejected("digest_mismatch")
        reader = Portal(db, token)
        base = reader.publication_base(expected_release_id=args.expected)
        if base["release_id"] != str(args.expected):
            raise _Rejected("stale_release")
        result = {"release_id": base["release_id"], "sha256": digest}
        if args.action == "diff":
            result["items"] = [
                _compare(reader, card, base["release_id"]) for card in cards
            ]
        else:
            with transaction(review_dsn, review_group) as reviewer:
                source = _server(db)
                target = _server(reviewer)
                if source[:3] != target[:3]:
                    raise _Rejected("database_mismatch")
                if source[3] == target[3]:
                    raise _Rejected("role_mismatch")
                result["decision_id"] = Portal(reviewer, review_token).review(
                    org, delivery, digest, args.rationale
                )
        return result


def main(argv: list[str]) -> int:
    try:
        if os.getenv("ANDROMEDA_DATA_MODE") != "db2":
            raise _Rejected("invalid_data_mode")
        args = _arguments(argv)
        result = _run(args)
        code = 1 if args.action == "stage" and result["issue"] is not None else 0
    except _Rejected as error:
        result, code = {"error": str(error)}, 2
    except PortalError as error:
        result, code = {"error": error.code}, 1
    except Exception:  # noqa: BLE001 - never echo file contents, DSNs or server details
        result, code = {"error": "catalog_command_failed"}, 1
    print(json.dumps(result, ensure_ascii=True))
    return code
