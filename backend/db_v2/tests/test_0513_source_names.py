"""Disambiguate the same external codes in independent supplier feeds."""

import json
from datetime import date
from uuid import uuid4

import pytest
from auth_helpers import seed_provenance
from extension_approvals import approve_types
from remediation_helpers import make_org
from test_0513_extensions import _publish, _roles
from test_0513_layout import DATA, LAYOUT, SCHEMA

from andromeda_db2 import operations_publication as pub
from andromeda_db2.extensions import Bundle, Contract, ContractError, Ref, Writer
from andromeda_db2.extensions.__main__ import main


def test_optional_only_schema_requires_a_nonempty_object():
    contract = Contract(
        {
            "kind": "ext_note",
            "channel": "library",
            "version": 1,
            "fields": {"comment": {"type": "text", "required": False}},
        }
    )
    assert contract.errors({}) and not contract.errors({"comment": "Reviewed"})
    shape = contract.json_schema()
    assert shape["required"] == []
    assert shape["minProperties"] == 1


def test_two_sources_can_reuse_a_layout_and_link_the_right_objects(db):
    org = make_org(db, "suppliers")
    et, it, _, rd = _roles(org)
    oid = org["org_id"]
    bundle = Bundle.load(SCHEMA)
    with db.admin() as c:
        c.execute("SET LOCAL ROLE andromeda_db2_owner")
        bundle.install(c)
    approve_types(db, org, *bundle.contracts)

    def inputs(namespace, path, known=None):
        p = seed_provenance(db, oid, org["roles"], label=f"{namespace}-{path.stem}")
        return bundle.read(
            path,
            layout=LAYOUT,
            partial=True,
            known=known,
            namespace=namespace,
            observation_id=p["observation_id"],
            decision_id=p["decision_id"],
        )

    with (
        db.connect("editor", autocommit=True) as e,
        db.connect("importer", autocommit=True) as i,
        db.connect("reviewer", autocommit=True) as r,
        db.connect("reader", autocommit=True) as reader,
    ):
        writer = Writer(oid, e, et, i, it)
        names = ("east", "west")
        shelves = writer.write([x for k in names for x in inputs(k, DATA[1])])
        assert len({v["entity_id"] for v in shelves.values()}) == 4
        with pytest.raises(ContractError, match="unresolved"):
            inputs("wrong", DATA[0], shelves)
        books = [x for k in names for x in inputs(k, DATA[0], shelves)]
        for row in books:
            scope = row.key.split(".", 1)[0]
            assert row.fields["code"] in ("001", "002")
            index = "002" if row.fields["code"] == "001" else "001"
            assert (
                row.fields["shelf"]
                == shelves[f"{scope}.ext_shelf:{index}"]["entity_id"]
            )
        saved = writer.write(books)
        assert writer.write(reversed(books)) == saved
        assert len({v["entity_id"] for v in saved.values()}) == 4
        rid = _publish(e, r, org, books[0].contract, "library", date(2026, 1, 1))[
            "release_id"
        ]
        assert pub.verify_release(reader, rd, rid)["valid"]
        assert len(pub.read_release(reader, rd, rid, exact=True)["entries"]) == 8


def test_two_sources_share_a_target_only_when_explicit(tmp_path, capsys):
    layout = json.loads(LAYOUT.read_text(encoding="utf-8-sig"))
    volumes, shelves = DATA
    layout[shelves.name]["namespace"] = "campus"
    layout[volumes.name].update(
        namespace="provider", link_namespaces={"shelf": "campus"}
    )
    bundle = Bundle.load(SCHEMA)
    rows = bundle.read(
        *DATA, layout=layout, observation_id=uuid4(), decision_id=uuid4()
    )
    book = next(r for r in rows if r.key == "provider.ext_volume:001")
    assert book.fields["shelf"] == Ref("campus.ext_shelf:002")
    with pytest.raises(ContractError, match="namespace"):
        bundle.plan(*DATA, layout=layout, preview=True, namespace="two")
    for value in ({"x": "campus"}, {"shelf": "bad.name"}, ["shelf"]):
        layout[volumes.name]["link_namespaces"] = value
        with pytest.raises(ContractError, match="namespace"):
            bundle.plan(*DATA, layout=layout, preview=True)
    draft = tmp_path / "draft"
    assert (
        main(
            [
                "scaffold",
                str(shelves),
                "--channel",
                "library",
                "--kind",
                "ext_shelf",
                "--key-column",
                "Код",
                "--key-field",
                "code",
                "--separator",
                "semicolon",
                "--namespace",
                "books",
                "-o",
                str(draft),
            ]
        )
        == 0
    )
    assert (
        json.loads((draft / "layout.json").read_text(encoding="utf-8"))[shelves.name][
            "namespace"
        ]
        == "books"
    )
    capsys.readouterr()
    assert (
        main(
            [
                "plan",
                str(volumes),
                str(SCHEMA),
                "--include",
                str(shelves),
                "--layout",
                str(LAYOUT),
                "--preview",
                "--namespace",
                "provider",
            ]
        )
        == 0
    )
    assert json.loads(capsys.readouterr().out)["rows"] == 4


def test_source_namespace_is_explicit_stable_and_unambiguous():
    bundle = Bundle.load(SCHEMA)
    for name in ("", "a.b", "Name", "a:x", 123, True):
        with pytest.raises(ContractError, match="namespace"):
            bundle.plan(*DATA, layout=LAYOUT, preview=True, namespace=name)
    with pytest.raises(ContractError, match="layout"):
        bundle.plan(DATA[0], preview=True, namespace="east")


def test_generate_and_check_an_evidence_map_without_exposing_rows(tmp_path, capsys):
    volumes, shelves = DATA
    template = tmp_path / "input.json"
    commands = [
        "plan",
        str(volumes),
        str(SCHEMA),
        "--include",
        str(shelves),
        "--layout",
        str(LAYOUT),
        "--namespace",
        "books",
    ]
    export = [*commands, "--preview", "--evidence-template", str(template)]
    assert main(export) == 0
    preview = capsys.readouterr().out
    keys = {f"books.ext_{kind}:00{n}" for kind in ("volume", "shelf") for n in (1, 2)}
    assert json.loads(preview)["rows"] == 4 and all(k not in preview for k in keys)
    original = template.read_text(encoding="utf-8")
    assert json.loads(original) == {k: [None, None] for k in keys}
    check = [*commands, "--evidence", str(template)]
    for args in (
        export,
        check,
        [*commands, "--evidence-template", str(template)],
        [*export, "--evidence", str(template)],
    ):
        with pytest.raises(SystemExit) as err:
            main(args)
        assert err.value.code == 2
        capsys.readouterr()
        assert template.read_text(encoding="utf-8") == original
    bound = {k: [str(uuid4()), str(uuid4())] for k in keys}
    template.write_text(json.dumps(bound), encoding="utf-8")
    assert main(check) == 0
    complete = json.loads(capsys.readouterr().out)
    assert complete["rows"] == 4 and "missing" not in complete
    for invalid in (None, {}, [1], {**bound, "unexpected": [1, 2]}):
        template.write_text(json.dumps(invalid), encoding="utf-8")
        with pytest.raises(SystemExit) as err:
            main(check)
        assert err.value.code == 2
        assert "Traceback" not in capsys.readouterr().err


def test_template_never_discards_existing_proof(tmp_path):
    out = tmp_path / "template.json"
    with pytest.raises(ContractError, match="evidence"):
        Bundle.load(SCHEMA).plan(
            *DATA,
            layout=LAYOUT,
            preview=True,
            observation_id=uuid4(),
            evidence_template=out,
        )
    assert not out.exists()


@pytest.mark.parametrize("target_ns", [None, "central"])
def test_reference_array_to_qualified_and_earlier_unqualified_keys(tmp_path, target_ns):
    from test_0513_incremental import _index

    bundle = Bundle(
        [
            *Bundle.load(SCHEMA).contracts,
            Contract(
                {
                    "kind": "ext_route",
                    "channel": "library",
                    "version": 1,
                    "fields": {
                        "shelves": {"type": "references", "target": "ext_shelf"}
                    },
                }
            ),
        ]
    )
    path = tmp_path / "route.csv"
    path.write_text('id;codes\nwalk;"[""002"",""001""]"\n', encoding="utf-8")
    layout = {
        path.name: {
            "kind": "ext_route",
            "version": 1,
            "separator": "semicolon",
            "columns": {"id": "key", "codes": "fields.shelves"},
            "namespace": "provider",
            "local": ["shelves"],
            "link_namespaces": {"shelves": target_ns},
        }
    }
    original = _index()
    prefix = f"{target_ns}." if target_ns else ""
    known = {prefix + k: dict(v, source_key=prefix + k) for k, v in original.items()}
    (row,) = bundle.read(
        path, layout=layout, observation_id=uuid4(), decision_id=uuid4(), known=known
    )
    assert row.key == "provider.ext_route:walk"
    assert row.fields["shelves"] == [
        original[f"ext_shelf:00{n}"]["entity_id"] for n in (2, 1)
    ]
    with pytest.raises(ContractError, match="unresolved"):
        bundle.plan(path, layout=layout, preview=True, known={})
