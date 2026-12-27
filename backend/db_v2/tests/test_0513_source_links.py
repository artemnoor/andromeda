"""An existing source code can identify a row and link to a different type."""

from datetime import date
from uuid import UUID, uuid4

import pytest
from extension_approvals import approve_types
from remediation_helpers import make_org
from test_0513_extensions import ASSET, _roles
from test_0513_files import FILE

from andromeda_db2.extensions import Bundle, Column, Item, Ref, Writer, scaffold
from andromeda_db2.extensions.__main__ import main
from andromeda_db2.sources import claim_files


def _inputs(folder):
    samples = folder / "specimens.csv"
    samples.write_text("Код;Вид\n001;Сосна\n002;Дуб\n", encoding="utf-8")
    cards = folder / "cards.tsv"
    cards.write_text(
        "Код\tМасса\n002\t0.002\n001\t1.234567890123456789\n", encoding="utf-8"
    )
    draft = folder / "draft"
    scaffold(
        samples,
        "ext_specimen",
        "herbarium",
        "Код",
        draft,
        "semicolon",
        key_field="accession",
    )
    return samples, cards, draft


def _check(samples, cards, result):
    bundle = Bundle.load(result / "contracts")
    items = bundle.read(
        cards,
        samples,
        layout=result / "layout.json",
        observation_id=uuid4(),
        decision_id=uuid4(),
    )
    by_key = {row.key: row for row in items}
    assert len(by_key) == 4
    for code in ("001", "002"):
        card = by_key["ext_card:" + code]
        assert card.fields["code"] == code
        assert card.fields["specimen"] == Ref("ext_specimen:" + code)
    assert by_key["ext_card:001"].fields["mass"] == "1.234567890123456789"


@pytest.mark.parametrize("flag", ["link", "link-key"])
def test_one_column_as_business_key_and_link(tmp_path, flag):
    samples, cards, draft = _inputs(tmp_path)
    dest = tmp_path / "linked"
    link = (
        ["--link", "Код", "specimen", samples.name]
        if flag == "link"
        else ["--link-key", "specimen", samples.name, "Код"]
    )
    main(
        list(
            map(
                str,
                [
                    "add",
                    cards,
                    draft / "contracts",
                    "--layout",
                    draft / "layout.json",
                    "--kind",
                    "ext_card",
                    "--channel",
                    "herbarium",
                    "--key-column",
                    "Код",
                    "--key-field",
                    "code",
                    "--field",
                    "Масса",
                    "mass",
                    "decimal",
                    *link,
                    "-o",
                    dest,
                ],
            )
        )
    )
    _check(samples, cards, dest)


def test_add_relationship_without_changing_original_header(tmp_path):
    samples, cards, draft = _inputs(tmp_path)
    independent = tmp_path / "initial"
    updated = tmp_path / "linked"
    package = Bundle.load(draft / "contracts")
    package.add_table(
        cards,
        layout=draft / "layout.json",
        output=independent,
        kind="ext_card",
        key_column="Код",
        key_field="code",
        channel="herbarium",
        bindings={"Масса": Column("mass", {"type": "decimal"})},
    )
    old = Bundle.load(independent / "contracts")
    changed = old.evolve(
        cards,
        layout=independent / "layout.json",
        output=updated,
        bindings={("Код",): Column.link("specimen", samples.name)},
    )
    assert changed.version == 2 and not changed.spec()["fields"]["specimen"]["required"]
    assert (
        old.plan(samples, cards, layout=independent / "layout.json", preview=True)[
            "rows"
        ]
        == 4
    )
    _check(samples, cards, updated)


def test_bound_writer_matches_normalized_organization(db):
    org = make_org(db, "shared-key")
    oid = UUID(str(org["org_id"]))
    et, it, _, _ = _roles(org)
    with db.admin() as owner:
        owner.execute("SET LOCAL ROLE andromeda_db2_owner")
        ASSET.install(owner)
    approve_types(db, org, ASSET)
    with (
        db.connect("importer", autocommit=True) as i,
        db.connect("editor", autocommit=True) as e,
    ):
        args = (i, it, oid.hex.upper(), "catalog", "v1", {"catalog": FILE})
        with claim_files(*args) as (run, files):
            editor, importer = run.writer(e, et, "edit"), run.writer(i, it, "ingest")
            row = Item(
                ASSET,
                "asset",
                {"name": "Папка"},
                files["catalog"].observation_id,
                org["prov"]["decision_id"],
                valid_from=date(2026, 1, 1),
                valid_to_open=True,
            )
            with pytest.raises(ValueError, match="match the organization"):
                Writer(uuid4(), editor, et, importer, it).write([row])
            result = Writer(oid.hex.upper(), editor, et, importer, it).write([row])
            assert Writer(oid, editor, et, importer, it).write([row]) == result
            done = run.finish(e, et, "succeeded", {"canonical_total": 1})
        with claim_files(*args) as (run, files):
            assert not files and run.result == done
