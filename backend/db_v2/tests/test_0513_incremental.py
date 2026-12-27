"""An existing shelf or a library object in another feed is a link, never a new assertion."""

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
from andromeda_db2.extensions import (
    Bundle,
    Contract,
    ContractError,
    Item,
    Ref,
    Writer,
    prepare,
)
from andromeda_db2.extensions.__main__ import main


def _receipt(number):
    key = f"ext_shelf:00{number}"
    return {
        "source_key": key,
        "entity_id": str(uuid4()),
        "kind": "ext_shelf",
        "version_id": str(uuid4()),
        "schema_version": 1,
    }


def _index():
    return {r["source_key"]: r for r in (_receipt(1), _receipt(2))}


def test_only_named_tables_and_previously_bound_links(tmp_path, capsys):
    bundle = Bundle.load(SCHEMA)
    partial = {"layout": LAYOUT, "partial": True, "preview": True}
    shelves = _index()
    with pytest.raises(ContractError, match="exactly once"):
        bundle.plan(DATA[0], layout=LAYOUT, known=shelves, preview=True)
    with pytest.raises(ContractError, match="unresolved"):
        bundle.plan(DATA[0], **partial)
    with pytest.raises(ContractError, match="layout"):
        bundle.plan(DATA[0], partial=True, known=shelves, preview=True)
    with pytest.raises(ContractError, match="layout"):
        bundle.plan(DATA[0], DATA[0], known=shelves, **partial)
    with pytest.raises(ContractError, match="layout"):
        bundle.plan(tmp_path / "unknown.csv", known=shelves, **partial)
    with pytest.raises(ContractError, match="also an input"):
        bundle.plan(*DATA, known=shelves, **partial)

    args = [
        "plan",
        str(DATA[0]),
        str(SCHEMA),
        "--layout",
        str(LAYOUT),
        "--partial",
        "--preview",
    ]
    path = tmp_path / "prior.json"
    path.write_text(json.dumps(shelves), encoding="utf-8")
    assert main([*args, "--known", str(path)]) == 0
    report = json.loads(capsys.readouterr().out)
    assert report == bundle.plan(DATA[0], known=shelves, **partial)
    assert report["rows"] == report["missing"]["observation_id"] == 2
    assert report["versions"] == {"ext_volume@1": 2}
    assert "entity_id" not in json.dumps(report)
    for value in ("null", "[]", '{"s":null,"s":{}}'):
        path.write_text(value, encoding="utf-8")
        with pytest.raises(SystemExit) as exc:
            main([*args, "--known", str(path)])
        assert exc.value.code == 2
        capsys.readouterr()


@pytest.mark.parametrize(
    "change",
    [
        {"kind": "ext_volume"},
        {"source_key": "ext_shelf:001"},
        {"entity_id": "not-an-id"},
        {"version_id": None},
        {"schema_version": True},
        {"schema_version": 0},
    ],
)
def test_wrong_prior_link_fails_before_writes(change):
    known = _index()
    known["ext_shelf:002"].update(change)
    with pytest.raises(ContractError):
        Bundle.load(SCHEMA).plan(
            DATA[0], layout=LAYOUT, known=known, partial=True, preview=True
        )


def test_known_and_local_lists_keep_order_and_validate_the_resolved_set():
    package = Contract(
        {
            "kind": "ext_room",
            "version": 1,
            "channel": "library",
            "fields": {"shelves": {"type": "references", "target": "ext_shelf"}},
        }
    )
    known = _index()
    key = "ext_shelf:002"
    prior = known[key]["entity_id"]
    local = Bundle.load(SCHEMA).read(
        DATA[1],
        layout=LAYOUT,
        partial=True,
        observation_id=uuid4(),
        decision_id=uuid4(),
    )[0]
    del known[local.key]

    def room(*values):
        return Item(package, "room", {"shelves": list(values)}, uuid4(), uuid4())

    row = room(Ref(key), Ref(local.key))
    prepared = prepare([row, local], known=known)
    assert prepared[0] == local
    assert prepared[1].fields == {"shelves": [prior, Ref(local.key)]}
    assert row.fields["shelves"][0] == Ref(key)
    with pytest.raises(ContractError, match="shelves"):
        prepare([room(Ref(key), prior)], known=known)
    with pytest.raises(ContractError, match="shelves"):
        prepare([room(Ref(key), Ref("absent"))], known=known)


def test_load_books_without_rewriting_shelves_and_correct_one_book(db, tmp_path):
    bundle = Bundle.load(SCHEMA)
    org = make_org(db, "incremental")
    et, it, _, rd = _roles(org)
    oid = org["org_id"]
    with db.admin() as c:
        c.execute("SET LOCAL ROLE andromeda_db2_owner")
        bundle.install(c)
    approve_types(db, org, *bundle.contracts)

    def inputs(path, label, known=None):
        evidence = seed_provenance(db, oid, org["roles"], label=label)
        return bundle.read(
            path,
            layout=LAYOUT,
            partial=True,
            known=known,
            observation_id=evidence["observation_id"],
            decision_id=evidence["decision_id"],
        )

    with (
        db.connect("editor", autocommit=True) as e,
        db.connect("importer", autocommit=True) as i,
        db.connect("reviewer", autocommit=True) as r,
        db.connect("reader", autocommit=True) as reader,
    ):
        writer = Writer(oid, e, et, i, it)
        shelves = writer.write(inputs(DATA[1], "shelves"))
        rows = inputs(DATA[0], "books", shelves)
        books = writer.write(rows)
        assert writer.write(reversed(rows)) == books
        assert set(books) == {"ext_volume:001", "ext_volume:002"}
        assert rows[0].fields["shelf"] == shelves["ext_shelf:002"]["entity_id"]
        volume = rows[0].contract
        day = date(2026, 1, 1)
        old = _publish(e, r, org, volume, "first", day)["release_id"]
        before = pub.read_release(reader, rd, old, exact=True)

        change = tmp_path / DATA[0].name
        header, first, _ = DATA[0].read_text(encoding="utf-8-sig").splitlines()
        change.write_text(
            header + "\n" + first.replace("\t3\t", "\t5\t") + "\n", encoding="utf-8"
        )
        changes = inputs(change, "change", shelves)
        previous = {changes[0].key: books[changes[0].key]}
        changed = writer.revise(changes, previous=previous, edition="more")
        assert writer.revise(changes, previous=previous, edition="more") == changed
        assert set(changed) == {"ext_volume:001"}
        assert changed["ext_volume:001"]["ordinal"] == 2
        new = _publish(e, r, org, volume, "second", day)["release_id"]
        assert pub.read_release(reader, rd, old, exact=True) == before
        assert all(pub.verify_release(reader, rd, rid)["valid"] for rid in (old, new))
        current = pub.read_active_release(reader, rd, oid, "library", exact=True)
        assert len(current["entries"]) == 4
        assert any(
            row["canonical"]["fields"].get("copies") == 5 for row in current["entries"]
        )

    with db.admin() as c:
        assert c.execute(
            "SELECT kind,count(*) FROM ext.revision GROUP BY kind ORDER BY kind"
        ).fetchall() == [("ext_shelf", 2), ("ext_volume", 3)]
