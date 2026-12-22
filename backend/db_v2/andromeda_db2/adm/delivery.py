"""Transactional receiver for aggregate envelopes, separate from the ADM writer."""

import json
from collections import defaultdict, deque
from graphlib import CycleError, TopologicalSorter
from hashlib import sha256

from .messages import validate_event


def _canonical(row):
    return json.dumps(row, sort_keys=True, separators=(",", ":"), allow_nan=False)


def _digest(body):
    return sha256(body.encode()).hexdigest()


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
        digest = _digest(_canonical(item))
        if manifest[owner].setdefault(code, digest) != digest:
            raise ValueError("key_conflict")
    if len(batches) != 1:
        raise ValueError("invalid_group")
    return dict(manifest)


def _scope(part):
    return part["event"]["university"], part["campaign"], part["stream"]


def _coordinates(part):
    _, campaign, stream = _scope(part)
    return (
        isinstance(campaign, str)
        and bool(campaign)
        and isinstance(stream, str)
        and bool(stream)
        and type(part["sequence"]) is int
        and 1 <= part["sequence"] < 2**63
    )


def _conflicts(batches, disputed):
    """Find conflicts in trusted evidence, including incomplete and confirmed groups."""
    codes = defaultdict(list)
    positions = defaultdict(list)
    successors = defaultdict(list)
    events = defaultdict(list)
    dependencies = {batch: set() for batch in batches}
    invalid = set()
    for batch, parts in batches.items():
        scopes = set()
        for part in parts:
            if not _coordinates(part):
                invalid.add(batch)
                continue
            scope = _scope(part)
            event = part["event"]
            code, parent = event["release_code"], event["predecessor"]
            seq = part["sequence"]
            codes[(scope[0], code)].append(batch)
            events[(scope, code)].append((seq, batch))
            positions[(scope, seq)].append(batch)
            successors[(scope, parent)].append((seq, batch))
            if scope in scopes or (seq == 1) != (parent == "root"):
                invalid.add(batch)
            scopes.add(scope)

    for (scope, parent), children in successors.items():
        if parent == "root":
            continue
        parents = events[(scope, parent)]
        for seq, batch in children:
            dependencies[batch].update(prior_batch for _, prior_batch in parents)
            if parents and any(prior_seq != seq - 1 for prior_seq, _ in parents):
                invalid.add(batch)

    # Nodes that remain after removing the acyclic prefix belong to a cycle
    # or depend on one. Missing predecessor codes do not create graph edges.
    sorter = TopologicalSorter(dependencies)
    try:
        sorter.prepare()
    except CycleError:
        pass
    remaining = set(dependencies)
    while sorter.is_active():
        ready = sorter.get_ready()
        remaining.difference_update(ready)
        sorter.done(*ready)
    for batch in remaining:
        disputed.setdefault(batch, "causal_cycle")
    claims_by_parent = (
        [batch for _, batch in claims] for claims in successors.values()
    )
    for groups, reason in (
        (codes.values(), "key_conflict"),
        (positions.values(), "fork"),
        (claims_by_parent, "fork"),
    ):
        for claims in groups:
            if len(claims) > 1:
                for batch in claims:
                    disputed.setdefault(batch, reason)
    for batch in invalid:
        disputed.setdefault(batch, "invalid_chain")

    dependents = defaultdict(set)
    for batch, parents in dependencies.items():
        for parent in parents:
            dependents[parent].add(batch)
    todo = deque(disputed)
    while todo:
        for batch in dependents[todo.popleft()]:
            if batch not in disputed:
                disputed[batch] = "disputed_predecessor"
                todo.append(batch)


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
        self._begin()
        try:
            self._create_tables()
            self._reconcile()
            db.execute("COMMIT")
        except BaseException:
            db.execute("ROLLBACK")
            raise

    def _begin(self):
        if self.db.in_transaction:
            raise ValueError("requires_idle_connection")
        self.db.execute("BEGIN IMMEDIATE")

    def _create_tables(self):
        db = self.db
        columns = db.execute("PRAGMA table_info(part)").fetchall()
        legacy = columns and not any(row[1] == "body" and row[5] for row in columns)
        if legacy:
            db.execute("ALTER TABLE part RENAME TO legacy_part")
        db.execute("""CREATE TABLE IF NOT EXISTS part(
            recipient TEXT,owner TEXT,code TEXT,batch TEXT,body TEXT NOT NULL,
            PRIMARY KEY(recipient,batch,owner,code,body))""")
        if legacy:
            db.execute(
                "INSERT INTO part SELECT recipient,owner,code,batch,body FROM legacy_part"
            )
            db.execute("DROP TABLE legacy_part")
        db.execute("""CREATE TABLE IF NOT EXISTS received(
            recipient TEXT,batch TEXT,manifest TEXT NOT NULL,
            PRIMARY KEY(recipient,batch))""")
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

    def head(self, owner, campaign, stream):
        """Return synchronization status and the last undisputed position, if any."""
        owner, campaign, stream = map(str, (owner, campaign, stream))
        self._check({owner: None})
        rows = self.db.execute(
            """SELECT h.seq,h.code,h.seats,p.batch,q.reason,r.batch,
                      CASE WHEN p.code=h.code AND q.reason IS NULL THEN r.manifest END
               FROM (SELECT ? AS recipient, ? AS owner, ? AS campaign, ? AS stream) s
               LEFT JOIN current_head h USING(recipient,owner,campaign,stream)
               LEFT JOIN part p ON p.recipient=s.recipient AND p.owner=s.owner
                 AND json_extract(p.body,'$.campaign')=s.campaign
                 AND json_extract(p.body,'$.stream')=s.stream
               LEFT JOIN quarantine q ON q.recipient=p.recipient AND q.batch=p.batch
                 AND q.reason!='invalid_envelope'
               LEFT JOIN processed r ON r.recipient=p.recipient AND r.batch=p.batch""",
            (self.recipient, owner, campaign, stream),
        ).fetchall()
        owners = {owner: None}
        for *_, head_manifest in rows:
            if head_manifest is not None:
                owners.update(json.loads(head_manifest))
        self._check(owners)
        seq, code, seats = rows[0][:3]
        position = (
            None if seq is None else {"sequence": seq, "code": code, "seats": seats}
        )
        if any(reason for _, _, _, _, reason, _, _ in rows):
            status = "reconciliation_required"
        elif any(batch and applied is None for _, _, _, batch, _, applied, _ in rows):
            status = "pending"
        else:
            status = "ready" if position else "unknown"
        return {"status": status, "head": position}

    def accept(self, batch, manifest, rows):
        self._check(manifest)
        if not isinstance(batch, str) or not batch:
            raise ValueError("invalid_batch")
        prepared = _canonical(manifest)
        self._begin()
        try:
            status = self._accept(batch, manifest, prepared, rows)
            self._check(manifest)
            self.db.execute("COMMIT")
            return status
        except BaseException:
            self.db.execute("ROLLBACK")
            raise

    def _accept(self, batch, manifest, prepared, rows):
        db = self.db
        key = (self.recipient, batch)
        known = db.execute(
            "SELECT manifest FROM processed WHERE recipient=? AND batch=?", key
        ).fetchone()
        received = db.execute(
            "SELECT manifest FROM received WHERE recipient=? AND batch=?", key
        ).fetchone()
        try:
            records = self._records(batch, manifest, rows)
        except (KeyError, ValueError, TypeError):
            if not (known or received):
                db.execute(
                    "INSERT OR IGNORE INTO quarantine VALUES (?,?,'invalid_envelope')",
                    key,
                )
            return "quarantine"

        prior = received or known
        legacy_parts = (
            db.execute(
                "SELECT owner,code,body FROM part WHERE recipient=? AND batch=?", key
            )
            if prior is None
            else ()
        )
        if (prior and prior[0] != prepared) or any(
            manifest.get(owner, {}).get(code) != _digest(body)
            for owner, code, body in legacy_parts
        ):
            self._quarantine(batch, "manifest_conflict")
        db.execute("INSERT OR IGNORE INTO received VALUES (?,?,?)", (*key, prepared))
        db.executemany("INSERT OR IGNORE INTO part VALUES (?,?,?,?,?)", records)
        if records:
            db.execute(
                "DELETE FROM quarantine WHERE recipient=? AND batch=? AND reason='invalid_envelope'",
                key,
            )
        batches, disputed = self._reconcile()
        if (
            batch in disputed
            or db.execute(
                "SELECT 1 FROM quarantine WHERE recipient=? AND batch=?",
                key,
            ).fetchone()
        ):
            return "quarantine"
        if known:
            return "duplicate"
        return self._apply(batch, manifest, prepared, batches.get(batch, ()))

    def _records(self, batch, manifest, rows):
        if any(
            not events or not isinstance(events, dict) for events in manifest.values()
        ):
            raise ValueError("invalid_manifest")
        records = []
        for part in rows:
            event = part["event"]
            validate_event(event)
            owner, code = event["university"], event["release_code"]
            stored = _canonical(part)
            if (
                part["batch"] != batch
                or type(part["parts"]) is not int
                or part["parts"] != len(manifest)
                or not _coordinates(part)
                or manifest.get(owner, {}).get(code) != _digest(stored)
                or set(part["manifest"]) != set(manifest[owner])
                or part["manifest"][code] != event["checksum"]
            ):
                raise ValueError("part_mismatch")
            records.append((self.recipient, owner, code, batch, stored))
        return records

    def _quarantine(self, batch, reason):
        self.db.execute(
            """INSERT INTO quarantine VALUES (?,?,?)
               ON CONFLICT(recipient,batch) DO UPDATE SET reason=excluded.reason""",
            (self.recipient, batch, reason),
        )

    def _reconcile(self):
        db, recipient = self.db, self.recipient
        batches = defaultdict(list)
        for batch, body in db.execute(
            "SELECT batch,body FROM part WHERE recipient=?", (recipient,)
        ):
            batches[batch].append(json.loads(body))
        previous = dict(
            db.execute(
                "SELECT batch,reason FROM quarantine WHERE recipient=? AND reason!='invalid_envelope'",
                (recipient,),
            )
        )
        disputed = {
            batch: reason
            for batch, reason in previous.items()
            if reason == "manifest_conflict"
        }
        _conflicts(batches, disputed)
        for batch, reason in disputed.items():
            if previous.get(batch) != reason:
                self._quarantine(batch, reason)
        applied = {
            batch
            for (batch,) in db.execute(
                "SELECT batch FROM processed WHERE recipient=?", (recipient,)
            )
        }
        if disputed.keys() & applied:
            # Keep immutable receipts and bodies. Rebuild only the current projection.
            latest = {}
            for batch in applied - disputed.keys():
                for part in batches[batch]:
                    scope = _scope(part)
                    seq = part["sequence"]
                    event = part["event"]
                    if scope not in latest or seq > latest[scope][0]:
                        latest[scope] = (seq, event["release_code"], event["seats"])
            db.execute("DELETE FROM current_head WHERE recipient=?", (recipient,))
            db.executemany(
                "INSERT INTO current_head VALUES(?,?,?,?,?,?,?)",
                ((recipient, *scope, *row) for scope, row in latest.items()),
            )
        return batches, disputed

    def _apply(self, batch, manifest, prepared, parts):
        actual = defaultdict(dict)
        assignments = {}
        for part in parts:
            event = part["event"]
            owner, campaign, stream = _scope(part)
            code = event["release_code"]
            actual[owner][code] = _digest(_canonical(part))
            key = (self.recipient, owner, campaign, stream)
            previous = self.db.execute(
                """SELECT seq,code FROM current_head
                   WHERE recipient=? AND owner=? AND campaign=? AND stream=?""",
                key,
            ).fetchone()
            last, parent = previous or (0, "root")
            if part["sequence"] != last + 1 or event["predecessor"] != parent:
                return "pending"
            assignments[key] = (part["sequence"], code, event["seats"])
        if actual != manifest:
            return "pending"
        self.db.executemany(
            "INSERT OR REPLACE INTO current_head VALUES(?,?,?,?,?,?,?)",
            ((*key, *row) for key, row in assignments.items()),
        )
        self.db.execute(
            "INSERT INTO processed VALUES(?,?,?)", (self.recipient, batch, prepared)
        )
        return "applied"
