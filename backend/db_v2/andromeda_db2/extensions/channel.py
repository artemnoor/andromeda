"""Serialize a reviewed change from the active release through activation."""

from contextlib import contextmanager
from copy import deepcopy
from dataclasses import dataclass
from datetime import date
from threading import Lock
from uuid import UUID
from weakref import WeakSet

from psycopg.pq import TransactionStatus

from andromeda_db2 import operations_publication as pub
from andromeda_db2._query import query_rows
from andromeda_db2.intake import RunWriter

from .batch import Writer
from .bindings import _compact
from .client import describe
from .codec import ContractError
from .state import _overlay, _partners, _Policy, restore_state


@dataclass(frozen=True, repr=False)
class Role:
    """One dedicated, authenticated application session."""

    connection: object
    token: str


_sessions = WeakSet()
_guard = Lock()


@contextmanager
def _exclusive(editor, org, channel):
    conn = editor.connection
    # Advisory locks are reentrant on a backend. Reject nested SDK calls.
    with _guard:
        if conn in _sessions:
            raise ContractError("editor already has a channel edit")
        _sessions.add(conn)
    try:
        # Same key as pub.activate_release and retraction. Keep it across
        # role-specific commits, including activation on this very backend.
        key = query_rows(
            conn,
            "SELECT pg_catalog.hashtextextended(%s,0)",
            (f"pub:activate:{channel}:{org}",),
        ).fetchone()[0]
        if not query_rows(
            conn, "SELECT pg_catalog.pg_try_advisory_lock(%s::bigint)", (key,)
        ).fetchone()[0]:
            raise ContractError(
                "channel busy: retry the entire edit with a fresh release"
            )
        try:
            yield
        finally:
            if not conn.closed:
                try:
                    released = query_rows(
                        conn, "SELECT pg_catalog.pg_advisory_unlock(%s::bigint)", (key,)
                    ).fetchone()[0]
                    if not released:
                        raise RuntimeError("channel lock lost")
                except BaseException:
                    conn.close()
                    raise
    finally:
        with _guard:
            _sessions.discard(conn)


def _idle(role):
    conn = role.connection
    if (
        conn.closed
        or not conn.autocommit
        or conn.info.transaction_status != TransactionStatus.IDLE
    ):
        raise ContractError("channel edits require idle dedicated autocommit sessions")


def _require_day(payload, day):
    if payload.get("coverage_kind") != "full" or payload.get("coverage_criteria") != {
        "valid_on": day.isoformat()
    }:
        raise ContractError(
            "release scope or business date differs from the original request"
        )


class _Change:
    def __init__(self, policy, org, editor, reader, prior, expected):
        self.policy = policy
        self.org = org
        self.editor = editor
        self.reader = reader
        self._prior = prior
        self._expected = expected
        self._closed = False
        self._written = None

    def _active(self):
        if self._closed:
            raise ContractError("channel edit is closed")
        _idle(self.editor)
        _idle(self.reader)
        current = pub.read_active_release(
            self.reader.connection,
            self.reader.token,
            self.org,
            self.policy.channel,
            exact=True,
        )
        if current.get("status") == "no_active_release":
            if self._expected is None:
                return None
        elif self._expected and current["id"] == self._expected:
            return current
        raise ContractError(
            "stale release: refresh the release and its bindings before retrying"
        )

    def _restore(self, payload, bindings):
        rows = restore_state(
            self.policy.bundle,
            payload,
            bindings,
            organization_id=self.org,
            channel=self.policy.channel,
            partner_ids=self.policy.partner_ids,
        )
        # Match local declarations against the immutable installed revisions.
        checked = set()
        for row in rows:
            c = row.contract
            if (c.kind, c.version) not in checked:
                actual = describe(
                    self.editor.connection,
                    self.editor.token,
                    self.org,
                    c.kind,
                    c.version,
                )
                actual.pop("schema_digest")
                if actual != c.spec():
                    raise ContractError(f"{c.kind}: reload the installed declaration")
                checked.add((c.kind, c.version))
        return rows

    def validate_base(self, *, valid_on=None):
        """Recheck the active state before adopting a map or acknowledging activation."""
        current = self._active()
        if valid_on is not None:
            _require_day(current, valid_on)
        self.policy.validate(self._base)

    def bindings(self, *, written=False):
        """Detach a complete checkpoint without exposing mutable session state."""
        result = self._written if written else self._prior
        if result is None:
            raise ContractError("no batch has been written")
        return deepcopy(result)

    def check_batch(self, items, *, additions=()):
        """Validate without retaining a second copy of the complete preview."""
        self._preview(items, additions=additions)

    def preview(self, items, *, additions=()):
        """Validate a complete prospective state before binding import evidence."""
        return deepcopy(self._preview(items, additions=additions))

    def _preview(self, items, *, additions):
        self._active()
        _, rows, _ = _overlay(
            self.policy,
            self._base,
            deepcopy(list(items)),
            self._prior,
            additions,
            preview=True,
        )
        return rows

    def write(self, writer, items, *, edition, additions=()):
        """Only write reviewed input rows. The caller still owns import closure."""
        self._active()
        if self._written is not None:
            raise ContractError("use one batch per edit")
        if not isinstance(writer, Writer):
            raise ContractError("expected an SDK writer")
        endpoint = (
            writer.editor.connection
            if isinstance(writer.editor, RunWriter)
            else writer.editor
        )
        if (
            endpoint is not self.editor.connection
            or writer.editor_token != self.editor.token
            or UUID(str(writer.organization_id)) != UUID(self.org)
        ):
            raise ContractError("writer must use the locked editor and organization")
        changes = deepcopy(list(items))
        selected, _, changes = _overlay(
            self.policy,
            self._base,
            changes,
            self._prior,
            additions,
        )
        result = writer.revise(changes, previous=selected, edition=edition)
        self._written = {**self._prior, **_compact(result)}
        return result

    def publish(
        self,
        reviewer,
        release_key,
        *,
        valid_on,
        policy_key,
        policy_version,
        checkpoint=None,
    ):
        """Validate exact membership and recheck rules on stored rows before activation.

        checkpoint is the complete saved map when recovering a finished import.
        """
        self._active()
        _idle(reviewer)
        if type(valid_on) is not date:
            raise ContractError("supply a business date")
        if (checkpoint is None) == (self._written is None):
            raise ContractError("supply either one write or a saved checkpoint")
        bindings = self._written if checkpoint is None else _compact(checkpoint)
        if not bindings or not self._prior.keys() <= bindings.keys():
            raise ContractError("checkpoint must retain the previous keys")
        for key, row in self._prior.items():
            if any(row[k] != bindings[key][k] for k in ("entity_id", "kind")):
                raise ContractError("checkpoint changed a prior identity")
        refs = [(b["kind"], b["version_id"]) for b in bindings.values()]
        result = pub.publish_release(
            self.editor.connection,
            self.editor.token,
            reviewer.connection,
            reviewer.token,
            self.org,
            self.policy.channel,
            release_key,
            refs,
            valid_on=valid_on,
            activate=False,
            policy_key=policy_key,
            policy_version=policy_version,
        )
        if result["validation"]["status"] != "passed":
            raise ContractError(
                "publication validation failed: inspect the full scope and versions"
            )
        result["activation"] = self._activate(
            result["release_id"], bindings, valid_on=valid_on
        )
        return result

    def _activate(self, rid, bindings, *, valid_on, idempotency_key=None):
        self._active()
        candidate = pub.read_release(
            self.reader.connection, self.reader.token, rid, exact=True
        )
        _require_day(candidate, valid_on)
        rows = self._restore(candidate, bindings)
        previous = {row.key: row for row in self._base}
        current = {row.key: row for row in rows}
        for key, row in previous.items():
            successor = current.get(key)
            if (
                successor is None
                or successor.entity_id != row.entity_id
                or successor.contract.kind != row.contract.kind
            ):
                raise ContractError("candidate changed a prior identity")
            if not set(row.partners) <= set(successor.partners):
                raise ContractError("cannot remove a published partner")
        self.policy.validate(rows)
        self._active()
        activation = pub.activate_release(
            self.editor.connection,
            self.editor.token,
            rid,
            "Reviewed typed channel edit",
            idempotency_key=idempotency_key,
        )
        self._closed = True
        return activation


@contextmanager
def edit_channel(
    bundle,
    *,
    organization_id,
    channel,
    editor,
    reader,
    expected_release_id,
    bindings,
    rules,
    extra_check=None,
    partner_ids=(),
):
    """Guard one root organization and its approved partners in a full typed channel. Pass None for its first release.

    Use dedicated sessions against the same database. All participants must
    cooperate. This serializes publication, not arbitrary out-of-band writes.
    """
    org = str(UUID(str(organization_id)))
    expected = (
        None if expected_release_id is None else str(UUID(str(expected_release_id)))
    )
    prior = _compact(bindings)
    if not expected and prior:
        raise ContractError("a prior map requires its release id")
    if not isinstance(channel, str) or not any(
        c.channel == channel for c in bundle.contracts
    ):
        raise ContractError("unknown bundle channel")
    _idle(editor)
    _idle(reader)
    if editor.connection is reader.connection:
        raise ContractError("use separate reader and editor sessions")
    with _exclusive(editor, org, channel):
        change = _Change(
            _Policy(
                bundle,
                channel,
                deepcopy(rules),
                extra_check,
                _partners(partner_ids, org),
            ),
            org,
            editor,
            reader,
            prior,
            expected,
        )
        try:
            payload = change._active()
            change._base = () if payload is None else change._restore(payload, prior)
            yield change
        finally:
            change._closed = True
