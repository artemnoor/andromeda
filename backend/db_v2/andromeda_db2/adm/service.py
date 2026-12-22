"""No owner access at runtime. Sessions and transactions belong to the caller."""

import hashlib
from dataclasses import dataclass, field
from pathlib import Path
from uuid import UUID

from psycopg.types.json import Jsonb

from andromeda_db2.extensions import Bundle, Item

from .assessment import replay
from .engine import choose, project
from .messages import terminal
from .selection import linear

ROOT = Path(__file__).parent


def contracts():
    return Bundle.load(ROOT / "catalog.toml", ROOT / "outcome.toml")


def catalog_item(catalog, raw_text, observation, decision, *, entity=None, predecessor=None):
    """Anchor a reviewed document in the SDK without publishing the private body."""
    import json
    from datetime import date

    if json.loads(raw_text) != catalog:
        raise ValueError("catalog_mismatch")
    digest = hashlib.sha256(raw_text.encode("utf8")).hexdigest()
    bounds = ("valid_from", "valid_to")
    if any(key in catalog for key in bounds):
        if not all(key in catalog for key in bounds):
            raise ValueError("incomplete_catalog_interval")
        start, end = (date.fromisoformat(catalog[key]) for key in bounds)
        if start >= end:
            raise ValueError("invalid_catalog_interval")
    else:
        start = end = None
    fields = {
        "campaign": catalog["id"],
        "university": catalog["owner"],
        "digest": digest,
    }
    return Item(
        contracts().lookup("ext_adm_catalog", 1),
        "catalog-" + catalog["id"],
        fields,
        observation,
        decision,
        valid_from=start,
        valid_to=end,
        valid_from_open=start is None,
        valid_to_open=end is None,
        entity_id=entity,
        supersedes_version_id=predecessor,
    )


def outcome_items(rows, owner, observation, decision, expected_codes):
    rows = tuple(rows)
    status, _ = terminal(rows, str(owner), expected_codes)
    if status != "ready":
        raise ValueError("incomplete_delivery")
    contract = contracts().lookup("ext_adm_outcome", 1)
    return [
        Item(
            contract,
            "adm-" + code,
            row,
            observation,
            decision,
            valid_from_open=True,
            valid_to_open=True,
        )
        for code, row in sorted({r["release_code"]: r for r in rows}.items())
    ]


def read_outcomes(release, owner, expected_codes):
    rows = [
        entry["canonical"]["fields"]
        for entry in release["entries"]
        if entry["component_kind"] == "ext_adm_outcome"
    ]
    return terminal(rows, str(owner), expected_codes)


@dataclass(frozen=True)
class Admission:
    connection: object = field(repr=False)
    token: str = field(repr=False)
    owner: str | UUID
    campaign: str | UUID

    def command(self, operation, key, revision, **body):
        return self.connection.execute(
            "SELECT adm.command(%s,%s::uuid,%s::uuid,%s,%s,%s::bigint,%s)",
            (
                self.token,
                self.owner,
                self.campaign,
                operation,
                key,
                revision,
                Jsonb(body),
            ),
        ).fetchone()[0]

    def read(self, task, ref=None):
        return self.connection.execute(
            "SELECT adm.read(%s,%s::uuid,%s::uuid,%s,%s::uuid)",
            (self.token, self.owner, self.campaign, task, ref),
        ).fetchone()[0]

    def query(self, task, ref=None, *, release=None, valid_on=None, known_at=None):
        if known_at is not None and known_at.utcoffset() is None:
            raise ValueError("invalid_known_at")
        return self.connection.execute(
            "SELECT adm.answer(%s,%s::uuid,%s::uuid,%s,%s::uuid,%s::uuid,%s::date,%s::timestamptz)",
            (
                self.token,
                self.owner,
                self.campaign,
                task,
                ref,
                release,
                valid_on,
                known_at,
            ),
        ).fetchone()[0]

    def prepare(self):
        snap = self.read("snapshot")
        return snap["input"]["revision"], choose(snap)

    def identity(self, event, *, valid_at, known_at):
        """Return the reviewed application and IDN result for an exact V/K."""
        if any(value.utcoffset() is None for value in (valid_at, known_at)):
            raise ValueError("ambiguous_time")
        return self.connection.execute(
            "SELECT adm.identity_at(%s,%s::uuid,%s::uuid,%s::uuid,%s,%s)",
            (self.token, self.owner, self.campaign, event, valid_at, known_at),
        ).fetchone()[0]

    def certify(self, candidate):
        body = _proposal(candidate)
        return self.connection.execute(
            "SELECT adm.certify(%s,%s::uuid,%s::uuid,%s)",
            (self.token, self.owner, self.campaign, Jsonb(body)),
        ).fetchone()[0]

    def commit(self, key, revision, candidate):
        if (
            candidate["status"]
            not in {"candidate", "ambiguous", "infeasible", "unproven"}
            or "stamp" not in candidate
        ):
            return {"status": candidate["status"]}
        # A retry may have a durable receipt even when its snapshot is old.
        # The command always checks that receipt before evaluating staleness.
        if candidate.get("mode") == "simulation":
            raise ValueError("simulation_only")
        proof = self.certify(candidate)
        if proof["status"] in {"not_certified", "projection_mismatch"}:
            return proof
        return self.command("commit", key, revision, **_proposal(candidate))


def _proposal(candidate):
    return {
        "plan": candidate["plan"] if candidate["status"] == "candidate" else None,
        "projection": candidate["projection"],
        "stamp": candidate["stamp"],
    }


def prepare_joint(services):
    """Solve across all campaigns, preserving each local projection and stamp."""
    data = {name: [] for name in ("pools", "resources", "limits", "members", "quotas")}
    options = []
    parts = []
    services = sorted(services, key=lambda s: str(s.campaign))
    ids = [str(s.campaign) for s in services]
    if len(set(ids)) != len(ids) or len(ids) < 2:
        raise ValueError("invalid_group")
    for service in services:
        snap = service.read("snapshot")
        src = snap["input"]
        k = str(service.campaign)
        if not src.get("mandate") or src["mandate"]["members"] != ids:
            return {"status": "incomplete_group"}
        if src["readiness"] != "ready":
            return {"status": src["readiness"]}
        rows = project(src)
        if rows != replay(src):
            return {"status": "projection_mismatch"}
        for r in rows:
            options.append([r[0], k + r[1], *r[2:]])
        data["resources"].extend(src["resources"])
        data["pools"].extend({**p, "id": k + p["id"]} for p in src["pools"])
        data["limits"].extend({**p, "pool": k + p["pool"]} for p in src["limits"])
        data["members"].extend(
            {**p, "pool": k + p["pool"], "quota": k + p["quota"]}
            for p in src["members"]
        )
        data["quotas"].extend({**p, "id": k + p["id"]} for p in src["quotas"])
        parts.append(
            (
                service,
                src["revision"],
                {"projection": rows, "stamp": snap["stamp"], "status": "candidate"},
            )
        )
    answer = linear(data, options)
    if answer["status"] != "candidate":
        return {"status": answer["status"]}
    for service, _, part in parts:
        k = str(service.campaign)
        part["plan"] = [
            [person, pool[len(k) :], basis]
            for person, pool, basis in answer["plan"]
            if pool.startswith(k)
        ]
    return {
        "status": "candidate",
        "objective": answer["objective"],
        "participants": parts,
    }


def commit_joint(batch, participants):
    """Each tuple is (authorized Admission, revision, candidate) in one database."""
    parts = sorted(participants, key=lambda x: str(x[0].campaign))
    if len(parts) < 2 or any(
        p["status"] != "candidate" or p.get("mode") == "simulation" for _, _, p in parts
    ):
        raise ValueError("invalid_group")
    items = []
    sessions = []
    for service, revision, plan in parts:
        sessions.append(service.token)
        items.append(
            {
                "owner": str(service.owner),
                "campaign": str(service.campaign),
                "revision": revision,
                "proposal": _proposal(plan),
            }
        )
    return (
        parts[0][0]
        .connection.execute(
            "SELECT adm.joint_commit(%s::text[],%s::uuid,%s)",
            (sessions, batch, Jsonb(items)),
        )
        .fetchone()[0]
    )
