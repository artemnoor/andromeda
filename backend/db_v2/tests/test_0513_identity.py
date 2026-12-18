"""AC-10: split reserves opaque IDs. A typed writer supplies new, explicit data."""

from concurrent.futures import ThreadPoolExecutor
from threading import Barrier
from uuid import uuid4

import psycopg
import pytest
from auth_helpers import seed_provenance, setup_org_roles
from remediation_helpers import add_full_dataset, make_org
from test_0512_isolation import _decision, _grant, _revoke, _split


def _program(db):
    org = make_org(db, "split-program")
    ds = add_full_dataset(db, org)
    a, b = str(uuid4()), str(uuid4())
    source = ds["program"]["entity_id"]
    change = _split(db, org, source, [a, b], _decision(db, org, "split"), "split")
    basis = seed_provenance(db, org["org_id"], org["roles"], label="new-program")
    return (
        {
            "token": org["roles"]["editor"]["token"],
            "oid": org["org_id"],
            "source": source,
            "change": change["change_id"],
            "target": a,
            "direction": ds["direction"]["entity_id"],
            "name": "Independent",
            "obs": basis["observation_id"],
            "decision": basis["decision_id"],
        },
        b,
        org,
    )


def _write(c, args):
    return c.execute(
        """SELECT prg.materialize_split_program(
        %(token)s,%(oid)s,%(source)s,%(change)s,%(target)s,%(direction)s,
        %(name)s,'main','active',%(obs)s,%(decision)s,2027,NULL,'2027-01-01',NULL,false,true)""",
        args,
    ).fetchone()[0]


def test_split_typed_program_lineage_scope_and_atomicity(db):
    args, other, org = _program(db)
    foreign = make_org(db, "foreign-split")
    with db.connect("editor", autocommit=True) as c:
        for patch in (
            {"change": str(uuid4())},
            {"target": str(uuid4())},
            {"source": other},
            {"obs": foreign["prov"]["observation_id"]},
            {"decision": foreign["prov"]["decision_id"]},
            {"name": ""},
        ):
            with pytest.raises(
                (
                    psycopg.errors.InsufficientPrivilege,
                    psycopg.errors.CheckViolation,
                    psycopg.errors.ForeignKeyViolation,
                )
            ):
                _write(c, args | patch)
        with db.admin() as admin:
            assert not admin.execute(
                "SELECT FROM prg.program WHERE id=%s", (args["target"],)
            ).fetchone()
        result = _write(c, args)
        assert result["entity_id"] == args["target"]
        assert result["change_id"] == args["change"]
        assert result == _write(c, args)
        with pytest.raises(psycopg.errors.CheckViolation, match="idempotency_conflict"):
            _write(c, args | {"name": "Changed"})
        with pytest.raises(psycopg.errors.InsufficientPrivilege):
            _write(c, args | {"token": foreign["roles"]["editor"]["token"]})
        second = _write(c, args | {"target": other, "name": "Second"})
        assert second["entity_id"] == other
    with db.admin() as admin:
        assert admin.execute(
            """SELECT v.name, v.observation_id::text, v.decision_id::text,
            o.id::text, v.version_id::text FROM prg.program_version v
            JOIN prg.program_owner o ON o.program_id=v.entity_id WHERE v.entity_id=%s""",
            (args["target"],),
        ).fetchall() == [
            (
                "Independent",
                args["obs"],
                args["decision"],
                result["owner_id"],
                result["version_id"],
            )
        ]
        assert (
            admin.execute(
                "SELECT count(*) FROM prg.program_version WHERE entity_id=%s",
                (args["source"],),
            ).fetchone()[0]
            == 1
        )
    with db.connect("reader") as reader:
        for at, expected in [
            ("2026-12-14 23:59:59+00", {args["source"]}),
            ("2026-12-15 00:00:00+00", {args["target"], other}),
        ]:
            ids = reader.execute(
                "SELECT idn.resolve_identity_targets_at_checked(%s,'program',%s,%s)",
                (org["roles"]["reader"]["token"], args["source"], at),
            ).fetchone()[0]
            assert set(map(str, ids)) == expected


def test_split_typed_organization_requires_both_scopes_even_on_replay(db):
    org = make_org(db, "before")
    oid, target, sibling = org["org_id"], str(uuid4()), str(uuid4())
    roles = setup_org_roles(db, target)
    prov = seed_provenance(db, target, roles, label="after")
    tok = org["roles"]["editor"]["token"]
    with db.connect("editor", autocommit=True) as c:
        result = c.execute(
            """SELECT idn.split_identity(%s,%s,'organization',%s,%s::uuid[],%s,
                              '2026-12-15 00:00:00+00','split-org')""",
            (tok, oid, oid, [target, sibling], _decision(db, org, "split")),
        ).fetchone()[0]

        def write(token):
            return c.execute(
                """SELECT core.materialize_split_organization(%s,%s,%s,%s,
                 'After','institute',NULL,NULL,'active',%s,%s)""",
                (
                    token,
                    oid,
                    result["change_id"],
                    target,
                    prov["observation_id"],
                    prov["decision_id"],
                ),
            ).fetchone()[0]

        for token in (tok, roles["editor"]["token"]):
            with pytest.raises(psycopg.errors.InsufficientPrivilege):
                write(token)
        grant = _grant(db, org, {"org_id": target})
        one = write(tok)
        assert one["entity_id"] == target and write(tok) == one
        _revoke(db, grant)
        fresh = db.issue_token_for(
            "editor", org["roles"]["editor"]["actor_id"], ["editor"], oid
        )
        with pytest.raises(psycopg.errors.InsufficientPrivilege):
            write(fresh)


def test_split_typed_concurrent_replay(db):
    args, _, _ = _program(db)
    barrier = Barrier(2)

    def commit(_):
        with db.connect("editor", autocommit=True) as c:
            barrier.wait(timeout=20)
            return _write(c, args)

    with ThreadPoolExecutor(max_workers=2) as pool:
        a, b = pool.map(commit, range(2))
    assert a == b
    with db.admin() as admin:
        assert (
            admin.execute(
                "SELECT count(*) FROM prg.program_version WHERE entity_id=%s",
                (args["target"],),
            ).fetchone()[0]
            == 1
        )
