"""Reviewed binding maps for complete and incremental supplier deliveries."""

import json
from concurrent.futures import ThreadPoolExecutor
from uuid import UUID, uuid4

import pytest
from test_0513_layout import DATA, LAYOUT, LIBRARY, SCHEMA

from andromeda_db2.extensions import (
    Bundle,
    ContractError,
    load_bindings,
    previous_for,
    save_bindings,
)
from andromeda_db2.extensions.__main__ import main


def _prior():
    before = load_bindings(LIBRARY / "shelves.example.json")
    key = "ext_volume:001"
    before[key] = {
        "source_key": key,
        "kind": "ext_volume",
        "entity_id": str(uuid4()),
        "version_id": str(uuid4()),
        "schema_version": 1,
    }
    return before


def _items(previous):
    return Bundle.load(SCHEMA).read(
        DATA[0],
        layout=LAYOUT,
        partial=True,
        prior=previous,
        observation_id=uuid4(),
        decision_id=uuid4(),
    )


def test_known_and_revised_rows_stay_separate(tmp_path, capsys):
    before = _prior()
    first = tmp_path / "первая поставка.json"
    assert save_bindings(first, before) == before
    paths = [
        "plan",
        DATA[0],
        SCHEMA,
        "--layout",
        LAYOUT,
        "--partial",
        "--preview",
        "--prior",
        first,
    ]
    assert main(list(map(str, paths))) == 0
    report = json.loads(capsys.readouterr().out)
    assert report["bindings"] == {"matched": 1, "new": 1, "outside_input": 2}
    assert "ext_volume:001" not in str(report)
    with pytest.raises(SystemExit):
        main(list(map(str, [*paths, "--known", first])))
    prior = load_bindings(first)
    items = _items(prior)
    assert items[0].fields["shelf"] == prior["ext_shelf:002"]["entity_id"]
    assert items[1].fields["shelf"] == prior["ext_shelf:001"]["entity_id"]
    with pytest.raises(ContractError, match="also an input"):
        Bundle.load(SCHEMA).plan(
            DATA[0], layout=LAYOUT, partial=True, known=prior, preview=True
        )
    for bad in ((), ["ext_volume:003"], ["ext_volume:002"] * 2, ["ext_volume:001"]):
        with pytest.raises(ContractError, match="approve exactly"):
            previous_for(items, prior, additions=bad)
    assert previous_for(items, prior, additions={"ext_volume:002"}) == {
        "ext_volume:001": prior["ext_volume:001"],
        "ext_volume:002": None,
    }


@pytest.mark.parametrize(
    "error", ["foreign_key", "duplicate", "type", "version", "uuid"]
)
def test_invalid_map_does_not_get_to_the_writer(tmp_path, error):
    path = tmp_path / "input.json"
    key = "ext_volume:001"
    source = _prior()
    if error == "duplicate":
        path.write_text('{"key": {}, "key": {}}', encoding="utf-8")
        with pytest.raises(ContractError, match="duplicate key"):
            load_bindings(path)
    elif error == "foreign_key":
        source[key] = source["ext_shelf:001"]
        with pytest.raises(ContractError, match="original source key"):
            save_bindings(path, source)
        assert not path.exists()
    else:
        field, value = {
            "type": ("kind", "ext_shelf"),
            "version": ("schema_version", 2),
            "uuid": ("version_id", "x"),
        }[error]
        source[key][field] = value
        with pytest.raises(ContractError, match="matching typed receipt"):
            _items(source)


def test_save_private_projection_and_verify_each_retry(tmp_path):
    base = _prior()
    key = "ext_volume:001"
    new = {
        **base[key],
        "entity_id": UUID(base[key]["entity_id"]),
        "version_id": uuid4(),
        "schema_version": 2,
        "claims": {"private": "not part of this map"},
        "receipts": {"n": 123},
    }
    output = tmp_path / "output.json"

    def persist(_):
        return save_bindings(output, {key: new}, prior=base)

    with ThreadPoolExecutor(max_workers=5) as pool:
        copies = list(pool.map(persist, range(16)))
    actual = load_bindings(output)
    assert all(value == actual for value in copies)
    assert actual.keys() == base.keys()
    assert actual["ext_shelf:002"] == base["ext_shelf:002"]
    assert actual[key] == {
        **base[key],
        "schema_version": 2,
        "version_id": str(new["version_id"]),
    }
    assert "private" not in output.read_text(encoding="utf-8")
    initial_bytes = output.read_bytes()
    with pytest.raises(FileExistsError):
        save_bindings(output, base)
    for change in ({"entity_id": uuid4()}, {"kind": "ext_another"}):
        with pytest.raises(ContractError):
            save_bindings(tmp_path / "bad.json", {key: {**new, **change}}, prior=base)
    with pytest.raises(ContractError):
        save_bindings(tmp_path / "older.json", base, prior=actual)
    assert list(tmp_path.iterdir()) == [output]
    assert output.read_bytes() == initial_bytes
