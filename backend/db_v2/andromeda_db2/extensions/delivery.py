"""Resumable, role-separated delivery of full-file observations to one channel."""

from __future__ import annotations

from collections.abc import Mapping
from contextlib import contextmanager
from copy import deepcopy
from dataclasses import dataclass, replace
from datetime import date
from hashlib import sha256
from pathlib import Path

from psycopg.errors import UniqueViolation

from andromeda_db2 import operations_publication as pub
from andromeda_db2.intake import claim_run
from andromeda_db2.sources import _delivery_evidence, delivery_inputs

from .batch import Writer
from .bundle import Bundle
from .channel import Role, _idle, _require_day, edit_channel
from .codec import ContractError, parse_json, render_json
from .contract import read_definition
from .fields import nonempty
from .journal import Journal, Record
from .recovery import read_inputs, save_inputs
from .rules import read_rules
from .state import _partners, _uuid, restore_state


def _digest(data):
    return sha256(render_json(data).encode()).hexdigest()


def _additions(keys):
    if keys is None:
        return None
    if (
        not isinstance(keys, (tuple, list, set, frozenset))
        or not all(map(nonempty, keys))
        or len(set(keys)) != len(keys)
    ):
        raise ContractError("additions must list distinct input keys")
    return sorted(keys)


@dataclass(frozen=True, repr=False)
class _Request:
    files: dict
    digest: str
    decisions: dict
    additions: list | None
    partners: dict

    def assign(self, items):
        if self.partners.keys() - {row.key for row in items}:
            raise ContractError("assign partners only to rows in this delivery")
        return [
            replace(row, partners=tuple(self.partners[row.key]))
            if row.key in self.partners
            else row
            for row in items
        ]


class Delivery:
    """One reviewed configuration. Use dedicated sessions against a single database.

    revision identifies the adapter including any extra_check implementation.
    Call deliver again with identical inputs after an interruption, or resume
    without files once the written checkpoint has been persisted.
    """

    def __init__(
        self,
        bundle: Bundle,
        journal: Journal,
        *,
        organization_id,
        channel,
        editor: Role,
        importer: Role,
        reviewer: Role,
        reader: Role,
        rules,
        layout,
        revision,
        policy_key,
        policy_version="1",
        partner_ids=(),
        extra_check=None,
        recovery_dir=None,
    ):
        if not all(map(nonempty, (revision, channel, policy_key, policy_version))):
            raise ContractError(
                "expected channel, adapter revision and publication policy"
            )
        if (
            len({id(role.connection) for role in (editor, importer, reviewer, reader)})
            != 4
        ):
            raise ContractError("use four dedicated role connections")
        self.recovery_dir = (
            None if recovery_dir is None else Path(recovery_dir).absolute()
        )
        self.org = _uuid(organization_id, "organization")
        self.channel = channel
        self.journal = journal
        self.editor, self.importer, self.reviewer, self.reader = (
            editor,
            importer,
            reviewer,
            reader,
        )
        self.bundle = bundle
        self.layout = (
            deepcopy(layout) if isinstance(layout, Mapping) else read_definition(layout)
        )
        self.rules = (
            deepcopy(list(rules))
            if isinstance(rules, (tuple, list))
            else read_rules(rules)
        )
        self.extra_check = extra_check
        self.partner_ids = _partners(partner_ids, self.org)
        self.revision = revision
        self.policy_key = policy_key
        self.policy_version = policy_version

    @classmethod
    def from_project(cls, project, journal, **options):
        """Use reviewed declarations, layout and rules. Never execute project code implicitly."""
        root = Path(project)
        return cls(
            Bundle.load(root / "contracts"),
            journal,
            layout=root / "layout.json",
            rules=root / "rules.json",
            **options,
        )

    def pending(self) -> Record | None:
        return self.journal.pending(self.org, self.channel)

    def _configuration(self):
        return _digest(
            [
                "delivery-v1",
                self.journal.namespace,
                self.org,
                self.channel,
                self.revision,
                self.policy_key,
                self.policy_version,
                sorted(self.partner_ids),
                self.extra_check is not None,
                self.rules,
                self.layout,
                [c.spec() for c in self.bundle.contracts],
            ]
        )

    def _edit(self, base, bindings=None):
        if bindings is None:
            bindings = (
                {}
                if base is None
                else self.journal.bindings(self.org, self.channel, base)
            )
        return edit_channel(
            self.bundle,
            organization_id=self.org,
            channel=self.channel,
            editor=self.editor,
            reader=self.reader,
            rules=self.rules,
            extra_check=self.extra_check,
            partner_ids=self.partner_ids,
            bindings=bindings,
            expected_release_id=base,
        )

    def adopt(self, release_id, bindings):
        """Attach an existing trusted map only after checking the exact active release."""
        rid = _uuid(release_id, "release")
        with self._edit(rid, bindings) as change:
            change.validate_base()
            self.journal.adopt(self.org, self.channel, rid, change.bindings())

    def _request(self, files, decisions, additions, partners, *, preview=False):
        ordered, digest = delivery_inputs(files)
        if preview:
            accepted = {}
        else:
            if not isinstance(decisions, Mapping) or decisions.keys() != ordered.keys():
                raise ContractError("supply one decision per file")
            accepted = {k: _uuid(v, "decision") for k, v in decisions.items()}
        if len({f.name for f in ordered.values()}) != len(ordered):
            raise ContractError("duplicate table filename")
        partners = {} if partners is None else partners
        if not isinstance(partners, Mapping) or not all(map(nonempty, partners)):
            raise ContractError("expected partner assignments by input key")
        assignments = {
            key: sorted(_partners(ids, self.org)) for key, ids in partners.items()
        }
        if not all(assignments.values()):
            raise ContractError("omit a partner assignment to retain ownership")
        return _Request(ordered, digest, accepted, _additions(additions), assignments)

    def _check(self, change, request):
        prior = change.bindings()
        options = {
            "layout": self.layout,
            "partial": bool(prior),
            "prior": prior or None,
        }
        items = request.assign(
            self.bundle._scan(tuple(request.files.values()), preview=True, **options)
        )
        approved = request.additions
        if approved is None:
            approved = [] if prior else [row.key for row in items]
        change.check_batch(items, additions=approved)
        return options, approved, len(items), len(prior)

    def preview(self, files, *, expected_release_id, additions=None, partners=None):
        """Check the overlay under the activation lock, without registering files or decisions."""
        request = self._request(files, None, additions, partners, preview=True)
        with self._edit(expected_release_id) as change:
            _, approved, total, before = self._check(change, request)
            updated = total - len(approved)
            return {
                "added": len(approved),
                "updated": updated,
                "retained": before - updated,
                "total": before + len(approved),
            }

    def deliver(
        self,
        key,
        files,
        *,
        decisions,
        expected_release_id,
        valid_on,
        additions=None,
        partners=None,
    ) -> Record:
        """Publish once. The first complete input introduces all its keys.

        Further additions require explicit approval. The operation key is also
        the release key. Retrying an older success never reactivates that release.
        """
        if not nonempty(key) or type(valid_on) is not date:
            raise ContractError("expected a stable delivery key and business date")
        base = (
            None
            if expected_release_id is None
            else _uuid(expected_release_id, "release")
        )
        request = self._request(files, decisions, additions, partners)
        config = self._configuration()
        fingerprint = _digest(
            [
                config,
                key,
                base,
                valid_on.isoformat(),
                request.digest,
                request.decisions,
                request.additions,
                request.partners,
            ]
        )
        prior = self.journal.get(self.org, self.channel, key)
        if prior is not None:
            if prior.fingerprint != fingerprint:
                raise ContractError("operation key conflicts with the original request")
            if prior.phase != "started":
                return self.resume(key)
        with self._edit(base) as change:
            pending = self.pending()
            if pending and pending.key != key:
                raise ContractError("another delivery is pending for this channel")
            _idle(self.importer)
            _idle(self.reviewer)
            options, approved, _, _ = self._check(change, request)
            if self.recovery_dir is not None and prior is None:
                save_inputs(self.recovery_dir, fingerprint, request)
            reservation = self._reserve(key, fingerprint)
            stored = {
                k: f.store(self.importer.connection, self.importer.token, self.org)
                for k, f in request.files.items()
            }
            context = {
                "reservation": reservation,
                "config": config,
                "day": valid_on.isoformat(),
                "digest": request.digest,
                "artifacts": sorted({v.artifact_id for v in stored.values()}),
                "count": len(stored),
            }
            record = self.journal.begin(
                self.org,
                self.channel,
                key,
                fingerprint=fingerprint,
                base=base,
                context=render_json(context),
            )
            if record.phase != "started":
                raise ContractError(
                    "operation advanced concurrently, retry with fresh state"
                )
            with self._claim(record, context) as run:
                if run.result is not None:
                    raise ContractError(
                        "sealed import without a saved map, restore its journal"
                    )
                evidence = _delivery_evidence(
                    run,
                    self.importer.connection,
                    self.importer.token,
                    stored,
                    request.digest,
                )
                rows = request.assign(
                    self.bundle.read_delivery(
                        request.files,
                        evidence=evidence,
                        decisions=request.decisions,
                        **options,
                    )
                )
                writer = Writer(
                    self.org,
                    run.writer(self.editor.connection, self.editor.token, "edit"),
                    self.editor.token,
                    run.writer(self.importer.connection, self.importer.token, "ingest"),
                    self.importer.token,
                )
                change.write(writer, rows, edition=fingerprint, additions=approved)
                record = self.journal.advance(
                    record, "written", bindings=change.bindings(written=True)
                )
                record = self._finish(record, context, run)
            return self._publish(change, record, valid_on)

    def _reserve(self, key, fingerprint):
        """Claim a unique release key before importing any rows."""
        try:
            return pub.create_release(
                self.editor.connection,
                self.editor.token,
                self.org,
                self.channel,
                key,
                idempotency_key="sdk-create:" + fingerprint,
            )
        except UniqueViolation as error:
            if (
                error.diag.constraint_name
                != "release_scope_org_id_channel_release_key_key"
            ):
                raise
            raise ContractError(
                "release key already used, choose a fresh operation key"
            ) from error

    def _claim(self, record, context):
        return claim_run(
            self.importer.connection,
            self.importer.token,
            self.org,
            "sdk:" + _digest([self.channel, record.key]),
            record.fingerprint,
            context["digest"],
            context["artifacts"],
        )

    def _finish(self, record, context, run):
        result = run.result
        if result is None:
            result = run.finish(
                self.editor.connection,
                self.editor.token,
                "succeeded",
                {"canonical_total": context["count"]},
            )
        if result["status"] != "succeeded":
            raise ContractError("the bound import did not succeed")
        return self.journal.advance(record, "finished")

    def _load(self, key):
        record = (
            self.pending()
            if key is None
            else self.journal.get(self.org, self.channel, key)
        )
        if record is None:
            raise ContractError("no matching delivery in the journal")
        context = parse_json(record.context)
        if self._configuration() != context["config"]:
            raise ContractError(
                "restore the original adapter revision, policy and declarations"
            )
        return record, context

    @contextmanager
    def _continue(self, record, *, activated=False):
        # A concurrent worker may have replaced the candidate or completed a
        # handoff between _load and the channel lock. Recheck before any effects.
        base, bindings = (
            (record.release_id, record.bindings) if activated else (record.base, None)
        )
        with self._edit(base, bindings) as change:
            if self.pending() != record:
                raise ContractError(
                    "the interrupted candidate changed, reload the operation"
                )
            yield change

    def reissue(self, key, *, candidate_id, new_release_key) -> Record:
        """Explicitly replace an interrupted candidate without repeating its sealed import."""
        record, context = self._load(key)
        expected = _uuid(candidate_id, "candidate")
        if not nonempty(new_release_key):
            raise ContractError("choose a new release key")
        history = context.get("replaced", [])
        if (
            history
            and history[-1]["release_id"] == expected
            and context["release_key"] == new_release_key
        ):
            return self.resume(key)
        if record.phase not in {"draft", "validated"} or record.release_id != expected:
            raise ContractError("expected the current interrupted candidate")
        with self._continue(record) as change:
            rid = self._reserve(
                new_release_key,
                _digest(["replacement", record.fingerprint, expected, new_release_key]),
            )
            record = self.journal._replace_candidate(record, rid, new_release_key)
            return self._publish(change, record, date.fromisoformat(context["day"]))

    def resume(self, key=None) -> Record:
        """Resume the pending delivery, including a lost activation acknowledgement."""
        record, context = self._load(key)
        if record.phase == "started":
            if self.recovery_dir is not None:
                inputs = read_inputs(self.recovery_dir, record.fingerprint)
                return self.deliver(
                    record.key,
                    **inputs,
                    expected_release_id=record.base,
                    valid_on=date.fromisoformat(context["day"]),
                )
            raise ContractError(
                "retry deliver with the original captured files and decisions"
            )
        if record.phase == "active":
            release = pub.read_release(
                self.reader.connection, self.reader.token, record.release_id, exact=True
            )
            _require_day(release, date.fromisoformat(context["day"]))
            restore_state(
                self.bundle,
                release,
                record.bindings,
                organization_id=self.org,
                channel=self.channel,
                partner_ids=self.partner_ids,
            )
            return record
        if record.phase == "validated":
            current = pub.read_active_release(
                self.reader.connection,
                self.reader.token,
                self.org,
                self.channel,
                exact=True,
            )
            if current.get("id") == record.release_id:
                with self._continue(record, activated=True) as change:
                    change.validate_base(valid_on=date.fromisoformat(context["day"]))
                    return self.journal.advance(record, "active")
        with self._continue(record) as change:
            if record.phase == "written":
                with self._claim(record, context) as run:
                    record = self._finish(record, context, run)
            return self._publish(change, record, date.fromisoformat(context["day"]))

    def _publish(self, change, record, day):
        editor, reviewer = self.editor, self.reviewer
        _idle(reviewer)
        context = parse_json(record.context)
        key = _digest([record.fingerprint, context["reservation"]])
        release_key = context.get("release_key", record.key)
        if record.phase == "finished":
            # The reservation is already durable. Reapply the same declaration
            # and entries if the draft commit was not acknowledged.
            rid = context["reservation"]
            with editor.connection.transaction():
                pub.declare_coverage(editor.connection, editor.token, rid, valid_on=day)
                pub.add_manifest_entries(
                    editor.connection,
                    editor.token,
                    rid,
                    [
                        (row["kind"], row["version_id"])
                        for row in record.bindings.values()
                    ],
                )
            record = self.journal.advance(record, "draft", release_id=rid)
        if record.phase == "draft":
            rid = record.release_id
            with reviewer.connection.transaction():
                decision = pub.create_decision(
                    reviewer.connection,
                    reviewer.token,
                    self.org,
                    "publish",
                    f"Validate {release_key} under {self.policy_key} v{self.policy_version}",
                    [rid],
                    idempotency_key="sdk-review:" + key,
                )
                validation = pub.validate_release(
                    reviewer.connection,
                    reviewer.token,
                    rid,
                    decision,
                    policy_key=self.policy_key,
                    policy_version=self.policy_version,
                    idempotency_key="sdk-validate:" + key,
                )
                if validation["status"] != "passed":
                    raise ContractError(
                        "release validation failed: " + ", ".join(validation["errors"])
                    )
            record = self.journal.advance(record, "validated")
        if record.phase != "validated":
            raise ContractError("expected a validated candidate")
        change._activate(
            record.release_id,
            record.bindings,
            valid_on=day,
            idempotency_key="sdk-activate:" + key,
        )
        return self.journal.advance(record, "active")
