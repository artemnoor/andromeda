"""Exercise the actual reviewed catalogue command after publication, not just SDK parsing."""

from contextlib import ExitStack
from dataclasses import replace
from datetime import date

import psycopg
import pytest
from helpers import EXPECTED_HEAD
from test_0512_legacy import _upgrade
from test_0512_legacy import legacy as legacy  # noqa: PLC0414
from test_adm import Lab, manifest, u
from test_adm import lab as lab  # noqa: PLC0414

from andromeda_db2.adm import catalog_item


def _revision(lab):
    catalog = manifest(lab.org)
    lab.setup(catalog)
    return {
        **catalog,
        "offerings": [],
        "links": [],
        "relations": [],
        "title": "Amended",
        "valid_from": "2026-07-01",
        "valid_to": "2026-09-01",
    }


def _publish(lab, revised):
    prov, raw = lab.evidence(revised)
    keys = {"observation": prov["observation_id"], "decision": prov["decision_id"]}
    item = catalog_item(revised, raw, keys["observation"], keys["decision"])
    lab.writer.write([replace(item, key=item.key + "-updated")])
    lab.publish("ext_adm_catalog", "catalog-new")
    return keys


@pytest.mark.parametrize(
    ("section", "patch"),
    [
        ("allocations", {}),
        ("allocations", {"quantity": 0}),
        ("allocations", {"quantity": True}),
        ("allocations", {"semantics": "unknown"}),
        ("allocations", {"state": "unknown", "quantity": None}),
        ("allocations", {"fund": u(4)}),
        ("links", {"offering": u(9), "pool": u(6), "places": 2}),
        ("links", {"offering": u(9), "pool": u(6)}),
        ("resources", {"reusable": False}),
        ("pools", {"scope_id": None}),
        ("pools", {"fund": u(4)}),
        ("relations", {"a": u(8), "b": u(8), "kind": "disjoint"}),
        ("exams", {"subject": "physics"}),
        ("routes", {"cap": 101}),
        ("slots", {"exam": u(300)}),
        ("slots", {"priority": 1}),
        ("bases", {"effect": "arbitrary"}),
        ("statistics", {"admitted": -1}),
        ("statistics", {"pool": u(99)}),
        ("quotas", {"lo": 2}),
        ("members", {"pool": u(7)}),
        ("channels", {"sender": u(500)}),
        ("stages", {"action": "other"}),
        ("proofs", {"extra": "unknown"}),
    ],
)
def test_invalid_revision_never_becomes_a_catalog(lab, section, patch):
    revised = _revision(lab)
    rows = revised[section]
    if not rows:
        rows.append(patch)
    elif patch:
        rows[0].update(patch)
    else:
        rows[0] = {}
    keys = _publish(lab, revised)
    with pytest.raises(psycopg.errors.InvalidParameterValue):
        lab.reviewer.command("catalog_version", "amend", 0, **keys)
    with lab.db.admin() as conn:
        assert conn.execute("SELECT version FROM adm.catalog_version").fetchall() == [
            (0,)
        ]
        assert conn.execute("SELECT rev FROM adm.campaign").fetchall() == [(0,)]


def test_disjoint_revision_keeps_one_allocation_per_fund(lab):
    revised = _revision(lab)
    revised["resources"].append({**revised["resources"][0], "id": u(51), "capacity": 0})
    revised["allocations"].append(
        {**revised["allocations"][0], "id": u(52), "fund": u(51), "quantity": 0}
    )
    revised["relations"] = [{"a": u(52), "b": u(8), "kind": "disjoint"}]
    keys = _publish(lab, revised)
    result = lab.reviewer.command("catalog_version", "amend", 0, **keys)
    assert result["revision"] == 1
    assert lab.reviewer.command("catalog_version", "amend", 0, **keys) == result
    assert lab.editor.query("catalog", valid_on=date(2026, 8, 1))["value"] == revised


@pytest.mark.parametrize(
    "case", ["valid", "wrong_form", "cross_scope", "duplicate_link"]
)
def test_revision_requires_the_same_academic_scope(lab, case):
    from remediation_helpers import add_full_dataset, publish_release

    dataset = add_full_dataset(lab.db, lab.org)
    release = publish_release(
        lab.db, lab.org, dataset["components"], key="adm-academic"
    )
    revised = _revision(lab)
    revised.update(
        academic_release=release["release_id"],
        offerings=[
            {
                "id": u(71),
                "scope_id": u(77) if case == "cross_scope" else u(5),
                "implementation": dataset["implementation"]["version_id"],
                "direction": dataset["direction"]["version_id"],
                "study_form": "заочная" if case == "wrong_form" else "очная",
            }
        ],
        links=[{"offering": u(71), "pool": u(6)}],
    )
    if case == "duplicate_link":
        revised["links"] *= 2
    keys = _publish(lab, revised)
    if case == "valid":
        assert (
            lab.reviewer.command("catalog_version", "amend", 0, **keys)["revision"] == 1
        )
        assert (
            lab.editor.query("catalog", valid_on=date(2026, 8, 1))["value"] == revised
        )
    else:
        reason = (
            "academic_scope_mismatch"
            if case == "wrong_form"
            else "invalid_pool_participation"
        )
        with pytest.raises(psycopg.errors.InvalidParameterValue, match=reason):
            lab.reviewer.command("catalog_version", "amend", 0, **keys)


@pytest.mark.parametrize(
    "case", ["missing_relation", "same_fund", "repeated_id", "wrong_relation"]
)
def test_revision_rejects_unproven_capacity(lab, case):
    revised = _revision(lab)
    revised["resources"].append({**revised["resources"][0], "id": u(51)})
    revised["allocations"].append(
        {
            **revised["allocations"][0],
            "id": u(8) if case == "repeated_id" else u(52),
            "fund": u(3) if case == "same_fund" else u(51),
        }
    )
    if case != "missing_relation":
        kind = "partial" if case == "wrong_relation" else "disjoint"
        revised["relations"] = [{"a": u(52), "b": u(8), "kind": kind}]
    keys = _publish(lab, revised)
    reason = "duplicate_catalog_id" if case == "repeated_id" else "unproved_capacity"
    with pytest.raises(psycopg.errors.InvalidParameterValue, match=reason):
        lab.reviewer.command("catalog_version", "amend", 0, **keys)


@pytest.mark.parametrize("review", ["accepted", "unverified", "disputed", "retracted"])
@pytest.mark.parametrize("new", [False, True])
def test_reviewed_tuition_keeps_status_separate_from_amount(lab, new, review):
    revised = _revision(lab) if new else manifest(lab.org)
    price = revised["prices"][0]
    accepted = review == "accepted"
    price.update(
        review_status=review,
        state="known" if accepted else "withheld",
        amount=0 if accepted else None,
    )
    if new:
        keys = _publish(lab, revised)
        lab.reviewer.command("catalog_version", "amend", 0, **keys)
    else:
        lab.setup(revised)
    with lab.db.admin() as conn:
        target = conn.execute(
            "SELECT valid_from FROM adm.catalog_version WHERE version=%s", (int(new),)
        ).fetchone()[0]
    result = lab.reader.query("tuition", u(6), valid_on=target)
    assert result["status"] == "ready"
    (statement,) = result["value"]
    assert statement["review_status"] == review
    assert statement["amount"] == ("0" if accepted else None)
    assert statement["state"] == price["state"]
    snapshot = lab.reader.query("tuition", u(6))
    legacy_rows = lab.reader.read("prices")
    if new:
        # Without a reviewed date the original campaign basis is stale.
        assert snapshot["status"] == "stale" and snapshot["value"] is None
        assert legacy_rows == []
    else:
        assert snapshot["status"] == "ready" and snapshot["value"] == [statement]
        (initial,) = legacy_rows
        assert initial["review_status"] == review
        assert initial["amount"] == price["amount"]


@pytest.mark.parametrize(
    "review", [None, "final", "retracted", "disputed", "unverified"]
)
def test_disputed_or_unreviewed_amount_never_appears(lab, review):
    revised = _revision(lab)
    revised["prices"][0].update(review_status=review, state="known", amount=10)
    keys = _publish(lab, revised)
    with pytest.raises(
        psycopg.errors.InvalidParameterValue, match="invalid_price_review"
    ):
        lab.reviewer.command("catalog_version", "amend", 0, **keys)
    assert lab.editor.query("catalog", valid_on=date(2026, 8, 1))["status"] != "ready"


@pytest.mark.parametrize("review", ["unverified", "disputed", "retracted"])
def test_quote_does_not_disclose_a_nonaccepted_statement(review):
    from datetime import UTC, datetime

    from andromeda_db2.adm import quote

    now = datetime(2026, 2, 1, tzinfo=UTC)
    scope = {
        "course": 1,
        "year": 2026,
        "pool": "P",
        "payer": "A",
        "form": "F",
        "campus": "C",
        "period": "year",
        "currency": "RUB",
        "discount": "none",
        "indexation": "flat",
        "bound": "max",
    }
    row = {
        "scope": scope,
        "evidence": "fragment",
        "decision": "D",
        "recorded": now,
        "from": now.date(),
        "to": date(2027, 1, 1),
        "retired": None,
        "amount": "999",
        "state": "known",
    }

    def get(**changes):
        return quote(
            [{**row, **changes}], scope=scope, valid_on=now.date(), known_at=now
        )

    for value in (get(review_status=review), get(status=review)):
        assert "amount" not in value and value["status"] == review
        assert value["decision"] == "D" and value["evidence"] == "fragment"
    assert get(review_status="accepted")["amount"] == 999
    with pytest.raises(ValueError, match="invalid_price_review"):
        get(status=review, review_status="accepted")
    with pytest.raises(ValueError, match="invalid_price_review"):
        get(review_status=None)


@pytest.mark.parametrize("valid", [False, True])
def test_preexisting_active_revision_is_verified_without_rewriting_history(
    legacy, valid
):
    _upgrade(legacy.migrator_dsn, legacy.database, "0033_vocabulary_order")
    with ExitStack() as stack:
        lab = Lab(legacy, stack)
        revised = _revision(lab)
        if not valid:
            revised["allocations"] = [{}]
        keys = _publish(lab, revised)
        lab.reviewer.command("catalog_version", "amend", 0, **keys)
    query = "SELECT version, document, digest FROM adm.catalog_version ORDER BY version"
    with legacy.admin() as root:
        before = root.execute(query).fetchall()
    assert len(before) == 2 and before[1][1] == revised
    if valid:
        _upgrade(legacy.migrator_dsn, legacy.database, "head")
        _upgrade(legacy.migrator_dsn, legacy.database, "head")
    else:
        with pytest.raises(AssertionError, match="incomplete_catalog_row"):
            _upgrade(legacy.migrator_dsn, legacy.database, "head")
    with legacy.admin() as root:
        assert root.execute(query).fetchall() == before
        (head,) = root.execute(
            "SELECT version_num FROM db2_meta.alembic_version_db2"
        ).fetchone()
        assert head == (EXPECTED_HEAD if valid else "0033_vocabulary_order")
