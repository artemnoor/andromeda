"""Portable developer workflow and executable dependency boundaries."""

from __future__ import annotations

import ast
import json
from datetime import datetime
from decimal import Decimal
from pathlib import Path
from uuid import uuid4

import pytest

from andromeda_db2.extensions import (
    Contract,
    ContractError,
    Item,
    Ref,
    install_order,
    prepare,
)
from andromeda_db2.extensions.__main__ import main
from andromeda_db2.extensions.codec import parse_json

PACKAGE = Path(__file__).parents[1]
EXAMPLES = PACKAGE / "examples" / "typed"
ROOM = Contract.load(EXAMPLES / "room.toml")
INSTRUMENT = Contract.load(EXAMPLES / "instrument.toml")


def test_offline_cli_compiles_adapters_in_dependency_order(tmp_path, capsys):
    room, device = map(str, (EXAMPLES / "room.toml", EXAMPLES / "instrument.toml"))
    starter = tmp_path / "starter.toml"
    assert main(["init", "ext_new2", "--channel", "demo", "-o", str(starter)]) == 0
    assert Contract.load(starter).kind == "ext_new2"
    with pytest.raises(SystemExit) as exc:
        main(["init", "ext_other", "--channel", "demo", "-o", str(starter)])
    assert exc.value.code == 2 and Contract.load(starter).kind == "ext_new2"
    assert main(["check", device, room]) == 0
    target = tmp_path / "migration.sql"
    assert main(["compile", device, room, "-o", str(target)]) == 0
    assert target.read_text(encoding="utf-8") == ROOM.sql() + "\n" + INSTRUMENT.sql()
    schema = tmp_path / "schema.json"
    assert main(["schema", device, "-o", str(schema)]) == 0
    data = json.loads(schema.read_text(encoding="utf-8"))
    assert (
        data["additionalProperties"] is False
        and data["properties"]["rooms"]["x-target"] == ROOM.kind
    )
    assert "last_inspection" not in data["required"]
    assert main(["validate", device, str(EXAMPLES / "instruments.jsonl")]) == 0
    capsys.readouterr()
    bad = tmp_path / "rows.jsonl"
    bad.write_text(
        '{"nmae":"not-for-diagnostics","state":"unknown"}\n{"name":1,"name":2}\n{}\n',
        encoding="utf-8",
    )
    assert main(["validate", device, str(bad)]) == 1
    out = capsys.readouterr()
    assert "3 rows, 3 invalid" in out.out
    assert "not-for-diagnostics" not in out.err and "did you mean 'name'" in out.err
    assert (
        "rows.jsonl:2:" in out.err
        and "duplicate key" in out.err
        and "rows.jsonl:3:" in out.err
    )


@pytest.mark.parametrize(
    "rule",
    [
        {"type": "varchar(200)"},
        {"type": "text", "max_length": 0},
        {"type": "integer", "min": 2, "max": 1},
        {"type": "text", "require": True},
        {"type": "reference"},
        {"type": "enum", "values": ["open", "open"]},
        {"type": "decimal", "min": True},
        {"type": "uuid", "evidence": "unknown"},
        {"type": "text", "required": "yes"},
        {"type": "instant", "values": ["now"]},
    ],
)
def test_bad_definition_is_rejected_with_field_path(rule):
    spec = ROOM.spec()
    spec["fields"]["title"] = rule
    with pytest.raises(ContractError, match=r"fields\.title"):
        Contract(spec)


def test_contract_order_and_evolution():
    old = ROOM.spec()
    old["version"] = 2
    old["fields"]["floor"] = {"type": "integer", "required": False}
    new = Contract(old)
    assert new.successor_fields(ROOM) == ["floor"]
    assert install_order([new, ROOM, INSTRUMENT]) == install_order(
        [ROOM, INSTRUMENT, new]
    )
    old["fields"]["name"]["required"] = False
    with pytest.raises(ContractError, match="Incompatible"):
        install_order([Contract(old), ROOM])
    old = ROOM.spec()
    old["fields"]["link"] = {"type": "reference", "target": "ext_instrument"}
    with pytest.raises(ContractError, match="cyclic"):
        install_order([INSTRUMENT, Contract(old)])
    with pytest.raises(ContractError, match="duplicate"):
        install_order([ROOM, ROOM])
    with pytest.raises(ContractError, match="reserved"):
        Contract(ROOM.spec() | {"channel": "publication"})
    old = ROOM.spec()
    old["fields"]["version_id"] = {"type": "uuid"}
    with pytest.raises(ContractError, match="reserved"):
        Contract(old)
    with pytest.raises(ContractError, match="finite"):
        parse_json('{"price":NaN}')


def test_offline_check_does_not_confuse_boolean_number_date_or_unknown():
    contract = Contract(
        {
            "kind": "ext_numbers",
            "channel": "demo",
            "version": 1,
            "fields": {
                "count": {"type": "integer"},
                "price": {"type": "decimal", "min": 0, "max": 10},
                "expiry": {"type": "instant"},
                "day": {"type": "date"},
                "text": {"type": "text"},
                "codes": {"type": "texts"},
                "visible": {"type": "boolean"},
            },
        }
    )
    input_row = parse_json(
        '{"count":5,"price":0.123456789012345678,"day":"2024-02-29",'
        '"expiry":"2025-01-01T04:00:00+04:00","text":"ид","codes":["А"],"visible":false}',
    )
    assert contract.validate(input_row)["price"] == "0.123456789012345678"
    assert contract.json_schema()["properties"]["price"]["oneOf"][0]["maximum"] == 10
    for name, value in (
        ("count", True),
        ("count", 2**63),
        ("price", 0.1),
        ("price", "10.1"),
        ("price", "1e2"),
        ("expiry", datetime(2026, 1, 1)),  # noqa: DTZ001 - intentionally naive input
        ("expiry", "2026-01-01T24:00:00Z"),
        ("day", "2025-02-29"),
        ("text", Decimal(3)),
        ("text", None),
        ("codes", [2]),
        ("visible", 0),
    ):
        errors = contract.errors(input_row | {name: value})
        assert len(errors) == 1 and f"record.{name} " in errors[0]


def test_preflight_has_no_database_dependency():
    observation, decision = uuid4(), uuid4()
    room = Item(
        ROOM, "a", {"name": "A", "organization": uuid4()}, observation, decision
    )
    device = Item(
        INSTRUMENT,
        "b",
        {"name": "B", "rooms": [Ref("a")], "state": "available"},
        observation,
        decision,
    )
    assert prepare([device, room]) == [room, device]
    with pytest.raises(ContractError, match="duplicate key"):
        prepare([room, room])
    with pytest.raises(ContractError, match="unresolved"):
        prepare([device])
    with pytest.raises(ContractError, match="requires a ext_room"):
        prepare([device, Item(INSTRUMENT, "a", device.fields, observation, decision)])
    nested = Contract(
        {
            "kind": "ext_tree",
            "channel": "demo",
            "version": 1,
            "fields": {
                "parent": {"type": "reference", "target": "ext_tree", "required": False}
            },
        }
    )
    with pytest.raises(ContractError, match="cyclic"):
        prepare(
            [
                Item(nested, key, {"parent": Ref(parent)}, observation, decision)
                for key, parent in [("a", "b"), ("b", "a")]
            ]
        )


def test_platform_extensions_do_not_import_academic_writers_or_fixtures():
    package = PACKAGE / "andromeda_db2"
    layers = [
        package / "intake.py",
        package / "operations_identity.py",
        *(package / "extensions").glob("*.py"),
    ]
    for path in layers:
        tree = ast.parse(path.read_text(encoding="utf8"), filename=path.name)
        imports = []
        for node in ast.walk(tree):
            if isinstance(node, ast.Import):
                imports.extend(alias.name for alias in node.names)
            elif isinstance(node, ast.ImportFrom):
                imports.extend(
                    f"{node.module or ''}.{alias.name}" for alias in node.names
                )
        for name in imports:
            assert not {"tests", "adapters", "academic", "bmstu"}.intersection(
                name.split(".")
            ), (path, name)
    # The descriptor compiler and writer are schema-independent. Domain
    # references cross the boundary through registries and owner resolvers.
    for name in ("0012_contract.sql", "0012_writer.sql", "0012_facts.sql"):
        sql = (package / "sql" / name).read_text(encoding="utf8")
        assert "prg." not in sql and "cls." not in sql and "bmstu" not in sql.lower()


def test_checked_business_period_and_decimal_encoding():
    from datetime import date

    from andromeda_db2.extensions import BusinessPeriod, render_json

    assert BusinessPeriod.forever().parameters() == (None, None, True, True)
    assert BusinessPeriod().parameters() == (None, None, False, False)
    with pytest.raises(ContractError, match="nonempty"):
        BusinessPeriod(date(2026, 1, 1), date(2026, 1, 1))
    with pytest.raises(ContractError, match="dated boundary"):
        BusinessPeriod(date(2026, 1, 1), start_open=True)
    with pytest.raises(ContractError, match="numeric"):
        render_json(Decimal("1e1000000000"))
    with pytest.raises(ContractError, match="numeric"):
        render_json(Decimal("1e-16384"))
    exact = Decimal("1.00000000000000001")
    spec = {
        "amount": exact,
        "description": 'A "quoted" line\nα',
        "empty": [],
        "nested": [True, {"min": exact}],
    }
    assert parse_json(render_json(spec)) == spec


def test_field_type_vocabulary_has_metadata_and_inverse():
    from andromeda_db2.extensions.fields import TYPES

    for name, descriptor in TYPES.items():
        field = {"type": name}
        if "values" in descriptor.options:
            field["values"] = ["x"]
        if "target" in descriptor.options:
            field["target"] = "organization"
        c = Contract(
            {
                "kind": "ext_vocab",
                "version": 1,
                "channel": "demo",
                "fields": {"sample": field},
            }
        )
        assert c.json_schema()["properties"]["sample"]["x-evidence"] == "fact"
        assert descriptor.column() is not None
        assert parse_json(c.sql().split("$domain$")[1]) == c.spec()
