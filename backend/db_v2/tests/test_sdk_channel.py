from copy import deepcopy
from dataclasses import replace
from datetime import date
from uuid import uuid4

import pytest
from extension_approvals import approve_types
from remediation_helpers import make_org
from test_0513_extensions import ASSET, _forever, _install, _roles

from andromeda_db2 import operations_publication as pub
from andromeda_db2.extensions import (
    Bundle,
    ContractError,
    Role,
    Writer,
    compare_releases,
    edit_channel,
    preview_patch,
    restore_state,
)


def test_locked_partial_update_and_recovery(db):
    org = make_org(db, "sdkchange")
    _install(db, ASSET)
    approve_types(db, org, ASSET)
    bundle = Bundle([ASSET])
    first = _forever(org, ASSET, "one", {"name": "one"})
    second = replace(first, key="two", fields={"name": "two"})
    et, it, rt, rd = _roles(org)
    oid = org["org_id"]
    rules = [{"kind": ASSET.kind, "op": "unique", "fields": ["name"]}]
    scope = {"organization_id": oid, "channel": ASSET.channel}
    config = {
        "valid_on": date(2026, 1, 1),
        "policy_key": ASSET.kind,
        "policy_version": "1",
    }
    with (
        db.connect("editor", autocommit=True) as editor,
        db.connect("editor", autocommit=True) as rival,
        db.connect("importer", autocommit=True) as importer,
        db.connect("reviewer", autocommit=True) as reviewer,
        db.connect("reader", autocommit=True) as reader,
    ):
        for connection in (editor, rival, importer, reviewer, reader):
            connection.execute("SET statement_timeout='15s'")

        def change(base=None, prior=None, conn=editor):
            return edit_channel(
                bundle,
                **scope,
                editor=Role(conn, et),
                reader=Role(reader, rd),
                bindings=prior or {},
                expected_release_id=base,
                rules=rules,
            )

        approvals = Role(reviewer, rt)
        writer = Writer(oid, editor, et, importer, it)
        with change() as job:
            with pytest.raises(ContractError, match="already"), change():
                pass
            with pytest.raises(ContractError, match="busy"), change(conn=rival):
                pass
            prior = job.write(
                writer, [first, second], edition="one", additions={"one", "two"}
            )
            old = job.publish(approvals, "v1", **config)["release_id"]
        with pytest.raises(ContractError, match="closed"):
            job.publish(approvals, "late", **config, checkpoint=prior)
        old_release = pub.read_release(reader, rd, old, exact=True)
        for field in ("version_id", "entity_id"):
            wrong = deepcopy(prior)
            wrong["one"][field] = str(uuid4())
            with pytest.raises(ContractError):
                restore_state(bundle, old_release, wrong, **scope)
        for attribute, value in (
            ("coverage_kind", "bounded"),
            ("channel", "other"),
            ("scope_org_id", str(uuid4())),
        ):
            with pytest.raises(ContractError, match="full release"):
                restore_state(bundle, {**old_release, attribute: value}, prior, **scope)
        shared = deepcopy(old_release)
        shared["entries"][0]["canonical"]["owners"].append(str(uuid4()))
        with pytest.raises(ContractError, match="single owner"):
            restore_state(bundle, shared, prior, **scope)
        with pytest.raises(ContractError, match="single owner"):
            preview_patch(
                bundle,
                old_release,
                prior,
                [replace(first, partners=(uuid4(),))],
                **scope,
            )
        duplicate = deepcopy(old_release)
        duplicate["entries"][1] = duplicate["entries"][0]
        with pytest.raises(ContractError, match="incomplete"):
            restore_state(bundle, duplicate, prior, **scope)
        with (
            pytest.raises(ContractError, match="incomplete"),
            change(old, {"one": prior["one"]}),
        ):
            pass
        with pytest.raises(ContractError, match="stale"), change():
            pass
        patch = replace(first, fields={"name": "two"})
        with pytest.raises(ContractError, match="unique"):
            preview_patch(bundle, old_release, prior, [patch], **scope, rules=rules)
        with change(old, prior) as job:
            with pytest.raises(ContractError, match="unique"):
                job.write(writer, [patch], edition="two")
            corrected = job.write(
                writer, [replace(patch, fields={"name": "three"})], edition="two"
            )
        with (
            change(old, prior) as job,
            pytest.raises(ContractError, match="prior identity"),
        ):
            job.publish(
                approvals,
                "bad",
                checkpoint={
                    **prior,
                    "one": {**prior["one"], "entity_id": prior["two"]["entity_id"]},
                },
                **config,
            )
        # A new owner of the same session lock can recover after a committed import.
        with change(old, prior, conn=rival) as job:
            new = job.publish(approvals, "v2", checkpoint=prior | corrected, **config)[
                "release_id"
            ]
        with pytest.raises(ContractError, match="stale"), change(old, prior):
            pass
        active = pub.read_active_release(reader, rd, oid, ASSET.channel, exact=True)
        assert active["id"] == new
        delta = compare_releases(old_release, active)
        assert delta["changed"][0]["fields"] == ["name"]
        assert not delta["conflicts"]
        assert (
            pub.read_release(reader, rd, old, exact=True)["entries"]
            == old_release["entries"]
        )
