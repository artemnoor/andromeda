"""One typed input, three transports. Parsers must not fabricate facts or defaults."""

import csv
import json
from pathlib import Path
from uuid import uuid4

import pytest

from andromeda_db2.extensions import Bundle, Contract, ContractError
from andromeda_db2.extensions.__main__ import main

EXAMPLE = Path(__file__).parents[1] / "examples/typed"


def test_references_between_tables_match_jsonl_and_cli(tmp_path, capsys):
    bundle = Bundle.load(EXAMPLE)
    rooms, instruments = EXAMPLE / "rooms.csv", EXAMPLE / "instruments.csv"
    original = bundle.read(EXAMPLE / "batch.jsonl")
    rows = bundle.read(instruments, rooms)
    assert [r.key for r in rows] == ["room-a", "analyzer"]
    assert rows == original == bundle.read(rooms, instruments)
    assert main(["plan", str(instruments), str(EXAMPLE), "--include", str(rooms)]) == 0
    assert json.loads(capsys.readouterr().out) == bundle.plan(EXAMPLE / "batch.jsonl")
    out = tmp_path / "edit.tsv"
    assert (
        main(
            [
                "template",
                str(EXAMPLE / "room.toml"),
                "--separator",
                "tab",
                "-o",
                str(out),
            ]
        )
        == 0
    )
    with out.open(encoding="utf-8", newline="") as src:
        names, seed = csv.reader(src, delimiter="\t")
    assert len(names) == len(seed) and names[-3:] == [
        "fields.capacity",
        "fields.name",
        "fields.organization",
    ]
    assert seed[:2] == ["ext_room", "1"] and not any(seed[2:])
    with pytest.raises(SystemExit):
        main(["template", str(EXAMPLE / "instrument.toml"), "-o", str(out)])
    assert "ext_room" in out.read_text(encoding="utf-8")


def test_local_columns_and_tsv_optional_fields(tmp_path):
    contract = Contract(
        {
            "kind": "ext_meter",
            "channel": "readings",
            "version": 1,
            "fields": {
                "key": {"type": "text"},
                "amount": {"type": "decimal"},
                "on": {"type": "boolean"},
                "tags": {"type": "texts", "required": False},
                "n": {"type": "integer"},
            },
        }
    )
    package = Bundle([contract])
    names = {
        "Ид": "key",
        "Инвентарный код": "fields.key",
        "Показание": "fields.amount",
        "Включён": "fields.on",
        "Пломбы": "fields.tags",
        "Номер": "fields.n",
    }
    table = tmp_path / "readings.csv"
    with table.open("w", encoding="utf-8-sig", newline="") as dest:
        writer = csv.writer(dest, delimiter=";")
        writer.writerow(names)
        writer.writerow(
            ["01", "0007", "12.000000000000007", "false", '["a","b"]', "-2"]
        )
        writer.writerow(["02", "0012", "0", "true", "", "0"])
    kwargs = {"observation_id": uuid4(), "decision_id": uuid4()}
    first, second = package.read(table, delimiter=";", columns=names, **kwargs)
    assert first.fields == {
        "key": "0007",
        "amount": "12.000000000000007",
        "on": False,
        "tags": ["a", "b"],
        "n": -2,
    }
    assert second.fields == {"key": "0012", "amount": "0", "on": True, "n": 0}
    assert first.valid_from is None and not first.valid_from_open
    tsv = tmp_path / "data.tsv"
    tsv.write_text(
        "key\tfields.key\tfields.amount\tfields.on\tfields.n\n02\t0012\t0\ttrue\t0\n",
        encoding="utf8",
    )
    assert package.read(tsv, **kwargs) == [second]
    with pytest.raises(ContractError, match="missing input"):
        package.read(table, delimiter=";", columns=names | {"Нет": "key"}, **kwargs)
    with pytest.raises(ContractError, match="duplicate"):
        package.read(
            table, delimiter=";", columns=names | {"Ид": "fields.key"}, **kwargs
        )


def test_refuse_shifted_duplicate_unknown_and_ambiguous_cells(tmp_path):
    bundle = Bundle.load(EXAMPLE / "room.toml")
    path = tmp_path / "test.csv"
    header = "key,fields.organization,fields.name,fields.capacity,valid_from_open"
    kwargs = {"observation_id": uuid4(), "decision_id": uuid4()}
    base = f"A,{uuid4()},private-value"
    for text, reason in (
        (header + ",fields.name\n", "duplicate"),
        (header + ",fields.nmae\n", "unknown"),
        (header + f"\n{base},42\n", "expected 5"),
        (header + f"\n{base},001,true\n", "integer"),
        (header + f"\n{base},42,1\n", "boundary"),
        (header + f"\n{base},42,yes\n", "boolean"),
        (header + f'\n{base},42,"yes\n', "malformed"),
        (header + "\n", "empty"),
    ):
        path.write_text(text, encoding="utf-8")
        with pytest.raises(ContractError, match=reason) as exc:
            bundle.read(path, **kwargs)
        assert "private-value" not in str(exc.value)


def test_linked_inputs_can_have_different_headings(tmp_path, capsys):
    package = Bundle.load(EXAMPLE)
    instruments = tmp_path / "a.csv"
    rooms = tmp_path / "b.csv"
    instruments.write_text(
        (EXAMPLE / "instruments.csv")
        .read_text(encoding="utf-8")
        .replace("fields.rooms", "Аудитории"),
        encoding="utf-8",
    )
    rooms.write_text(
        (EXAMPLE / "rooms.csv")
        .read_text(encoding="utf-8")
        .replace("fields.capacity", "Вместимость"),
        encoding="utf-8",
    )
    mapping = {"Аудитории": "fields.rooms", "Вместимость": "fields.capacity"}
    expected = package.read(EXAMPLE / "batch.jsonl")
    assert package.read(instruments, rooms, columns=mapping) == expected
    mapping_path = tmp_path / "columns.json"
    mapping_path.write_text(json.dumps(mapping, ensure_ascii=False), encoding="utf-8")
    assert (
        main(
            [
                "plan",
                str(instruments),
                str(EXAMPLE),
                "--include",
                str(rooms),
                "--columns",
                str(mapping_path),
            ]
        )
        == 0
    )
    assert json.loads(capsys.readouterr().out) == package.plan(EXAMPLE / "batch.jsonl")
    one = tmp_path / "instrument.jsonl"
    one.write_text(
        (EXAMPLE / "batch.jsonl").read_text(encoding="utf-8").splitlines()[0],
        encoding="utf-8",
    )
    assert (
        package.read(one, rooms, columns={"Вместимость": "fields.capacity"}) == expected
    )
    with pytest.raises(ContractError, match="missing input"):
        package.read(one, rooms, columns=mapping)


def test_placeholder_never_shadows_a_real_uuid():
    from dataclasses import replace
    from uuid import UUID

    from andromeda_db2.extensions import Ref, prepare

    room, instrument = Bundle.load(EXAMPLE).read(EXAMPLE / "batch.jsonl")
    linked = replace(
        instrument, fields=instrument.fields | {"rooms": [Ref(room.key), UUID(int=1)]}
    )
    assert prepare([room, linked]) == [room, linked]
    # The same two references do collide when the local item names that exact entity.
    with pytest.raises(ContractError, match="rooms"):
        prepare([replace(room, entity_id=UUID(int=1)), linked])
