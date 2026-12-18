"""Only membership on the business date in the visible record set can add roots."""

import pytest
from remediation_helpers import make_org
from test_0513_audit import _joint
from test_remediation_publication import _grant_all


@pytest.mark.parametrize("role", ["agreement", "owner"])
def test_partner_window(db, role):
    a, _, joint, _ = _joint(db)
    guest = make_org(db, "visitor")["org_id"]
    _grant_all(db, guest, a["roles"]["editor"]["actor_id"], "edit")
    prov = a["prov"]
    with db.admin() as c:
        before = c.execute("SELECT clock_timestamp()").fetchone()[0]
    if role == "agreement":
        with db.connect("editor", autocommit=True) as ec:
            ec.execute(
                """SELECT core.add_joint_agreement_participant(
                    %s,%s,%s,%s,'awarding','certificate','2026-03-01','2026-04-01',
                    false,false,%s,%s,'guest')""",
                (
                    a["roles"]["editor"]["token"],
                    a["org_id"],
                    joint["agreement_id"],
                    guest,
                    prov["observation_id"],
                    prov["decision_id"],
                ),
            )
    else:
        with db.admin() as c:
            c.execute(
                """INSERT INTO prg.program_owner(program_id,organization_id,
                    provenance_organization_id,role,valid_from,valid_to,observation_id,decision_id)
                    VALUES (%s,%s,%s,'partner','2026-03-01','2026-04-01',%s,%s)""",
                (
                    joint["entity_id"],
                    guest,
                    a["org_id"],
                    prov["observation_id"],
                    prov["decision_id"],
                ),
            )
            c.commit()
    with db.admin() as c:

        def includes(day, cutoff=None):
            return c.execute(
                """SELECT EXISTS(SELECT FROM pub._selection(%s,'academic',%s,
                   coalesce(%s,statement_timestamp())) WHERE component_kind='joint_agreement'
                   AND row_version_ref=%s)""",
                (guest, day, cutoff, joint["agreement_version_id"]),
            ).fetchone()[0]

        def lead_includes_guest(day, cutoff=None):
            return c.execute(
                """SELECT EXISTS(SELECT FROM pub._selection(%s,'academic',%s,
                   coalesce(%s,statement_timestamp())) WHERE component_kind='organization'
                   AND entity_id=%s)""",
                (a["org_id"], day, cutoff, guest),
            ).fetchone()[0]

        assert lead_includes_guest("2026-03-01")
        assert not lead_includes_guest("2026-03-01", before)
        assert not lead_includes_guest("2026-02-28")
        assert not lead_includes_guest("2026-04-01")
        assert includes("2026-03-01")
        assert includes("2026-03-31")
        assert not includes("2026-03-01", before)
        assert not includes("2026-02-28")
        assert not includes("2026-04-01")
        assert includes("2026-03-31")


def test_joint_program_sets_membership_periods(db):
    _, partner, joint, _ = _joint(db, "2024-01-01", "2025-01-01")
    with db.admin() as c:
        rows = c.execute(
            """SELECT valid_from::text,valid_to::text FROM prg.program_owner WHERE program_id=%s
               UNION ALL SELECT valid_from::text,valid_to::text
               FROM core.joint_agreement_participant WHERE agreement_id=%s""",
            (joint["entity_id"], joint["agreement_id"]),
        ).fetchall()
        assert rows == [("2024-01-01", "2025-01-01")] * 4
        for day, expected in (("2024-12-31", True), ("2025-01-01", False)):
            selected = c.execute(
                """SELECT DISTINCT component_kind FROM pub._selection(%s,'academic',%s,now())""",
                (partner["org_id"], day),
            ).fetchall()
            for kind in ("program", "program_owner", "joint_agreement"):
                assert ((kind,) in selected) == expected
