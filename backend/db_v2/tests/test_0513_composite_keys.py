"""Onboard delimited tables with overlapping codes and compound foreign keys."""

import csv
import json
from dataclasses import replace
from datetime import UTC, date, datetime
from pathlib import Path
from uuid import uuid4

import pytest
from extension_approvals import approve_types
from remediation_helpers import make_org
from test_0513_extensions import _publish, _roles

from andromeda_db2 import operations_publication as pub
from andromeda_db2.extensions import (
    Bundle,
    Column,
    ContractError,
    Ref,
    Writer,
)
from andromeda_db2.extensions.__main__ import main
from andromeda_db2.extensions.layout import scaffold
from andromeda_db2.sources import CapturedFile, claim_files

FOLDER = Path(__file__).parents[1] / "examples/reading_rooms"
ROOMS, VISITS = FOLDER / "rooms.csv", FOLDER / "visits.tsv"
KEY = ("Корпус", "Аудитория")
FIELDS = {
    heading: Column(name, {"type": "text"})
    for heading, name in zip(
        (*KEY, "Название"), ("building", "number", "name"), strict=True
    )
}


def _rooms(output):
    scaffold(ROOMS, "ext_room", "reading", KEY, output, "semicolon", bindings=FIELDS)
    return Bundle.load(output / "contracts")


def _layout(folder):
    return json.loads((folder / "layout.json").read_text(encoding="utf-8"))


def _combined(tmp_path, *, keys="Код"):
    base, dest = tmp_path / "base", tmp_path / "both"
    package = _rooms(base)
    package.add_table(
        VISITS,
        layout=_layout(base),
        output=dest,
        kind="ext_visit",
        channel="reading",
        key_column=keys,
        key_field="code" if keys == "Код" else None,
        bindings={
            KEY: Column.link("room", ROOMS.name),
            "Читателей": Column("visitors", {"type": "integer", "min": 0}),
        },
    )
    return Bundle.load(dest / "contracts"), _layout(dest)


def _rows(package, layout, *paths, **kwargs):
    return package.read(
        *paths, layout=layout, observation_id=uuid4(), decision_id=uuid4(), **kwargs
    )


def test_scaffold_public_entry_point():
    from andromeda_db2.extensions import scaffold as public

    assert public is scaffold


def test_source_columns_form_one_key(tmp_path):
    path = tmp_path / "rooms.csv"
    path.write_text(
        "Корпус,Аудитория,Название\nА,001,Химия\nБ,001,Физика\nА,002,Астрономия\n",
        encoding="utf-8",
    )
    for index, key in enumerate((*KEY, KEY)):
        folder = tmp_path / str(index)
        scaffold(path, "ext_room", "places", key, folder)
        pkg = Bundle.load(folder / "contracts")
        if isinstance(key, str):
            with pytest.raises(ContractError, match="duplicate key"):
                _rows(pkg, _layout(folder), path)
        else:
            assert {row.key for row in _rows(pkg, _layout(folder), path)} == {
                'ext_room#["А","001"]',
                'ext_room#["Б","001"]',
                'ext_room#["А","002"]',
            }


def test_composite_keys_are_stable_across_order_and_schema_changes(tmp_path):
    parent = tmp_path / "parent"
    package = _rooms(parent)
    old = _layout(parent)
    assert old[ROOMS.name]["key_columns"] == list(KEY)
    found = _rows(package, old, ROOMS)
    assert {row.key for row in found} == {
        'ext_room#["А","001"]',
        'ext_room#["Б","001"]',
        'ext_room#["А","002"]',
    }
    # Keep every saved declaration and use the explicitly reviewed key order.
    next_file = tmp_path / ROOMS.name
    next_file.write_text(
        "Название;Аудитория;Корпус;Мест\nФизика;001;Б;21\nИстория;001;А;18\nАстрономия;002;А;5\n",
        encoding="utf-8",
    )
    new = tmp_path / "new"
    package.evolve(
        next_file,
        layout=old,
        output=new,
        bindings={"Мест": Column("seats", {"type": "integer"})},
    )
    latest = Bundle.load(new / "contracts")
    changed = _rows(latest, _layout(new), next_file)
    assert {row.key for row in changed} == {row.key for row in found}
    assert [row.contract.version for row in changed] == [2] * 3
    assert {row.key: row.fields["seats"] for row in changed}[
        'ext_room#["Б","001"]'
    ] == 21
    assert _layout(parent) == old


def test_key_and_foreign_key_share_a_column(tmp_path):
    package, layout = _combined(tmp_path, keys=("Корпус", "Код"))
    items = _rows(package, layout, VISITS, ROOMS, namespace="west")
    visits = {row.key: row.fields for row in items if row.contract.kind == "ext_visit"}
    assert visits['west.ext_visit#["Б","001"]']["room"] == Ref(
        'west.ext_room#["Б","001"]'
    )
    assert visits['west.ext_visit#["А","002"]']["visitors"] == 8
    # The foreign-only column did not create an extra predicate.
    assert "Аудитория" not in layout[VISITS.name]["columns"]
    assert layout[VISITS.name]["link_columns"] == {"room": list(KEY)}


def test_json_looking_keys_and_delimiters_are_distinct(tmp_path):
    path = tmp_path / ROOMS.name
    base = tmp_path / "base"
    package = _rooms(base)
    with path.open("w", encoding="utf-8", newline="") as out:
        w = csv.writer(out, delimiter=";")
        w.writerow([*KEY, "Название"])
        for a, b in (
            ("x:y", "z"),
            ("x", "y:z"),
            ('a"', "б;д"),
            ("x", "001"),
            ("x", "1"),
        ):
            w.writerow([a, b, "same"])
    items = _rows(package, _layout(base), path)
    assert len({x.key for x in items}) == 5
    literal = tmp_path / "literal"
    scaffold(path, "ext_room", "reading", "Корпус", literal, "semicolon")
    with path.open("w", encoding="utf-8", newline="") as out:
        csv.writer(out, delimiter=";").writerows(
            [[*KEY, "Название"], ['["x","001"]', "001", "same"]]
        )
    scalar = _rows(Bundle.load(literal / "contracts"), _layout(literal), path)[0]
    assert scalar.key == 'ext_room:["x","001"]' and scalar.key not in {
        x.key for x in items
    }


def test_json_links_and_lists_follow_the_target_key_shape(tmp_path):
    base, dest = tmp_path / "base", tmp_path / "links"
    package = _rooms(base)
    linked = tmp_path / "classes.csv"

    def source(first, others):
        with linked.open("w", encoding="utf-8", newline="") as out:
            csv.writer(out).writerows(
                [
                    ["Code", "Preferred", "Other"],
                    ["C01", json.dumps(first), json.dumps(others)],
                ]
            )

    source(["Б", "001"], [["А", "002"], ["А", "001"]])
    package.add_table(
        linked,
        layout=_layout(base),
        output=dest,
        kind="ext_class",
        channel="reading",
        key_column="Code",
        namespace="visits",
        bindings={
            "Preferred": Column.link("room", ROOMS.name),
            "Other": Column.link("rooms", ROOMS.name, many=True),
        },
    )
    latest = Bundle.load(dest / "contracts")
    layout = _layout(dest)
    row = next(
        x
        for x in _rows(latest, layout, linked, ROOMS)
        if x.key == "visits.ext_class:C01"
    )
    assert row.fields["room"] == Ref('ext_room#["Б","001"]')
    assert {v.key for v in row.fields["rooms"]} == {
        'ext_room#["А","002"]',
        'ext_room#["А","001"]',
    }
    for first, others in [
        (["А", 1], []),
        (["А", "001"], [["Б"]]),
        (["А", "001", "X"], []),
    ]:
        source(first, others)
        with pytest.raises(ContractError, match="two|2 nonblank text parts"):
            latest.plan(ROOMS, linked, layout=layout, preview=True)


def test_missing_foreign_part_never_means_an_absent_optional_link(tmp_path):
    parent, dest = tmp_path / "base", tmp_path / "links"
    package = _rooms(parent)
    path = tmp_path / "meeting.csv"
    header = "code,a,b\n"
    path.write_text(header + "01,,\n", encoding="utf-8")
    package.add_table(
        path,
        layout=_layout(parent),
        output=dest,
        kind="ext_meeting",
        channel="reading",
        key_column="code",
        key_field="code",
        bindings={("a", "b"): Column.link("room", ROOMS.name, required=False)},
    )
    latest = Bundle.load(dest / "contracts")
    assert _rows(latest, _layout(dest), path, partial=True)[0].fields == {"code": "01"}
    path.write_text(header + "01,private-value,\n02,,private-value\n", encoding="utf-8")
    with pytest.raises(ContractError, match="incomplete reference room") as exc:
        _rows(latest, _layout(dest), path, partial=True)
    assert str(exc.value).count(
        "incomplete reference room"
    ) == 2 and "private-value" not in str(exc.value)


@pytest.mark.parametrize(
    "key", [(), ("Корпус",), ("Код", "Код"), ("Корпус", "Нет"), ("Корпус", 42)]
)
def test_invalid_compound_heading_does_not_create_output(tmp_path, key):
    with pytest.raises(ContractError):
        scaffold(ROOMS, "ext_room", "reading", key, tmp_path / "rejected", "semicolon")
    assert not (tmp_path / "rejected").exists()


@pytest.mark.parametrize(
    "change",
    [
        {"key_columns": ["Корпус", "Корпус"]},
        {"key_columns": ["Корпус", "Другое"]},
        {"key_field": "alias"},
        {"link_columns": {"missing": ["co", "room"]}},
        {"link_widths": {"room": 0}},
    ],
)
def test_bad_keys_are_checked_even_when_loading_only_child(tmp_path, change):
    package, layout = _combined(tmp_path)
    layout[ROOMS.name].update(change)
    with pytest.raises(ContractError):
        package.plan(VISITS, layout=layout, partial=True, preview=True)


def test_cli_composite_table_and_link(tmp_path, capsys):
    base, child = tmp_path / "rooms", tmp_path / "visits"

    def run(*cmd):
        assert main(list(map(str, cmd))) == 0
        return capsys.readouterr().out

    run(
        "scaffold",
        ROOMS,
        "--kind",
        "ext_room",
        "--channel",
        "reading",
        "--separator",
        "semicolon",
        "--key-column",
        "Корпус",
        "--key-column",
        "Аудитория",
        "-o",
        base,
    )
    args = [
        "add",
        VISITS,
        base / "contracts",
        "--layout",
        base / "layout.json",
        "--kind",
        "ext_visit",
        "--channel",
        "reading",
        "--key-column",
        "Код",
        "--key-field",
        "code",
        "--field",
        "Читателей",
        "visitors",
        "integer",
        "-o",
        child,
    ]
    for invalid in [("Корпус",), ("Корпус", "Код", "Аудитория"), ("Корпус", "Корпус")]:
        with pytest.raises(SystemExit):
            main(list(map(str, [*args, "--link-key", "room", ROOMS.name, *invalid])))
        assert not child.exists()
    optional = tmp_path / "optional"
    run(*args[:-1], optional, "--optional-link-key", "room", ROOMS.name, *KEY)
    declared = Bundle.load(optional / "contracts")
    visits = next(c for c in declared.contracts if c.kind == "ext_visit")
    assert visits.spec()["fields"]["room"]["required"] is False
    run(*args, "--link-key", "room", ROOMS.name, *KEY)
    result = run(
        "plan",
        VISITS,
        child / "contracts",
        "--include",
        ROOMS,
        "--layout",
        child / "layout.json",
        "--preview",
        "--evidence-template",
        tmp_path / "keys.json",
    )
    assert json.loads(result)["rows"] == 5
    saved = json.loads((tmp_path / "keys.json").read_text(encoding="utf-8"))
    assert saved['ext_room#["Б","001"]'] == [None, None]


def _captures():
    return {
        label: CapturedFile.read(
            path,
            supplier="lab",
            dataset="reading",
            edition="v1",
            observed_at=datetime(2026, 12, 12, tzinfo=UTC),
        )
        for label, path in (("spaces", ROOMS), ("visits", VISITS))
    }


def test_one_decision_per_file_and_late_delivery_replay(db, tmp_path):
    from andromeda_db2.extensions import load_bindings, previous_for, save_bindings

    package, layout = _combined(tmp_path)
    org = make_org(db, "compound")
    oid = org["org_id"]
    et, it, _, rd = _roles(org)
    files = _captures()
    decisions = {label: org["prov"]["decision_id"] for label in files}
    with db.admin() as c:
        c.execute("SET LOCAL ROLE andromeda_db2_owner")
        package.install(c)
    approve_types(db, org, *package.contracts)
    with (
        db.connect("editor", autocommit=True) as e,
        db.connect("importer", autocommit=True) as i,
        db.connect("reviewer", autocommit=True) as r,
        db.connect("reader", autocommit=True) as reader,
    ):

        def claim():
            return claim_files(i, it, oid, "pair", "layout1", files)

        with claim() as (run, evidence):

            def read(observed, docs=files, approvals=decisions):
                return package.read_delivery(
                    docs, evidence=observed, decisions=approvals, layout=layout
                )

            with pytest.raises(ContractError, match="captured delivery"):
                read({"spaces": evidence["visits"], "visits": evidence["spaces"]})
            altered = replace(files["visits"], payload=files["visits"].payload + b"\n")
            with pytest.raises(ContractError, match="captured delivery"):
                read(evidence, {**files, "visits": altered})
            with pytest.raises(ContractError, match="every file label"):
                read(evidence, approvals={})
            with pytest.raises(ContractError, match="one run"):
                read(
                    {
                        **evidence,
                        "spaces": replace(evidence["spaces"], run_id=str(uuid4())),
                    }
                )
            items = read(evidence)
            assert all(
                x.observation_id
                == evidence[
                    "spaces" if x.contract.kind == "ext_room" else "visits"
                ].observation_id
                for x in items
            )
            writer = Writer(
                oid, run.writer(e, et, "edit"), et, run.writer(i, it, "ingest"), it
            )
            result = writer.write(items)
            assert writer.write(reversed(items)) == result
            save_bindings(tmp_path / "first.json", result)
            done = run.finish(e, et, "succeeded", {"canonical_total": 2})
            assert done["receipt"]["effects"]["by_table"]["ext.revision"]["INSERT"] == 5
        with claim() as (run, empty):
            assert not empty and run.result == done
        visit = next(c for c in package.contracts if c.kind == "ext_visit")
        release = _publish(e, r, org, visit, "paired", date(2026, 1, 1))["release_id"]
        frozen = pub.read_release(reader, rd, release, exact=True)
        assert len(frozen["entries"]) == 5
        expected = result['ext_room#["Б","001"]']["entity_id"]
        assert any(
            row["canonical"]["fields"].get("room") == expected
            for row in frozen["entries"]
        )
        assert pub.verify_release(reader, rd, release)["receipt_snapshot_verified"]

        # A later table can refer to published entities using just their original bindings.
        previous = load_bindings(tmp_path / "first.json")
        change = replace(
            files["visits"],
            payload="Код\tКорпус\tАудитория\tЧитателей\n001\tБ\t001\t11\n003\tБ\t001\t7\n".encode(),
            edition="v2",
        )
        docs = {"visits": change}
        with claim_files(i, it, oid, "late", "layout1", docs) as (run, evidence):
            new = package.read_delivery(
                docs,
                layout=layout,
                evidence=evidence,
                decisions={"visits": decisions["visits"]},
                partial=True,
                prior=previous,
            )
            assert new[0].fields["room"] == expected
            writer = Writer(
                oid, run.writer(e, et, "edit"), et, run.writer(i, it, "ingest"), it
            )
            selected = previous_for(new, previous, additions={"ext_visit:003"})
            late = writer.revise(new, previous=selected, edition="second")
            saved = save_bindings(tmp_path / "second.json", late, prior=previous)
            assert (
                len(saved) == 6 and saved["ext_visit:002"] == previous["ext_visit:002"]
            )
            assert (
                saved["ext_visit:001"]["entity_id"]
                == previous["ext_visit:001"]["entity_id"]
            )
            assert (
                saved["ext_visit:001"]["version_id"]
                != previous["ext_visit:001"]["version_id"]
            )
            run.finish(e, et, "succeeded", {"canonical_total": 1})
        after = _publish(e, r, org, visit, "late", date(2026, 1, 1))["release_id"]
        assert len(pub.read_release(reader, rd, after)["entries"]) == 6
        assert pub.read_release(reader, rd, release, exact=True) == frozen
        for rid in (release, after):
            verified = pub.verify_release(reader, rd, rid)
            assert verified["valid"] and verified["receipt_snapshot_verified"], (
                verified["errors"]
            )
