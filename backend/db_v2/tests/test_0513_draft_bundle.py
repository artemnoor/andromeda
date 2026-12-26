"""An outsider can draft several related types without changing the source tables."""

import json
from datetime import UTC, date, datetime
from decimal import Decimal
from pathlib import Path
from uuid import uuid4

import pytest
from extension_approvals import approve_types
from remediation_helpers import make_org
from test_0513_extensions import _publish, _roles

from andromeda_db2 import operations_publication as pub
from andromeda_db2.extensions import Bundle, ContractError, Ref, Writer, scaffold_bundle
from andromeda_db2.extensions.__main__ import main
from andromeda_db2.sources import CapturedFile, claim_files

HERBARIUM = Path(__file__).parents[1] / "examples" / "herbarium"
DEFINITION = HERBARIUM / "tables.toml"
FILES = ["cards.tsv", "cabinets.csv", "specimens.csv"]


def _herbarium(path):
    assert scaffold_bundle(DEFINITION, path, strict=True)["rows"] == 8
    package = Bundle.load(path / "contracts")
    assert [c.kind for c in package.contracts] == [
        "ext_cabinet",
        "ext_specimen",
        "ext_card",
    ]
    return package


def test_preview_is_deterministic_and_exact(tmp_path, capsys):
    out = tmp_path / "черновик пакета"
    assert main(["bundle", str(DEFINITION), "--strict", "-o", str(out)]) == 0
    summary = json.loads(capsys.readouterr().out)
    assert summary["rows"] == 8 and summary["generated_fields"] == {}
    assert summary["missing"] == {"observation_id": 8, "decision_id": 8}
    assert summary["preview"] and not summary["prerequisites"]
    second = tmp_path / "second"
    bundle = _herbarium(second)
    files = [p.relative_to(out) for p in out.rglob("*") if p.is_file()]
    assert len(files) == 4 and all(
        (out / f).read_bytes() == (second / f).read_bytes() for f in files
    )
    with pytest.raises(FileExistsError):
        scaffold_bundle(DEFINITION, out)
    assert all((out / f).read_bytes() == (second / f).read_bytes() for f in files)
    card = bundle.contracts[-1].spec()
    assert card["fields"]["mass"]["min"] == Decimal("0.000000000000000001")
    items = bundle.read(
        *(HERBARIUM / f for f in FILES),
        layout=out / "layout.json",
        observation_id=uuid4(),
        decision_id=uuid4(),
    )
    rows = {r.key: r.fields for r in items}
    assert rows["ext_card:001"]["specimen"] == Ref("ext_specimen:001")
    assert rows["ext_specimen:002"]["cabinet"] == Ref('ext_cabinet#["Б","01"]')


def test_generate_or_require_an_explicit_mapping(tmp_path):
    definition = tmp_path / "sample.json"
    definition.write_text(
        json.dumps(
            {
                "tables": [
                    {
                        "file": "cards.tsv",
                        "kind": "ext_card",
                        "channel": "sample",
                        "key": "Код",
                    }
                ]
            }
        ),
        encoding="utf-8-sig",
    )
    out = tmp_path / "draft"
    with pytest.raises(ContractError, match="unmapped columns"):
        scaffold_bundle(definition, out, input_dir=HERBARIUM, strict=True)
    assert not out.exists()
    draft = scaffold_bundle(definition, out, input_dir=HERBARIUM)
    assert len(draft["generated_fields"]["cards.tsv"]) == 3 and draft["rows"] == 3


def test_tree_in_any_row_order_and_source_dates(tmp_path):
    path = tmp_path / "places.csv"
    path.write_text(
        "Code,Parent,Start\nD,C,2026-02-02\nC,,2026-01-01\n", encoding="utf-8"
    )
    config = tmp_path / "places.toml"
    config.write_text(
        """channel = "geography"
[[tables]]
kind = "ext_place"
file = "places.csv"
key = "Code"
key_field = "code"
namespace = "town"
metadata = {Start = "valid_from"}
[tables.fields]
parent = {column = "Parent", source = "places.csv", required = false}
""",
        encoding="utf-8",
    )
    out = tmp_path / "tree"
    assert scaffold_bundle(config, out, strict=True)["rows"] == 2
    bundle = Bundle.load(out / "contracts")
    rows = bundle.read(
        path, layout=out / "layout.json", observation_id=uuid4(), decision_id=uuid4()
    )
    assert [r.key for r in rows] == ["town.ext_place:C", "town.ext_place:D"]
    assert rows[1].fields["parent"] == Ref(rows[0].key)
    assert rows[1].valid_from == date(2026, 2, 2)
    path.write_text(
        "Code,Parent,Start\nD,C,2026-02-02\nC,D,2026-01-01\n", encoding="utf-8"
    )
    with pytest.raises(ContractError, match="cycl"):
        scaffold_bundle(config, tmp_path / "invalid")
    assert not (tmp_path / "invalid").exists()


@pytest.mark.parametrize(
    ("old", "bad", "error"),
    [
        ('file = "cards.tsv"', 'file = "unknown.tsv"', "input directory"),
        ('file = "cards.tsv"', 'file = "../cards.tsv"', "filename"),
        ('file = "specimens.csv"', 'file = "CARDS.TSV"', "duplicate table"),
        ('source = "specimens.csv"', 'source = "missing.tsv"', "unknown source"),
        ('key = "Код"', 'kee = "Код"', "unknown"),
        ('column = "Масса, г"', 'column = "Код"', "repeated mapping"),
        ('source = "specimens.csv"', 'source = "cabinets.csv"', "key columns"),
        ('column = "Масса, г"', 'column = "Неверно"', "unmapped"),
        (
            "min = 0.000000000000000001",
            "min = 0.1",
            r"cards\.tsv row 1 record\.mass expects decimal.*min=0\.1",
        ),
        ("condition = ", "condition = 0\nother = ", "must be an object"),
        (
            '"Хрупкое"',
            '"Непригодно"',
            r"cards\.tsv row 1 record\.condition expects enum",
        ),
        ('"ext_card"', '"ext_specimen"', "duplicate contract"),
    ],
    ids=[
        "missing-file",
        "filename",
        "repeated-table",
        "missing-target",
        "unknown-option",
        "repeated-column",
        "wrong-width",
        "missing-column",
        "decimal-bound",
        "field-object",
        "enum-option",
        "repeated-kind",
    ],
)
def test_bad_definition_or_rows_leave_no_partial_draft(tmp_path, old, bad, error):
    content = DEFINITION.read_text(encoding="utf-8")
    definition = tmp_path / "input.toml"
    assert old in content
    definition.write_text(content.replace(old, bad, 1), encoding="utf-8")
    with pytest.raises(ContractError, match=error) as exc:
        scaffold_bundle(definition, tmp_path / "unused", input_dir=HERBARIUM)
    assert not (tmp_path / "unused").exists()
    assert "Хрупкое" not in str(exc.value) and "1.234567890123456789" not in str(
        exc.value
    )


def test_bundle_preserves_both_links_and_exact_receipt_membership(db, tmp_path):
    out = tmp_path / "draft"
    bundle = _herbarium(out)
    org = make_org(db, "herbarium")
    oid = org["org_id"]
    et, it, _, rd = _roles(org)
    captures = {
        file: CapturedFile.read(
            HERBARIUM / file,
            supplier="collection",
            dataset="plants",
            edition="one",
            observed_at=datetime(2026, 4, 1, tzinfo=UTC),
        )
        for file in FILES
    }
    with db.admin() as owner:
        owner.execute("SET LOCAL ROLE andromeda_db2_owner")
        assert len(bundle.install(owner)) == 3
    approve_types(db, org, *bundle.contracts)
    with (
        db.connect("editor", autocommit=True) as e,
        db.connect("importer", autocommit=True) as i,
        db.connect("reviewer", autocommit=True) as r,
        db.connect("reader", autocommit=True) as reader,
    ):
        args = (i, it, oid, "collection", "v1")
        with claim_files(*args, captures) as (run, evidence):
            items = bundle.read_delivery(
                captures,
                layout=out / "layout.json",
                evidence=evidence,
                decisions={key: org["prov"]["decision_id"] for key in captures},
            )
            writer = Writer(
                oid, run.writer(e, et, "edit"), et, run.writer(i, it, "ingest"), it
            )
            result = writer.write(reversed(items))
            assert writer.write(items) == result
            done = run.finish(e, et, "succeeded", {"canonical_total": len(captures)})
            assert done["receipt"]["effects"]["by_table"]["ext.revision"]["INSERT"] == 8
        with claim_files(*args, dict(reversed(captures.items()))) as (run, empty):
            assert not empty and run.result == done
        release = _publish(e, r, org, bundle.contracts[-1], "garden", date(2026, 4, 1))[
            "release_id"
        ]
        frozen = pub.read_release(reader, rd, release, exact=True)
        assert len(frozen["entries"]) == 8
        fields = [row["canonical"]["fields"] for row in frozen["entries"]]
        for code, building in (("001", "А"), ("002", "Б"), ("003", "А")):
            specimen = next(x for x in fields if x.get("accession") == code)
            assert (
                specimen["cabinet"]
                == result[f'ext_cabinet#["{building}","01"]']["entity_id"]
            )
            card = next(x for x in fields if x.get("code") == code)
            assert card["specimen"] == result[f"ext_specimen:{code}"]["entity_id"]
        assert next(x for x in fields if x.get("code") == "001")["mass"] == Decimal(
            "1.234567890123456789"
        )
        proof = pub.verify_release(reader, rd, release)
        assert proof["valid"] and proof["receipt_snapshot_verified"]
    expected = {
        receipt for row in result.values() for receipt in row["receipts"].values()
    }
    with db.admin() as c:
        actual = c.execute(
            "SELECT receipt_ids FROM pub.release_validation WHERE release_id=%s AND validation_status='passed'",
            (release,),
        ).fetchone()[0]
        assert len(actual) == 30 and {str(x) for x in actual} == expected


def test_empty_root_and_malformed_input_give_actionable_diagnostics(tmp_path):
    places = tmp_path / "places.csv"
    places.write_text("Code,Parent\nD,C\nC,\n", encoding="utf-8")
    config = tmp_path / "places.toml"
    config.write_text(
        """channel = "geography"
[[tables]]
kind = "ext_place"
file = "places.csv"
key = "Code"
[tables.fields]
parent = {column = "Parent", source = "places.csv", required = false}
""",
        encoding="utf-8",
    )
    out = tmp_path / "tree"
    with pytest.raises(ContractError, match=r"places\.csv row 2 .*key_field"):
        scaffold_bundle(config, out)
    assert not out.exists()
    places.write_text('Code,Parent\nD,"unclosed\nC,\n', encoding="utf-8")
    with pytest.raises(ContractError, match=r"places\.csv malformed table at line 3"):
        scaffold_bundle(config, out)
    assert not out.exists()
