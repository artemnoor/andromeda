"""Transactional receiver for aggregate envelopes, separate from the ADM writer."""

import json
import re
from collections import defaultdict, deque
from graphlib import CycleError, TopologicalSorter
from hashlib import sha256
from uuid import UUID

from .messages import validate_event

LEGACY_ENVELOPE = "invalid_envelope"
UNTRUSTED_ENVELOPE = "untrusted_envelope"
ENVELOPE_ERRORS = (LEGACY_ENVELOPE, UNTRUSTED_ENVELOPE)
_CODE = re.compile(r"[A-Za-z0-9._-]{1,80}")
_DIGEST = re.compile(r"[a-f0-9]{64}")


def _valid_manifest(manifest):
    if not isinstance(manifest, dict) or not manifest:
        return False
    for owner, claims in manifest.items():
        try:
            identity = UUID(owner)
        except (ValueError, AttributeError, TypeError):
            return False
        if not identity.int or owner != str(identity):
            return False
        if not isinstance(claims, dict) or not claims:
            return False
        for code, digest in claims.items():
            if (
                not isinstance(code, str)
                or code == "root"
                or not _CODE.fullmatch(code)
                or not isinstance(digest, str)
                or not _DIGEST.fullmatch(digest)
            ):
                return False
    return True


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


def _valid_coordinates(part):
    _, campaign, stream = _scope(part)
    return (
        isinstance(campaign, str)
        and bool(campaign)
        and isinstance(stream, str)
        and bool(stream)
        and type(part["sequence"]) is int
        and 1 <= part["sequence"] < 2**63
    )


def _delivery_order(batches, manifests, disputed):
    """Find conflicts in trusted evidence, including incomplete and confirmed groups."""
    codes = defaultdict(set)
    positions = defaultdict(list)
    successors = defaultdict(list)
    events = defaultdict(list)
    dependencies = {batch: set() for batch in batches.keys() | manifests.keys()}
    invalid = set()
    ambiguous_parents = set()
    for batch, versions in manifests.items():
        if len(versions) > 1:
            disputed[batch] = "manifest_conflict"
        for manifest in versions.values():
            for owner, claims in manifest.items():
                for code in claims:
                    codes[(owner, code)].add(batch)
    for batch, parts in batches.items():
        scopes = set()
        for part in parts:
            if not _valid_coordinates(part):
                invalid.add(batch)
                continue
            scope = _scope(part)
            event = part["event"]
            code, parent = event["release_code"], event["predecessor"]
            seq = part["sequence"]
            codes[(scope[0], code)].add(batch)
            events[(scope, code)].append((seq, batch))
            positions[(scope, seq)].append(batch)
            successors[(scope, parent)].append((seq, batch))
            if (
                scope in scopes
                or (seq == 1) != (parent == "root")
                or event["seats"] >= 2**63
            ):
                invalid.add(batch)
            scopes.add(scope)

    actual_codes = {(scope[0], code) for scope, code in events}
    for (scope, parent), children in successors.items():
        if parent == "root":
            continue
        parents = events.get((scope, parent), ())
        owner_code = (scope[0], parent)
        claims = codes.get(owner_code, ())
        for seq, batch in children:
            if parents:
                dependencies[batch].update(prior_batch for _, prior_batch in parents)
                if any(prior_seq != seq - 1 for prior_seq, _ in parents):
                    invalid.add(batch)
            elif owner_code in actual_codes or (scope, seq - 1) in positions:
                invalid.add(batch)
            elif len(claims) == 1:
                # The verified index fixes the batch that must deliver this code.
                # Scope and position are still checked when its body arrives.
                dependencies[batch].update(claims)
            elif claims:
                ambiguous_parents.add(batch)

    # Nodes that remain after removing the acyclic prefix belong to a cycle
    # or depend on one. Missing predecessor codes do not create graph edges.
    sorter = TopologicalSorter(dependencies)
    try:
        sorter.prepare()
    except CycleError:
        pass
    order = []
    remaining = set(dependencies)
    while sorter.is_active():
        ready = sorter.get_ready()
        order.extend(ready)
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
    for batch in ambiguous_parents:
        disputed.setdefault(batch, "disputed_predecessor")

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
    return order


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
        # A current inbox supports head reads on an existing read transaction
        # or on a read-only connection. Only setup and upgrade need a writer.
        if db.execute(
            "SELECT 1 FROM sqlite_master WHERE type='table' AND name='adm_inbox_schema'"
        ).fetchone():
            return
        self._begin()
        try:
            self._create_tables()
            recipients = db.execute(
                """SELECT recipient FROM part
                   UNION SELECT recipient FROM received
                   UNION SELECT recipient FROM processed"""
            ).fetchall()
            for (stored_recipient,) in recipients:
                self._reconcile(stored_recipient)
            db.execute(
                "CREATE TABLE IF NOT EXISTS adm_inbox_schema(version INTEGER PRIMARY KEY)"
            )
            db.execute("INSERT OR IGNORE INTO adm_inbox_schema VALUES (1)")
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
            PRIMARY KEY(recipient,batch,manifest))""")
        db.execute("""CREATE TABLE IF NOT EXISTS processed(
            recipient TEXT,batch TEXT,manifest TEXT NOT NULL,
            reported INTEGER NOT NULL DEFAULT 1,
            PRIMARY KEY(recipient,batch))""")
        if not any(
            row[1] == "reported" for row in db.execute("PRAGMA table_info(processed)")
        ):
            db.execute(
                "ALTER TABLE processed ADD COLUMN reported INTEGER NOT NULL DEFAULT 1"
            )
        db.execute("""CREATE TABLE IF NOT EXISTS current_head(
            recipient TEXT,owner TEXT,campaign TEXT,stream TEXT,seq INTEGER,code TEXT,seats INTEGER,
            PRIMARY KEY(recipient,owner,campaign,stream))""")
        db.execute("""CREATE TABLE IF NOT EXISTS quarantine(
            recipient TEXT,batch TEXT,reason TEXT,PRIMARY KEY(recipient,batch))""")
        db.execute("""CREATE TABLE IF NOT EXISTS legacy_dispute(
            recipient TEXT,batch TEXT,PRIMARY KEY(recipient,batch))""")
        db.execute(
            """INSERT OR IGNORE INTO legacy_dispute
            SELECT recipient,batch FROM quarantine WHERE reason=?""",
            (LEGACY_ENVELOPE,),
        )

    def _check(self, manifest):
        if not manifest or self.authorize(self.recipient, set(manifest)) is not True:
            raise PermissionError("denied")

    def head(self, owner, campaign, stream):
        """Return synchronization status and the last undisputed position, if any."""
        owner, campaign, stream = map(str, (owner, campaign, stream))
        self._check({owner: None})
        rows = self.db.execute(
            """SELECT h.seq,h.code,h.seats,p.batch,q.reason,r.batch,
                      CASE WHEN r.batch IS NULL OR q.reason IS NOT NULL OR p.code=h.code
                           THEN m.manifest END,
                      CASE WHEN q.reason IS NOT NULL OR p.code=h.code THEN r.manifest END,
                      CASE WHEN r.batch IS NULL THEN json_extract(p.body,'$.parts') END,
                      EXISTS (SELECT 1 FROM legacy_dispute old
                              WHERE old.recipient=s.recipient)
               FROM (SELECT ? AS recipient, ? AS owner, ? AS campaign, ? AS stream) s
               LEFT JOIN current_head h USING(recipient,owner,campaign,stream)
               LEFT JOIN part p ON p.recipient=s.recipient AND p.owner=s.owner
                 AND json_extract(p.body,'$.campaign')=s.campaign
                 AND json_extract(p.body,'$.stream')=s.stream
               LEFT JOIN quarantine q ON q.recipient=p.recipient AND q.batch=p.batch
                 AND q.reason NOT IN (?,?)
               LEFT JOIN processed r ON r.recipient=p.recipient AND r.batch=p.batch
               LEFT JOIN received m ON m.recipient=p.recipient AND m.batch=p.batch""",
            (self.recipient, owner, campaign, stream, *ENVELOPE_ERRORS),
        ).fetchall()
        owners = {owner: None}
        for *_, incoming, processed, part_count, legacy_dispute in rows:
            for manifest in (incoming, processed):
                if manifest is not None:
                    owners.update(json.loads(manifest))
            if incoming is None and processed is None and part_count and part_count > 1:
                raise PermissionError("unverified_legacy_manifest")
        self._check(owners)
        if legacy_dispute:
            return {"status": "reconciliation_required", "head": None}
        seq, code, seats = rows[0][:3]
        position = (
            None if seq is None else {"sequence": seq, "code": code, "seats": seats}
        )
        if any(row[4] for row in rows):
            status = "reconciliation_required"
        elif any(row[3] and row[5] is None for row in rows):
            status = "pending"
        else:
            status = "ready" if position else "unknown"
        return {"status": status, "head": position}

    def accept(self, batch, manifest, rows):
        self._check(manifest)
        if not isinstance(batch, str) or not batch:
            raise ValueError("invalid_batch")
        # Authorization identifies the caller's scope. The caller must supply
        # an independently verified index; shape alone proves no provenance.
        if not _valid_manifest(manifest):
            return "quarantine"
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
            "SELECT manifest,reported FROM processed WHERE recipient=? AND batch=?", key
        ).fetchone()
        received = db.execute(
            "SELECT manifest FROM received WHERE recipient=? AND batch=?", key
        ).fetchone()
        records, bad_body = self._records(batch, manifest, rows)

        if known and known[1] and known[0] == prepared and not records:
            return "quarantine" if bad_body or self._quarantined(batch) else "duplicate"
        prior = received or known
        legacy_parts = (
            db.execute(
                "SELECT owner,code,body FROM part WHERE recipient=? AND batch=?", key
            )
            if prior is None
            else ()
        )
        if any(
            manifest.get(owner, {}).get(code) != _digest(body)
            for owner, code, body in legacy_parts
        ):
            self._quarantine(batch, "manifest_conflict")
        db.execute("INSERT OR IGNORE INTO received VALUES (?,?,?)", (*key, prepared))
        db.executemany("INSERT OR IGNORE INTO part VALUES (?,?,?,?,?)", records)
        if records:
            db.execute(
                "DELETE FROM quarantine WHERE recipient=? AND batch=? AND reason=?",
                (*key, UNTRUSTED_ENVELOPE),
            )
        if db.execute(
            "SELECT 1 FROM legacy_dispute WHERE recipient=? AND batch=?", key
        ).fetchone():
            available = {
                (owner, code, _digest(body))
                for owner, code, body in db.execute(
                    "SELECT owner,code,body FROM part WHERE recipient=? AND batch=?",
                    key,
                )
            }
            if all(
                (owner, code, digest) in available
                for owner, claims in manifest.items()
                for code, digest in claims.items()
            ):
                db.execute(
                    "DELETE FROM legacy_dispute WHERE recipient=? AND batch=?", key
                )
                db.execute(
                    "DELETE FROM quarantine WHERE recipient=? AND batch=? AND reason=?",
                    (*key, LEGACY_ENVELOPE),
                )
        batches, manifests, disputed, order, applied = self._reconcile(self.recipient)
        rejected = {
            name
            for (name,) in db.execute(
                """SELECT batch FROM quarantine WHERE recipient=?
                   AND reason IN (?,?)""",
                (self.recipient, *ENVELOPE_ERRORS),
            )
        }
        for ready in order:
            versions = manifests.get(ready)
            if (
                ready in disputed
                or ready in rejected
                or ready in applied
                or not versions
            ):
                continue
            text, candidate = next(iter(versions.items()))
            if (
                ready != batch
                and self.authorize(self.recipient, set(candidate)) is not True
            ):
                continue
            if self._apply(ready, candidate, text, batches.get(ready, ())):
                if ready != batch:
                    self._check(candidate)
                applied.add(ready)
        if bad_body or batch in disputed or batch in rejected:
            return "quarantine"
        if batch not in applied:
            return "pending"
        if known and known[1]:
            return "duplicate"
        db.execute("UPDATE processed SET reported=1 WHERE recipient=? AND batch=?", key)
        return "applied"

    def _quarantined(self, batch):
        return (
            self.db.execute(
                "SELECT 1 FROM quarantine WHERE recipient=? AND batch=?",
                (self.recipient, batch),
            ).fetchone()
            is not None
        )

    def _records(self, batch, manifest, rows):
        try:
            parts = iter(rows)
        except TypeError:
            return [], True
        records = []
        bad_body = False
        for part in parts:
            try:
                records.append(self._record(batch, manifest, part))
            except (KeyError, ValueError, TypeError):
                bad_body = True
        return records, bad_body

    def _record(self, batch, manifest, part):
        event = part["event"]
        validate_event(event)
        owner, code = event["university"], event["release_code"]
        stored = _canonical(part)
        if (
            part["batch"] != batch
            or type(part["parts"]) is not int
            or part["parts"] != len(manifest)
            or not _valid_coordinates(part)
            or manifest.get(owner, {}).get(code) != _digest(stored)
            or set(part["manifest"]) != set(manifest[owner])
            or part["manifest"][code] != event["checksum"]
        ):
            raise ValueError("part_mismatch")
        return self.recipient, owner, code, batch, stored

    def _quarantine(self, batch, reason, recipient=None):
        self.db.execute(
            """INSERT INTO quarantine VALUES (?,?,?)
               ON CONFLICT(recipient,batch) DO UPDATE SET reason=excluded.reason""",
            (self.recipient if recipient is None else recipient, batch, reason),
        )

    def _reconcile(self, recipient):
        db = self.db
        batches = defaultdict(list)
        for batch, body in db.execute(
            "SELECT batch,body FROM part WHERE recipient=?", (recipient,)
        ):
            batches[batch].append(json.loads(body))
        manifests = defaultdict(dict)
        for batch, manifest in db.execute(
            """SELECT batch,manifest FROM received WHERE recipient=?
               UNION SELECT batch,manifest FROM processed WHERE recipient=?""",
            (recipient, recipient),
        ):
            manifests[batch][manifest] = json.loads(manifest)
        previous = dict(
            db.execute(
                """SELECT batch,reason FROM quarantine WHERE recipient=?
                   AND reason NOT IN (?,?)""",
                (recipient, *ENVELOPE_ERRORS),
            )
        )
        disputed = {
            batch: reason
            for batch, reason in previous.items()
            if reason == "manifest_conflict"
        }
        order = _delivery_order(batches, manifests, disputed)
        changed = {
            batch for batch, reason in disputed.items() if previous.get(batch) != reason
        }
        for batch in changed:
            self._quarantine(batch, disputed[batch], recipient)
        applied = {
            batch
            for (batch,) in db.execute(
                "SELECT batch FROM processed WHERE recipient=?", (recipient,)
            )
        }
        if changed & applied:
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
        return batches, manifests, disputed, order, applied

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
                return False
            assignments[key] = (part["sequence"], code, event["seats"])
        if actual != manifest:
            return False
        self.db.executemany(
            "INSERT OR REPLACE INTO current_head VALUES(?,?,?,?,?,?,?)",
            ((*key, *row) for key, row in assignments.items()),
        )
        self.db.execute(
            "INSERT INTO processed VALUES(?,?,?,0)", (self.recipient, batch, prepared)
        )
        return True
