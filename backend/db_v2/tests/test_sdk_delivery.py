"""Drop acknowledgements after each PostgreSQL commit, then reopen everything."""

from contextlib import ExitStack, contextmanager
from datetime import UTC, date, datetime
from uuid import uuid4

import pytest
from extension_approvals import approve_types
from remediation_helpers import make_org

from andromeda_db2 import operations_publication as pub
from andromeda_db2.extensions import (
    Bundle,
    ContractError,
    Delivery,
    Journal,
    Role,
    init_project,
)
from andromeda_db2.sources import CapturedFile

TABLES = """
channel="ledgers"
[[tables]]
file="entries.csv"
kind="ext_ledgeritem"
key="id"
key_field="identifier"
[tables.fields]
label={column="name",type="text"}
"""


def test_managed_delivery_recovery(db, tmp_path, monkeypatch):
    folder = tmp_path / "project"
    path = tmp_path / "entries.csv"
    path.write_text("id,name\nA,initial\n", encoding="utf-8")
    spec = tmp_path / "tables.toml"
    spec.write_text(TABLES, encoding="utf-8")
    rules = tmp_path / "rules.toml"
    rules.write_text(
        '[[rules]]\nop="unique"\nfields=["label"]\nkind="ext_ledgeritem"\n',
        encoding="utf-8",
    )
    init_project(spec, folder, rules=rules)
    org = make_org(db, "managed")
    oid = org["org_id"]
    with db.admin() as owner:
        owner.execute("SET LOCAL ROLE andromeda_db2_owner")
        bundle = Bundle.load(folder / "contracts")
        bundle.install(owner)
    approve_types(db, org, *bundle.contracts)

    @contextmanager
    def open_sdk(name="db.sqlite", revision="v1", recovery_dir=None):
        with ExitStack() as stack:
            roles = {
                role: Role(
                    stack.enter_context(db.connect(role, autocommit=True)),
                    org["roles"][role]["token"],
                )
                for role in ("reader", "reviewer", "importer", "editor")
            }
            yield Delivery.from_project(
                folder,
                Journal(tmp_path / name, namespace="demo"),
                **roles,
                organization_id=oid,
                channel="ledgers",
                revision=revision,
                recovery_dir=recovery_dir,
                policy_key="ext_ledgeritem",
            )

    def request(label, base):
        document = CapturedFile(
            name=path.name,
            payload=f"id,name\nA,{label}\nB,stable\n".encode(),
            dataset="ledger",
            edition=label,
            supplier="desk",
            observed_at=datetime(2026, 1, 1, tzinfo=UTC),
        )
        return {
            "files": {"table": document},
            "expected_release_id": base,
            "valid_on": date(2026, 1, 1),
            "decisions": {"table": org["prov"]["decision_id"]},
        }

    with open_sdk() as sdk, pytest.raises(ContractError, match="duplicate"):
        sdk.deliver("invalid", **request("stable", None))
    with open_sdk() as sdk:
        assert sdk.preview(
            request("first", None)["files"], expected_release_id=None
        ) == {"added": 2, "updated": 0, "retained": 0, "total": 2}
        assert sdk.pending() is None
    base = None
    operations = []
    for n, phase in enumerate(
        ("written", "finished", "draft", "validated", "active"), 1
    ):
        key = f"part-{n}"
        data = request(key, base)
        with open_sdk() as sdk:
            advance = sdk.journal.advance

            def interrupt(record, transition, *, cut=phase, save=advance, **kwargs):
                if transition == cut:
                    raise ConnectionError("lost response after commit")
                return save(record, transition, **kwargs)

            monkeypatch.setattr(sdk.journal, "advance", interrupt)
            with pytest.raises(ConnectionError, match="lost response"):
                sdk.deliver(key, **data)
        with open_sdk() as sdk:
            assert sdk.pending().key == key
            with pytest.raises(ContractError, match="conflicts"):
                sdk.deliver(key, **request("changed", base))
            if phase == "written":
                with pytest.raises(ContractError, match="original"):
                    sdk.resume()
                result = sdk.deliver(key, **data)
            else:
                with (
                    open_sdk(revision="changed") as other,
                    pytest.raises(ContractError, match="original"),
                ):
                    other.resume()
                result = sdk.resume()
            assert result.phase == "active" and sdk.pending() is None
            assert sdk.deliver(key, **data) == result
            assert (
                sdk.journal.bindings(oid, "ledgers", result.release_id)
                == result.bindings
            )
            active = pub.read_active_release(
                sdk.reader.connection, sdk.reader.token, oid, "ledgers", exact=True
            )
            assert active["id"] == result.release_id
            assert {x["canonical"]["fields"]["label"] for x in active["entries"]} == {
                key,
                "stable",
            }
            assert pub.verify_release(
                sdk.reader.connection, sdk.reader.token, result.release_id
            )["receipt_snapshot_verified"]
            if operations:
                previous = operations[-1][2].bindings
                for source, row in result.bindings.items():
                    assert row["entity_id"] == previous[source]["entity_id"]
                    assert row["version_id"] != previous[source]["version_id"]
            operations.append((key, data, result))
            base = result.release_id
        with db.admin() as owner:
            assert (
                owner.execute(
                    "SELECT count(*) FROM ext.revision WHERE kind='ext_ledgeritem'"
                ).fetchone()[0]
                == n * 2
            )
            assert (
                owner.execute(
                    "SELECT count(*) FROM pub.release WHERE channel='ledgers'"
                ).fetchone()[0]
                == n
            )
            for table in ("pub.release_activation", "pub.release_validation"):
                assert (
                    owner.execute(
                        "SELECT count(*) FROM " + table + " WHERE release_id=%s",
                        (base,),
                    ).fetchone()[0]
                    == 1
                )
    with open_sdk() as sdk:
        old, data, first = operations[0]
        assert sdk.deliver(old, **data) == first
        assert (
            pub.read_active_release(
                sdk.reader.connection, sdk.reader.token, oid, "ledgers"
            )["id"]
            == base
        )
        with pytest.raises(ContractError, match="stale"):
            sdk.deliver("late", **request("late", first.release_id))
        assert sdk.pending() is None
        assert sdk.preview(
            request("next", base)["files"], expected_release_id=base
        ) == {"added": 0, "updated": 2, "retained": 0, "total": 2}
    with open_sdk("adopt.sqlite") as other:
        wrong = result.bindings
        next(iter(wrong.values()))["version_id"] = str(uuid4())
        with pytest.raises(ContractError):
            other.adopt(base, wrong)
        other.adopt(base, result.bindings)
        assert other.journal.bindings(oid, "ledgers", base) == result.bindings

    # Drop a connection between the canonical and provenance phases.
    assert not list(tmp_path.glob("*.zip"))
    recovery = tmp_path / "private"
    recovery.mkdir()
    with open_sdk(recovery_dir=recovery) as sdk, monkeypatch.context() as patch:

        def lost(*args, **kwargs):
            raise ConnectionError("lost importer")

        patch.setattr("andromeda_db2.extensions.batch.record_fields", lost)
        with pytest.raises(ConnectionError, match="lost importer"):
            sdk.deliver("archived", **request("archived", base))
        assert sdk.pending().phase == "started"
    with open_sdk(recovery_dir=recovery) as sdk:
        (snapshot,) = recovery.glob("*.zip")
        saved = snapshot.read_bytes()
        snapshot.write_bytes(b"partial")
        with pytest.raises(ContractError, match="original input snapshot"):
            sdk.resume()
        snapshot.write_bytes(saved)
        assert sdk.resume().phase == "active"
        assert sdk.pending() is None
        with db.admin() as owner:
            assert (
                owner.execute(
                    "SELECT count(*) FROM ext.revision WHERE kind='ext_ledgeritem'"
                ).fetchone()[0]
                == 12
            )

    # A previously used release key must not strand newly committed revisions.
    with open_sdk() as sdk:
        last = sdk.resume("archived")
        pub.create_release(
            sdk.editor.connection, sdk.editor.token, oid, "ledgers", "legacy"
        )
        with pytest.raises(ContractError, match="release key"):
            sdk.deliver("legacy", **request("prior-key", last.release_id))
        assert sdk.pending() is None
        with db.admin() as owner:
            assert (
                owner.execute(
                    "SELECT count(*) FROM ext.revision WHERE kind='ext_ledgeritem'"
                ).fetchone()[0]
                == 12
            )
    # A different editor may correct the draft while our sessions are down.
    with open_sdk() as sdk, monkeypatch.context() as patch:
        last = sdk.resume("archived")
        patch.setattr(pub, "create_decision", lost)
        with pytest.raises(ConnectionError):
            sdk.deliver("date-change", **request("last", last.release_id))
        assert sdk.pending().phase == "draft"
    with open_sdk() as sdk:
        pub.declare_coverage(
            sdk.editor.connection,
            sdk.editor.token,
            sdk.pending().release_id,
            valid_on=date(2026, 1, 2),
        )
        with pytest.raises(ContractError, match="business date"):
            sdk.resume()
        assert (
            pub.read_active_release(
                sdk.reader.connection, sdk.reader.token, oid, "ledgers"
            )["id"]
            == last.release_id
        )

        interrupted = sdk.pending()
        with pytest.raises(ContractError, match="candidate"):
            sdk.reissue(
                "date-change", candidate_id=uuid4(), new_release_key="unreviewed"
            )
        options = {
            "candidate_id": interrupted.release_id,
            "new_release_key": "replacement",
        }
        fixed = sdk.reissue("date-change", **options)
        assert sdk.pending() is None and sdk.reissue("date-change", **options) == fixed
        assert (
            fixed.bindings == interrupted.bindings
            and fixed.release_id != interrupted.release_id
        )
        restored = pub.read_active_release(
            sdk.reader.connection, sdk.reader.token, oid, "ledgers", exact=True
        )
        assert restored["id"] == fixed.release_id
        assert restored["coverage_criteria"] == {"valid_on": "2026-01-01"}
        assert restored["release_key"] == "replacement"
        with db.admin() as owner:
            assert (
                owner.execute(
                    "SELECT count(*) FROM ext.revision WHERE kind='ext_ledgeritem'"
                ).fetchone()[0]
                == 14
            )
            assert (
                owner.execute(
                    "SELECT count(*) FROM pub.release_activation WHERE release_id=%s",
                    (interrupted.release_id,),
                ).fetchone()[0]
                == 0
            )

    # A worker can be paused between reading its checkpoint and taking the lock.
    # Replace the candidate using a second set of real application connections.
    with open_sdk() as old_worker, open_sdk() as replacement:
        with monkeypatch.context() as patch:
            patch.setattr(pub, "activate_release", lost)
            with pytest.raises(ConnectionError):
                old_worker.deliver("race", **request("race", fixed.release_id))
        candidate = old_worker.pending().release_id
        acquire = old_worker._edit

        def interleave(*args, **kwargs):
            with monkeypatch.context() as patch:
                patch.setattr(pub, "add_manifest_entries", lost)
                with pytest.raises(ConnectionError):
                    replacement.reissue(
                        "race", candidate_id=candidate, new_release_key="race-new"
                    )
            return acquire(*args, **kwargs)

        monkeypatch.setattr(old_worker, "_edit", interleave)
        with pytest.raises(ContractError, match="candidate changed"):
            old_worker.resume()
        assert (
            pub.read_active_release(
                replacement.reader.connection, replacement.reader.token, oid, "ledgers"
            )["id"]
            == fixed.release_id
        )
        recovered = replacement.resume()
        assert recovered.release_id != candidate and recovered.phase == "active"
        with db.admin() as owner:
            assert (
                owner.execute(
                    "SELECT count(*) FROM pub.release_activation WHERE release_id=%s",
                    (candidate,),
                ).fetchone()[0]
                == 0
            )
