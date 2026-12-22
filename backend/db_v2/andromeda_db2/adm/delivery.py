"""Transactional receiver for aggregate envelopes, separate from the ADM writer."""

import json
import re
from collections import defaultdict, deque
from concurrent.futures import CancelledError
from graphlib import CycleError, TopologicalSorter
from hashlib import sha256
from uuid import UUID

from .messages import validate_event

LEGACY_ENVELOPE = "invalid_envelope"
UNTRUSTED_ENVELOPE = "untrusted_envelope"
ENVELOPE_ERRORS = (LEGACY_ENVELOPE, UNTRUSTED_ENVELOPE)
_ENVELOPE_MARKERS = ",".join("?" for _ in ENVELOPE_ERRORS)
_BODY_ERRORS = (KeyError, ValueError, TypeError, RecursionError)
_SCHEMA_VERSION = 3
_CODE = re.compile(r"[A-Za-z0-9._-]{1,80}")
_DIGEST = re.compile(r"[a-f0-9]{64}")


class PartReadError(Exception):
    """A delivery adapter could not decode or finish reading the part stream."""


# Existing iterable adapters can report the data errors handled by dev9.
_STREAM_ERRORS = (PartReadError, EOFError, OSError, ValueError, RecursionError)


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


def _cyclic_batches(dependencies, remaining):
    """Find strongly connected components in the residual graph, without recursion."""
    finish = []
    seen = set()
    reverse = defaultdict(set)
    graph = {node: dependencies[node] & remaining for node in remaining}
    for node, parents in graph.items():
        for parent in parents:
            reverse[parent].add(node)
    for root, parents in graph.items():
        if root in seen:
            continue
        seen.add(root)
        stack = [(root, iter(parents))]
        while stack:
            node, parents = stack[-1]
            parent = next(parents, None)
            if parent is None:
                finish.append(node)
                stack.pop()
            elif parent not in seen:
                seen.add(parent)
                stack.append((parent, iter(graph[parent])))

    while finish:
        root = finish.pop()
        if root not in seen:
            continue
        component = [root]
        seen.remove(root)
        for node in component:
            others = reverse[node] & seen
            seen.difference_update(others)
            component.extend(others)
        if len(component) > 1 or root in graph[root]:
            yield from component


def _literal_stream_cycles(batches, events, blocked):
    """Keep explicit cycles of event codes even when their sequences disagree."""
    graph = {}
    owners = {}
    for batch, parts in batches.items():
        if batch in blocked:
            continue
        for part in parts:
            if not _valid_coordinates(part):
                continue
            scope = _scope(part)
            code, parent = (
                part["event"][key] for key in ("release_code", "predecessor")
            )
            node = (scope, code)
            if len(events[node]) == 1:
                owners[node] = batch
                graph[node] = {(scope, parent)}
    return {owners[node] for node in _cyclic_batches(graph, set(graph))}


def _incompatible_prerequisites(requirements, dependencies, blocked):
    """Find groups whose prerequisites impose incompatible coordinates."""
    competing = [
        choices.values() for choices in requirements.values() if len(choices) > 1
    ]
    if not competing:
        return set()
    followers = defaultdict(set)
    for batch, parents in dependencies.items():
        if batch not in blocked:
            for parent in parents - blocked:
                followers[parent].add(batch)
    invalid = set()
    for alternatives in competing:
        seen = set()
        for batches in alternatives:
            reached = batches - blocked
            todo = list(reached)
            while todo:
                new = followers[todo.pop()] - reached
                reached.update(new)
                todo.extend(new)
            invalid.update(seen & reached)
            seen.update(reached)
    return invalid


def _delivery_order(batches, manifests, disputed):
    """Find conflicts in trusted evidence, including incomplete and confirmed groups."""
    codes = defaultdict(set)
    positions = defaultdict(list)
    successors = defaultdict(list)
    events = defaultdict(list)
    dependencies = {batch: set() for batch in batches.keys() | manifests.keys()}
    invalid = set()
    ambiguous_parents = set()
    occupied_scopes = {}
    incompatible_demands = set()
    unresolved = defaultdict(lambda: defaultdict(set))
    wrong_sequence = False
    for batch, versions in manifests.items():
        if len(versions) > 1:
            disputed[batch] = "manifest_conflict"
        for manifest in versions.values():
            for owner, claims in manifest.items():
                for code in claims:
                    codes[(owner, code)].add(batch)
    for batch, parts in batches.items():
        scopes = set()
        required_parents = {}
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
            if parent != "root":
                requirement = (scope, seq - 1)
                if (
                    required_parents.setdefault((scope[0], parent), requirement)
                    != requirement
                ):
                    incompatible_demands.add(batch)
            if (
                scope in scopes
                or (seq == 1) != (parent == "root")
                or event["seats"] >= 2**63
            ):
                invalid.add(batch)
            scopes.add(scope)
        occupied_scopes[batch] = scopes

    equivocations = {
        batch for batch, reason in disputed.items() if reason == "manifest_conflict"
    }
    actual_codes = {(scope[0], code) for scope, code in events}
    for (scope, parent), children in successors.items():
        if parent == "root":
            continue
        parents = events.get((scope, parent), ())
        owner_code = (scope[0], parent)
        claims = codes.get(owner_code, ())
        for seq, batch in children:
            if owner_code not in actual_codes and len(claims) <= 1:
                unresolved[owner_code][(scope, seq - 1)].add(batch)
            if len(claims) > 1:
                ambiguous_parents.add(batch)
            elif parents:
                for prior_seq, prior_batch in parents:
                    if prior_seq == seq - 1:
                        dependencies[batch].add(prior_batch)
                    else:
                        wrong_sequence = True
                        invalid.add(batch)
            elif owner_code in actual_codes or (scope, seq - 1) in positions:
                invalid.add(batch)
            elif len(claims) == 1:
                # The verified index fixes the batch that must deliver this code.
                # Scope and position are still checked when its body arrives.
                claimant = next(iter(claims))
                if scope in occupied_scopes.get(claimant, ()):
                    invalid.add(batch)
                else:
                    dependencies[batch].add(claimant)

    # Contradictory manifests prove a blocker without proving a cyclic order.
    blocked_cycles = equivocations | incompatible_demands
    incompatible_demands.update(
        _incompatible_prerequisites(unresolved, dependencies, blocked_cycles)
    )
    blocked_cycles.update(incompatible_demands)
    graph = (
        dependencies
        if not blocked_cycles
        else {
            batch: parents - blocked_cycles if batch not in blocked_cycles else set()
            for batch, parents in dependencies.items()
        }
    )
    sorter = TopologicalSorter(graph)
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
    cycles = set(_cyclic_batches(graph, remaining))
    if wrong_sequence:
        contested = {b for claims in codes.values() if len(claims) > 1 for b in claims}
        cycles.update(
            _literal_stream_cycles(batches, events, contested | blocked_cycles)
        )
    for batch in cycles:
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
    for batch in invalid | incompatible_demands:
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
        if self._schema_current():
            return
        self._begin()
        try:
            if not self._schema_current():
                self._upgrade()
            db.execute("COMMIT")
        except BaseException:
            if db.in_transaction:
                db.execute("ROLLBACK")
            raise

    def _schema_current(self):
        return (
            self.db.execute(
                "SELECT 1 FROM sqlite_master WHERE type='table' AND name='adm_inbox_schema'"
            ).fetchone()
            and self.db.execute(
                "SELECT 1 FROM adm_inbox_schema WHERE version=?", (_SCHEMA_VERSION,)
            ).fetchone()
        )

    def _upgrade(self):
        db = self.db
        self._create_tables()
        affected = self._recheck_stored_attestations()
        recipients = db.execute(
            """SELECT recipient FROM part
               UNION SELECT recipient FROM received
               UNION SELECT recipient FROM processed"""
        ).fetchall()
        for (recipient,) in recipients:
            self._reconcile(recipient, affected.get(recipient, ()))
        db.execute(
            "CREATE TABLE IF NOT EXISTS adm_inbox_schema(version INTEGER PRIMARY KEY)"
        )
        db.execute("INSERT INTO adm_inbox_schema VALUES (?)", (_SCHEMA_VERSION,))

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
            verified INTEGER NOT NULL DEFAULT 1,
            PRIMARY KEY(recipient,batch,owner,code,body))""")
        if legacy:
            db.execute(
                """INSERT INTO part(recipient,owner,code,batch,body)
                   SELECT recipient,owner,code,batch,body FROM legacy_part"""
            )
            db.execute("DROP TABLE legacy_part")
        db.execute("""CREATE TABLE IF NOT EXISTS received(
            recipient TEXT,batch TEXT,manifest TEXT NOT NULL,
            verified INTEGER NOT NULL DEFAULT 1,
            PRIMARY KEY(recipient,batch,manifest))""")
        for table in ("part", "received"):
            if not any(
                row[1] == "verified"
                for row in db.execute(f"PRAGMA table_info({table})")
            ):
                db.execute(
                    f"ALTER TABLE {table} ADD COLUMN verified INTEGER NOT NULL DEFAULT 1"
                )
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

    def _recheck_stored_attestations(self):
        """Retain malformed legacy evidence without using it to prove claims."""
        db = self.db
        affected = defaultdict(set)
        stored = db.execute("SELECT recipient,batch,manifest FROM received").fetchall()
        for recipient, batch, text in stored:
            if not _valid_manifest(json.loads(text)):
                db.execute(
                    "UPDATE received SET verified=0 WHERE recipient=? AND batch=? AND manifest=?",
                    (recipient, batch, text),
                )
                affected[recipient].add(batch)
        for recipient, batches in affected.items():
            for batch in batches:
                key = (recipient, batch)
                attested = defaultdict(set)
                for (text,) in db.execute(
                    """SELECT manifest FROM received WHERE recipient=? AND batch=? AND verified
                       UNION SELECT manifest FROM processed WHERE recipient=? AND batch=?""",
                    (*key, *key),
                ):
                    for owner, claims in json.loads(text).items():
                        for code, digest in claims.items():
                            attested[(owner, code)].add(digest)
                for owner, code, body in db.execute(
                    "SELECT owner,code,body FROM part WHERE recipient=? AND batch=?",
                    key,
                ).fetchall():
                    if _digest(body) not in attested.get((owner, code), ()):
                        db.execute(
                            """UPDATE part SET verified=0 WHERE recipient=? AND batch=?
                               AND owner=? AND code=? AND body=?""",
                            (*key, owner, code, body),
                        )
        return affected

    def _check(self, manifest):
        if not manifest or self.authorize(self.recipient, set(manifest)) is not True:
            raise PermissionError("denied")

    def head(self, owner, campaign, stream):
        """Return synchronization status and the last undisputed position, if any."""
        owner, campaign, stream = map(str, (owner, campaign, stream))
        self._check({owner: None})
        rows = self.db.execute(
            f"""SELECT h.seq,h.code,h.seats,p.batch,q.reason,r.batch,
                      CASE WHEN r.batch IS NULL OR q.reason IS NOT NULL OR p.code=h.code
                           THEN m.manifest END,
                      CASE WHEN q.reason IS NOT NULL OR p.code=h.code THEN r.manifest END,
                      CASE WHEN r.batch IS NULL THEN json_extract(p.body,'$.parts') END,
                      EXISTS (SELECT 1 FROM legacy_dispute old
                              WHERE old.recipient=s.recipient)
               FROM (SELECT ? AS recipient, ? AS owner, ? AS campaign, ? AS stream) s
               LEFT JOIN current_head h USING(recipient,owner,campaign,stream)
               LEFT JOIN part p ON p.recipient=s.recipient AND p.owner=s.owner
                 AND p.verified
                 AND json_extract(p.body,'$.campaign')=s.campaign
                 AND json_extract(p.body,'$.stream')=s.stream
               LEFT JOIN quarantine q ON q.recipient=p.recipient AND q.batch=p.batch
                 AND q.reason NOT IN ({_ENVELOPE_MARKERS})
               LEFT JOIN processed r ON r.recipient=p.recipient AND r.batch=p.batch
               LEFT JOIN received m ON m.recipient=p.recipient AND m.batch=p.batch AND m.verified""",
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
        if self.db.in_transaction:
            raise ValueError("requires_idle_connection")
        prepared = _canonical(manifest)
        manifest = json.loads(prepared)
        records, bad_body, read_error = self._records(batch, manifest, rows)
        if isinstance(read_error, CancelledError):
            raise read_error
        unexpected = read_error is not None and not isinstance(
            read_error, _STREAM_ERRORS
        )

        # Acquire the writer lock only after reading the external source.
        # Independently verified evidence survives input failure. Database and
        # authorization failures still roll back the entire change.
        self._begin()
        try:
            status = self._accept(
                batch, manifest, prepared, records, bad_body, not unexpected
            )
            self._check(manifest)
            self.db.execute("COMMIT")
        except BaseException:
            if self.db.in_transaction:
                self.db.execute("ROLLBACK")
            raise
        if unexpected:
            raise read_error
        return status

    def _accept(self, batch, manifest, prepared, records, bad_body, apply):
        db = self.db
        key = (self.recipient, batch)
        known = db.execute(
            "SELECT manifest,reported FROM processed WHERE recipient=? AND batch=?", key
        ).fetchone()
        received = db.execute(
            "SELECT manifest FROM received WHERE recipient=? AND batch=? AND verified",
            key,
        ).fetchone()

        if known and known[1] and known[0] == prepared and not records:
            return "quarantine" if bad_body or self._quarantined(batch) else "duplicate"
        prior = received or known
        legacy_parts = self._verified_parts(key) if prior is None else ()
        if any(
            manifest.get(owner, {}).get(code) != _digest(body)
            for owner, code, body in legacy_parts
        ):
            self._quarantine(batch, "manifest_conflict")
        db.execute(
            "INSERT OR IGNORE INTO received(recipient,batch,manifest) VALUES (?,?,?)",
            (*key, prepared),
        )
        # A newly verified manifest may authenticate bytes already on disk.
        for owner, code, body in db.execute(
            """SELECT owner,code,body FROM part
               WHERE recipient=? AND batch=? AND NOT verified""",
            key,
        ):
            if manifest.get(owner, {}).get(code) == _digest(body):
                try:
                    records.append(self._record(batch, manifest, json.loads(body)))
                except _BODY_ERRORS:
                    continue
        db.executemany(
            """INSERT INTO part(recipient,owner,code,batch,body) VALUES (?,?,?,?,?)
               ON CONFLICT(recipient,batch,owner,code,body) DO UPDATE SET verified=1
               WHERE NOT part.verified""",
            records,
        )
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
                for owner, code, body in self._verified_parts(key)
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
        if not apply:
            return "quarantine"
        rejected = {
            name
            for (name,) in db.execute(
                f"""SELECT batch FROM quarantine WHERE recipient=?
                   AND reason IN ({_ENVELOPE_MARKERS})""",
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
        records = []
        bad_body = False
        try:
            source = iter(rows)
        except Exception as error:  # noqa: BLE001 - made visible after committing independent evidence
            return records, True, error
        end = object()
        while True:
            try:
                part = next(source, end)
            except Exception as error:  # noqa: BLE001 - same boundary as iter(rows)
                return records, True, error
            if part is end:
                return records, bad_body, None
            try:
                records.append(self._record(batch, manifest, part))
            except _BODY_ERRORS:
                bad_body = True

    def _verified_parts(self, key):
        return self.db.execute(
            "SELECT owner,code,body FROM part WHERE recipient=? AND batch=? AND verified",
            key,
        )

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

    def _reconcile(self, recipient, invalid_legacy_batches=()):
        db = self.db
        batches = defaultdict(list)
        for batch, body in db.execute(
            "SELECT batch,body FROM part WHERE recipient=? AND verified", (recipient,)
        ):
            batches[batch].append(json.loads(body))
        manifests = defaultdict(dict)
        for batch, manifest in db.execute(
            """SELECT batch,manifest FROM received WHERE recipient=? AND verified
               UNION SELECT batch,manifest FROM processed WHERE recipient=?""",
            (recipient, recipient),
        ):
            manifests[batch][manifest] = json.loads(manifest)
        previous = dict(
            db.execute(
                f"""SELECT batch,reason FROM quarantine WHERE recipient=?
                   AND reason NOT IN ({_ENVELOPE_MARKERS})""",
                (recipient, *ENVELOPE_ERRORS),
            )
        )
        disputed = {
            batch: reason
            for batch, reason in previous.items()
            if reason == "manifest_conflict" and batch not in invalid_legacy_batches
        }
        order = _delivery_order(batches, manifests, disputed)
        if invalid_legacy_batches:
            db.executemany(
                "DELETE FROM quarantine WHERE recipient=? AND batch=?",
                ((recipient, batch) for batch in previous.keys() - disputed.keys()),
            )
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
        if invalid_legacy_batches or changed & applied:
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
