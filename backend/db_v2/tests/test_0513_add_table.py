"""Onboard a completely new input beside installed schemas and immutable releases."""

import json
from concurrent.futures import ThreadPoolExecutor
from datetime import date
from decimal import Decimal
from threading import Barrier
from uuid import uuid4

import pytest
from auth_helpers import seed_provenance
from extension_approvals import approve_types
from remediation_helpers import make_org
from test_0513_extensions import _publish, _roles
from test_0513_layout import DATA, KEYS, LAYOUT, LIBRARY, SCHEMA

from andromeda_db2 import operations_publication as pub
from andromeda_db2.extensions import Bundle, Column, ContractError, Ref, Writer
from andromeda_db2.extensions.__main__ import main

TABLE = LIBRARY / "readings.tsv"
OPTIONS = {
    "layout": LAYOUT,
    "kind": "ext_reading",
    "channel": "library",
    "key_column": "Код",
    "key_field": "code",
}


def _mapping(path):
    return json.loads(path.read_text(encoding="utf-8"))


def _cli(dest):
    return [
        "add",
        str(TABLE),
        str(SCHEMA),
        "--layout",
        str(LAYOUT),
        "--kind",
        "ext_reading",
        "--channel",
        "library",
        "--key-column",
        "Код",
        "--key-field",
        "code",
        "--link",
        "Книга",
        "volume",
        "volumes.tsv",
        "--field",
        "Дата",
        "day",
        "date",
        "--field",
        "Мест",
        "seats",
        "integer",
        "-o",
        str(dest),
    ]


def test_add_another_table_cli(tmp_path, capsys):
    dst = tmp_path / "draft"
    args = _cli(dst)
    assert main(args) == 0
    assert "ext_reading v1" in capsys.readouterr().out
    layout = dst / "layout.json"
    assert _mapping(layout).items() >= _mapping(LAYOUT).items()
    paths = [str(dst / "contracts")]
    assert main(["check", *paths, "--complete"]) == 0
    capsys.readouterr()
    assert (
        main(
            [
                "plan",
                str(TABLE),
                *paths,
                "--layout",
                str(layout),
                "--include",
                str(DATA[0]),
                "--include",
                str(DATA[1]),
                "--preview",
            ]
        )
        == 0
    )
    plan = json.loads(capsys.readouterr().out)
    assert plan["versions"] == {"ext_shelf@1": 2, "ext_volume@1": 2, "ext_reading@1": 2}
    assert plan["missing"] == {"observation_id": 6, "decision_id": 6}
    before = {p: p.read_bytes() for p in dst.rglob("*.json")}
    with pytest.raises(SystemExit):
        main(args)
    assert all(p.read_bytes() == contents for p, contents in before.items())


def test_add_typed_columns_dates_and_foreign_ids(tmp_path):
    source, dest = tmp_path / "items.csv", tmp_path / "draft"
    partner = uuid4()
    source.write_text(
        f"item,price,owner,start,end,note\n001,2.00000000000000001,{partner},2026-01-01,2026-02-01,\n",
        encoding="utf-8",
    )
    assert (
        main(
            [
                "scaffold",
                str(source),
                "--kind",
                "ext_fee",
                "--channel",
                "library",
                "--key-column",
                "item",
                "--field",
                "price",
                "amount",
                "decimal",
                "--reference",
                "owner",
                "partner",
                "organization",
                "--metadata",
                "start",
                "valid_from",
                "--metadata",
                "end",
                "valid_to",
                "--field",
                "note",
                "note",
                "text",
                "--optional",
                "note",
                "-o",
                str(dest),
            ]
        )
        == 0
    )
    rows = Bundle.load(dest / "contracts").read(
        source,
        layout=dest / "layout.json",
        evidence={"ext_fee:001": (uuid4(), uuid4())},
    )
    assert len(rows) == 1
    row = rows[0]
    assert (row.valid_from, row.valid_to) == (date(2026, 1, 1), date(2026, 2, 1))
    assert str(row.fields["partner"]) == str(partner)
    assert Decimal(row.fields["amount"]) == Decimal("2.00000000000000001")
    assert "note" not in row.fields


def test_link_lists_and_versioned_links_preserve_supplier_identity(tmp_path):
    mapped = _mapping(LAYOUT)
    mapped["shelves.csv"]["namespace"] = "buildings"
    mapped["volumes.tsv"]["link_namespaces"] = {"shelf": "buildings"}
    source = tmp_path / "lists.tsv"
    dest = tmp_path / "first"
    source.write_text('Код\tКниги\n001\t"[""002"",""001""]"\n', encoding="utf-8")
    initial = Bundle.load(SCHEMA)
    original = json.dumps(mapped, sort_keys=True)
    first = initial.add_table(
        source,
        **{**OPTIONS, "layout": mapped},
        output=dest,
        namespace="staff",
        bindings={"Книги": Column.link("books", "volumes.tsv", many=True)},
    )
    assert json.dumps(mapped, sort_keys=True) == original
    assert first.spec()["fields"]["books"]["target"] == "ext_volume"
    updated = tmp_path / "second"
    source.write_text(
        'Книги\tКод\tЗал\n"[""002"",""001""]"\t001\t002\n', encoding="utf-8"
    )
    second = Bundle.load(dest / "contracts").evolve(
        source,
        layout=dest / "layout.json",
        output=updated,
        bindings={"Зал": Column.link("room", "shelves.csv")},
    )
    assert second.spec()["fields"]["room"]["required"] is False
    layout = updated / "layout.json"
    sheet = _mapping(layout)["lists.tsv"]
    assert sheet["link_namespaces"] == {"books": None, "room": "buildings"}
    keys = {"staff.ext_reading:001"} | {
        ("buildings." if k.startswith("ext_shelf") else "") + k for k in KEYS
    }
    rows = Bundle.load(updated / "contracts").read(
        source, *DATA, layout=layout, evidence={k: (uuid4(), uuid4()) for k in keys}
    )
    fields = next(r.fields for r in rows if r.key == "staff.ext_reading:001")
    assert fields["books"] == [Ref("ext_volume:002"), Ref("ext_volume:001")]
    assert fields["room"] == Ref("buildings.ext_shelf:002")


@pytest.mark.parametrize(
    ("changes", "error"),
    [
        ({"kind": "ext_volume"}, "already exists"),
        ({"bindings": {"missing": Column("x", {"type": "date"})}}, "unmapped"),
        ({"bindings": {"Код": Column("x", {"type": "text"})}}, "unmapped"),
        ({"bindings": {"Дата": Column("code", {"type": "date"})}}, "duplicate"),
        ({"bindings": {"Дата": "key"}}, "metadata"),
        ({"bindings": {"Дата": "valid_from", "Книга": "valid_from"}}, "duplicate"),
        ({"bindings": {"Книга": Column.link("v", "typo.tsv")}}, "unknown source"),
        (
            {
                "bindings": {
                    "Книга": Column.link("v", "volumes.tsv", target="ext_shelf")
                }
            },
            "match",
        ),
        (
            {"bindings": {"Книга": Column("v", {"type": "integer"}, "volumes.tsv")}},
            "reference",
        ),
    ],
)
def test_inconsistent_mapping_creates_nothing(tmp_path, changes, error):
    dst = tmp_path / "out"
    with pytest.raises(ContractError, match=error):
        Bundle.load(SCHEMA).add_table(TABLE, **{**OPTIONS, **changes}, output=dst)
    assert not dst.exists()


def test_add_rejects_source_collision_and_repeated_cli_flags(tmp_path):
    out = tmp_path / "out"
    with pytest.raises(ContractError, match="filename"):
        Bundle.load(SCHEMA).add_table(DATA[0], **OPTIONS, output=out)
    for extra in (["--optional", "missing"], ["--field", "Книга", "alias", "text"]):
        with pytest.raises(SystemExit):
            main([*_cli(out), *extra])
    assert not out.exists()


def _publish_library(db, tmp_path):
    org = make_org(db, "linked")
    eid, iid, _, rid = _roles(org)
    oid = org["org_id"]
    initial = Bundle.load(SCHEMA)
    expanded = tmp_path / "bundle"
    new = initial.add_table(
        TABLE,
        **OPTIONS,
        output=expanded,
        namespace="events",
        bindings={
            "Книга": Column.link("volume", "volumes.tsv"),
            "Мест": Column("seats", {"type": "integer", "min": 1}),
            "Дата": Column("day", {"type": "date"}),
        },
    )
    latest = Bundle.load(expanded / "contracts")

    def evidence(keys):
        bindings = {}
        for key in sorted(keys):
            p = seed_provenance(db, oid, org["roles"], label=key)
            bindings[key] = (p["observation_id"], p["decision_id"])
        return bindings

    def install(bundle):
        with db.admin() as c:
            c.execute("SET LOCAL ROLE andromeda_db2_owner")
            return bundle.install(c)

    with (
        db.connect("editor", autocommit=True) as e,
        db.connect("importer", autocommit=True) as i,
        db.connect("reviewer", autocommit=True) as r,
        db.connect("reader", autocommit=True) as reader,
    ):
        writer = Writer(oid, e, eid, i, iid)
        original = install(initial)
        approve_types(db, org, *initial.contracts)
        rows = initial.read(*DATA, layout=LAYOUT, evidence=evidence(KEYS))
        prior = writer.write(rows)
        old_type = next(c for c in initial.contracts if c.kind == "ext_volume")
        day = date(2026, 1, 1)
        old = _publish(e, r, org, old_type, "before", day)["release_id"]
        frozen = pub.read_release(reader, rid, old, exact=True)
        assert original.items() <= install(latest).items()
        approve_types(db, org, new)
        assert writer.write(rows) == prior
        added = latest.read(
            TABLE,
            layout=expanded / "layout.json",
            known=prior,
            partial=True,
            evidence=evidence({"events.ext_reading:001", "events.ext_reading:002"}),
        )
        result = writer.write(added)
        assert writer.write(reversed(added)) == result
        current = _publish(e, r, org, new, "after", day)["release_id"]
        assert frozen == pub.read_release(reader, rid, old, exact=True)
        for release in (old, current):
            verified = pub.verify_release(reader, rid, release)
            assert verified["valid"] and verified["snapshot_verified"]
        active = pub.read_active_release(reader, rid, oid, "library", exact=True)
        assert len(frozen["entries"]) == 4 and len(active["entries"]) == 6
        fields = [entry["canonical"]["fields"] for entry in active["entries"]]
        links = {f["code"]: f["volume"] for f in fields if "volume" in f}
        assert links == {
            "001": prior["ext_volume:002"]["entity_id"],
            "002": prior["ext_volume:001"]["entity_id"],
        }
        return oid, {
            (row["version_id"], predicate, receipt)
            for row in (prior | result).values()
            for predicate, receipt in row["receipts"].items()
        }


def test_add_table_after_publication_keeps_original_bindings(db, tmp_path):
    _publish_library(db, tmp_path)


def test_same_source_label_has_distinct_evidence(db):
    first, second = (make_org(db, "linked") for _ in range(2))
    assert first["prov"].keys() == second["prov"].keys()
    assert set(first["prov"].values()).isdisjoint(second["prov"].values())
    for org in (first, second):
        replay = seed_provenance(db, org["org_id"], org["roles"], label="linked")
        assert replay == org["prov"]


@pytest.mark.parametrize("schools", [2, 5, 10])
def test_shared_library(db, tmp_path, schools):
    """Same package, source labels, bytes, foreign keys and channel in one database."""
    start = Barrier(schools)

    def publish(i):
        folder = tmp_path / str(i)
        folder.mkdir()
        start.wait(timeout=60)
        return _publish_library(db, folder)

    with ThreadPoolExecutor(schools) as pool:
        by_owner = dict(pool.map(publish, range(schools)))
    assert len(by_owner) == schools
    expected = {(oid, *row) for oid, facts in by_owner.items() for row in facts}
    with db.admin() as c:
        assert c.execute("""
            SELECT count(*), count(DISTINCT organization_id), count(DISTINCT entity_id)
            FROM ext.revision
        """).fetchone() == (6 * schools, schools, 6 * schools)
        assert c.execute("""
            SELECT count(*), count(*) FILTER (WHERE a.organization_id = b.organization_id)
            FROM ext.edge e JOIN ext.revision a USING(version_id)
            LEFT JOIN ext.subject b ON (b.kind,b.id) = (e.ref_kind,e.ref_id)
        """).fetchone() == (4 * schools, 4 * schools)
        assert c.execute("""
            SELECT count(*), count(*) FILTER (WHERE status='active'), count(DISTINCT scope_org_id)
            FROM pub.release_activation WHERE channel='library'
        """).fetchone() == (2 * schools, schools, schools)
        actual = c.execute("""
            SELECT r.organization_id::text, r.version_id::text, f.predicate, f.id::text
              FROM ext.revision r
              JOIN prv.accepted_fact f ON f.canonical_version_id=r.version_id
              JOIN prv.accepted_fact_claim fc ON fc.accepted_fact_id=f.id
              JOIN prv.claim k ON k.id=fc.claim_id AND k.predicate=f.predicate
              JOIN prv.observation o ON o.id=k.observation_id AND o.id=r.observation_id
              JOIN prv.source_artifact a ON a.id=o.artifact_id
              JOIN prv.source s ON s.id=a.source_id
             WHERE r.organization_id=f.organization_id
               AND r.organization_id=k.organization_id
               AND r.organization_id=o.organization_id
               AND r.organization_id=a.organization_id
               AND r.organization_id=s.organization_id
        """).fetchall()
        assert len(actual) == len(expected) and set(actual) == expected


def test_key_plus_an_absent_optional_link_needs_explicit_field(tmp_path):
    source = tmp_path / "sessions.csv"
    source.write_text("Код,Книга\n001,\n", encoding="utf-8")
    bundle = Bundle.load(SCHEMA)

    def plan(key_field):
        dest = tmp_path / ("keyed" if key_field else "empty")
        bundle.add_table(
            source,
            **{**OPTIONS, "key_field": key_field},
            output=dest,
            bindings={"Книга": Column.link("volume", "volumes.tsv", required=False)},
        )
        return Bundle.load(dest / "contracts").plan(
            source, layout=dest / "layout.json", partial=True, preview=True
        )

    with pytest.raises(ContractError, match="sessions.csv row 1.*--key-field"):
        plan(None)
    assert plan("code")["rows"] == 1
