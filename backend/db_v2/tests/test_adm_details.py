"""Synthetic admissions supplements over the real isolated SDK schema."""

from datetime import date, datetime

import psycopg
import pytest
from remediation_helpers import add_full_dataset, publish_release
from test_adm import lab as lab  # noqa: PLC0414
from test_adm import manifest, u

from andromeda_db2.adm.details import (
    aggregate_seats,
    evaluate_requirements,
    read_details,
    register_detail,
)


def observed(lab, kind, target, fields, previous=None, **changes):
    release = lab.editor.query("catalog", valid_on=date(2026, 8, 1))["release_ref"]
    record = {
        "format": "adm-detail-1",
        "owner": lab.owner,
        "campaign": u(1),
        "release": release,
        "kind": kind,
        "target": target,
        "fields": fields,
        "previous": str(previous) if previous is not None else None,
    }
    source, _ = lab.evidence({**record, **changes})
    return source


def accept(lab, source):
    return register_detail(
        lab.reviewer, source["observation_id"], rationale="Reviewed coordinates"
    )


def test_detail_replay_revision_and_historical_withdrawal(lab):
    lab.setup()
    before = lab.editor.read("catalog")
    assert read_details(lab.editor)["items"] == []
    target = {"exam": u(10)}
    first = observed(
        lab, "exam", target, {"code": "01", "name": "Письменное испытание"}
    )
    one = accept(lab, first)
    assert accept(lab, first) == one
    with pytest.raises(
        psycopg.errors.InvalidParameterValue, match="detail_replay_conflict"
    ):
        register_detail(
            lab.reviewer, first["observation_id"], rationale="Another reason"
        )
    snap = read_details(lab.editor, historical_id=one)
    assert snap["mode"] == "historical"
    (item,) = snap["items"]
    assert item["value"]["name"] == "Письменное испытание"
    assert item["edition"] == first["edition_id"]
    assert item["source"] == first["source_id"]
    assert item["artifact"] == first["artifact_id"]
    assert item["locator_type"] == "line" and item["locator"] == "1"
    edit = {"code": "01", "name": "Профильное испытание"}
    two = accept(lab, observed(lab, "exam", target, edit, one))
    assert accept(lab, first) == one
    (current,) = read_details(lab.editor)["items"]
    assert current["previous_id"] == str(one) and current["revision"] == 2
    assert current["value"]["name"] == edit["name"]
    assert read_details(lab.editor, historical_id=one) == snap
    with pytest.raises(
        psycopg.errors.InvalidParameterValue, match="stale_detail_revision"
    ):
        accept(lab, observed(lab, "exam", target, edit, one))
    tombstone = accept(lab, observed(lab, "exam", target, None, two))
    assert read_details(lab.editor)["items"] == []
    (old,) = read_details(lab.editor, historical_id=tombstone)["items"]
    assert old["withdrawn"] and old["value"] is None
    assert lab.editor.read("catalog") == before


def test_typed_endpoints_and_independent_source_links(lab):
    ds = add_full_dataset(lab.db, lab.org)
    rel = publish_release(lab.db, lab.org, ds["components"], key="detail-academic")
    catalog = manifest(lab.org)
    catalog.update(
        academic_release=rel["release_id"],
        offerings=[
            {
                "id": u(71),
                "scope_id": u(5),
                "implementation": ds["implementation"]["version_id"],
                "direction": ds["direction"]["version_id"],
                "study_form": "очная",
            }
        ],
        links=[{"offering": u(71), "pool": u(6)}],
        relations=[{"a": u(8), "b": u(9), "kind": "disjoint"}],
    )
    catalog["resources"].append({**catalog["resources"][0], "id": u(12_000)})
    catalog["pools"][1]["fund"] = u(12_000)
    catalog["allocations"].append(
        {
            **catalog["allocations"][0],
            "id": u(9),
            "fund": u(12_000),
            "locator": "1:2:4",
        }
    )
    lab.setup(catalog)
    examples = [
        ("stage", {"stage": u(2)}, {"label": "Подача", "stage_kind": "submission"}),
        ("pool", {"pool": u(6)}, {"scope_level": "direction"}),
        (
            "participation",
            {"offering": u(71), "pool": u(6)},
            {"relation_type": "competes_in_pool", "status": "active"},
        ),
        ("rule", {"pool": u(6)}, {"version_label": "2026.1"}),
        (
            "achievement",
            {"pool": u(6), "achievement_code": "a"},
            {
                "achievement_name": "Конкурс",
                "rule_version": "v1",
                "additional_points": 0,
            },
        ),
        (
            "achievement",
            {"pool": u(6), "achievement_code": "b"},
            {
                "achievement_name": "Олимпиада",
                "rule_version": "v2",
                "additional_points": None,
            },
        ),
        ("exception", {"pool": u(7), "basis": u(27)}, {"justification": "Пункт 7"}),
        ("relation", {"a": u(8), "b": u(9)}, {"basis": "Независимые места, п. 2"}),
    ]
    expected = {}
    for kind, target, fields in examples:
        src = observed(lab, kind, target, fields)
        ref = accept(lab, src)
        expected[str(ref)] = kind, target, fields, src
    result = read_details(lab.editor)
    assert len(result["items"]) == len(examples)
    assert result["mode"] == "current" and result["valid_from"] == "2026-08-01"
    with lab.db.admin() as conn:
        for record in result["items"]:
            kind, target, fields, source = expected.pop(record["id"])
            assert record["kind"] == kind and record["target"] == target
            assert record["value"] == {**target, **fields}
            assert record["observation_id"] == source["observation_id"]
            decision = conn.execute(
                "SELECT target_refs,evidence_refs FROM gov.editorial_decision WHERE id=%s",
                (record["decision_id"],),
            ).fetchone()
            assert decision[0][:3] == [u(1), result["release"], kind]
            assert decision[1] == [source["observation_id"]]
    assert not expected
    for kind, target, fields in (
        (
            "participation",
            {"offering": u(71), "pool": u(7)},
            {"relation_type": "competes_in_pool", "status": "active"},
        ),
        ("exception", {"pool": u(6), "basis": u(27)}, {"justification": "Пункт 7"}),
        ("relation", {"a": u(9), "b": u(8)}, {"basis": "Wrong order"}),
    ):
        with pytest.raises(psycopg.errors.ForeignKeyViolation):
            accept(lab, observed(lab, kind, target, fields))
    assert read_details(lab.editor) == result


def test_reject_foreign_malformed_and_unauthorized(lab):
    from dataclasses import replace
    from uuid import uuid4

    lab.setup()
    target = {"exam": u(10)}
    fields = {"code": "01", "name": "Письменное испытание"}
    valid = observed(lab, "exam", target, fields)
    with pytest.raises(psycopg.errors.InsufficientPrivilege):
        register_detail(lab.editor, valid["observation_id"], rationale="Wrong role")
    with pytest.raises(psycopg.errors.InsufficientPrivilege):
        read_details(lab.reader)
    with pytest.raises(psycopg.errors.InsufficientPrivilege):
        read_details(replace(lab.editor, owner=uuid4()))
    with pytest.raises(psycopg.errors.InsufficientPrivilege):
        lab.editor.connection.execute("SELECT * FROM adm.detail_revision")
    with pytest.raises(psycopg.errors.InsufficientPrivilege):
        lab.reviewer.connection.execute("DELETE FROM adm.exam_detail")
    with pytest.raises(psycopg.errors.InvalidParameterValue):
        register_detail(lab.reviewer, valid["observation_id"], rationale=" ")
    for changes in (
        {"owner": u(7)},
        {"campaign": u(2)},
        {"release": u(3)},
        {"extra": "x"},
    ):
        with pytest.raises(
            psycopg.errors.InvalidParameterValue, match="invalid_detail_envelope"
        ):
            accept(lab, observed(lab, "exam", target, fields, **changes))
    for example in [
        ("exam", target, None),
        ("exam", {"exam": u(10), "unused": "x"}, fields),
        ("exam", {"exam": u(10).upper()}, fields),
        ("exam", target, {"code": "01"}),
        ("exam", target, {"code": True, "name": "test"}),
        ("exam", target, {**fields, "name": "\n"}),
        ("exam", target, {**fields, "extra": False}),
        ("unknown", target, fields),
        ("stage", {"stage": u(2)}, {"label": "Test", "stage_kind": "exam"}),
        (
            "achievement",
            {"pool": u(6), "achievement_code": "a"},
            {
                "achievement_name": "Prize",
                "rule_version": "1",
                "additional_points": "1",
            },
        ),
    ]:
        src = observed(lab, *example)
        with pytest.raises(psycopg.errors.InvalidParameterValue):
            accept(lab, src)
    with lab.reviewer.connection.transaction(force_rollback=True):
        accept(lab, valid)
    assert read_details(lab.editor)["items"] == []


def test_two_writers_one_head(lab):
    from concurrent.futures import ThreadPoolExecutor
    from dataclasses import replace
    from threading import Barrier

    lab.setup()
    candidates = [
        observed(lab, "rule", {"pool": u(7)}, {"version_label": version})
        for version in ("v1", "v2")
    ]
    gate = Barrier(2, timeout=30)

    def perform(source):
        with lab.db.connect("reviewer", autocommit=True) as conn:
            gate.wait()
            try:
                return register_detail(
                    replace(lab.reviewer, connection=conn),
                    source["observation_id"],
                    rationale="Review",
                )
            except psycopg.errors.InvalidParameterValue as error:
                assert error.diag.message_primary == "stale_detail_revision"
                return None

    with ThreadPoolExecutor(2) as pool:
        results = list(pool.map(perform, candidates))
    assert results.count(None) == 1
    (item,) = read_details(lab.editor)["items"]
    assert item["revision"] == 1 and item["id"] in {str(value) for value in results}


def test_new_catalog_never_inherits_private_supplement(lab):
    from dataclasses import replace

    from andromeda_db2.adm import catalog_item

    catalog = manifest(lab.org)
    lab.setup(catalog)
    src = observed(lab, "pool", {"pool": u(6)}, {"scope_level": "direction"})
    saved = accept(lab, src)
    old = read_details(lab.editor, historical_id=saved)
    revised = {
        "offerings": [],
        "links": [],
        "relations": [],
        **catalog,
        "title": "Amended",
        "valid_from": "2026-07-01",
        "valid_to": "2026-09-01",
    }
    prov, raw = lab.evidence(revised)
    item = catalog_item(revised, raw, prov["observation_id"], prov["decision_id"])
    lab.writer.write([replace(item, key=item.key + "-updated")])
    lab.publish("ext_adm_catalog", "detail-new")
    with pytest.raises(
        psycopg.errors.InvalidParameterValue, match="stale_detail_catalog"
    ):
        read_details(lab.editor)
    with pytest.raises(
        psycopg.errors.InvalidParameterValue, match="stale_detail_catalog"
    ):
        accept(lab, src)
    assert read_details(lab.editor, historical_id=saved) == old


def explicit_inputs():
    rule = {
        "id": "R1",
        "version_label": "2026.1",
        "status": "published",
        "root_node_ref": "x",
        "valid_from": "2026-01-01",
        "valid_to": "2027-01-01",
    }
    node = {
        "id": "x",
        "node_kind": "exam",
        "exam_ref": "E1",
        "minimum_score": 46,
        "rule_set_ref": "R1",
    }
    fact = {
        "id": "F1",
        "version_label": "2026.1",
        "subject_ref": "opaque-a",
        "rule_set_ref": "R1",
        "condition_node_ref": "x",
        "fact_status": "met",
    }

    return rule, node, fact


def test_explicit_node_subject_version_and_indeterminate_answer():
    rule, node, fact = explicit_inputs()

    def calculate(facts):
        return evaluate_requirements(
            rule, [node], facts, subject_ref="opaque-a", as_of=date(2026, 8, 1)
        )

    out = calculate([fact])
    assert out["status"] == "eligible"
    assert out["algorithm_version"] == "adm-explicit-exam-facts-v1"
    assert datetime.fromisoformat(out["computed_at"]).utcoffset().total_seconds() == 0
    assert out["facts_refs"] == ["F1"] and out["version_label"] == "2026.1"
    assert calculate([])["status"] == "indeterminate"
    for state in ("unknown", "not_applicable"):
        fresh = calculate([{**fact, "fact_status": state}])
        assert fresh["status"] == "indeterminate" and fresh["fact_statuses"] == {
            "F1": state
        }
    assert calculate([{**fact, "fact_status": "not_met"}])["status"] == "not_eligible"
    for field in (
        "subject_ref",
        "rule_set_ref",
        "version_label",
        "condition_node_ref",
        "fact_status",
    ):
        with pytest.raises(ValueError):
            calculate([{**fact, field: "foreign"}])
    with pytest.raises(ValueError):
        calculate([fact, fact])
    with pytest.raises(ValueError):
        evaluate_requirements(
            rule, [node], [fact], subject_ref="opaque-a", as_of=date(2027, 1, 1)
        )


def test_seat_question_and_clock_are_preserved_without_evidence():
    q = {
        "query_kind": "pool_capacity",
        "target_ids": ["P1"],
        "context": {"campaign_ref": "C1", "as_of": "2026-06-01"},
    }
    out = aggregate_seats(
        [],
        q,
        [],
        query_scope="Места конкурса P1 на 1 июня",
        proof=None,
        corpus_checksum="a" * 64,
    )
    assert out["query_scope"] == "Места конкурса P1 на 1 июня"
    assert out["aggregation_status"] != "exact" and out["value"] is None
    assert datetime.fromisoformat(out["computed_at"]).tzinfo is not None


def test_observation_must_match_document_line(lab):
    import json

    from auth_helpers import seed_provenance

    lab.setup()
    release = lab.editor.query("catalog", valid_on=date(2026, 8, 1))["release_ref"]
    record = {
        "format": "adm-detail-1",
        "owner": lab.owner,
        "campaign": u(1),
        "release": release,
        "kind": "rule",
        "target": {"pool": u(6)},
        "fields": {"version_label": "official"},
        "previous": None,
    }
    raw = json.dumps(record)
    other = json.dumps({**record, "fields": {"version_label": "other"}})
    for payload in [other, other + "\n" + raw]:
        src = seed_provenance(
            lab.db,
            lab.owner,
            lab.org["roles"],
            payload=payload.encode(),
            raw_value=raw,
        )
        with pytest.raises(
            psycopg.errors.InvalidParameterValue, match="missing_detail_source"
        ):
            accept(lab, src)
    good = seed_provenance(
        lab.db,
        lab.owner,
        lab.org["roles"],
        payload=(raw + "\r\n" + other).encode(),
        raw_value=raw,
    )
    accept(lab, good)
    (current,) = read_details(lab.editor)["items"]
    assert current["value"]["version_label"] == "official"


@pytest.mark.parametrize(
    "changes",
    [
        {"exam_ref": "  "},
        {"minimum_score": False},
        {"minimum_score": "bad"},
        {"ordinal": False},
        {"ordinal": -1},
    ],
)
def test_explicit_fact_cannot_bypass_tree_validation(changes):
    rule, node, fact = explicit_inputs()
    out = evaluate_requirements(
        rule, [node | changes], [fact], subject_ref="opaque-a", as_of=date(2026, 1, 1)
    )
    assert out["status"] == "indeterminate" and out["facts_refs"] == []


@pytest.mark.parametrize(
    "changes",
    [
        {"valid_period": {"valid_from": "1999-01-01", "valid_to": "2000-01-01"}},
        {"open_start": True},
        {"valid_to": None},
        {"valid_from": "20260101"},
    ],
)
def test_explicit_period_has_one_canonical_form(changes):
    rule, node, fact = explicit_inputs()
    with pytest.raises(ValueError):
        evaluate_requirements(
            rule | changes,
            [node],
            [fact],
            subject_ref="opaque-a",
            as_of=date(2026, 1, 1),
        )


@pytest.mark.parametrize(
    "changes", [{}, {"ordinal": 0}, {"ordinal": 2, "choice_group": 42}]
)
def test_explicit_sibling_order_and_choice_group(changes):
    rule, node, fact = explicit_inputs()
    root = {
        "id": "root",
        "rule_set_ref": "R1",
        "node_kind": "operator",
        "operator": "AND",
    }
    first = node | {"parent_node_ref": "root", "ordinal": 0}
    second = node | {"id": "a", "exam_ref": "E2", "parent_node_ref": "root"}
    facts = [fact, fact | {"id": "F2", "condition_node_ref": "a"}]

    def evaluate(fields):
        return evaluate_requirements(
            rule | {"root_node_ref": "root"},
            [second | fields, root, first],
            facts,
            subject_ref="opaque-a",
            as_of=date(2026, 1, 1),
        )

    valid = evaluate({"ordinal": 1, "choice_group": "G1"})
    assert valid["eligible"] is True
    assert [row["node"] for row in valid["trace"]] == ["x", "a", "root"]
    assert evaluate(changes)["status"] == "indeterminate"
