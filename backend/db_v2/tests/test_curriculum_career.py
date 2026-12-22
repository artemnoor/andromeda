from copy import deepcopy
from datetime import UTC, datetime
from hashlib import sha256
from itertools import permutations

import pytest

from andromeda_db2.curriculum import BinarySource, CurriculumClient, XLSX


class ControlAdapter:
    version = "independent-control-v1"

    def __init__(self, academic, cohort):
        self.academic = str(academic)
        self.cohort = cohort

    def parse(self, source):
        def item(locator, group):
            return {
                "locator": locator,
                "kind": "item",
                "scope": "choice",
                "title": locator,
                "block": "B1",
                "choice": group,
                "selectable": True,
                "observation": {"code": "shared"},
                "terms": [
                    {
                        "semester": 6,
                        "control_state": "observed",
                        "controls": [{"kind": "credit", "locator": f"E{locator}"}],
                        "quantities": [
                            {
                                "measure": "practice",
                                "unit": "academic_hour",
                                "state": "known",
                                "value": 0,
                            },
                            {
                                "measure": "credits",
                                "unit": "ECTS",
                                "state": "unavailable",
                                "value": None,
                            },
                        ],
                    }
                ],
            }

        return [
            {
                "plan": "control-plan",
                "cohort": self.cohort,
                "implementation_version": self.academic,
                "coverage": "parsed",
                "groups": [
                    {"key": group, "minimum": 1, "maximum": 1, "locator": group}
                    for group in ("first", "second")
                ],
                "elements": [
                    item("63", "first"),
                    item("64", "first"),
                    item("66", "second"),
                    item("67", "second"),
                ],
            }
        ]


def source(key):
    payload = key.encode()
    return BinarySource(
        source_key=key,
        edition="1",
        publisher="synthetic control",
        media_type=XLSX,
        origin=f"https://example.test/{key}",
        observed_at=datetime(2026, 1, 1, tzinfo=UTC),
        expected_sha256=sha256(payload).hexdigest(),
        payload=payload,
    )


@pytest.mark.usefixtures("imported_db")
def test_choice_career_and_compatibility_history(imported_db, imported_base):
    db = imported_db
    org = imported_base["organization_id"]
    tokens = imported_base["roles"]
    with db.admin() as admin:
        academic, cohort = admin.execute(
            "SELECT version_id,admission_year FROM prg.implementation_version WHERE organization_id=%s LIMIT 1",
            (org,),
        ).fetchone()

    with db.connect("importer", autocommit=True) as conn:
        client = CurriculumClient(conn, tokens["importer"]["token"], org)
        adapter = ControlAdapter(academic, cohort)
        delivery = client.deliver("plan", source("plan"), adapter)
        replay = client.deliver("plan", source("plan"), adapter)
        assert replay == dict(delivery, replayed=True)
        assert (
            client.deliver("plan", source("other"), adapter)["issue"]
            == "delivery_key_conflict"
        )
        evidence = client.deliver("evidence", source("evidence"))
        edition = delivery["editions"][0]["id"]
        assert evidence["status"] == "accepted"

    events = [
        dict(
            sequence=1,
            key="requirement",
            kind="requirement",
            action="accept",
            review="independent control",
            role="system-analyst",
            function="B/01.5",
            statement="Requirements elicitation",
            document=evidence["document"],
            locator="standard:3.2.1",
        ),
        dict(
            sequence=2,
            key="claim",
            kind="claim",
            action="accept",
            review="independent control",
            requirement_sequence=1,
            edition=edition,
            plan_locator="66",
            document=evidence["document"],
            locator="p2",
            extent="partial",
            outcome="Formulate a requirements list",
        ),
        dict(
            sequence=3,
            key="block",
            kind="compatibility",
            action="accept",
            review="synthetic rule",
            edition=edition,
            left_group="first",
            left_option="63",
            right_group="second",
            right_option="66",
            verdict="exclude",
            document=evidence["document"],
            locator="rule:1",
            synthetic=True,
        ),
        dict(
            sequence=4,
            key="allow",
            kind="compatibility",
            action="accept",
            review="synthetic rule",
            edition=edition,
            left_group="first",
            left_option="64",
            right_group="second",
            right_option="66",
            verdict="allow",
            document=evidence["document"],
            locator="rule:2",
            synthetic=True,
        ),
    ]
    with (
        db.connect("reviewer", autocommit=True) as editorial,
        db.connect("reader", autocommit=True) as reading,
        db.connect("editor", autocommit=True) as publishing,
    ):
        review = CurriculumClient(editorial, tokens["reviewer"]["token"], org)
        reader = CurriculumClient(reading, tokens["reader"]["token"], org)
        publisher = CurriculumClient(publishing, tokens["editor"]["token"], org)
        assert review.edit_catalog(1, events) == {
            "status": "accepted",
            "revision": 2,
            "replayed": False,
        }
        first = publisher.publish(2)["release"]

        def request(first, *second):
            return dict(
                document=delivery["document"],
                cohort=cohort,
                selection=dict(first=[first], second=list(second)),
            )

        def answer(q, **kwargs):
            direct = reader.answer(plan="control-plan", request=q, **kwargs)
            reverse = reader.answer(role="system-analyst", request=q, **kwargs)
            assert direct == reverse
            return direct["editions"][0] if direct["status"] == "ready" else direct

        assert answer(request("63", "66"))["global_compatibility"] == "known_conflict"
        allowed = answer(request("64", "66"))
        assert allowed["career"][0]["grounds"][0]["state"] == "reasoned"
        assert allowed["compatibility"][0]["synthetic"] is True
        assert answer(request("64", "67"))["career"][0]["state"] == "no_verified_basis"
        assert answer(request("64", "66", "67"))["career"] == []
        for fields in permutations([("first", []), ("second", ["unknown"])]):
            assert (
                answer(dict(request("64", "66"), selection=dict(fields)))["status"]
                == "invalid"
            )

        for invalid in [True, False, 2.0, "2", None, -1, 2**63]:
            with pytest.raises(ValueError):
                review.edit_catalog(invalid, events)
            damaged = deepcopy(events)
            damaged[0]["sequence"] = invalid
            with pytest.raises(ValueError):
                review.edit_catalog(2, damaged)
        assert review.edit_catalog(2, events)["replayed"]
        withdrawn = dict(
            sequence=5,
            key="block",
            kind="compatibility",
            action="revoke",
            review="withdraw fixture",
        )
        assert review.edit_catalog(2, [*events, withdrawn])["revision"] == 3
        assert answer(request("63", "66"))["status"] == "stale"
        assert publisher.publish(2)["status"] == "stale"
        old = answer(request("63", "66"), release=first)
        assert old["global_compatibility"] == "known_conflict"
        updated = publisher.publish(3)["release"]
        assert updated != first
        after = answer(request("63", "66"))
        assert after["global_compatibility"] == "unverified"
        assert after["career"][0]["grounds"][0]["state"] == "reasoned"
        assert answer(request("63", "66"), release=first) == old
