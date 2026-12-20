"""Local, transactional recovery metadata for one or more trusted installations."""

from __future__ import annotations

import json
import os
import sqlite3
from contextlib import closing, contextmanager
from dataclasses import dataclass, field, replace
from pathlib import Path
from tempfile import TemporaryDirectory
from uuid import UUID

from .bindings import _compact, _require_compatible_binding
from .codec import ContractError, parse_json
from .fields import nonempty

_NEXT = {
    "started": "written",
    "written": "finished",
    "finished": "draft",
    "draft": "validated",
    "validated": "active",
}
_SCOPE = "namespace=? AND org=? AND channel=?"
_PENDING = "phase <> 'active'"
_APP_ID = 1094992433
_SCHEMA = (
    """CREATE TABLE deliveries (
        namespace TEXT NOT NULL, org TEXT NOT NULL, channel TEXT NOT NULL,
        operation TEXT NOT NULL, fingerprint TEXT NOT NULL, context TEXT NOT NULL, base TEXT,
        phase TEXT NOT NULL CHECK(phase IN ('started','written','finished','draft','validated','active')),
        release_id TEXT, packed TEXT NOT NULL,
        PRIMARY KEY(namespace, org, channel, operation),
        UNIQUE(namespace, org, channel, release_id),
        CHECK((phase IN ('draft','validated','active')) = (release_id IS NOT NULL))
    )""",
    f"CREATE UNIQUE INDEX one_pending ON deliveries(namespace, org, channel) WHERE {_PENDING}",
    """CREATE TABLE snapshots (
        namespace TEXT NOT NULL, org TEXT NOT NULL, channel TEXT NOT NULL, release_id TEXT NOT NULL,
        packed TEXT NOT NULL, PRIMARY KEY(namespace, org, channel, release_id)
    )""",
    f"PRAGMA application_id={_APP_ID}",
    "PRAGMA user_version=1",
)


def _text(value, label):
    if not nonempty(value):
        raise ContractError(f"expected a nonempty {label}")
    return value


def _id(value):
    if isinstance(value, UUID):
        return str(value)
    try:
        if nonempty(value) and str(UUID(value)) == value.lower():
            return value.lower()
    except ValueError:
        pass
    raise ContractError("expected organization or release UUID")


def _pack(bindings, previous=None):
    rows = _compact(bindings)
    if not rows or any(
        len({row[k] for row in rows.values()}) != len(rows)
        for k in ("entity_id", "version_id")
    ):
        raise ContractError(
            "expected a nonempty map with distinct identities and versions"
        )
    for key, old in (previous or {}).items():
        row = rows.get(key)
        if not row or row["entity_id"] != old["entity_id"]:
            raise ContractError("complete bindings must retain every prior identity")
        _require_compatible_binding(old, row["kind"], row["schema_version"], "journal")
    return json.dumps(rows, sort_keys=True, separators=(",", ":"))


@dataclass(frozen=True)
class Record:
    namespace: str
    org: str
    channel: str
    key: str
    fingerprint: str = field(repr=False)
    context: str = field(repr=False)
    base: str | None
    phase: str
    release_id: str | None
    _packed: str = field(repr=False)

    @property
    def bindings(self):
        """Return a detached map, safe to merge with a new batch."""
        return _compact(parse_json(self._packed))

    @property
    def _scope(self):
        return self.namespace, self.org, self.channel

    def _next(self, phase, bindings, release_id):
        if _NEXT.get(self.phase) != phase or not isinstance(phase, str):
            raise ContractError("invalid journal transition")
        if (phase == "written") != (bindings is not None):
            raise ContractError("supply complete bindings only for the written phase")
        if (phase == "draft") != (release_id is not None):
            raise ContractError("supply release_id only for the draft phase")
        return replace(
            self,
            phase=phase,
            release_id=self.release_id if release_id is None else _id(release_id),
            _packed=self._packed
            if bindings is None
            else _pack(bindings, self.bindings),
        )


def _read(db, scope, key=None):
    where = _PENDING if key is None else "operation=?"
    params = scope if key is None else (*scope, key)
    row = db.execute(
        f"SELECT namespace,org,channel,operation,fingerprint,context,base,phase,release_id,packed FROM deliveries WHERE {_SCOPE} AND {where}",
        params,
    ).fetchone()
    return None if row is None else Record(*row)


def _snapshot(db, scope, rid):
    row = db.execute(
        f"SELECT packed FROM snapshots WHERE {_SCOPE} AND release_id=?", (*scope, rid)
    ).fetchone()
    if not row:
        raise ContractError(
            "no bindings for this release: adopt the verified original map first"
        )
    return row[0]


def _save(db, scope, rid, packed):
    db.execute(
        "INSERT INTO snapshots VALUES (?,?,?,?,?) ON CONFLICT DO NOTHING",
        (*scope, rid, packed),
    )
    if _snapshot(db, scope, rid) != packed:
        raise ContractError("conflicting immutable release bindings")


class Journal:
    """A trusted local SQLite file. Use a separate namespace for each database."""

    def __init__(self, path, *, namespace: str, create=True):
        self.namespace = _text(namespace, "namespace")
        self.path = Path(path).absolute()
        if str(path) == ":memory:" or self.path.is_symlink():
            raise ContractError("use a dedicated persistent journal file")
        if create:
            try:
                fd = os.open(self.path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
            except FileExistsError:
                if not self.path.is_file():
                    raise ContractError("journal path must be a regular file") from None
            else:
                os.close(fd)
        elif not self.path.is_file():
            raise ContractError("expected an existing private journal")
        with self._transaction(write=create) as db:
            app = db.execute("PRAGMA application_id").fetchone()[0]
            version = db.execute("PRAGMA user_version").fetchone()[0]
            if (
                create
                and (app, version) == (0, 0)
                and not db.execute("SELECT 1 FROM sqlite_master LIMIT 1").fetchone()
            ):
                for statement in _SCHEMA:
                    db.execute(statement)
            elif (app, version) != (_APP_ID, 1):
                raise ContractError("unknown journal format")

    @contextmanager
    def _transaction(self, *, write=False):
        # Never create a fresh, empty journal if a live file disappears.
        try:
            with closing(
                sqlite3.connect(
                    self.path.as_uri() + "?mode=rw", uri=True, isolation_level=None
                )
            ) as db:
                db.execute("PRAGMA synchronous=FULL")
                db.execute("BEGIN IMMEDIATE" if write else "BEGIN")
                yield db
                db.commit()
        except sqlite3.Error as error:
            raise ContractError(
                "journal unavailable or conflicting operation"
            ) from error

    def backup(self, target):
        """Install a complete SQLite snapshot at a fresh name on the same local volume."""
        target = Path(target).absolute()
        if target.exists() or target.is_symlink():
            raise FileExistsError(target)
        with TemporaryDirectory(dir=target.parent) as temp:
            path = Path(temp) / "copy.db"
            path.touch(mode=0o600, exist_ok=False)
            with self._transaction() as db, closing(sqlite3.connect(path)) as copy:
                copy.execute("PRAGMA synchronous=FULL")
                db.backup(copy)
                if copy.execute("PRAGMA quick_check").fetchall() != [("ok",)]:
                    raise ContractError("journal backup failed integrity check")
            os.link(path, target)

    def _scope(self, org, channel):
        return self.namespace, _id(org), _text(channel, "channel")

    def get(self, org, channel, key):
        with self._transaction() as db:
            return _read(db, self._scope(org, channel), _text(key, "operation key"))

    def pending(self, org, channel):
        with self._transaction() as db:
            return _read(db, self._scope(org, channel))

    def bindings(self, org, channel, release_id):
        with self._transaction() as db:
            packed = _snapshot(db, self._scope(org, channel), _id(release_id))
        return _compact(parse_json(packed))

    def adopt(self, org, channel, release_id, bindings):
        """Import an existing map after verifying it against the original exact release."""
        scope = self._scope(org, channel)
        rid = _id(release_id)
        packed = _pack(bindings)
        with self._transaction(write=True) as db:
            pending = _read(db, scope)
            if pending and pending.release_id == rid:
                raise ContractError("complete the pending release before adoption")
            _save(db, scope, rid, packed)

    def begin(self, org, channel, key, *, fingerprint, base, context=""):
        scope = self._scope(org, channel)
        key = _text(key, "operation key")
        fingerprint = _text(fingerprint, "fingerprint")
        if not isinstance(context, str) or "\x00" in context:
            raise ContractError("context must be a string")
        base = None if base is None else _id(base)
        with self._transaction(write=True) as db:
            current = _read(db, scope, key)
            if current:
                if (
                    current.fingerprint != fingerprint
                    or current.base != base
                    or current.context != context
                ):
                    raise ContractError(
                        "operation key conflicts with original request or base"
                    )
                return current
            if _read(db, scope):
                raise ContractError("another operation is pending for this channel")
            packed = "{}" if base is None else _snapshot(db, scope, base)
            db.execute(
                "INSERT INTO deliveries VALUES (?,?,?,?,?,?,?,'started',NULL,?)",
                (*scope, key, fingerprint, context, base, packed),
            )
            return _read(db, scope, key)

    def _replace_candidate(self, record, reservation, release_key):
        """Keep the original request, map and all abandoned candidate references."""
        if record.namespace != self.namespace or record.phase not in {
            "draft",
            "validated",
        }:
            raise ContractError("expected an unfinished publication")
        context = parse_json(record.context)
        history = context.setdefault("replaced", [])
        history.append(
            {
                "release_id": record.release_id,
                "phase": record.phase,
                "release_key": context.get("release_key", record.key),
            }
        )
        context.update(
            reservation=_id(reservation), release_key=_text(release_key, "release key")
        )
        with self._transaction(write=True) as db:
            if _read(db, record._scope, record.key) != record:
                raise ContractError("stale journal record: reread the operation")
            db.execute(
                f"UPDATE deliveries SET phase='finished',release_id=NULL,context=? WHERE {_SCOPE} AND operation=?",
                (json.dumps(context), *record._scope, record.key),
            )
            return _read(db, record._scope, record.key)

    def advance(self, record: Record, phase: str, *, bindings=None, release_id=None):
        """Compare and advance exactly one phase, or acknowledge the identical transition."""
        if not isinstance(record, Record) or record.namespace != self.namespace:
            raise ContractError("record from another journal namespace")
        target = record._next(phase, bindings, release_id)
        with self._transaction(write=True) as db:
            current = _read(db, record._scope, record.key)
            if current == target:
                return current
            if current != record:
                raise ContractError("stale journal record: reread the operation")
            if (
                phase == "draft"
                and db.execute(
                    f"SELECT 1 FROM snapshots WHERE {_SCOPE} AND release_id=?",
                    (*record._scope, target.release_id),
                ).fetchone()
            ):
                raise ContractError("release already has immutable bindings")
            if phase == "active":
                _save(db, record._scope, target.release_id, target._packed)
            db.execute(
                f"UPDATE deliveries SET phase=?, release_id=?, packed=? WHERE {_SCOPE} AND operation=?",
                (phase, target.release_id, target._packed, *record._scope, record.key),
            )
            return target
