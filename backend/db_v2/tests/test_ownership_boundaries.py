"""Cross-organization invariants exercised through the application roles."""

from concurrent.futures import ThreadPoolExecutor

import psycopg
import pytest
from remediation_helpers import make_org
from test_m2_org_core import add_relation, create_unit
from test_m3_academic import create_direction, create_program
from test_m4_identity_provenance import make_decision
from test_registry_order import wait_for_lock
from test_remediation_publication import _grant_all


@pytest.fixture
def parties(db):
    lead, partner = make_org(db, "lead"), make_org(db, "partner")
    _grant_all(db, partner["org_id"], lead["roles"]["editor"]["actor_id"])
    return lead, partner


def test_joint_program_rejects_single_owner_and_replays_both_roles(db, parties):
    lead, partner = parties
    org, roles, prov = lead["org_id"], lead["roles"], lead["prov"]
    direction = create_direction(db, org, roles, prov)["entity_id"]
    other = partner["org_id"]
    with db.connect("editor", autocommit=True) as conn:

        def joint(partners):
            return conn.execute(
                """SELECT prg.create_joint_program(
                    %s,%s,%s,'Shared',%s::uuid[],'Shared agreement',%s,
                    p_observation_id=>%s,p_decision_id=>%s,p_idempotency_key=>'joint')""",
                (
                    roles["editor"]["token"],
                    org,
                    direction,
                    partners,
                    prov["edition_id"],
                    prov["observation_id"],
                    prov["decision_id"],
                ),
            ).fetchone()[0]

        for partners, reason in (
            (None, "joint_program_requires_multiple_owners"),
            ([], "joint_program_requires_multiple_owners"),
            ([org], "joint_program_invalid_participants"),
        ):
            with pytest.raises(psycopg.errors.CheckViolation, match=reason):
                joint(partners)
        with db.admin() as root:
            assert root.execute(
                """SELECT (SELECT count(*) FROM prg.program),
                          (SELECT count(*) FROM core.joint_agreement)"""
            ).fetchone() == (0, 0)
        created = joint([other])
        assert joint([other]) == created

    args = (partner["org_id"], partner["roles"], partner["prov"])
    second = create_direction(db, *args)
    with pytest.raises(
        psycopg.errors.CheckViolation, match="joint_program_requires_agreement"
    ):
        create_program(
            db, *args, direction_id=second["entity_id"], name="Shared", kind="joint"
        )
    with db.admin() as root:
        assert root.execute(
            "SELECT id::text,program_id::text FROM core.joint_agreement"
        ).fetchall() == [(created["agreement_id"], created["entity_id"])]
        expected = [("lead", org), ("partner", other)]
        assert (
            root.execute(
                "SELECT role,organization_id::text FROM prg.program_owner WHERE program_id=%s ORDER BY role",
                (created["entity_id"],),
            ).fetchall()
            == expected
        )
        assert (
            root.execute(
                """SELECT role,participant_organization_id::text FROM core.joint_agreement_participant
               WHERE agreement_id=%s ORDER BY role""",
                (created["agreement_id"],),
            ).fetchall()
            == expected
        )


def test_relation_requires_kind_and_basis_and_preserves_unknown_period(db):
    org = make_org(db, "units")
    oid, roles, prov = org["org_id"], org["roles"], org["prov"]
    with pytest.raises(psycopg.errors.ForeignKeyViolation, match="unknown_unit_type"):
        create_unit(db, oid, roles, prov, unit_type="unregistered", idem="child")
    child = create_unit(db, oid, roles, prov, idem="child")["entity_id"]
    parent = create_unit(
        db, oid, roles, prov, unit_type="branch", branch="branch", code="B"
    )["entity_id"]

    def link(basis, kind="administrative_subordination"):
        return add_relation(
            db,
            oid,
            roles,
            basis,
            kind=kind,
            from_kind="org_unit",
            from_id=child,
            to_kind="org_unit",
            to_id=parent,
            vf=None,
            vt=None,
            idem="link",
        )

    with pytest.raises(psycopg.errors.NotNullViolation) as err:
        link(prov, None)
    assert err.value.diag.column_name == "relation_kind"
    for field, reason in (
        ("observation_id", "missing_basis"),
        ("decision_id", "missing_decision"),
    ):
        with pytest.raises(psycopg.errors.CheckViolation, match=reason):
            link({**prov, field: None})
    relation = link(prov)
    assert link(prov) == relation
    with db.admin() as root:
        assert root.execute(
            """SELECT id,valid_from,valid_to,valid_from_open,valid_to_open
               FROM core.org_relation WHERE from_id=%s""",
            (child,),
        ).fetchall() == [(relation, None, None, False, False)]


def _propose(db, lead, partner, evidence):
    oid = lead["org_id"]
    token = lead["roles"]["editor"]["token"]
    other = partner["org_id"]
    with db.connect("editor", autocommit=True) as conn:
        return conn.execute(
            """SELECT idn.propose_match(%s,%s,'organization',%s,'organization',%s,
               'exact_code',99,'observation',%s,'match')""",
            (token, oid, other, oid, evidence),
        ).fetchone()[0]


def test_match_needs_evidence_and_effective_decision(db, parties):
    lead, partner = parties
    with pytest.raises(
        psycopg.errors.InsufficientPrivilege, match="permission_denied"
    ) as err:
        _propose(db, lead, partner, None)
    assert err.value.diag.message_detail == "missing_link_scope"
    with db.admin() as root:
        assert root.execute("SELECT count(*) FROM idn.identity_match").fetchone() == (
            0,
        )
    match = _propose(db, lead, partner, lead["prov"]["observation_id"])
    with (
        db.connect("editor", autocommit=True) as conn,
        pytest.raises(psycopg.errors.ForeignKeyViolation, match="invalid_decision"),
    ):
        conn.execute(
            "SELECT idn.confirm_match(%s,%s,%s,NULL)",
            (lead["roles"]["editor"]["token"], lead["org_id"], match),
        )
    with db.admin() as root:
        assert root.execute(
            "SELECT match_status,decision_id FROM idn.identity_match WHERE id=%s",
            (match,),
        ).fetchone() == ("proposed", None)


@pytest.mark.parametrize("confirm_first", [True, False])
@pytest.mark.parametrize("commit", [True, False])
def test_one_match_serializes_opposite_decisions(db, parties, confirm_first, commit):
    lead, partner = parties
    oid, roles = lead["org_id"], lead["roles"]
    token = roles["editor"]["token"]
    other = partner["org_id"]
    match = _propose(db, lead, partner, lead["prov"]["observation_id"])
    confirm = (
        "SELECT idn.confirm_match(%s,%s,%s,%s)",
        "confirmed",
        make_decision(db, oid, roles, "accept"),
    )
    reject = (
        "SELECT idn.reject_match(%s,%s,%s,%s)",
        "rejected",
        make_decision(db, oid, roles, "reject"),
    )
    first, second = (confirm, reject) if confirm_first else (reject, confirm)

    def decide(conn, action):
        return conn.execute(action[0], (token, oid, match, action[2])).fetchone()[0]

    with (
        db.connect("editor", autocommit=False) as one,
        db.connect("editor", autocommit=False) as two,
        ThreadPoolExecutor(max_workers=1) as pool,
    ):
        two.execute("SET LOCAL lock_timeout='30s'")
        assert decide(one, first) == match
        blocker, blocked = one.info.backend_pid, two.info.backend_pid
        pending = pool.submit(decide, two, second)
        try:
            wait_for_lock(db, blocked, blocker, pending)
            if commit:
                one.commit()
        finally:
            one.rollback()
        if commit:
            with pytest.raises(
                psycopg.errors.CheckViolation, match="invalid_match_transition"
            ):
                pending.result(timeout=15)
            two.rollback()
        else:
            assert pending.result(timeout=15) == match
            two.commit()

    winner = first if commit else second
    with db.admin() as root:
        assert (
            root.execute(
                "SELECT match_status,decision_id FROM idn.identity_match WHERE id=%s",
                (match,),
            ).fetchone()
            == winner[1:]
        )
        assert root.execute(
            """SELECT status,merged_into_id FROM idn.identity
               WHERE entity_kind='organization' AND entity_id IN (%s,%s)""",
            (oid, other),
        ).fetchall() == [("active", None), ("active", None)]


def test_reciprocal_relation_after_rollback_and_touching_periods(db):
    org = make_org(db, "periods")
    oid, roles, prov = org["org_id"], org["roles"], org["prov"]
    child, parent = [
        create_unit(db, oid, roles, prov, code=code)["entity_id"] for code in ("A", "B")
    ]

    def edge(conn, source, target, start, end, key):
        return conn.execute(
            """SELECT core.create_org_relation(%s,%s,'administrative_subordination',
                'org_unit',%s,'org_unit',%s,false,'verified',%s,%s,false,false,
                NULL,NULL,%s,%s,%s)""",
            (
                roles["editor"]["token"],
                oid,
                source,
                target,
                start,
                end,
                prov["observation_id"],
                prov["decision_id"],
                key,
            ),
        ).fetchone()[0]

    with (
        db.connect("editor", autocommit=False) as one,
        db.connect("editor", autocommit=False) as two,
        ThreadPoolExecutor(max_workers=1) as pool,
    ):
        two.execute("SET LOCAL lock_timeout='30s'")
        blocker, blocked = one.info.backend_pid, two.info.backend_pid
        first = (one, child, parent, "2026-01-01", "2027-01-01", "forward")
        assert edge(*first)
        pending = pool.submit(
            edge, two, parent, child, "2026-01-01", "2027-01-01", "reverse"
        )
        try:
            wait_for_lock(db, blocked, blocker, pending)
        finally:
            one.rollback()
        assert pending.result(timeout=15)
        two.commit()
        with pytest.raises(psycopg.errors.CheckViolation, match="administrative_cycle"):
            edge(*first)
        one.rollback()
        assert edge(one, child, parent, "2027-01-01", "2028-01-01", "forward")
        one.commit()
    with db.admin() as root:
        assert root.execute(
            """SELECT from_id::text,to_id::text FROM core.org_relation
               WHERE organization_id=%s ORDER BY valid_from""",
            (oid,),
        ).fetchall() == [(parent, child), (child, parent)]
