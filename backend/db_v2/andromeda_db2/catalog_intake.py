"""Bind a normalized, attributed catalogue to the public Academic commands."""

from __future__ import annotations

import hashlib
import json
from urllib.parse import urlsplit
from uuid import NAMESPACE_URL, uuid5

from psycopg.types.json import Jsonb

from .portal import Portal, PortalError


class QuarantinedExtract(PortalError):
    """An invalid batch has a durable receipt but has not created academic rows."""

    def __init__(self, receipt):
        self.receipt = receipt
        super().__init__(422, "quarantined_extract")


def canonical(value):
    return json.dumps(
        value,
        ensure_ascii=False,
        allow_nan=False,
        sort_keys=True,
        separators=(",", ":"),
    )


def _digest(value):
    return hashlib.sha256(canonical(value).encode("utf-8")).hexdigest()


class AcademicBinder:
    """Each call preserves the underlying upstream reference in a curated extract.

    The artifact here represents the operator's extract. It is intentionally not
    the publisher's binary document. Full plans use CurriculumClient separately.
    Sessions need autocommit so the next role can see committed evidence.
    """

    def __init__(self, owner, importer, reviewer, editor, tokens):
        self.owner = owner
        self.importer = importer
        self.reviewer = reviewer
        self.editor = editor
        self.tokens = tokens

    def evidence(self, card):
        o = self.owner
        doc = card["source"]
        token = self.tokens["importer"]
        value = canonical(card)
        digest = _digest(card)
        source = self.importer.execute(
            """SELECT prv.register_source(%s,%s,%s,%s,
            'document_repository','aggregator','unknown',NULL)""",
            (token, o, "rc:catalog:" + o, "Reviewed catalogue extracts"),
        ).fetchone()[0]
        artifact = self.importer.execute(
            """SELECT prv.ingest_artifact(%s,%s,%s,%s,%s,%s::timestamptz,
            'application/json',%s,'stored','catalog-extract')""",
            (
                token,
                o,
                source,
                doc["url"],
                doc["url"],
                doc["observed_at"],
                value.encode("utf-8"),
            ),
        ).fetchone()[0]
        edition = self.importer.execute(
            """SELECT prv.register_document_edition(%s,%s,%s,
            'source',%s,%s,'catalog-extract',%s,NULL,'ru',%s,NULL)""",
            (
                token,
                o,
                artifact,
                source,
                "Reviewed extract " + card["id"],
                card["id"],
                digest,
            ),
        ).fetchone()[0]
        observation = self.importer.execute(
            """SELECT prv.record_observation(%s,%s,%s,%s,
            'file','catalog-extract.json',%s,'portal-intake','import',%s::timestamptz,'ok','known','portal-v1')""",
            (token, o, artifact, edition, value, doc["observed_at"]),
        ).fetchone()[0]
        decision = self.reviewer.execute(
            """SELECT gov.create_decision(%s,%s,'accept',%s,
            'Registered programme, campus and cohort for the isolated catalogue',%s,NULL,NULL,%s)""",
            (
                self.tokens["reviewer"],
                o,
                [card["id"]],
                [str(observation), doc["sha256"], doc["locator"]],
                "rc:accept:" + digest,
            ),
        ).fetchone()[0]
        return observation, decision

    def bind(self, cards, *, existing_owner=False):
        o = self.owner
        # On an upgrade the old schema deliberately has no portal lookup.
        # New observations must not change the idempotency digest of an older
        # academic creation command. Resolve its stable entity and latest leaf.
        resolvable = self.editor.execute("""SELECT to_regprocedure(
            'portal.academic_binding(text,uuid,text,text,integer,jsonb)') IS NOT NULL""").fetchone()[
            0
        ]

        # Keep accepted academic creations together, even though source
        # observations and their decisions have separate authenticated writers.
        # Concurrent binders for the same owner re-read committed predecessors.
        with self.editor.transaction():
            if resolvable:
                self.editor.execute(
                    "SELECT pg_advisory_xact_lock(hashtextextended('portal:bind:' || %s::text,0))",
                    (o,),
                )
            return self._prepare(cards, existing_owner, resolvable)

    def _prepare(self, cards, existing_owner, resolvable):
        directions = {}
        programs = {}
        bound = []
        token = self.tokens["editor"]
        o = self.owner
        if resolvable:
            checked = self.importer.execute(
                "SELECT portal.check_input(%s,%s,%s)",
                (self.tokens["importer"], o, Jsonb(cards)),
            ).fetchone()[0]
            if not checked:
                batch = uuid5(
                    NAMESPACE_URL,
                    "andromeda:preflight:" + str(o) + ":" + _digest(cards),
                )
                receipt = Portal(self.importer, self.tokens["importer"]).stage(
                    o, batch, cards
                )
                raise QuarantinedExtract(receipt)

        def prior(kind, key, year=None, descriptor=None):
            if not resolvable:
                return None
            return self.editor.execute(
                "SELECT portal.academic_binding(%s,%s,%s,%s,%s::integer,%s::jsonb)",
                (token, o, kind, key, year, Jsonb(descriptor) if descriptor else None),
            ).fetchone()[0]

        ordered = sorted(cards, key=lambda x: x["id"])
        evidence = [self.evidence(card) for card in ordered]
        if not existing_owner:
            known = prior("organization", "rc:org:" + o)
            existing_owner = known is not None
        for card, anchor in zip(ordered, evidence, strict=True):
            if not existing_owner:
                url = urlsplit(card["source"]["url"])
                self.editor.execute(
                    """SELECT core.create_organization(%s,%s,%s,'university',NULL,
                    %s,'active',NULL,NULL,false,false,%s,%s,%s)""",
                    (
                        token,
                        o,
                        card["university"],
                        f"{url.scheme}://{url.netloc}",
                        *anchor,
                        "rc:org:" + o,
                    ),
                )
                existing_owner = True
            # A renamed direction retains its subject ID. Consult the program
            # first, then an exact registered label for an entirely new course.
            route = card.get("route", {})
            program = route.get("program", card["program"])
            year = card["cohort"] if resolvable else None
            program_key = program, year
            known = programs.get(program_key) or prior(
                "program", "rc:program:" + program, year
            )
            key = (card["level"], card["code"], card["direction"])
            direction_key = key, year
            if known and "direction" in known:
                directions[direction_key] = known["direction"]
            if direction_key not in directions:
                directions[direction_key] = (
                    prior("direction", "rc:direction:" + _digest(key), year, key)
                    or self.editor.execute(
                        """SELECT prg.create_direction(p_token=>%s,
                    p_organization_id=>%s,p_level_code=>%s,p_official_code=>%s,p_name=>%s,
                    p_observation_id=>%s,p_decision_id=>%s,p_idempotency_key=>%s)""",
                        (token, o, *key, *anchor, "rc:direction:" + _digest(key)),
                    ).fetchone()[0]
                )
            dr = directions[direction_key]
            if program_key not in programs:
                programs[program_key] = (
                    known
                    or self.editor.execute(
                        """SELECT prg.create_program(p_token=>%s,
                    p_organization_id=>%s,p_direction_id=>%s,p_name=>%s,p_program_kind=>%s,
                    p_observation_id=>%s,p_decision_id=>%s,p_idempotency_key=>%s)""",
                        (
                            token,
                            o,
                            dr["entity_id"],
                            route.get("name", card["name"]),
                            "other" if route.get("scope") == "direction" else "main",
                            *anchor,
                            "rc:program:" + program,
                        ),
                    ).fetchone()[0]
                )
            pr = programs[program_key]
            impl = None
            if card["cohort"] is not None:
                impl = (
                    prior("implementation", "rc:cohort:" + card["id"], year)
                    or self.editor.execute(
                        """SELECT prg.create_implementation(p_token=>%s,
                    p_organization_id=>%s,p_program_id=>%s,p_admission_year=>%s::integer,
                    p_study_form=>%s,p_study_form_status=>%s,p_duration_months=>%s,p_delivery_mode=>%s,
                    p_observation_id=>%s,p_decision_id=>%s,p_idempotency_key=>%s)""",
                        (
                            token,
                            o,
                            pr["entity_id"],
                            card["cohort"],
                            route.get("study_form"),
                            "known" if route.get("study_form") else "not_stated",
                            route.get("duration_months"),
                            route.get("delivery_mode"),
                            *anchor,
                            "rc:cohort:" + card["id"],
                        ),
                    ).fetchone()[0]
                )["version_id"]
            bound.append(
                dict(
                    card,
                    observation_id=str(anchor[0]),
                    academic_decision_id=str(anchor[1]),
                    program_version_id=pr["version_id"],
                    direction_version_id=dr["version_id"],
                    implementation_version_id=impl,
                )
            )
        return bound
