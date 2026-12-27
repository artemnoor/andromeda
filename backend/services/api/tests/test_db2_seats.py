"""Offline v2 seat API. Use the actual BMSTU mapper and SDK, replacing only storage."""

from contextlib import contextmanager
from pathlib import Path

import pytest
from andromeda_api.application.compat_import import project, project_bundle
from andromeda_api.dependencies import db2
from andromeda_api.main import create_app
from andromeda_db2 import compat
from fastapi.testclient import TestClient

PATH = "/api/v2/admissions/seats"
CAMPAIGN = "campaign:bmstu:2026"
OFFER = "offering:bmstu:2026:app8.1:p1:t1:r3"
POOL = "competition_pool:bmstu:2026:01.03.03:budget:separate"
ZERO = "competition_pool:bmstu:2026:offering:bmstu:2026:app8.1:p1:t1:r9:paid:general_competition"
DAY = "2026-10-03"


class Projection:
    def __init__(self, mapped):
        self.metadata = {
            "release_key": f"bmstu-2026:{mapped.input_digest}:bmstu-2026-bundle-v5+db2-profile-1",
            "source_bundle_sha256": mapped.input_digest,
        }
        self.records = {
            (row["kind"], row["external_key"]): row["body"]
            for row in project(mapped)
            if row["kind"] in {"campaigns", "offerings", "pools"}
        }

    def get(self, kind, key):
        return self.records.get((kind, key))

    def read(self, kind, criteria, key, after, limit):
        assert key is None and 1 <= limit <= 100
        pools = [
            row
            for (k, _), row in sorted(self.records.items())
            if k == kind and all(row[f] == v for f, v in criteria.items())
        ]
        return {
            "total": len(pools),
            "items": [
                row for row in pools if after is None or row["external_key"] > after
            ][: limit + 1],
        }


@pytest.fixture(scope="module")
def publication():
    return Projection(
        project_bundle(Path(__file__).resolve().parents[3] / "data/bmstu-2026")
    )


@pytest.fixture
def client(publication, monkeypatch):
    @contextmanager
    def snapshot(_):
        yield publication

    monkeypatch.setenv("ANDROMEDA_DATA_MODE", "db2")
    for key in ("ANDROMEDA_DB2_DSN", "ANDROMEDA_DB2_EDITOR_DSN"):
        monkeypatch.delenv(key, raising=False)
    monkeypatch.setattr(db2, "_dsn", lambda request: "offline")
    monkeypatch.setattr(compat, "snapshot", snapshot)
    with TestClient(create_app()) as api:
        assert api.app.state.engine is None
        yield api


@pytest.fixture
def query(publication):
    return {
        "query_kind": "pool_capacity",
        "target_ids": [POOL],
        "campaign_ref": CAMPAIGN,
        "as_of": DAY,
        "expected_release_key": publication.metadata["release_key"],
    }


def ask(client, query):
    response = client.post(PATH, json=query)
    assert response.status_code == 200, response.text[:300]
    answer = response.json()
    assert (
        answer["release_key"]
        == response.headers["x-release-id"]
        == query["expected_release_key"]
    )
    assert (
        answer["corpus_checksum"]
        == response.headers["x-source-id"]
        in {
            "296d966d921e8640f149b21a317000997084e3858e1704c48bd21cfcd0404f2c",
            "09ad35d134f4dd109e38605dc6e7fed3808c31bdb30d28a316d67aea69fc0a41",
        }
    )
    assert "no-store" in response.headers["cache-control"]
    assert answer["query_kind"] == query["query_kind"]
    assert answer["query_targets"] == query["target_ids"]
    assert answer["context"] == {
        k: v for k, v in query.items() if k.endswith("_ref") or k == "as_of"
    }
    assert answer["rule_version"] == "seat-aggregation-v3"
    assert answer["aggregation_status"] == answer["status"]
    assert answer["value"] is None
    return answer


@pytest.mark.parametrize(("key", "capacity"), [(POOL, None), (ZERO, 0)])
def test_published_values_without_validity_period(client, query, key, capacity):
    answer = ask(client, dict(query, target_ids=[key]))
    assert answer["raw_pools"][0]["pool_capacity"] == capacity
    # This missing count also has no evidence bridge in the original bundle.
    assert bool(answer["raw_pools"][0]["evidence_refs"]) == (capacity is not None)
    assert answer["status"] == "indeterminate"
    assert answer["reasons"] == ["no_definite_applicable_allocation"]
    assert answer["uncertain_scope"] == [{"id": key, "reason": "valid_period_unknown"}]
    assert answer["lower_bound"] is answer["upper_bound"] is None
    assert answer["completeness"] == "unknown"


@pytest.mark.parametrize("kind", ["dedicated_allocation", "sum_dedicated_allocations"])
def test_missing_dedicated_distribution(client, query, kind, publication):
    targets = publication.get("pools", POOL)["offering_keys"]
    answer = ask(client, dict(query, query_kind=kind, target_ids=targets))
    assert answer["status"] == "unknown"
    assert answer["reasons"] == ["dedicated_distribution_not_stated"]
    assert answer["missing_targets"] == sorted(targets)
    expected = {
        key
        for (k, key), p in publication.records.items()
        if k == "pools" and set(targets).intersection(p["offering_keys"])
    }
    assert sorted(p["pool_key"] for p in answer["raw_pools"]) == sorted(expected)
    assert answer["included_allocations"] == []
    assert {"id": POOL, "reason": "semantics_mismatch"} in answer[
        "excluded_allocations"
    ]


@pytest.mark.parametrize(
    "kind", ["accessible_competition_capacity", "aggregate_capacity"]
)
def test_shared_pool_once_filtered(client, query, kind, publication):
    targets = publication.get("pools", POOL)["offering_keys"]
    answer = ask(
        client,
        dict(
            query,
            query_kind=kind,
            target_ids=targets,
            funding_type_ref="budget",
            quota_type_ref="separate",
        ),
    )
    assert [p["pool_key"] for p in answer["raw_pools"]] == [POOL]
    assert answer["status"] == "indeterminate"


def test_real_general_competition_positive(client, query, publication):
    row = next(
        row
        for (k, _), row in publication.records.items()
        if k == "pools"
        and row["quota_type"] == "general_competition"
        and row["funding_type"] == "budget"
        and row["places"]
    )
    answer = ask(
        client,
        dict(
            query,
            target_ids=[row["external_key"]],
            funding_type_ref="budget",
            quota_type_ref="general_competition",
        ),
    )
    assert answer["raw_pools"][0]["pool_capacity"] == row["places"]
    assert answer["status"] == "indeterminate"


@pytest.mark.parametrize(
    "field",
    ["query_kind", "target_ids", "campaign_ref", "as_of", "expected_release_key"],
)
def test_required(client, query, field):
    del query[field]
    assert client.post(PATH, json=query).status_code == 422


@pytest.mark.parametrize(
    ("patch", "status"),
    [
        ({"target_ids": []}, 422),
        ({"target_ids": [POOL, POOL]}, 422),
        ({"target_ids": [str(i) for i in range(101)]}, 422),
        ({"target_ids": [POOL, ZERO]}, 422),
        ({"target_ids": [" "]}, 422),
        ({"target_ids": [OFFER]}, 404),
        ({"query_kind": "aggregate_capacity"}, 404),
        ({"query_kind": "sum"}, 422),
        ({"query_kind": "accessible_competition_capacity", "target_ids": [OFFER]}, 422),
        ({"funding_type_ref": "paid"}, 422),
        ({"quota_type_ref": "general_competition"}, 422),
        ({"proof": {"complete": True}}, 422),
        ({"allocations": [{"quantity": 10000}]}, 422),
        ({"as_of": 2026}, 422),
        ({"as_of": "2026-02-29"}, 422),
        ({"as_of": "2026-03-01T00:00:00Z"}, 422),
        ({"as_of": "2025-10-03"}, 422),
        ({"campaign_ref": "foreign"}, 404),
        ({"expected_release_key": "stale", "campaign_ref": "foreign"}, 409),
    ],
)
def test_bad_request(client, query, patch, status):
    response = client.post(PATH, json={**query, **patch})
    assert response.status_code == status
    assert response.json()["error"]["code"]


def test_synthetic_known_period_still_requires_proof(
    client, publication, query, monkeypatch
):
    original = publication.get("pools", ZERO)
    monkeypatch.setitem(
        publication.records,
        ("pools", ZERO),
        dict(original, valid_from="2026-01-01", valid_to="2027-01-01"),
    )
    answer = ask(client, dict(query, target_ids=[ZERO]))
    assert answer["status"] == "indeterminate"
    assert answer["included_allocations"] == [ZERO]
    assert answer["lower_bound"] is answer["upper_bound"] is None
    assert any("proof" in reason for reason in answer["reasons"])


def test_incomplete_page(client, publication, query, monkeypatch):
    monkeypatch.setattr(publication, "read", lambda *args: {"items": [], "total": 1})
    response = client.post(
        PATH, json=dict(query, query_kind="dedicated_allocation", target_ids=[OFFER])
    )
    assert response.status_code == 503


def test_synthetic_distinct_known_forms(client, publication, query, monkeypatch):
    targets = publication.get("pools", POOL)["offering_keys"]
    for key, form in zip(targets, ["A", "B"], strict=True):
        monkeypatch.setitem(
            publication.records,
            ("offerings", key),
            dict(publication.get("offerings", key), study_form=form),
        )
    response = client.post(
        PATH, json=dict(query, query_kind="dedicated_allocation", target_ids=targets)
    )
    assert response.status_code == 422
    assert response.json()["error"]["code"] == "ambiguous_seat_context"


def test_synthetic_foreign_campaign(client, publication, query, monkeypatch):
    monkeypatch.setitem(
        publication.records,
        ("pools", POOL),
        dict(publication.get("pools", POOL), campaign_key="foreign"),
    )
    response = client.post(PATH, json=query)
    assert response.status_code == 422
    assert response.json()["error"]["code"] == "seat_context_mismatch"


def test_db1_unchanged(monkeypatch):
    monkeypatch.setenv("ANDROMEDA_DATA_MODE", "db1")
    assert PATH not in create_app().openapi()["paths"]
