"""An existing package can evolve without changing source keys or old releases."""

import json
from dataclasses import replace
from datetime import date
from decimal import Decimal
from uuid import uuid4

import psycopg
import pytest
from auth_helpers import seed_provenance
from extension_approvals import approve_types
from remediation_helpers import make_org
from test_0513_extensions import _forever, _install, _publish, _roles
from test_0513_ingest import Intake
from test_0513_layout import DATA, LAYOUT, LIBRARY, SCHEMA

from andromeda_db2 import operations_publication as pub
from andromeda_db2.extensions import Bundle, ContractError, Ref, Writer
from andromeda_db2.extensions.__main__ import main
from andromeda_db2.intake import RunWriter

REVISED = LIBRARY / "revised" / "volumes.tsv"


def test_extend_table_from_existing_layout(tmp_path, capsys):
    dest = tmp_path / "next"
    args = [
        "evolve",
        str(REVISED),
        str(SCHEMA),
        "--layout",
        str(LAYOUT),
        "-o",
        str(dest),
    ]
    assert main(args) == 0
    assert "ext_volume v2" in capsys.readouterr().out
    source = json.loads(LAYOUT.read_text(encoding="utf-8"))
    layout = json.loads((dest / "layout.json").read_text(encoding="utf-8"))
    assert layout["shelves.csv"] == source["shelves.csv"]
    sheet = layout["volumes.tsv"]
    assert sheet["version"] == 2
    assert sheet["key_field"] == "code" and sheet["local"] == ["shelf"]
    assert sheet["columns"].items() >= source["volumes.tsv"]["columns"].items()
    assert sheet["columns"]["Переплёт"] == "fields.column_1"
    package = Bundle.load(dest / "contracts")
    assert not package.prerequisites()
    assert main(["check", str(dest / "contracts"), "--complete"]) == 0
    before, after = [c for c in package.contracts if c.kind == "ext_volume"]
    assert after.successor_fields(before) == ["column_1"]
    assert after.spec()["fields"]["column_1"]["required"] is False
    assert all(
        "Твёрдый" not in p.read_text(encoding="utf8") for p in dest.rglob("*.json")
    )
    rows = package.read(
        REVISED, DATA[1], layout=layout, observation_id=uuid4(), decision_id=uuid4()
    )
    row = next(i for i in rows if i.key == "ext_volume:001")
    assert row.fields["shelf"] == Ref("ext_shelf:002")
    assert row.fields["price"] == "0.010000000000000001"
    assert row.fields["column_1"] == "Твёрдый"
    with pytest.raises(SystemExit):
        main(args)
    assert (dest / "layout.json").exists()


@pytest.mark.parametrize(
    "heading",
    [
        "Код\tНазвание\tПолка\tЭкземпляров\tЦена",
        "Код\tНазвание\tПолка\tПереименовано\tЦена",
        "Код\tНазвание\tПолка\tЭкземпляров\tЦена\tA\tA",
        "Название\tПолка\tЭкземпляров\tЦена\tНовый",
    ],
    ids=["same", "rename", "duplicate", "missing"],
)
def test_evolve_rejects_empty_renamed_and_dropped_fields(tmp_path, heading):
    src = tmp_path / "volumes.tsv"
    dest = tmp_path / "output"
    src.write_text(heading + "\n", encoding="utf-8")
    with pytest.raises(ContractError):
        Bundle.load(SCHEMA).evolve(src, layout=LAYOUT, output=dest)
    assert not dest.exists()


def test_evolve_preserves_exact_constraints_and_generated_names(tmp_path):
    src = tmp_path / "books.csv"
    src.write_text("Код,column_2,Старое,Добавлено\n", encoding="utf8")
    mapping = {
        "books.csv": {
            "kind": "ext_book",
            "version": 1,
            "columns": {"Код": "key", "Старое": "fields.column_1"},
        }
    }
    source = tmp_path / "old.json"
    source.write_text(
        '{"kind":"ext_book","channel":"art","version":1,'
        '"fields":{"column_1":{"type":"decimal","min":0.0000000000000000001}}}',
        encoding="utf8",
    )
    dest = tmp_path / "v2"
    old = Bundle.load(source)
    result = old.evolve(src, layout=mapping, output=dest)
    assert result.successor_fields(old.contracts[0]) == ["column_2", "column_3"]
    assert mapping["books.csv"]["version"] == 1
    versions = Bundle.load(dest / "contracts")
    for contract in versions.contracts:
        assert contract.spec()["fields"]["column_1"]["min"] == Decimal(
            "0.0000000000000000001"
        )
    with pytest.raises(ContractError, match="latest"):
        versions.evolve(src, layout=mapping, output=tmp_path / "fork")


def test_revision_requires_a_complete_prior_mapping():
    bundle = Bundle.load(SCHEMA)
    rows = bundle.read(
        *DATA, layout=LAYOUT, observation_id=uuid4(), decision_id=uuid4()
    )
    writer = Writer(uuid4(), None, "", None, "")
    previous = {
        r.key: {
            "kind": r.contract.kind,
            "source_key": r.key,
            "schema_version": 1,
            "entity_id": uuid4(),
            "version_id": uuid4(),
        }
        for r in rows
    }
    a, b = "ext_volume:001", "ext_volume:002"
    with pytest.raises(ContractError, match="source key"):
        writer.revise(
            rows,
            previous={**previous, a: previous[b], b: previous[a]},
            edition="second",
        )
    for bad in [
        {},
        dict(previous, missing=None),
        {**previous, rows[0].key: {}},
        {**previous, rows[0].key: {**previous[rows[0].key], "kind": "ext_other"}},
        {**previous, rows[0].key: {**previous[rows[0].key], "version_id": None}},
    ]:
        with pytest.raises(ContractError):
            writer.revise(rows, previous=bad, edition="second")
    with pytest.raises(ContractError):
        writer.revise(rows, previous=previous, edition=" ")
    with pytest.raises(ContractError):
        writer.revise(
            [replace(rows[0], entity_id=uuid4()), *rows[1:]],
            previous=previous,
            edition="next",
        )


def test_additive_package_corrections_and_new_rows_replay(db, tmp_path):
    org = make_org(db, "editions")
    et, it, _, rd = _roles(org)
    first = Bundle.load(SCHEMA)
    next_type = first.evolve(REVISED, layout=LAYOUT, output=tmp_path / "edition")
    second = Bundle.load(tmp_path / "edition/contracts")
    oid = org["org_id"]

    def load(bundle, data, layout, label):
        keys = {f"ext_{kind}:00{n}" for kind in ("shelf", "volume") for n in (1, 2)}
        if label == "new":
            keys.add("ext_volume:003")
        bindings = {}
        for key in sorted(keys):
            evidence = seed_provenance(db, oid, org["roles"], label=label + key)
            bindings[key] = (evidence["observation_id"], evidence["decision_id"])
        return bundle.read(*data, layout=layout, evidence=bindings)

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
        writer = Writer(oid, e, et, i, it)
        original_digests = install(first)
        approve_types(db, org, *first.contracts)
        initial = load(first, DATA, LAYOUT, "old")
        previous = writer.write(initial)
        old_type = next(c for c in first.contracts if c.kind == "ext_volume")
        day = date(2026, 1, 1)
        old = _publish(e, r, org, old_type, "before", day)["release_id"]
        frozen = pub.read_release(reader, rd, old, exact=True)
        assert original_digests.items() <= install(second).items()
        approve_types(db, org, next_type, previous=1)
        assert writer.write(initial) == previous

        rows = load(second, (REVISED, DATA[1]), tmp_path / "edition/layout.json", "new")
        bindings = {**previous, "ext_volume:003": None}
        result = writer.revise(rows, previous=bindings, edition="release-02")
        assert (
            writer.revise(reversed(rows), previous=bindings, edition="release-02")
            == result
        )
        assert set(result) == set(bindings)
        for key, prior in previous.items():
            assert prior["entity_id"] == result[key]["entity_id"]
            assert prior["version_id"] != result[key]["version_id"]
            assert result[key]["ordinal"] == 2
        assert result["ext_volume:003"]["ordinal"] == 1
        different = [
            replace(row, fields={**row.fields, "copies": 8})
            if row.key == "ext_volume:001"
            else row
            for row in rows
        ]
        with pytest.raises(psycopg.Error, match="idempotency"):
            writer.revise(different, previous=bindings, edition="release-02")
        new = _publish(e, r, org, next_type, "after", day)["release_id"]
        assert frozen == pub.read_release(reader, rd, old, exact=True)
        assert (
            pub.verify_release(reader, rd, old)["valid"]
            and pub.verify_release(reader, rd, new)["valid"]
        )
        active = pub.read_active_release(reader, rd, oid, "library", exact=True)
        assert len(active["entries"]) == 5
        volume = next(
            x["canonical"]["fields"]
            for x in active["entries"]
            if x["canonical"]["fields"].get("column_1") == "Твёрдый"
        )
        assert volume["copies"] == 4 and volume["price"] == Decimal(
            "0.010000000000000001"
        )
        assert volume["shelf"] == previous["ext_shelf:002"]["entity_id"]
    with db.admin() as c:
        assert c.execute(
            "SELECT count(distinct entity_id),count(*) FROM ext.revision"
        ).fetchone() == (5, 9)


def test_bound_correction_and_new_item_match_effects_and_seal(db):
    job = Intake(db)
    kind = next(c for c in Bundle.load(SCHEMA).contracts if c.kind == "ext_shelf")
    _install(db, kind)
    approve_types(db, job.org, kind)
    earlier = seed_provenance(db, job.oid, job.org["roles"], label="earlier")

    def shelf(key, label):
        return _forever(job.org, kind, key, {"code": key, "label": label})

    with (
        db.connect("editor", autocommit=True) as e,
        db.connect("importer", autocommit=True) as i,
    ):
        first = Writer(job.oid, e, job.et, i, job.it).write(
            [
                replace(
                    shelf("001", "A"),
                    observation_id=earlier["observation_id"],
                    decision_id=earlier["decision_id"],
                )
            ]
        )
        assert first["001"]["source_key"] == "001"
        rid = job.begin_bound(i, "next")
        writer = Writer(
            job.oid,
            RunWriter(e, job.et, job.oid, rid, "edit"),
            job.et,
            RunWriter(i, job.it, job.oid, rid, "ingest"),
            job.it,
        )
        rows = [shelf("001", "A2"), shelf("002", "B")]
        previous = {**first, "002": None}
        after = writer.revise(rows, previous=previous, edition="two")
        assert after["001"]["entity_id"] == first["001"]["entity_id"]
        assert after["002"]["entity_id"] != after["001"]["entity_id"]
        assert after == writer.revise(reversed(rows), previous=previous, edition="two")
        complete = job.finish(e, rid, {"canonical_total": 1}, "succeeded")
        tables = complete["receipt"]["effects"]["by_table"]
        assert tables["ext.revision"] == {"INSERT": 2, "REUSE": 2}
        assert tables["ext.ext_shelf_v1"] == {"INSERT": 2, "REUSE": 2}
        assert complete == job.finish(e, rid, {"canonical_total": 1}, "succeeded")
        with pytest.raises(
            psycopg.errors.ObjectNotInPrerequisiteState, match="run_not_running"
        ):
            writer.revise(rows, previous=previous, edition="two")
        assert complete == job.finish(e, rid, {"canonical_total": 1}, "succeeded")
