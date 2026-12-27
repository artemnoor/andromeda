"""Known semester aliases from archived adapters; no real corpus required."""

import psycopg
import pytest
from test_curriculum_career import ControlAdapter, source

from andromeda_db2.curriculum import CurriculumClient


def quantity(measure, unit, value):
    return {
        "measure": measure,
        "unit": unit,
        "value": value,
        "state": "known" if value is not None else "unknown",
    }


class Semester(ControlAdapter):
    def __init__(self, base, entries):
        super().__init__(*base)
        self.entries = entries

    def parse(self, document):
        records = super().parse(document)
        first = records[0]["elements"][0]
        first["terms"][0]["quantities"] = self.entries
        first["observation"] = {"raw": self.entries}
        return records


@pytest.fixture
def delivery(imported_db, imported_base):
    db = imported_db
    org = imported_base["organization_id"]
    token = imported_base["roles"]["importer"]["token"]
    with db.admin() as admin:
        base = admin.execute(
            "SELECT version_id,admission_year FROM prg.implementation_version WHERE organization_id=%s LIMIT 1",
            (org,),
        ).fetchone()
    with db.connect("importer", autocommit=True) as conn:
        yield db, org, base, CurriculumClient(conn, token, org)


@pytest.mark.parametrize("reverse", [True, False])
def test_canonicalize_legacy_semester_measures_once(delivery, reverse):
    db, org, base, client = delivery
    entries = [
        quantity("credits", "ZET", 4),
        quantity("credits", "academic", 4),
        quantity("з.е.", "ZET", 4),
        quantity("hours", "academic", 144),
        quantity("Итого", "academic", 144),
        quantity("lecture_source_units", "academic", 2),
        quantity("lab_source_units", "academic", None),
        quantity("practice_source_units", "academic", 0),
    ]
    if reverse:
        entries.reverse()
    adapter = Semester(base, entries)
    item = client.deliver("alias", source("alias"), adapter)
    assert item["status"] == "accepted"
    assert client.deliver("alias", source("alias"), adapter) == dict(
        item, replayed=True
    )
    ref = item["editions"][0]["id"]
    with db.admin() as admin:
        rows = admin.execute(
            """SELECT measure,unit,state,value FROM cur.quantity
          WHERE organization_id=%s AND edition_id=%s AND locator='63'
          ORDER BY measure,unit""",
            (org, ref),
        ).fetchall()
        assert rows == [
            ("credits", "ZET", "known", 4),
            ("hours", "academic", "known", 144),
            ("lab_source_units", "source", "unknown", None),
            ("lecture_source_units", "source", "known", 2),
            ("practice_source_units", "source", "known", 0),
        ]
        assert admin.execute(
            """SELECT observation FROM cur.element
          WHERE organization_id=%s AND edition_id=%s AND locator='63'""",
            (org, ref),
        ).fetchone()[0] == {"raw": entries}
        public = admin.execute("SELECT portal.terms(%s,%s)", (org, ref)).fetchone()[0][
            "63"
        ][0]["quantities"]
        assert [
            (q["measure"], q["unit"], q["state"], q["value"]) for q in public
        ] == rows


@pytest.mark.parametrize(
    "entries",
    [
        [quantity("credits", "academic", 4)],
        [quantity("hours", "ZET", 8)],
        [quantity("credits", "ZET", 4), quantity("credits", "academic", 3)],
        [quantity("credits", "ZET", None), quantity("credits", "academic", 0)],
        [quantity("hours", "academic", 1), quantity("Итого", "academic", 2)],
        [quantity("credits", "ZET", 4), quantity("з.е.", "ZET", 5)],
        [quantity("lecture_source_units", "ZET", 2)],
    ],
)
def test_invalid_semester_rolls_back_whole_delivery(delivery, entries):
    db, org, base, client = delivery
    with pytest.raises(psycopg.errors.InvalidParameterValue, match="quantity"):
        client.deliver("conflict", source("conflict"), Semester(base, entries))
    with db.admin() as admin:
        assert admin.execute(
            """SELECT count(*) FROM cur.document
          WHERE organization_id=%s AND source_key='conflict'""",
            (org,),
        ).fetchone() == (0,)
    repaired = Semester(base, [quantity("credits", "ECTS", 2)])
    assert (
        client.deliver("conflict", source("conflict"), repaired)["status"] == "accepted"
    )
