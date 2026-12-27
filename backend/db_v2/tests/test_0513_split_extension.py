"""An installed type uses its own module for lineage writes, reads and retries."""

from datetime import UTC, datetime
from uuid import uuid4

import psycopg
import pytest
from extension_approvals import approve_types
from psycopg.types.json import Jsonb
from remediation_helpers import make_org
from test_0512_isolation import _decision
from test_m1_foundation import insert_grant

from andromeda_db2.config import ROLE_OWNER
from andromeda_db2.operations_identity import materialize_split, reserve_split


def _limited(db, oid, module, role, operation):
    with db.admin() as c:
        actor = db.create_actor(c, "synthetic-" + module + "-" + role)
        insert_grant(
            c,
            organization_id=oid,
            actor_id=actor,
            permission=operation,
            module_scope=f"explicit:{module}",
        )
    return db.issue_token_for(role, actor, [role], oid)


def test_split_extension_module_and_history(db):
    org = make_org(db, "split-extension")
    oid = org["org_id"]
    kind = "ext_split_case"
    with db.admin() as c:
        c.execute(f'SET ROLE "{ROLE_OWNER}"')
        c.execute(
            "SELECT ext.install(%s)",
            (
                Jsonb(
                    {
                        "kind": kind,
                        "channel": "demo",
                        "version": 1,
                        "fields": {"name": {"type": "text", "evidence": "row"}},
                    }
                ),
            ),
        )
    approve_types(db, org, kind)
    full_editor = org["roles"]["editor"]["token"]
    editor = _limited(db, oid, "demo", "editor", "edit")
    blocked = _limited(db, oid, "academic", "editor", "edit")
    reader = _limited(db, oid, "demo", "reader", "read")
    blocked_reader = _limited(db, oid, "academic", "reader", "read")
    with db.connect("editor", autocommit=True) as c:

        def put(tok, key, target=None, source=None, change=None):
            return c.execute(
                """SELECT ext.put_revision(p_token=>%s,p_organization_id=>%s,p_kind=>%s,
                p_fields=>%s,p_observation_id=>%s,p_decision_id=>%s,p_key=>%s,p_schema_version=>1,
                p_valid_from_open=>true,p_valid_to_open=>true,p_entity_id=>%s,p_source_id=>%s,p_change_id=>%s)""",
                (
                    tok,
                    oid,
                    kind,
                    Jsonb({"name": key}),
                    org["prov"]["observation_id"],
                    org["prov"]["decision_id"],
                    key,
                    target,
                    source,
                    change,
                ),
            ).fetchone()[0]

        a, b = [put(full_editor, key)["entity_id"] for key in ("first", "second")]
        merge_decision = _decision(db, org, "merge")

        def merge(tok):
            return c.execute(
                """SELECT idn.merge_identity(%s,%s,%s,%s,%s,%s,%s,'2026-12-10 00:00:00+00','merge')""",
                (tok, oid, kind, a, kind, b, merge_decision),
            ).fetchone()[0]

        with pytest.raises(psycopg.errors.InsufficientPrivilege):
            merge(blocked)
        joined = merge(editor)
        undo_decision = _decision(db, org, "unmerge")

        def unmerge(tok):
            return c.execute(
                """SELECT idn.unmerge_identity(%s,%s,%s,%s,'2026-12-11 00:00:00+00','undo')""",
                (tok, oid, joined["change_id"], undo_decision),
            ).fetchone()[0]

        with pytest.raises(psycopg.errors.InsufficientPrivilege):
            unmerge(blocked)
        assert unmerge(editor) == unmerge(editor)
        targets = [uuid4(), uuid4()]
        dec = _decision(db, org, "split")

        def split(tok):
            return reserve_split(
                c,
                tok,
                oid,
                kind,
                a,
                targets,
                decision_id=dec,
                effective_at=datetime(2026, 12, 15, tzinfo=UTC),
                key="reserve",
            )

        receipt = split(editor)
        with pytest.raises(psycopg.errors.InsufficientPrivilege):
            split(blocked)
        with pytest.raises(psycopg.errors.InsufficientPrivilege):
            put(editor, "unreserved", targets[0])
        with pytest.raises(
            psycopg.errors.CheckViolation, match="split_target_not_effective"
        ):
            put(editor, "wrong", targets[0], a, uuid4())

        def write(tok, name="successor", *, target=targets[0]):
            return materialize_split(
                c,
                tok,
                oid,
                kind,
                receipt,
                target,
                fields={"name": name},
                schema_version=1,
                observation_id=org["prov"]["observation_id"],
                decision_id=org["prov"]["decision_id"],
                valid_from_open=True,
                valid_to_open=True,
            )

        assert write(editor)["entity_id"] == str(targets[0])
        assert (
            write(editor)
            == write(editor, target=str(targets[0]).upper())
            == write(editor)
        )
        assert write(editor)["change_id"] == receipt["change_id"]
        with pytest.raises(psycopg.errors.CheckViolation, match="idempotency_conflict"):
            write(editor, "changed")
        assert put(editor, "sibling", targets[1], a, receipt["change_id"])[
            "entity_id"
        ] == str(targets[1])
        with pytest.raises(psycopg.errors.InsufficientPrivilege):
            write(blocked)
    with db.connect("reader", autocommit=True) as c:

        def resolve(tok, day):
            return set(
                map(
                    str,
                    c.execute(
                        """SELECT idn.resolve_identity_targets_at_checked(%s,%s,%s,%s)""",
                        (tok, kind, a, datetime(2026, 12, day, tzinfo=UTC)),
                    ).fetchone()[0],
                )
            )

        with pytest.raises(psycopg.errors.InsufficientPrivilege):
            resolve(blocked_reader, 15)
        canonical = "SELECT idn.canonical_identity_checked(%s,%s,%s)"
        for invalid_kind in (kind, "ext_missing"):
            with pytest.raises(psycopg.errors.InvalidAuthorizationSpecification):
                c.execute(canonical, (None, invalid_kind, b))
        with pytest.raises(psycopg.errors.InsufficientPrivilege):
            c.execute(canonical, (blocked_reader, kind, b))
        assert str(c.execute(canonical, (reader, kind, b)).fetchone()[0]) == b
        assert resolve(reader, 10) == {b}
        assert resolve(reader, 11) == {a}
        assert resolve(reader, 15) == set(map(str, targets))
