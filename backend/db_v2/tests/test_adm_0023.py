"""Disclosure policy at both ADM read entry points, using normal role sessions."""

from dataclasses import replace
from datetime import UTC, datetime, timedelta
from time import monotonic, sleep

from test_adm import lab as lab  # noqa: PLC0414
from test_adm import manifest, u
from test_adm_0019 import record


def statistics_row(day, admitted, *, kind="passing", score=None):
    return {
        "pool": u(6), "year": 2025, "kind": kind, "as_of": f"2025-08-{day:02d}",
        "admitted": admitted, "score": score,
    }


def setup_statistics(lab, rows):
    catalog = manifest(lab.org)
    catalog["statistics"] = rows
    lab.setup(catalog)


def set_mandate(lab, until, *, members=None):
    return record(
        lab, "mandate", group=u(980), members=members or [u(1)],
        agreement="approved-fixture", threshold=5, valid_until=until.isoformat(),
        corpus="a" * 64,
    )


def verify_statistics(lab, dates):
    result = lab.reader.read("statistics")
    assert [row["as_of"] for row in result] == dates
    answer = lab.reader.query("statistics")
    assert answer["value"] == result
    assert answer["status"] == ("ready" if dates else "unknown")


def test_statistics_without_mandate_only_preserves_empty_count(lab):
    setup_statistics(lab, [
        statistics_row(1, 0), statistics_row(2, 0, score=220),
        statistics_row(3, 1, score=210), statistics_row(4, 20, score=215),
    ])
    verify_statistics(lab, ["2025-08-01"])


def test_statistics_suppresses_series_with_small_dated_change(lab):
    setup_statistics(lab, [
        statistics_row(1, 5), statistics_row(2, 20), statistics_row(3, 6),
        statistics_row(4, 2, kind="closed"), statistics_row(5, 10, kind="closed"),
        statistics_row(6, 15, kind="closed"),
    ])
    assert set_mandate(lab, datetime(2090, 1, 1, tzinfo=UTC))["status"] == "accepted"
    verify_statistics(lab, ["2025-08-05", "2025-08-06"])


def test_statistics_expire_at_emission(lab):
    setup_statistics(lab, [statistics_row(1, 12)])
    until = datetime.now(UTC) + timedelta(seconds=5)
    assert set_mandate(lab, until)["status"] == "accepted"
    verify_statistics(lab, ["2025-08-01"])
    deadline = monotonic() + 10
    while lab.reader.connection.execute("SELECT clock_timestamp() < %s", (until,)).fetchone()[0]:
        assert monotonic() < deadline
        sleep(0.1)
    verify_statistics(lab, [])


def test_read_projections_share_a_committed_revision_during_publication(lab):
    lab.ready()
    revision, plan = lab.editor.prepare()
    assert lab.editor.certify(plan)["status"] == "certified"
    body = {key: plan[key] for key in ("plan", "projection", "stamp")}
    reader = lab.reader
    reader.connection.execute("SET statement_timeout='2s'")
    with lab.db.connect("editor") as pending:
        result = replace(lab.editor, connection=pending).command("commit", "open", revision, **body)
        assert result["status"] == "published"
        balance = reader.read("balance")
        assert balance["revision"] == revision and balance["funds"][0]["used"] == 0
        assert reader.query("balance")["value"] == balance
        assert reader.read("public") == {"status": "withheld"}
        verify_statistics(lab, ["2025-08-01"])
        for task, ref in (("deadline", u(2)), ("tuition", u(6))):
            answer = reader.query(task, ref)
            assert answer["status"] == "ready" and answer["revision"] == revision
    balance = reader.read("balance")
    assert balance["revision"] == result["revision"] and balance["funds"][0]["used"] == 1
    assert reader.query("deadline", u(2))["revision"] == result["revision"]
