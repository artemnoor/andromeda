"""One source package goes from the command line to PostgreSQL without a custom writer."""

import json
from pathlib import Path
from uuid import UUID, uuid4

import psycopg
import pytest
from extension_approvals import approve_types
from remediation_helpers import make_org
from test_0513_extensions import _roles

from andromeda_db2.extensions import Bundle, Contract, ContractError, Ref, Writer
from andromeda_db2.extensions.__main__ import main

EXAMPLE = Path(__file__).parents[1] / "examples/typed"


def test_cli_plan_and_complete_compile(capsys, tmp_path):
    assert main(["targets"]) == 0
    assert "organization" in capsys.readouterr().out.splitlines()
    assert main(["plan", str(EXAMPLE / "batch.jsonl"), str(EXAMPLE)]) == 0
    out = capsys.readouterr().out
    assert json.loads(out) == {
        "rows": 2,
        "versions": {"ext_instrument@1": 1, "ext_room@1": 1},
        "channels": ["equipment", "facilities"],
        "prerequisites": [],
    }
    assert "analyzer" not in out
    target = tmp_path / "migration.sql"
    assert (
        main(
            ["compile", "--complete", "--transaction", str(EXAMPLE), "-o", str(target)]
        )
        == 0
    )
    sql = target.read_text(encoding="utf-8")
    assert sql.startswith("BEGIN;") and sql.endswith("COMMIT;\n")
    assert sql.index('"kind": "ext_room"') < sql.index('"kind": "ext_instrument"')
    with pytest.raises(SystemExit):
        main(["check", str(EXAMPLE / "instrument.toml"), "--complete"])
    assert "ext_room" in capsys.readouterr().err
    bundle = Bundle.load(EXAMPLE)
    rows = bundle.read(EXAMPLE / "batch.jsonl")
    assert rows[0].key == "room-a"
    assert rows[1].fields["rooms"] == [Ref("room-a")]
    base = bundle.contracts[0]
    with pytest.raises(ContractError, match="nonconsecutive"):
        Bundle([base, Contract(base.spec() | {"version": 3})])


def test_batch_path_diagnostics(tmp_path):
    bundle = Bundle.load(EXAMPLE)
    path = tmp_path / "bad.jsonl"
    row = json.loads(
        (EXAMPLE / "batch.jsonl").read_text(encoding="utf-8").splitlines()[0]
    )
    path.write_text(
        "\n".join(
            json.dumps(row | mutation)
            for mutation in (
                {"fields": {"rooms": [{"$ref": None}]}},
                {"partners": None},
                {"kind": "wrong"},
                {"valid_from": "2026/01/01"},
                {"decision_idd": "private-result"},
                {"version": True},
            )
        ),
        encoding="utf-8",
    )
    with pytest.raises(ContractError) as err:
        bundle.read(path)
    assert all(f"row {i} " in str(err.value) for i in range(1, 7))
    assert "private-result" not in str(err.value)
    path.write_text(json.dumps(row), encoding="utf-8")
    with pytest.raises(ContractError, match="unresolved"):
        bundle.read(path)


def test_atomic_install_and_mixed_file_import(db, tmp_path):
    bundle = Bundle.load(EXAMPLE)
    # A missing dependency on the last install must roll back the preceding DDL.
    missing = Contract(
        {
            "kind": "ext_z",
            "channel": "demo",
            "version": 1,
            "fields": {"link": {"type": "reference", "target": "ext_missing"}},
        }
    )
    with db.admin() as c:
        c.execute("SET ROLE andromeda_db2_owner")
        with pytest.raises(psycopg.errors.ForeignKeyViolation):
            Bundle([bundle.contracts[0], missing]).install(c)
        assert c.execute("SELECT count(*) FROM ext.contract").fetchone() == (0,)
        assert bundle.install(c) == bundle.install(c)
    org = make_org(db, "batch")
    approve_types(db, org, *bundle.contracts)
    et, it, _, _ = _roles(org)
    source = tmp_path / "records.jsonl"
    records = []
    for line in (EXAMPLE / "batch.jsonl").read_text(encoding="utf-8").splitlines():
        record = json.loads(line)
        if record["kind"] == "ext_room":
            record["fields"]["organization"] = str(org["org_id"])
        del record["observation_id"], record["decision_id"]
        records.append(json.dumps(record))
    source.write_text("\n".join(records), encoding="utf-8")
    with pytest.raises(ContractError, match="missing"):
        bundle.read(source)
    with pytest.raises(ContractError, match="UUID"):
        bundle.read(source, observation_id="none", decision_id=uuid4())
    rows = bundle.read(
        source,
        observation_id=org["prov"]["observation_id"],
        decision_id=org["prov"]["decision_id"],
    )
    with (
        db.connect("editor", autocommit=True) as e,
        db.connect("importer", autocommit=True) as i,
    ):
        writer = Writer(org["org_id"], e, et, i, it)
        result = writer.write(rows)
        assert writer.write(rows) == result
        csv_inputs = []
        for name in ("instruments.csv", "rooms.csv"):
            text = (EXAMPLE / name).read_text(encoding="utf8")
            for n, value in enumerate(
                (
                    org["org_id"],
                    org["prov"]["observation_id"],
                    org["prov"]["observation_id"],
                    org["prov"]["decision_id"],
                ),
                1,
            ):
                text = text.replace(
                    f"00000000-0000-4000-8000-00000000000{n}", str(value)
                )
            target = tmp_path / name
            target.write_text(text, encoding="utf8")
            csv_inputs.append(target)
        assert writer.write(bundle.read(*csv_inputs)) == result
        assert (
            len(result["room-a"]["receipts"]) == 2
            and len(result["analyzer"]["receipts"]) == 4
        )
    with db.admin() as c:
        assert c.execute("SELECT rooms FROM ext.ext_instrument_v1").fetchone()[0] == [
            UUID(result["room-a"]["entity_id"])
        ]
