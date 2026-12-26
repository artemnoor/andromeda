"""Joint SDK edits retain the complete authorized owner set."""

from dataclasses import replace
from datetime import date
from uuid import uuid4

import psycopg
import pytest
from extension_approvals import approve_types
from remediation_helpers import make_org
from test_0513_extensions import ASSET, _forever, _install, _roles
from test_remediation_publication import _grant_all

from andromeda_db2 import operations_publication as pub
from andromeda_db2.extensions import (
    Bundle,
    Contract,
    ContractError,
    Ref,
    Role,
    Writer,
    edit_channel,
    preview_patch,
    restore_state,
)

PART = Contract(
    {
        "kind": "ext_part",
        "channel": ASSET.channel,
        "version": 1,
        "fields": {
            "name": {"type": "text"},
            "asset": {"type": "reference", "target": ASSET.kind},
        },
    }
)


def test_joint_edit_scope_and_inheritance(db):
    org = make_org(db, "joint-lead")
    oid = org["org_id"]
    owner = make_org(db, "joint-partner")
    partner = owner["org_id"]
    _install(db, ASSET, PART)
    approve_types(db, org, ASSET, PART)
    approve_types(db, owner, ASSET, PART)
    bundle = Bundle([ASSET, PART])
    et, it, rt, rd = _roles(org)
    first = _forever(org, ASSET, "one", {"name": "asset"}, partners=(partner,))
    part = _forever(org, PART, "part", {"name": "part", "asset": Ref("one")})
    scope = {"organization_id": oid, "channel": ASSET.channel}
    config = {
        "valid_on": date(2026, 1, 1),
        "policy_key": ASSET.kind,
        "policy_version": "1",
    }
    with (
        db.connect("editor", autocommit=True) as editor,
        db.connect("importer", autocommit=True) as importer,
        db.connect("reviewer", autocommit=True) as reviewer,
        db.connect("reader", autocommit=True) as reader,
    ):

        def change(base=None, prior=None, partners=(partner,)):
            return edit_channel(
                bundle,
                **scope,
                editor=Role(editor, et),
                reader=Role(reader, rd),
                bindings=prior or {},
                expected_release_id=base,
                rules=[],
                partner_ids=partners,
            )

        def grant(role, permission):
            _grant_all(db, partner, org["roles"][role]["actor_id"], permission)

        approvals = Role(reviewer, rt)
        writer = Writer(oid, editor, et, importer, it)
        with change() as job, pytest.raises(psycopg.errors.InsufficientPrivilege):
            job.write(writer, [first], edition="one", additions={"one"})
        for role, permission in (
            ("editor", "edit"),
            ("editor", "publish"),
            ("reviewer", "decide"),
            ("importer", "ingest"),
            ("reader", "read"),
        ):
            grant(role, permission)
        with change() as job:
            preview = job.preview(
                [part, replace(first, observation_id=None, decision_id=None)],
                additions={"one", "part"},
            )
            assert all(item.partners == (partner,) for item in preview)
            prior = job.write(
                writer, [first, part], edition="one", additions={"one", "part"}
            )
            old = job.publish(approvals, "v1", **config)["release_id"]
        old_release = pub.read_release(reader, rd, old, exact=True)
        for partners in ((), (oid,), (partner, partner), (uuid4(),)):
            with pytest.raises(ContractError):
                restore_state(bundle, old_release, prior, **scope, partner_ids=partners)
        restored = restore_state(
            bundle, old_release, prior, **scope, partner_ids=[partner]
        )
        assert len(restored) == 2 and all(r.partners == (partner,) for r in restored)
        patch = replace(first, fields={"name": "new"}, partners=())
        with pytest.raises(ContractError, match="remove"):
            second = str(uuid4())
            preview_patch(
                bundle,
                old_release,
                prior,
                [replace(patch, partners=(second,))],
                **scope,
                partner_ids=[partner, second],
            )
        with change(old, prior) as job:
            retained = job.preview(
                [replace(part, fields={"asset": Ref("one"), "name": "retained"})]
            )
            assert all(item.partners == (partner,) for item in retained)
            merged = job.preview([patch])
            assert all(r.partners == (partner,) for r in merged)
            revised = job.write(writer, [patch], edition="two")
        with change(old, prior) as job:
            replay = job.write(writer, [patch], edition="two")
            assert replay == revised
            new = job.publish(approvals, "v2", **config)["release_id"]
        active = pub.read_release(reader, rd, new, exact=True)
        assert pub.verify_release(reader, rd, new)["receipt_snapshot_verified"]
        assert all(
            set(r["canonical"]["owners"]) == {oid, partner} for r in active["entries"]
        )
        assert (
            pub.read_release(reader, rd, old, exact=True)["entries"]
            == old_release["entries"]
        )

        # Simulate a delivery committed through a different adapter that omitted
        # an explicit partner. The saved checkpoint must not silently drop it.
        dropped = writer.revise([patch], previous=revised, edition="three")
        current = prior | revised
        with change(new, current) as job, pytest.raises(ContractError, match="remove"):
            job.publish(approvals, "v3", checkpoint=current | dropped, **config)
        assert (
            pub.read_active_release(reader, rd, oid, ASSET.channel, exact=True)["id"]
            == new
        )
