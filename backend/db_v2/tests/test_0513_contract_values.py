"""Keep the offline compiler, the installed catalog and the SQL writers in agreement."""

from datetime import date
from decimal import Decimal
from uuid import uuid4

import psycopg
import pytest
from alembic.autogenerate import compare_metadata
from alembic.runtime.migration import MigrationContext
from extension_approvals import approve_types
from psycopg.types.json import Jsonb
from remediation_helpers import make_org
from sqlalchemy import create_engine
from test_0513_extensions import _forever, _install, _publish, _roles

from andromeda_db2 import operations_publication as pub
from andromeda_db2.extensions import (
    Contract,
    ContractError,
    Writer,
    builtin_kinds,
    put_revision,
)
from andromeda_db2.migrations.autogen import include_object, metadata_for
from andromeda_db2.models import Base
from andromeda_db2.operations_identity import split_writers

RULE = Contract(
    {
        "kind": "ext_calendar_slot",
        "channel": "calendar",
        "version": 1,
        "fields": {
            "start": {"type": "instant"},
            "end": {"type": "instant", "after": "start"},
            "amount": {"type": "decimal", "min": 0},
            "persons": {"type": "integer", "min": 1},
            "day": {"type": "date"},
            "ref": {"type": "uuid"},
            "tags": {"type": "texts", "required": False},
            "state": {"type": "enum", "values": ["ready", "pending"]},
        },
    }
)


def test_installation_refuses_unusable_contracts(db):
    bad_fields = [
        (
            {"org": {"type": "reference", "target": "organisaton"}},
            "organization",
            "23503",
        ),
        ({"n": {"type": "integer", "min": 2**63}}, "int64", "23514"),
        ({"n": {"type": "integer", "min": 0.1, "max": 0.2}}, "int64", "23514"),
        ({"n": {"type": "date", "after": "missing"}}, "same type", "23514"),
        (
            {"n": {"type": "date", "after": "m"}, "m": {"type": "instant"}},
            "same type",
            "23514",
        ),
        (
            {"n": {"type": "date", "after": "m"}, "m": {"type": "date", "after": "n"}},
            "cycle",
            "23514",
        ),
        ({"n": {"type": "integer", "after": "n"}}, "cycle", "23514"),
    ]
    with db.admin() as c:
        c.execute("SET ROLE andromeda_db2_owner")
        for fields, message, state in bad_fields:
            spec = RULE.spec() | {"fields": fields}
            with pytest.raises(ContractError, match=message):
                Contract(spec)
            with pytest.raises(psycopg.Error) as err, c.transaction():
                c.execute("SELECT ext.install(%s)", (Jsonb(spec),))
            assert err.value.sqlstate == state, err.value
        assert c.execute("SELECT count(*) FROM ext.contract").fetchone() == (0,)
        assert c.execute("SELECT count(*) FROM ext.domain_type").fetchone() == (0,)
        db_map = dict(
            c.execute("SELECT writer,kind FROM idn.builtin_writer").fetchall()
        )
        assert sorted(set(db_map.values())) == list(builtin_kinds())
        assert set(split_writers(c)) == set(db_map)
        assert db_map["joint_program"] == db_map["program"] == "program"
        assert RULE.json_schema()["properties"]["end"]["x-after"] == "start"
        RULE.install(c)


def test_typed_replay_and_strict_inputs(db):
    _install(db, RULE)
    org = make_org(db, "reservations")
    approve_types(db, org, RULE)
    oid = org["org_id"]
    et, it, _rt, reader = _roles(org)
    start = "2026-03-01T04:30:00+03:00"
    price = Decimal("101.9999999999999999900")
    original = {
        "start": start,
        "end": "2026-03-01T02:00:00Z",
        "amount": str(price),
        "persons": 2,
        "day": "2026-03-01",
        "ref": str(uuid4()),
        "state": "ready",
    }
    same = original | {
        "start": "2026-03-01T01:30:00Z",
        "ref": original["ref"].upper(),
        "amount": "101.99999999999999999",
    }
    with (
        db.connect("editor", autocommit=True) as e,
        db.connect("importer", autocommit=True) as i,
        db.connect("reader", autocommit=True) as rd,
        db.connect("reviewer", autocommit=True) as r,
    ):

        def put(fields):
            return put_revision(
                e,
                et,
                oid,
                RULE.kind,
                fields,
                key="slot-1",
                schema_version=1,
                decision_id=org["prov"]["decision_id"],
                observation_id=org["prov"]["observation_id"],
                valid_from_open=True,
                valid_to_open=True,
            )

        for patch in (
            {"end": "2026-03-01T01:30:00Z"},
            {"end": "2026-03-01T02:00:00+01:00"},
            {"end": "2026-03-01T25:00:00Z"},
            {"start": "2026-03-01T00:00:00"},
            {"start": "2026-03-01T00:00:00+16:00"},
            {"day": "2025-02-29"},
            {"amount": "-0.0001"},
            {"amount": "NaN"},
            {"persons": True},
            {"persons": "1"},
            {"persons": 2**63},
            {"persons": 0},
            {"tags": []},
            {"tags": [""]},
            {"state": "other"},
            {"state": None},
            {"ref": "1234"},
            {"extra": "value"},
        ):
            candidate = original | patch
            assert RULE.errors(candidate), patch.keys()
            with pytest.raises(psycopg.errors.CheckViolation):
                put(candidate)
        first = put(original)
        assert first["ordinal"] == 1
        e.execute("SET TIME ZONE 'Asia/Tokyo'")
        e.execute("SET DateStyle='German, DMY'")
        assert put(same) == first
        with pytest.raises(psycopg.Error, match="idempoten"):
            put(same | {"persons": 3})
        writer = Writer(oid, e, et, i, it)
        data = writer.write([_forever(org, RULE, "slot-1", same)])
        assert data["slot-1"]["version_id"] == first["version_id"]
        assert writer.write([_forever(org, RULE, "slot-1", original)]) == data
        released = _publish(e, r, org, RULE, "slots", date(2026, 3, 1))
        doc = pub.read_release(rd, reader, released["release_id"], exact=True)
        now = rd.execute("SELECT clock_timestamp()").fetchone()[0]
        for release in (
            doc,
            pub.read_active_release(rd, reader, oid, RULE.channel, exact=True),
            pub.read_release_at(rd, reader, oid, RULE.channel, now, exact=True),
        ):
            assert release["entries"] == doc["entries"]
            value = release["entries"][0]["canonical"]["fields"]["amount"]
            assert isinstance(value, Decimal) and value == price
        assert isinstance(rd.execute("SELECT '1.1'::jsonb").fetchone()[0], float)
    with db.admin() as c:
        assert c.execute("SELECT count(*) FROM ext.revision").fetchone() == (1,)


def test_orm_includes_installed_versions_and_detects_real_drift(db):
    newer = Contract(
        RULE.spec()
        | {"version": 2, "fields": RULE.spec()["fields"] | {"note": {"type": "text"}}}
    )
    _install(db, RULE, newer)
    engine = create_engine(
        db.admin_dsn.replace("postgresql://", "postgresql+psycopg://", 1)
    )
    try:
        with engine.connect() as conn:
            mc = MigrationContext.configure(
                conn,
                opts={
                    "include_schemas": True,
                    "include_object": include_object,
                    "compare_type": True,
                },
            )
            assert any(
                row[0] == "remove_table" and row[1].name == "ext_calendar_slot_v1"
                for row in compare_metadata(mc, Base.metadata)
            )
            metadata = metadata_for(conn)
            assert "ext.ext_calendar_slot_v1" not in Base.metadata.tables
            assert "ext.ext_calendar_slot_v2" in metadata.tables
            assert compare_metadata(mc, metadata) == []
            conn.exec_driver_sql(
                "ALTER TABLE ext.ext_calendar_slot_v2 ADD COLUMN drift integer"
            )
            diff = compare_metadata(mc, metadata_for(conn))
            assert any(
                row[0] == "remove_column" and row[3].name == "drift" for row in diff
            )
    finally:
        engine.dispose()


def test_failed_second_phase_preserves_exact_versions_and_resume(db):
    from test_0513_extensions import ASSET

    _install(db, ASSET)
    org = make_org(db, "resume")
    approve_types(db, org, ASSET)
    other = make_org(db, "wrong-import")
    oid = org["org_id"]
    et, it, _rt, _ = _roles(org)
    items = [_forever(org, ASSET, key, {"name": key}) for key in ("first", "second")]
    with (
        db.connect("editor", autocommit=True) as e,
        db.connect("importer", autocommit=True) as i,
        db.connect("reviewer", autocommit=True) as reviewer,
    ):
        bad = Writer(oid, e, et, i, other["roles"]["importer"]["token"])
        with pytest.raises(psycopg.errors.InsufficientPrivilege) as err:
            bad.write(items)
        assert any("observation" in msg for msg in err.value.__notes__)
        with db.admin() as c:
            initial = {
                str(x[0]) for x in c.execute("SELECT version_id FROM ext.revision")
            }
            assert len(initial) == 2
            assert c.execute(
                "SELECT count(*) FROM prv.accepted_fact WHERE canonical_version_id=ANY(%s::uuid[])",
                (list(initial),),
            ).fetchone() == (0,)
        writer = Writer(oid, e, et, i, it)
        result = writer.write(items)
        assert initial == {x["version_id"] for x in result.values()}
        assert writer.write(items) == result
        assert _publish(e, reviewer, org, ASSET, "resume", date(2026, 1, 1))[
            "entry_counts"
        ] == {ASSET.kind: 2}


def test_decimal_bounds_survive_json_toml_and_installed_descriptor(db, tmp_path):
    from andromeda_db2.extensions import describe
    from andromeda_db2.extensions.__main__ import main
    from andromeda_db2.extensions.codec import parse_json

    org = make_org(db, "precision")
    lower = Decimal("1.00000000000000001")
    spec = {
        "kind": "ext_exact_price",
        "channel": "pricing",
        "version": 1,
        "fields": {"amount": {"type": "decimal", "min": lower}},
    }
    file = tmp_path / "exact.json"
    file.write_text(
        '{"kind":"ext_exact_price","channel":"pricing","version":1,"fields":{"amount":{"type":"decimal","min":1.00000000000000001}}}',
        encoding="utf-8",
    )
    toml = tmp_path / "exact.toml"
    toml.write_text(
        'kind = "ext_exact_price"\nchannel = "pricing"\nversion = 1\n[fields.amount]\ntype = "decimal"\nmin = 1.00000000000000001\n',
        encoding="utf-8",
    )
    contract = Contract.load(file)
    assert contract.errors({"amount": "1"})
    assert Contract.load(toml).spec() == contract.spec() == spec
    assert Contract(spec).sql() == contract.sql()
    target = tmp_path / "schema.json"
    assert main(["schema", str(file), "-o", str(target)]) == 0
    schema = parse_json(target.read_text(encoding="utf-8"))
    assert schema["properties"]["amount"]["oneOf"][0]["minimum"] == lower
    _install(db, contract)
    approve_types(db, org, contract)
    with db.connect("editor", autocommit=True) as e:
        oid = org["org_id"]
        token = org["roles"]["editor"]["token"]
        installed = describe(e, token, oid, contract.kind)
        assert installed["fields"] == spec["fields"]

        def write(amount):
            return put_revision(
                e,
                token,
                oid,
                contract.kind,
                {"amount": amount},
                schema_version=1,
                observation_id=org["prov"]["observation_id"],
                decision_id=org["prov"]["decision_id"],
                key="first",
            )

        with pytest.raises(psycopg.errors.CheckViolation, match="out_of_range"):
            write(1)
        assert write(lower)["schema_digest"] == installed["schema_digest"]


def test_writer_rejects_mismatched_declaration_before_persisting(db):
    from test_0513_extensions import ASSET

    spec = ASSET.spec()
    spec["fields"]["name"]["evidence"] = "row"
    installed = Contract(spec)
    _install(db, installed)
    org = make_org(db, "wrong-evidence")
    approve_types(db, org, installed)
    et, it, _, _ = _roles(org)
    wrong = _forever(org, ASSET, "asset", {"name": "item"})
    correct = _forever(org, installed, "asset-2", {"name": "item"})
    with (
        db.connect("editor", autocommit=True) as e,
        db.connect("importer", autocommit=True) as i,
    ):
        writer = Writer(org["org_id"], e, et, i, it)
        with pytest.raises(psycopg.errors.CheckViolation, match="contract_mismatch"):
            writer.write([wrong])
        with pytest.raises(ContractError, match="conflicting declarations"):
            writer.write([correct, wrong])
        with db.admin() as c:
            assert c.execute("SELECT count(*) FROM ext.revision").fetchone() == (0,)
        found = Contract.from_installed(e, et, org["org_id"], ASSET.kind, 1)
        assert found.spec() == installed.spec()
        assert writer.write([correct])["asset-2"]["receipts"] == {}


def test_wide_decimal_schema_import_and_exact_publication(db):
    from andromeda_db2.extensions import render_json, value_at
    from andromeda_db2.extensions.codec import parse_json

    org = make_org(db, "wide")
    oid = org["org_id"]
    huge = Decimal("1e4300")
    spec = {
        "kind": "ext_wide",
        "channel": "archive",
        "version": 1,
        "fields": {"amount": {"type": "decimal", "min": huge}},
    }
    contract = Contract(spec)
    _install(db, contract)
    approve_types(db, org, contract)
    et, it, _, reader = _roles(org)
    with (
        db.connect("editor", autocommit=True) as e,
        db.connect("importer", autocommit=True) as i,
        db.connect("reviewer", autocommit=True) as r,
        db.connect("reader", autocommit=True) as rd,
    ):
        assert Contract.from_installed(e, et, oid, contract.kind).spec() == spec
        assert (
            parse_json(render_json(contract.json_schema()))["properties"]["amount"][
                "x-min"
            ]
            == huge
        )
        writer = Writer(oid, e, et, i, it)
        data = writer.write([_forever(org, contract, "wide", {"amount": huge})])
        assert (
            writer.write([_forever(org, contract, "wide", {"amount": 10**4300})])
            == data
        )
        released = _publish(e, r, org, contract, "wide", date(2026, 1, 1))
        doc = pub.read_release(rd, reader, released["release_id"], exact=True)
        amount = doc["entries"][0]["canonical"]["fields"]["amount"]
        assert isinstance(amount, Decimal) and amount == huge
        now = rd.execute("select clock_timestamp()").fetchone()[0]
        hist = value_at(
            rd,
            reader,
            contract.kind,
            data["wide"]["entity_id"],
            valid_on=date(2026, 1, 1),
            known_at=now,
        )
        assert hist["canonical_json"]["fields"]["amount"] == huge
