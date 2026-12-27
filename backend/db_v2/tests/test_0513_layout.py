"""Ordinary exports with no artificial identifiers or renamed source columns."""

import json
from datetime import date
from decimal import Decimal
from pathlib import Path
from uuid import uuid4

import pytest
from auth_helpers import seed_provenance
from extension_approvals import approve_types
from remediation_helpers import make_org
from test_0513_extensions import _publish, _roles

from andromeda_db2 import operations_publication as pub
from andromeda_db2.extensions import Bundle, Contract, ContractError, Ref, Writer
from andromeda_db2.extensions.__main__ import main

LIBRARY = Path(__file__).parents[1] / "examples/library"
DATA = LIBRARY / "volumes.tsv", LIBRARY / "shelves.csv"
SCHEMA = LIBRARY / "contracts"
LAYOUT = LIBRARY / "layout.json"
KEYS = {f"ext_{kind}:00{n}" for kind in ("shelf", "volume") for n in (1, 2)}


def test_scaffold_only_needs_a_header(tmp_path, capsys):
    source, draft = tmp_path / "source.csv", tmp_path / "start"
    source.write_text(
        "Код;Зал;column_2;kind;price\n0001;Круглый;007;Рукописи;0.005\n",
        encoding="utf-8-sig",
    )
    args = [
        "scaffold",
        str(source),
        "--key-column",
        "Код",
        "--key-field",
        "code",
        "--kind",
        "ext_room",
        "--channel",
        "archive",
        "--separator",
        "semicolon",
        "-o",
        str(draft),
    ]
    assert main(args) == 0
    schema = draft / "contracts"
    mapping = draft / "layout.json"
    original = mapping.read_bytes()
    assert "Круглый" not in original.decode("utf8")
    bundle = Bundle.load(schema)
    contract = bundle.contracts[0]
    assert all(v["type"] == "text" for v in contract.spec()["fields"].values())
    assert len(contract.spec()["fields"]) == 5
    (first,) = bundle.read(
        source, layout=mapping, observation_id=uuid4(), decision_id=uuid4()
    )
    assert first.key == "ext_room:0001" and first.fields["code"] == "0001"
    assert first.fields["column_2"] == "007" and first.fields["price"] == "0.005"
    mapping.write_text("custom", encoding="utf-8")
    with pytest.raises(SystemExit) as exc:
        main(args)
    assert exc.value.code == 2 and mapping.read_text(encoding="utf-8") == "custom"
    capsys.readouterr()
    # Restore the original generated layout for offline planning.
    mapping.write_bytes(original)
    assert (
        main(["plan", str(source), str(schema), "--layout", str(mapping), "--preview"])
        == 0
    )
    assert json.loads(capsys.readouterr().out)["missing"] == {
        "decision_id": 1,
        "observation_id": 1,
    }
    source.write_text("Код;X;X\n", encoding="utf8")
    with pytest.raises(SystemExit):
        main([*args[:-1], str(tmp_path / "invalid")])
    assert not (tmp_path / "invalid").exists()


def test_preview_is_not_a_writable_batch(capsys):
    bundle = Bundle.load(SCHEMA)
    args = [
        "plan",
        str(DATA[0]),
        str(SCHEMA),
        "--include",
        str(DATA[1]),
        "--layout",
        str(LAYOUT),
    ]
    with pytest.raises(SystemExit):
        main(args)
    assert "missing decision_id, observation_id" in capsys.readouterr().err
    assert main([*args, "--preview"]) == 0
    out = capsys.readouterr().out
    assert "Атлас" not in out and "001" not in out
    assert json.loads(out) == {
        "preview": True,
        "channels": ["library"],
        "prerequisites": [],
        "versions": {"ext_shelf@1": 2, "ext_volume@1": 2},
        "rows": 4,
        "missing": {"observation_id": 4, "decision_id": 4},
    }
    preview = bundle.plan(*DATA, layout=LAYOUT, preview=True, decision_id=uuid4())
    assert preview["missing"] == {"observation_id": 4, "decision_id": 0}
    with pytest.raises(ContractError, match="missing"):
        bundle.read(*DATA, layout=LAYOUT)
    with pytest.raises(ContractError, match="UUID"):
        bundle.plan(*DATA, layout=LAYOUT, preview=True, decision_id="bad")
    mapping = {k: (uuid4(), uuid4()) for k in KEYS}
    items = bundle.read(*DATA, layout=LAYOUT, evidence=mapping)
    assert {row.key for row in items} == KEYS
    assert all(
        mapping[row.key] == (row.observation_id, row.decision_id) for row in items
    )
    first = next(i for i in items if i.key == "ext_volume:001")
    assert first.fields["shelf"] == Ref("ext_shelf:002")
    assert first.fields["price"] == "0.010000000000000001"
    with pytest.raises(ContractError, match="exactly"):
        bundle.read(
            *DATA, layout=LAYOUT, evidence={**mapping, "other": (uuid4(), uuid4())}
        )
    mapping.pop("ext_shelf:001")
    with pytest.raises(ContractError, match="missing evidence"):
        bundle.read(*DATA, layout=LAYOUT, evidence=mapping)


def test_preview_requires_all_real_ids_or_no_id(tmp_path):
    source = tmp_path / "shelf.jsonl"
    row = {"kind": "ext_shelf", "key": "x", "fields": {"label": "A"}}
    bundle = Bundle.load(SCHEMA)
    for value in (
        None,
        "bad",
        False,
        {},
        "1234-5678123456781234567812345678",
        12345678901234567890123456789012,
    ):
        source.write_text(json.dumps({**row, "decision_id": value}), encoding="utf-8")
        with pytest.raises(ContractError):
            bundle.plan(source, preview=True)
        with pytest.raises(ContractError):
            bundle.read(source, observation_id=uuid4())
    source.write_text(
        json.dumps({**row, "observation_id": str(uuid4())}), encoding="utf8"
    )
    with pytest.raises(ContractError, match="conflicts"):
        bundle.read(source, evidence={"x": (uuid4(), uuid4())})


@pytest.mark.parametrize(
    "change",
    [
        {"version": 2},
        {"local": ["title"]},
        {"local": ["shelf", "shelf"]},
        {"separator": "pipe"},
        {"kind": "missing"},
        {"columns": {"Код": "key"}},
        {"versions": 1},
    ],
)
def test_layout_rejects_mistakes_in_preview(change):
    mapping = json.loads(LAYOUT.read_text(encoding="utf-8"))
    mapping["volumes.tsv"].update(change)
    with pytest.raises(ContractError, match="volumes.tsv"):
        Bundle.load(SCHEMA).plan(*DATA, layout=mapping, preview=True)


def test_exact_layout_and_source_diagnostics(tmp_path):
    bundle = Bundle.load(SCHEMA)
    with pytest.raises(ContractError, match="each distinct"):
        bundle.plan(DATA[0], layout=LAYOUT, preview=True)
    with pytest.raises(ContractError, match="global"):
        bundle.plan(*DATA, layout=LAYOUT, preview=True, columns={})
    wrong = tmp_path / DATA[0].name
    text = DATA[0].read_text(encoding="utf8")
    wrong.write_text(text.replace("\t002\t", "\t999\t"), encoding="utf-8")
    with pytest.raises(ContractError, match=r"volumes.tsv row 1.*unresolved"):
        bundle.plan(wrong, DATA[1], layout=LAYOUT, preview=True)
    wrong.write_text(text.replace("\t3\t", "\t-1\t"), encoding="utf-8")
    with pytest.raises(ContractError, match=r"volumes.tsv row 1.*copies"):
        bundle.plan(wrong, DATA[1], layout=LAYOUT, preview=True)


def test_layout_preserves_source_key_and_rejects_noncanonical_ids(tmp_path):
    kind = "ext_collection"
    bundle = Bundle(
        [
            Contract(
                {
                    "kind": kind,
                    "version": 1,
                    "channel": "library",
                    "fields": {"code": {"type": "text"}, "year": {"type": "integer"}},
                }
            )
        ]
    )
    path = tmp_path / "source.csv"
    spec = {
        "kind": kind,
        "version": 1,
        "key_field": "code",
        "columns": {"Код": "key", "Год": "fields.year", "Решение": "decision_id"},
    }
    mapping = {path.name: spec}

    def source(decision):
        path.write_text(f"Код,Год,Решение\n0003,2026,{decision}\n", encoding="utf-8")

    source(uuid4())
    (row,) = bundle.read(path, layout=mapping, observation_id=uuid4())
    assert row.key == "ext_collection:0003" and row.fields == {
        "year": 2026,
        "code": "0003",
    }
    source("1234-5678123456781234567812345678")
    with pytest.raises(ContractError, match="UUID"):
        bundle.plan(path, layout=mapping, preview=True)
    with pytest.raises(ContractError, match="UUID"):
        bundle.read(path, layout=mapping, observation_id=uuid4())
    duplicate = {**spec, "columns": {**spec["columns"], "Год": "fields.code"}}
    with pytest.raises(ContractError, match="key_field"):
        bundle.plan(path, layout={path.name: duplicate}, preview=True)
    for name in ("year", None, "missing"):
        with pytest.raises(ContractError, match="key_field"):
            bundle.plan(
                path, layout={path.name: {**spec, "key_field": name}}, preview=True
            )


def test_self_links_and_lists_use_literal_codes(tmp_path):
    kind = "ext_collection"
    bundle = Bundle(
        [
            Contract(
                {
                    "kind": kind,
                    "version": 1,
                    "channel": "library",
                    "fields": {
                        "label": {"type": "text"},
                        "children": {
                            "type": "references",
                            "target": kind,
                            "required": False,
                        },
                    },
                }
            )
        ]
    )
    path = tmp_path / "list.csv"
    # '@' and leading zeros are literal source data in explicit local columns.
    source = 'code;name;links\nroot;A;"[""@x"",""01""]"\n01;B;\n@x;C;\n'
    path.write_text(source, encoding="utf-8")
    layout = {
        path.name: {
            "kind": kind,
            "version": 1,
            "separator": "semicolon",
            "columns": {
                "code": "key",
                "name": "fields.label",
                "links": "fields.children",
            },
            "local": ["children"],
        }
    }
    rows = bundle.read(path, layout=layout, observation_id=uuid4(), decision_id=uuid4())
    assert rows[-1].fields["children"] == [
        Ref("ext_collection:@x"),
        Ref("ext_collection:01"),
    ]
    for invalid in ("@x", "root", "", "missing"):
        path.write_text(source.replace('""01""', f'""{invalid}""'), encoding="utf-8")
        with pytest.raises(ContractError):
            bundle.plan(path, preview=True, layout=layout)


def test_compose_ordinary_tables_then_publish_and_replay(db):
    org = make_org(db, "library")
    et, it, _, rd = _roles(org)
    bundle = Bundle.load(SCHEMA)
    with db.admin() as c:
        c.execute("SET ROLE andromeda_db2_owner")
        bundle.install(c)
    approve_types(db, org, *bundle.contracts)
    evidence = {}
    for key in sorted(KEYS):
        row = seed_provenance(db, org["org_id"], org["roles"], label=key)
        evidence[key] = (row["observation_id"], row["decision_id"])
    items = bundle.read(*DATA, layout=LAYOUT, evidence=evidence)
    with (
        db.connect("editor", autocommit=True) as e,
        db.connect("importer", autocommit=True) as i,
        db.connect("reviewer", autocommit=True) as r,
        db.connect("reader", autocommit=True) as reader,
    ):
        writer = Writer(org["org_id"], e, et, i, it)
        result = writer.write(items)
        assert (
            writer.write(bundle.read(*reversed(DATA), layout=LAYOUT, evidence=evidence))
            == result
        )
        assert sum(len(v["receipts"]) for v in result.values()) == 13
        contract = next(c for c in bundle.contracts if c.kind == "ext_volume")
        release = _publish(e, r, org, contract, "books", date(2026, 12, 1))
        assert release["entry_counts"] == {"ext_shelf": 2, "ext_volume": 2}
        active = pub.read_active_release(
            reader, rd, org["org_id"], "library", exact=True
        )
        assert active["id"] == release["release_id"]
        values = [entry["canonical"]["fields"] for entry in active["entries"]]
        atlas = next(v for v in values if "price" in v)
        assert atlas["price"] == Decimal("0.010000000000000001")
        assert atlas["code"] == "001"
        assert atlas["shelf"] == result["ext_shelf:002"]["entity_id"]
        assert pub.verify_release(reader, rd, active["id"])["valid"]
