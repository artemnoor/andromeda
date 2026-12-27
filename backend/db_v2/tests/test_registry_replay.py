"""Receipts for approved references outlive changes to the target identity."""

from datetime import UTC, datetime, timedelta
from uuid import uuid4

import psycopg
import pytest
from extension_approvals import approve_types
from remediation_helpers import make_org
from test_0512_isolation import _decision
from test_0513_extensions import ASSET, _install
from test_0513_split_extension import _limited
from test_registry_approval import registry as registry  # noqa: PLC0414
from test_remediation_publication import _grant_all

from andromeda_db2.extensions import Contract, put_revision
from andromeda_db2.operations_identity import reserve_split

LINK = Contract(
    {
        "kind": "ext_asset_link",
        "channel": "equipment",
        "version": 1,
        "fields": {"target": {"type": "reference", "target": ASSET.kind}},
    }
)


@pytest.mark.parametrize("event", ["merge", "split", "partner"])
def test_reference_receipt_rechecks_owners_but_not_target_liveness(registry, db, event):
    r = registry
    r.approve(None)
    a = r.write("first")
    b = r.write("second")
    target = a["entity_id"]
    _install(db, ASSET, LINK)
    approve_types(db, r.org, LINK)
    editor = r.org["roles"]["editor"]
    token = editor["token"]
    oid = r.org["org_id"]
    local = _limited(db, oid, ASSET.channel, "editor", "edit")
    scope = {
        "observation_id": r.org["prov"]["observation_id"],
        "decision_id": r.org["prov"]["decision_id"],
        "schema_version": 1,
        "valid_from_open": True,
        "valid_to_open": True,
    }

    def write(key, actor=token, ref=target):
        return put_revision(
            r.editor, actor, oid, LINK.kind, {"target": ref}, key=key, **scope
        )

    old = write("refer")
    assert write("refer", local) == old
    if event == "merge":
        r.editor.execute(
            "SELECT idn.merge_identity(%s,%s,%s,%s,%s,%s,%s,clock_timestamp(),'merge')",
            (
                token,
                oid,
                ASSET.kind,
                target,
                ASSET.kind,
                b["entity_id"],
                _decision(db, r.org, "merge"),
            ),
        )
    elif event == "split":
        reserve_split(
            r.editor,
            token,
            oid,
            ASSET.kind,
            target,
            [uuid4(), uuid4()],
            decision_id=_decision(db, r.org, "split"),
            effective_at=datetime.now(UTC) - timedelta(seconds=1),
            key="reserve",
        )
    else:
        partner = make_org(db, "partner")
        _grant_all(db, partner["org_id"], editor["actor_id"])
        approve_types(db, partner, ASSET, LINK)
        put_revision(
            r.editor,
            token,
            oid,
            ASSET.kind,
            {"name": "shared"},
            key="add-partner",
            entity_id=target,
            supersedes_version_id=a["version_id"],
            partners=[partner["org_id"]],
            **scope,
        )
        with pytest.raises(psycopg.errors.InsufficientPrivilege):
            write("refer", local)

    if event != "partner":
        with pytest.raises(
            psycopg.errors.CheckViolation, match="invalid_reference_target"
        ):
            write("new")
    r.editor.execute("SET TIME ZONE 'America/New_York'")
    assert write("refer") == old
    with pytest.raises(psycopg.errors.CheckViolation, match="idempotency_conflict"):
        write("refer", ref=b["entity_id"])
    with db.admin() as root:
        assert root.execute(
            "SELECT count(*) FROM ext.revision WHERE kind=%s", (LINK.kind,)
        ).fetchone() == (1,)
        assert root.execute(
            "SELECT count(*) FROM ext.definition_binding WHERE kind=%s", (LINK.kind,)
        ).fetchone() == (1,)
