"""Transactional receiver for aggregate envelopes, separate from the ADM writer."""

import json
from collections import defaultdict
from hashlib import sha256

from .messages import validate_event


def _canonical(row):
    return json.dumps(row, sort_keys=True, separators=(",", ":"), allow_nan=False)


def delivery_manifest(verified_parts):
    """Create the recipient's trusted index from a separate verified release."""
    manifest = defaultdict(dict)
    batches = set()
    for item in verified_parts:
        event = item["event"]
        validate_event(event)
        batches.add(item["batch"])
        owner = event["university"]
        code = event["release_code"]
        digest = sha256(_canonical(item).encode()).hexdigest()
        if manifest[owner].setdefault(code, digest) != digest:
            raise ValueError("key_conflict")
    if len(batches) != 1:
        raise ValueError("invalid_group")
    return dict(manifest)


class Inbox:
    """One local SQLite database per recipient. Only non-personal aggregates.

    authorize must re-check the receiver's current access for all participants.
    The trusted manifest is supplied by the release verifier, separately from
    the envelopes. Never derive it from a partial delivery.
    """

    def __init__(self, db, recipient, authorize):
        self.db = db
        self.recipient = recipient
        self.authorize = authorize
        if not recipient or not callable(authorize):
            raise ValueError("invalid_recipient")
        with db:
            db.execute("""CREATE TABLE IF NOT EXISTS part(
                recipient TEXT,owner TEXT,code TEXT,batch TEXT,body TEXT NOT NULL,
                PRIMARY KEY(recipient,owner,code))""")
            db.execute("""CREATE TABLE IF NOT EXISTS processed(
                recipient TEXT,batch TEXT,manifest TEXT NOT NULL,
                PRIMARY KEY(recipient,batch))""")
            db.execute("""CREATE TABLE IF NOT EXISTS current_head(
                recipient TEXT,owner TEXT,campaign TEXT,stream TEXT,seq INTEGER,code TEXT,seats INTEGER,
                PRIMARY KEY(recipient,owner,campaign,stream))""")
            db.execute("""CREATE TABLE IF NOT EXISTS quarantine(
                recipient TEXT,batch TEXT,reason TEXT,PRIMARY KEY(recipient,batch))""")

    def _check(self, manifest):
        if not manifest or self.authorize(self.recipient, set(manifest)) is not True:
            raise PermissionError("denied")

    def accept(self, batch, manifest, rows):
        self._check(manifest)
        db = self.db
        recipient = self.recipient
        prepared = _canonical(manifest)
        if db.in_transaction or not batch:
            raise ValueError("requires_idle_connection")
        db.execute("BEGIN IMMEDIATE")
        try:
            if db.execute(
                "SELECT 1 FROM quarantine WHERE recipient=? AND batch=?",
                (recipient, batch),
            ).fetchone():
                raise ValueError("quarantine")
            known = db.execute(
                "SELECT manifest FROM processed WHERE recipient=? AND batch=?",
                (recipient, batch),
            ).fetchone()
            if known and known[0] != prepared:
                raise ValueError("manifest_conflict")
            for part in rows:
                event = part["event"]
                validate_event(event)
                owner = event["university"]
                code = event["release_code"]
                expected = manifest.get(owner, {}).get(code)
                if (
                    part["batch"] != batch
                    or part["parts"] != len(manifest)
                    or expected != sha256(_canonical(part).encode()).hexdigest()
                    or set(part["manifest"]) != set(manifest[owner])
                    or part["manifest"][code] != event["checksum"]
                ):
                    raise ValueError("part_mismatch")
                args = (recipient, owner, code)
                stored = db.execute(
                    "SELECT body FROM part WHERE recipient=? AND owner=? AND code=?",
                    args,
                ).fetchone()
                if stored and stored[0] != _canonical(part):
                    raise ValueError("key_conflict")
                db.execute(
                    "INSERT OR IGNORE INTO part VALUES (?,?,?,?,?)",
                    (*args, batch, _canonical(part)),
                )
            status = "duplicate" if known else self._apply(batch, manifest)
            self._check(manifest)
            db.commit()
            return status
        except (KeyError, ValueError, TypeError):
            db.rollback()
            with db:
                db.execute(
                    "INSERT OR IGNORE INTO quarantine VALUES (?,?,?)",
                    (recipient, batch, "invalid_envelope"),
                )
            return "quarantine"
        except BaseException:
            db.rollback()
            raise

    def _apply(self, batch, manifest):
        rows = self.db.execute(
            "SELECT body FROM part WHERE recipient=? AND batch=?",
            (self.recipient, batch),
        )
        actual = defaultdict(dict)
        assignments = {}
        pending = False
        for (stored,) in rows:
            part = json.loads(stored)
            event = part["event"]
            owner = event["university"]
            actual[owner][event["release_code"]] = sha256(stored.encode()).hexdigest()
            key = (self.recipient, owner, part["campaign"], part["stream"])
            if (
                key in assignments
                or type(part["sequence"]) is not int
                or part["sequence"] < 1
            ):
                raise ValueError("fork")
            previous = self.db.execute(
                """SELECT seq,code FROM current_head
                  WHERE recipient=? AND owner=? AND campaign=? AND stream=?""",
                key,
            ).fetchone()
            last, code = previous or (0, "root")
            if part["sequence"] > last + 1:
                pending = True
            elif part["sequence"] != last + 1 or event["predecessor"] != code:
                raise ValueError("fork")
            assignments[key] = (part["sequence"], event["release_code"], event["seats"])
        if any(not events for events in manifest.values()) or any(
            manifest.get(owner, {}).get(code) != h
            for owner, events in actual.items()
            for code, h in events.items()
        ):
            raise ValueError("manifest_conflict")
        if pending or actual != manifest:
            return "pending"
        for key, row in assignments.items():
            self.db.execute(
                "INSERT OR REPLACE INTO current_head VALUES(?,?,?,?,?,?,?)",
                (*key, *row),
            )
        self.db.execute(
            "INSERT INTO processed VALUES(?,?,?)",
            (self.recipient, batch, _canonical(manifest)),
        )
        return "applied"
