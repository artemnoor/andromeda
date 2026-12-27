"""Bounded pagination over synthetic compatibility records."""

import pytest
from andromeda_api.application import seat_aggregation as seats
from andromeda_api.application.queries import ApiReadError


class Reader:
    def __init__(self, total):
        self.rows = [
            {"external_key": f"p{i:04}", "offering_keys": ["target"]}
            for i in range(total)
        ]
        self.calls = 0

    def read(self, kind, filters, key, after, limit):
        self.calls += 1
        assert kind == "pools" and filters == {} and key is None
        assert 1 <= limit <= 100
        remaining = [
            row for row in self.rows if not after or row["external_key"] > after
        ]
        return {"items": remaining[: limit + 1], "total": len(self.rows)}


@pytest.mark.parametrize("total", [0, 1, 100, 101, 999, 1000])
def test_pool_page_boundaries(total):
    reader = Reader(total)
    assert list(seats._linked_pools(reader, {}, {"target"})) == reader.rows
    assert reader.calls == max(1, (total + 99) // 100)


def test_partial_last_page_at_scan_limit(monkeypatch):
    monkeypatch.setattr(seats, "_POOL_PAGE_SIZE", 99)
    reader = Reader(1000)
    assert list(seats._linked_pools(reader, {}, {"target"})) == reader.rows
    assert reader.calls == 11


@pytest.mark.parametrize(
    "defect", ["over_limit", "short", "extra", "duplicate", "changed"]
)
def test_incomplete_scope_never_yields_an_answer(defect):
    class Broken(Reader):
        def read(self, kind, filters, key, after, limit):
            data = super().read(kind, filters, key, after, limit)
            if defect == "short":
                data["items"].pop()
            elif defect == "extra":
                data["items"].append(self.rows[-1])
            elif after and defect == "duplicate":
                data["items"][0] = self.rows[0]
            elif after and defect == "changed":
                data["total"] += 1
            return data

    reader = Broken(1001 if defect == "over_limit" else 101)
    with pytest.raises(ApiReadError) as error:
        list(seats._linked_pools(reader, {}, {"target"}))
    assert error.value.status_code == 503
    assert reader.calls <= 2
