"""Typed extensions exercise the production roles, history and publication pipeline."""

from __future__ import annotations

from dataclasses import replace
from datetime import UTC, date, datetime, timedelta, timezone
from decimal import Decimal
from uuid import uuid4

import psycopg
import pytest
from extension_approvals import approve_types
from remediation_helpers import make_org
from test_0512_isolation import _decision
from test_0513_ingest import Intake

from andromeda_db2 import operations_publication as pub
from andromeda_db2.extensions import (
    Contract,
    Item,
    Ref,
    Writer,
    describe,
    install_order,
    put_revision,
    value_at,
)
from andromeda_db2.intake import RunWriter

ROOM = Contract(
    {
        "kind": "ext_space2",
        "channel": "facilities",
        "version": 1,
        "fields": {
            "title": {"type": "text", "max_length": 100},
            "host": {"type": "reference", "target": "organization", "evidence": "row"},
        },
    }
)
ASSET = Contract(
    {
        "kind": "ext_asset",
        "channel": "equipment",
        "version": 1,
        "fields": {
            "name": {"type": "text"},
            "info": {"type": "text", "required": False},
        },
    }
)
ITEM = Contract(
    {
        "kind": "ext_instrument",
        "channel": "equipment",
        "version": 1,
        "fields": {
            "label": {"type": "text", "max_length": 24},
            "state": {"type": "enum", "values": ["open", "closed"]},
            "count": {"type": "integer", "min": 0, "max": 1000},
            "price": {"type": "decimal", "min": 0},
            "shared": {"type": "boolean"},
            "inspected": {"type": "date"},
            "expires": {"type": "instant"},
            "serial": {"type": "uuid"},
            "tags": {"type": "texts", "max_length": 30},
            "rooms": {"type": "references", "target": "ext_space2"},
            "primary_room": {"type": "reference", "target": "ext_space2"},
        },
    }
)


def _install(db, *contracts):
    with db.admin() as c:
        c.execute("SET ROLE andromeda_db2_owner")
        for contract in install_order(contracts):
            digest = contract.install(c)
            assert c.execute(contract.sql()).fetchone()[0] == digest


def _item(org, contract, key, fields, **flags):
    return Item(
        contract,
        key,
        fields,
        org["prov"]["observation_id"],
        org["prov"]["decision_id"],
        **flags,
    )


def _forever(org, contract, key, fields, **flags):
    return _item(
        org, contract, key, fields, valid_from_open=True, valid_to_open=True, **flags
    )


def _roles(org):
    return (
        org["roles"][role]["token"]
        for role in ("editor", "importer", "reviewer", "reader")
    )


def _dataset(org):
    a, b = Ref("room_a"), Ref("room_b")
    fields = {
        "label": "Общий прибор",
        "state": "open",
        "count": 0,
        "price": Decimal("71399.123456789012345"),
        "shared": False,
        "inspected": date(2024, 2, 29),
        "expires": datetime(2026, 12, 31, 23, 30, tzinfo=timezone(timedelta(hours=-3))),
        "serial": uuid4(),
        "tags": ["α", "бета"],
        "rooms": [b, a],
        "primary_room": a,
    }
    return [
        _forever(org, ITEM, "device", fields),
        _forever(org, ROOM, "room_b", {"title": "B", "host": org["org_id"]}),
        _forever(org, ROOM, "room_a", {"title": "A", "host": org["org_id"]}),
    ]


def _publish(e, reviewer, org, contract, key, day):
    et, _, rt, _ = _roles(org)
    result = pub.publish_release(
        e,
        et,
        reviewer,
        rt,
        org["org_id"],
        contract.channel,
        key,
        valid_on=day,
        policy_key=contract.kind,
        policy_version=str(contract.version),
    )
    assert result["validation"]["status"] == "passed", result
    assert (
        result["activation"]["manifest_digest"]
        == result["validation"]["manifest_digest"]
    )
    return result


def test_cross_domain_typed_import_and_full_release(db):
    job = Intake(db)
    org = job.org
    _install(db, ITEM, ROOM)
    approve_types(db, org, ITEM, ROOM)
    et, it, _rt, reader = _roles(org)
    items = _dataset(org)
    with (
        db.connect("editor", autocommit=True) as e,
        db.connect("importer", autocommit=True) as i,
        db.connect("reviewer", autocommit=True) as r,
        db.connect("reader", autocommit=True) as rd,
    ):
        rid = job.begin_bound(i)
        e.execute("SET TIME ZONE 'Asia/Tokyo'")
        i.execute("SET TIME ZONE 'America/New_York'")
        e.execute("SET DateStyle='German, DMY'")
        writer = Writer(
            job.oid,
            RunWriter(e, et, job.oid, rid, "edit"),
            et,
            RunWriter(i, it, job.oid, rid, "ingest"),
            it,
        )
        result = writer.write(items)
        e.execute("SET TIME ZONE 'Pacific/Honolulu'")
        e.execute("SET DateStyle='ISO, YMD'")
        assert writer.write(reversed(items)) == result
        data = result["device"]
        assert (
            set(data["claims"])
            == set(data["receipts"])
            == {f"{ITEM.kind}.{x}" for x in items[0].fields}
        )
        receipt = job.finish(e, rid, {"canonical_total": 1}, "succeeded")["receipt"][
            "effects"
        ]
        assert receipt["by_table"]["ext.revision"]["INSERT"] == 3
        assert receipt["by_table"]["ext.edge"]["INSERT"] == 4
        assert receipt["by_table"]["prv.accepted_fact"]["INSERT"] == 13
        version = describe(e, et, job.oid, ITEM.kind)
        assert (
            version.pop("schema_digest") == data["schema_digest"]
            and version == ITEM.spec()
        )
        # A third room is not reachable through the two references.
        Writer(job.oid, e, et, i, it).write(
            [_forever(org, ROOM, "other", {"title": "unrelated", "host": job.oid})]
        )
        day = date(2026, 7, 1)
        released = _publish(e, r, org, ITEM, "devices", day)
        assert released["entry_counts"] == {
            "organization": 1,
            ROOM.kind: 2,
            ITEM.kind: 1,
        }
        rd.execute("SET TIME ZONE 'America/Los_Angeles'")
        release = pub.read_active_release(rd, reader, job.oid, ITEM.channel)
        assert release["id"] == released["release_id"]
        evidence = release["coverage_report"]["evidence"]
        assert evidence["contract"] == "basis-v2" and evidence["unclassified"] == 0
        assert evidence["predicate_fields"] == 15
        actual = value_at(
            rd,
            reader,
            ITEM.kind,
            data["entity_id"],
            valid_on=day,
            known_at=datetime.fromisoformat(data["recorded_at"]),
        )
        value = actual["canonical_json"]["fields"]
        assert value["price"] == items[0].fields["price"]
        assert value["rooms"] == [
            result["room_b"]["entity_id"],
            result["room_a"]["entity_id"],
        ]
        assert value["expires"] == "2027-01-01T02:30:00+00:00"
        assert value["shared"] is False and value["count"] == 0
        assert pub.verify_release(rd, reader, released["release_id"])["valid"]
        with pytest.raises(psycopg.Error):
            writer.write(items)
    with db.admin() as c:
        assert (
            c.execute("SELECT price FROM ext.ext_instrument_v1").fetchone()[0]
            == items[0].fields["price"]
        )
        assert c.execute("SELECT count(*) FROM ext.revision").fetchone()[0] == 4
        with pytest.raises(
            psycopg.errors.ObjectNotInPrerequisiteState, match="immutable_record"
        ):
            c.execute("UPDATE ext.ext_instrument_v1 SET price=0")


def _v2():
    spec = ASSET.spec()
    spec["version"] = 2
    spec["fields"]["revision_note"] = {"type": "text", "required": False}
    return Contract(spec)


def _facts(rd, token, entity, day, at, key="name"):
    return rd.execute(
        """SELECT prv.accepted_fact_at_checked(%s,%s,'ext_asset',%s,%s,%s)""",
        (token, f"ext_asset.{key}", entity, day, at),
    ).fetchone()[0]


def test_upgrade_partial_correction_and_historical_proof(db):
    org = make_org(db, "typed-history")
    oid = org["org_id"]
    et, it, _rt, reader = _roles(org)
    _install(db, ASSET)
    approve_types(db, org, ASSET)
    start, end = date(2025, 1, 1), date(2028, 1, 1)
    spring, summer, fall = date(2026, 3, 1), date(2026, 6, 1), date(2026, 9, 1)
    original = _item(
        org,
        ASSET,
        "asset",
        {"name": "First", "info": "v1"},
        valid_from=start,
        valid_to=end,
    )
    with (
        db.connect("editor", autocommit=True) as e,
        db.connect("importer", autocommit=True) as i,
        db.connect("reviewer", autocommit=True) as r,
        db.connect("reader", autocommit=True) as rd,
    ):
        writer = Writer(oid, e, et, i, it)
        base = writer.write([original])["asset"]
        entity, old_ref = base["entity_id"], base["version_id"]
        old = _publish(e, r, org, ASSET, "v1", spring)
        old_id = old["release_id"]
        frozen = pub.read_release(rd, reader, old_id)
        assert frozen["entries"][0]["canonical"]["schema_version"] == 1
        assert frozen["coverage_report"]["evidence"]["predicate_fields"] == 2

        _install(db, _v2())
        approve_types(db, org, _v2(), previous=1)
        assert writer.write([original])["asset"] == base
        with pytest.raises(psycopg.errors.CheckViolation, match="superseded_contract"):
            writer.write([replace(original, key="new-v1")])
        patch = _item(
            org,
            _v2(),
            "spring",
            {"name": "Spring", "revision_note": "changed"},
            valid_from=spring,
            valid_to=summer,
            entity_id=entity,
            supersedes_version_id=old_ref,
        )
        amended = writer.write([patch])["spring"]
        autumn = replace(
            patch,
            key="autumn",
            fields={"name": "Autumn"},
            valid_from=fall,
            valid_to=end,
        )
        after = writer.write([autumn])["autumn"]
        nested = replace(
            patch,
            key="nested",
            fields={"name": "May"},
            valid_from=date(2026, 5, 1),
            supersedes_version_id=amended["version_id"],
        )
        may = writer.write([nested])["nested"]
        with pytest.raises(
            psycopg.errors.ExclusionViolation, match="domain_period_overlap"
        ):
            writer.write([replace(patch, key="overlap", valid_from=date(2026, 4, 1))])
        with pytest.raises(psycopg.errors.CheckViolation, match="invalid_predecessor"):
            writer.write([replace(nested, key="escape", valid_to=fall)])
        with pytest.raises(
            psycopg.errors.ExclusionViolation, match="domain_period_overlap"
        ):
            writer.write(
                [
                    replace(
                        patch,
                        key="implicit",
                        valid_from=summer,
                        valid_to=fall,
                        supersedes_version_id=None,
                    )
                ]
            )
        with pytest.raises(psycopg.errors.CheckViolation, match="idempotency_conflict"):
            writer.write([replace(patch, fields={"name": "edited"})])

        known_at = datetime.now(UTC) + timedelta(seconds=1)
        for day, expected, label in [
            (start, base, "First"),
            (spring, amended, "Spring"),
            (date(2026, 5, 1), may, "May"),
            (summer, base, "First"),
            (fall, after, "Autumn"),
        ]:
            value = value_at(
                rd, reader, ASSET.kind, entity, valid_on=day, known_at=known_at
            )
            assert (
                value["status"] == "known"
                and value["version_id"] == expected["version_id"]
            )
            assert _facts(rd, reader, entity, day, known_at)["value"] == label
            rid = pub.create_release(e, et, oid, ASSET.channel, f"preview-{day}")
            pub.declare_coverage(e, et, rid, valid_on=day)
            assert pub.plan_full_release(e, et, rid) == [
                (ASSET.kind, expected["version_id"], "active")
            ]
        assert _facts(rd, reader, entity, summer, known_at, "info")["value"] == "v1"
        assert (
            _facts(rd, reader, entity, spring, known_at, "info")["status"] == "unknown"
        )
        assert (
            value_at(rd, reader, ASSET.kind, entity, valid_on=end, known_at=known_at)[
                "status"
            ]
            == "unknown"
        )
        earlier = datetime.fromisoformat(amended["recorded_at"]) - timedelta(
            microseconds=1
        )
        assert (
            value_at(rd, reader, ASSET.kind, entity, valid_on=spring, known_at=earlier)[
                "version_id"
            ]
            == old_ref
        )
        assert _facts(rd, reader, entity, spring, earlier)["value"] == "First"
        new = _publish(e, r, org, _v2(), "v2", spring)
        current = pub.read_active_release(rd, reader, oid, ASSET.channel)
        assert current["id"] == new["release_id"]
        assert current["entries"][0]["canonical"]["schema_version"] == 2
        assert current["entries"][0]["canonical"]["fields"] == patch.fields
        rd.execute("SET TIME ZONE 'Asia/Kathmandu'")
        assert pub.verify_release(rd, reader, old_id)["snapshot_verified"]
        assert pub.read_release(rd, reader, old_id)["entries"] == frozen["entries"]
        assert pub.verify_release(rd, reader, new["release_id"])["valid"]
        history = rd.execute(
            "SELECT prv.canonical_history_checked(%s,'ext_asset',%s)", (reader, entity)
        ).fetchone()[0]
        assert [x["version_id"] for x in history] == [
            v["version_id"] for v in (base, amended, after, may)
        ]


@pytest.mark.parametrize("operation", ["split", "upgrade", "concurrent", "registry"])
def test_repeatable_read_cannot_write_from_a_stale_contract_or_branch(db, operation):
    org = make_org(db, "old-snapshot")
    _install(db, ASSET)
    approve_types(db, org, ASSET)
    oid = org["org_id"]
    et = org["roles"]["editor"]["token"]
    prov = org["prov"]

    def put(conn, key, **kw):
        return put_revision(
            conn,
            et,
            oid,
            ASSET.kind,
            {"name": key},
            observation_id=prov["observation_id"],
            decision_id=prov["decision_id"],
            schema_version=1,
            key=key,
            valid_from_open=True,
            valid_to_open=True,
            **kw,
        )

    with (
        db.connect("editor", autocommit=True) as e,
        db.connect("editor", autocommit=True) as old,
    ):
        original = put(e, "first")
        refs = {
            "entity_id": original["entity_id"],
            "supersedes_version_id": original["version_id"],
        }
        if operation == "registry":
            with db.admin(autocommit=True) as admin:
                admin.execute("SET ROLE andromeda_db2_owner")
                with (
                    pytest.raises(psycopg.errors.SerializationFailure),
                    admin.transaction(),
                ):
                    admin.execute("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ")
                    admin.execute("SELECT pg_current_snapshot()")
                    _install(db, ROOM)
                    _v2().install(admin)
                assert (
                    admin.execute("SELECT count(*) FROM ext.payload").fetchone()[0] == 1
                )
                assert describe(e, et, oid, ROOM.kind)["version"] == 1
                assert describe(e, et, oid, ASSET.kind)["version"] == 1
            return
        with (
            pytest.raises(
                (psycopg.errors.SerializationFailure, psycopg.errors.UniqueViolation)
            ),
            old.transaction(),
        ):
            old.execute("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ")
            old.execute("SELECT pg_current_snapshot()")
            if operation == "split":
                e.execute(
                    "SELECT idn.split_identity(%s,%s,%s,%s,%s::uuid[],%s,clock_timestamp(),'split')",
                    (
                        et,
                        oid,
                        ASSET.kind,
                        original["entity_id"],
                        [uuid4(), uuid4()],
                        _decision(db, org, "split"),
                    ),
                )
            elif operation == "upgrade":
                _install(db, _v2())
            else:
                put(e, "winner", **refs)
            put(old, "stale", **refs)
        with db.admin() as c:
            assert c.execute("SELECT count(*) FROM ext.revision").fetchone()[0] == (
                2 if operation == "concurrent" else 1
            )
