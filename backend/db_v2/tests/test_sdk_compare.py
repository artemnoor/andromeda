"""Source-independent schema review and lossless release comparisons."""

import json
from decimal import Decimal
from uuid import UUID

import pytest

from andromeda_db2.extensions import Bundle, Contract, ContractError, render_json
from andromeda_db2.extensions.compare import (
    compare_releases,
    compare_schemas,
    read_release_json,
)


def sample(version=1, channel="collections", kind="ext_case", **fields):
    return Contract(
        {
            "kind": kind,
            "channel": channel,
            "version": version,
            "fields": fields or {"code": {"type": "text"}},
        }
    )


def test_schema_delta():
    first = sample()
    optional = sample(
        2, code={"type": "text"}, title={"type": "text", "required": False}
    )
    newest = sample(
        3,
        code={"type": "text"},
        title={"type": "text", "required": False},
        opened={"type": "date"},
    )
    crate = sample(kind="ext_crate", item={"type": "reference", "target": "ext_case"})
    before = Bundle([first])
    report = compare_schemas(before, Bundle([crate, newest, optional]))
    assert report["added"] == ["ext_crate"]
    assert report["retained_versions"] == [{"kind": "ext_case", "version": 1}]
    assert not report["conflicts"] and not report["prerequisites"]
    assert [r["fields"] for r in report["changed"]] == [["title"], ["opened"]]
    assert [r["required"] for r in report["changed"]] == [[], ["opened"]]
    assert not compare_schemas(before, before)["changed"]


@pytest.mark.parametrize(
    "old,new,expected",
    [
        (sample(), sample(code={"type": "integer"}), "version_redefined"),
        (sample(), sample(2, code={"type": "integer"}), "incompatible_contract"),
        (sample(), sample(2, field={"type": "text"}), "incompatible_contract"),
        (sample(), sample(2, channel="replacement"), "incompatible_contract"),
        (sample(), sample(3), "version_gap"),
        (sample(), sample(kind="ext_locker"), "missing_kind"),
        (sample(2), sample(), "downgrade"),
    ],
)
def test_actionable_schema_errors(old, new, expected):
    report = compare_schemas(Bundle([old]), Bundle([new]))
    assert any(e["code"] == expected and e["action"] for e in report["conflicts"])


def uid(n):
    return str(UUID(int=n))


def entry(version=1, entity=1, kind="ext_case", **fields):
    return {
        "component_kind": kind,
        "entity_id": uid(entity),
        "row_version_ref": uid(version),
        "canonical": {"fields": fields},
    }


def release(*rows, number=88):
    return {
        "id": uid(number),
        "channel": "collections",
        "scope_org_id": uid(90),
        "entries": list(rows),
    }


def test_json_and_api_keep_precision_and_types(tmp_path):
    a = release(
        entry(
            total=Decimal("9.000000000000000001"),
            flag=False,
            note="private",
            tags=["a", "b"],
        )
    )
    b = release(
        entry(2, total=Decimal("9.000000000000000002"), flag=0, tags=["b", "a"]),
        number=87,
    )
    f = tmp_path / "export.json"
    f.write_text(render_json(a), encoding="utf8")
    report = compare_releases(read_release_json(f), b)
    assert report == compare_releases(a, b)
    assert report["changed"][0]["fields"] == ["flag", "note", "tags", "total"]
    assert "private" not in render_json(report)
    with pytest.raises(ContractError, match="exact=True"):
        compare_releases(a, release(entry(total=0.1)))
    f.write_text('{"a":1,"a":2}', encoding="utf8")
    with pytest.raises(ContractError, match="unique keys"):
        read_release_json(f)


def test_same_subject_can_have_multiple_versions_and_different_kinds():
    a = release(entry(), entry(2), entry(kind="ext_box"), entry(3, 3))
    b = release(entry(2), entry(4), entry(kind="ext_box"), entry(5, 5), number=89)
    report = compare_releases(a, b)
    assert not report["conflicts"]
    assert report["changed"][0]["before_versions"] == [uid(1), uid(2)]
    assert report["changed"][0]["after_versions"] == [uid(2), uid(4)]
    assert len(report["changed"]) == 1
    assert [r["entity_id"] for r in report["added"]] == [uid(5)]
    assert [r["entity_id"] for r in report["removed"]] == [uid(3)]
    unpaired = compare_releases(a, release(entry(6), entry(7)))
    assert unpaired["changed"][0]["unpaired"]
    assert report == compare_releases(release(*reversed(a["entries"])), b)


def test_conflicting_manifests_and_coverage():
    a = release(entry(total=1))
    b = release(entry(total=2), number=89)
    b["coverage_kind"] = "bounded"
    report = compare_releases(a, b)
    assert report["coverage_changed"]
    assert report["conflicts"][0]["code"] == "same_version_different_content"
    assert (
        compare_releases(a, release(entry(entity=2)))["conflicts"][0]["code"]
        == "version_moved"
    )
    assert (
        compare_releases(a, {**b, "channel": "elsewhere"})["conflicts"][0]["code"]
        == "different_scope"
    )
    with pytest.raises(ContractError, match="Duplicate"):
        compare_releases(a, release(entry(), entry()))
    with pytest.raises(ContractError, match="canonical"):
        compare_releases(a, release({}))


def test_same_release_requires_same_entries():
    a = release(entry())
    report = compare_releases(a, release(entry(2)))
    assert report["conflicts"][-1]["code"] == "same_release_different_manifest"
    assert not compare_releases(a, a)["conflicts"]
    row = entry()
    row["canonical"]["version_id"] = uid(5)
    with pytest.raises(ContractError, match="Canonical version"):
        compare_releases(a, release(row))


def test_review_from_cli(tmp_path, capsys):
    from andromeda_db2.extensions.__main__ import main

    a, b, out = (tmp_path / name for name in ("left.json", "right.json", "report.json"))
    a.write_text(render_json(sample().spec()), encoding="utf-8")
    b.write_text(
        render_json(
            sample(
                2,
                code={"type": "text"},
                item={"type": "reference", "target": "ext_other"},
            ).spec()
        ),
        encoding="utf-8",
    )
    assert main(["diff-schema", str(a), str(b)]) == 0
    data = json.loads(capsys.readouterr().out)
    assert data["prerequisites"] == [{"kind": "ext_other", "version": 1}]
    assert data["changed"][0]["required"] == ["item"]
    b.write_text(render_json(sample(3).spec()), encoding="utf-8")
    assert main(["diff-schema", str(a), str(b)]) == 1
    assert json.loads(capsys.readouterr().out)["conflicts"][0]["code"] == "version_gap"
    a.write_text(render_json(release(entry())), encoding="utf-8")
    b.write_text(
        render_json(release(entry(3, label="private"), number=89)), encoding="utf-8"
    )
    assert main(["diff-release", str(a), str(b), "-o", str(out)]) == 0
    assert json.loads(out.read_bytes())["changed"][0]["fields"] == ["label"]
    assert b"private" not in out.read_bytes()
