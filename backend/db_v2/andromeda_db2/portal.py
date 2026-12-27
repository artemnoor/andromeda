"""Scoped admissions and curriculum catalogue for the Andromeda HTTP application."""

from __future__ import annotations

import os
from collections.abc import Callable
from contextlib import ExitStack, contextmanager
from uuid import UUID

import psycopg
from psycopg.types.json import Jsonb

from .config import DB_NAME_PATTERN, LOOPBACK_ADDRESSES
from .curriculum.routes import evaluate_route
from .delivery import DeliveryDeadline
from .transport import LocalPool, transaction


class PortalError(RuntimeError):
    """Stable public code. Never forward a connection string or PostgreSQL detail."""

    def __init__(self, status_code: int, code: str):
        super().__init__(code)
        self.status_code = status_code
        self.code = code


def _identifier(value):
    if not isinstance(value, (str, UUID)):
        raise PortalError(422, "invalid_identifier")
    try:
        return UUID(str(value))
    except ValueError:
        raise PortalError(422, "invalid_identifier") from None


def _translate(error: psycopg.Error):
    state = error.sqlstate
    if state == "28000":
        return PortalError(401, "invalid_identity")
    if state == "42501":
        return PortalError(403, "permission_denied")
    if state == "P0002":
        return PortalError(404, "program_not_found")
    if state == "P0001":
        if error.diag.message_primary == "catalog_unavailable":
            return PortalError(503, "catalog_unavailable")
        return PortalError(409, "stale_release")
    if state in ("23505", "40001", "40P01"):
        return PortalError(409, "conflict")
    if state in ("55P03", "57014"):
        return PortalError(503, "database_busy")
    if state and state.startswith(("22", "23")):
        return PortalError(422, "invalid_publication")
    return PortalError(503, "database_unavailable")


def check_local_dsn(dsn: str):
    """The RC is allowed to talk only to a named loopback sandbox."""
    if not dsn:
        raise PortalError(503, "database_unavailable")
    try:
        info = psycopg.conninfo.conninfo_to_dict(dsn)
    except (psycopg.Error, TypeError, AttributeError):
        raise PortalError(503, "unsafe_target") from None
    if (
        info.get("host") not in LOOPBACK_ADDRESSES
        or not DB_NAME_PATTERN.fullmatch(info.get("dbname", ""))
        or not info.get("port", "").isdigit()
        or info.get("hostaddr", info["host"]) != info["host"]
        or info.get("service")
        or os.getenv("PGSERVICE")
        or os.getenv("PGHOSTADDR")
        or os.getenv("PGOPTIONS")
    ):
        raise PortalError(503, "unsafe_target")
    return info


class Portal:
    """One transaction per command or read. A supplied connection stays caller-owned."""

    def __init__(
        self,
        dsn: str | LocalPool | psycopg.Connection,
        credential: str | None = None,
        *,
        read_lifetime: ExitStack | None = None,
        on_delivery: Callable[[DeliveryDeadline], None] | None = None,
    ):
        # A request-specific stack keeps the grant and head locks through
        # transport emission. A command always commits before its receipt.
        if on_delivery is not None and read_lifetime is None:
            raise ValueError("A delivery check requires a request lifetime")
        self._on_delivery = on_delivery
        self._read_lifetime = read_lifetime
        self._target = dsn
        self._token = (
            os.getenv("ANDROMEDA_DB2_PUBLIC_TOKEN")
            if credential is None
            else credential
        )

    @contextmanager
    def _transaction(self):
        if not self._token:
            raise PortalError(401, "credentials_required")
        try:
            if isinstance(self._target, psycopg.Connection):
                check_local_dsn(self._target.info.dsn)
                if self._target.info.server_version != 160012:
                    raise PortalError(503, "unexpected_server")
                with self._target.transaction():
                    yield self._target
            else:
                with transaction(self._target) as db:
                    yield db
        except psycopg.Error as error:
            raise _translate(error) from None

    def _call(self, sql, *params):
        with self._transaction() as db:
            return db.execute(sql, (self._token, *params)).fetchone()[0]

    def _read_call(self, sql, *params):
        if self._read_lifetime is None:
            return self._call(sql, *params)
        db = self._read_lifetime.enter_context(self._transaction())
        try:
            if self._on_delivery is not None:
                # The identity remains pinned while the original SQL below
                # checks the exact cards, release, grants and all partners.
                deadline = db.execute(
                    "SELECT portal.delivery_deadline(%s)", (self._token,)
                ).fetchone()[0]
                self._on_delivery(DeliveryDeadline(db, deadline, 401))
            return db.execute(sql, (self._token, *params)).fetchone()[0]
        except psycopg.Error as error:
            raise _translate(error) from None

    def publication_base(self, expected_release_id=None):
        """Read only the latest publication ID, including during catalog repair."""
        expected = (
            _identifier(expected_release_id)
            if expected_release_id is not None
            else None
        )
        return self._read_call("SELECT portal.publication_base(%s,%s)", expected)

    def catalog(
        self,
        q=None,
        organization=None,
        year=None,
        limit=None,
        *,
        after=None,
        expected_release_id=None,
    ):
        if (year is not None and type(year) is not int) or (
            limit is not None and type(limit) is not int
        ):
            raise PortalError(422, "invalid_filter")
        if after is not None and (
            not isinstance(after, str) or not expected_release_id
        ):
            raise PortalError(422, "invalid_cursor")
        expected = (
            _identifier(expected_release_id)
            if expected_release_id is not None
            else None
        )
        return self._read_call(
            "SELECT portal.catalog(%s,%s,%s,%s,%s,%s,%s)",
            q,
            organization,
            year,
            limit,
            after,
            expected,
        )

    def _read(self, card_id, *, historical=None, expected=None, choices=None):
        card = self._read_call(
            "SELECT portal.card_at(%s,%s,%s,%s,%s)",
            card_id,
            historical,
            expected,
            choices is None,
        )
        plan = card["plan"]
        if plan is None:
            if choices is not None:
                raise PortalError(409, "plan_unavailable")
            return card
        edition = plan["edition"]
        request = None
        if choices is not None:
            request = {
                "document": edition["document_id"],
                "cohort": card["cohort"],
                "edition": edition["id"],
                "selection": choices,
            }
        result = evaluate_route(edition, plan["requirements"], request)
        if choices is not None:
            return {
                "release_id": card["release_id"],
                "id": card_id,
                "source": card["source"],
                "status": result["status"],
                "global_compatibility": result["global_compatibility"],
                "career": result["career"],
                "compatibility": result["compatibility"],
            }
        fields = (
            "locator",
            "title",
            "kind",
            "scope",
            "group_key",
            "parent_locator",
            "selectable",
        )
        elements = [
            dict(
                {key: element[key] for key in fields},
                terms=plan["terms"].get(element["locator"], []),
            )
            for element in edition["elements"]
        ]
        labels = {row["group_key"]: row for row in plan.get("group_details", [])}
        for group in result["choice_groups"]:
            if label := labels.get(group["key"]):
                group.update(name=label["name"], source_locator=label["source_locator"])
        card["plan"] = {
            "id": edition["id"],
            "choice_groups": result["choice_groups"],
            "elements": elements,
            "career": result["career"],
        }
        return card

    def program(self, id):
        return self._read(id)

    def history(self, id, release_id):
        return self._read(id, historical=_identifier(release_id))

    def withdrawal(self, id, release_id):
        """Read a specific withdrawal under current historical access rights."""
        return self._read_call(
            "SELECT portal.withdrawal_at(%s,%s,%s)", id, _identifier(release_id)
        )

    def evaluate(self, id, choices, release_id):
        if not isinstance(choices, dict):
            raise PortalError(422, "invalid_selection")
        return self._read(id, expected=_identifier(release_id), choices=choices)

    def evaluate_history(self, id, choices, release_id):
        if not isinstance(choices, dict):
            raise PortalError(422, "invalid_selection")
        return self._read(id, historical=_identifier(release_id), choices=choices)

    def stage(self, organization_id, delivery_id, cards):
        return self._call(
            "SELECT portal.stage(%s,%s,%s,%s)",
            _identifier(organization_id),
            _identifier(delivery_id),
            Jsonb(cards),
        )

    def review(self, organization_id, delivery_id, digest, rationale):
        return str(
            self._call(
                "SELECT portal.review_delivery(%s,%s,%s,%s,%s)",
                _identifier(organization_id),
                _identifier(delivery_id),
                digest,
                rationale,
            )
        )

    def _activate(
        self,
        op,
        expected,
        command,
        *,
        card=None,
        org=None,
        delivery=None,
        correction=None,
        restore_from=None,
    ):
        return self._call(
            "SELECT portal.activate(%s,%s,%s,%s,%s,%s,%s,%s,%s)",
            org,
            None if expected is None and op == "install" else _identifier(expected),
            _identifier(command),
            op,
            delivery,
            card,
            None if correction is None else Jsonb(correction),
            restore_from,
        )

    def install(self, organization_id, delivery_id, expected_release_id, command_id):
        return self._activate(
            "install",
            expected_release_id,
            command_id,
            org=_identifier(organization_id),
            delivery=_identifier(delivery_id),
        )

    def publish(self, id, expected_release_id, command_id, correction):
        return self._activate(
            "publish", expected_release_id, command_id, card=id, correction=correction
        )

    def revoke(self, id, expected_release_id, command_id, reason):
        """Withdraw a card with an explicit reason, visible only in the audit history."""
        if not isinstance(reason, str) or "\x00" in reason:
            raise PortalError(422, "invalid_withdrawal_reason")
        reason = reason.strip()
        if not 1 <= len(reason) <= 500 or reason.casefold() == "portal revoke":
            raise PortalError(422, "invalid_withdrawal_reason")
        return self._activate(
            "revoke",
            expected_release_id,
            command_id,
            card=id,
            correction={"reason": reason},
        )

    def rollback(self, id, expected_release_id, command_id, restore_from):
        return self._activate(
            "rollback",
            expected_release_id,
            command_id,
            card=id,
            restore_from=_identifier(restore_from),
        )
