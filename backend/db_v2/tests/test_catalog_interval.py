"""Cross-entity applicability for a cohort tied to academic versions."""

from contextlib import ExitStack
from datetime import date
from uuid import uuid4

import pytest
from test_0512_legacy import _upgrade
from test_0512_legacy import legacy as legacy  # noqa: PLC0414
from test_portal import Lab, error, sample

from andromeda_db2.catalog_intake import AcademicBinder, QuarantinedExtract, _digest


def dated(lab, stack, row, direction, program):
    roles = ("importer", "reviewer", "editor")
    conns = [stack.enter_context(lab.db.connect(r, autocommit=True)) for r in roles]
    tokens = {r: lab.keys[r]["token"] for r in roles}
    binder = AcademicBinder(lab.org, *conns, tokens)
    anchor = binder.evidence(row)
    data = tokens["editor"], lab.org
    key = row["level"], row["code"], row["direction"]
    prior = (
        conns[-1]
        .execute(
            """SELECT prg.create_direction(p_token=>%s,p_organization_id=>%s,
        p_level_code=>%s,p_official_code=>%s,p_name=>%s,
        p_valid_from=>%s::date,p_valid_to=>%s::date,
        p_observation_id=>%s,p_decision_id=>%s,p_idempotency_key=>%s)""",
            (*data, *key, *direction, *anchor, "rc:direction:" + _digest(key)),
        )
        .fetchone()[0]
    )
    conns[-1].execute(
        """SELECT prg.create_program(p_token=>%s,p_organization_id=>%s,
        p_direction_id=>%s,p_name=>%s,p_program_kind=>'main',
        p_valid_from=>%s::date,p_valid_to=>%s::date,
        p_observation_id=>%s,p_decision_id=>%s,p_idempotency_key=>%s)""",
        (
            *data,
            prior["entity_id"],
            row["name"],
            *program,
            *anchor,
            "rc:program:" + row["program"],
        ),
    )
    return binder


START = date(2026, 1, 1)
CUT = date(2026, 7, 1)
END = date(2027, 1, 1)


def scoped():
    return dict(sample("first", "summer"), direction="Other", code="09.03.01")


def test_disjoint_intervals_must_not_assemble_a_cohort(db):
    lab = Lab(db)
    row = scoped()
    with ExitStack() as stack:
        binder = dated(lab, stack, row, (START, CUT), (CUT, END))
        try:
            lab.bound = binder.bind([row], existing_owner=True)
        except QuarantinedExtract as exc:
            assert exc.receipt["issue"] == "academic_scope"
        else:
            lab.install()
            assert lab.reader.program(row["id"])["name"] == row["name"]
            pytest.fail("Disjoint direction and program reached the current catalogue")
    assert lab.importer.stage(lab.org, uuid4(), [row])["issue"] == "academic_scope"


def set_alias(lab, lo, hi):
    with lab.db.connect("editor") as c:
        c.execute(
            """SELECT core.add_designation(%s,%s,'organization',%s,'Short','short','ru',
                %s::date,%s::date,false,false,'active',NULL,%s,%s,%s)""",
            (
                lab.keys["editor"]["token"],
                lab.org,
                lab.org,
                lo,
                hi,
                lab.bound[0]["observation_id"],
                lab.bound[0]["academic_decision_id"],
                str(uuid4()),
            ),
        )


@pytest.mark.parametrize("outline", [True, False])
def test_one_common_day_is_sufficient_and_does_not_bleed_into_next_row(db, outline):
    lab = Lab(db)
    row = scoped()
    if outline:
        row.update(cohort=None, coverage="outline", admission=[])
    with ExitStack() as stack:
        binder = dated(lab, stack, row, (START, date(2026, 7, 2)), (CUT, END))
        other = dict(sample("first", "winter"), cohort=2027, admission=[])
        lab.bound = binder.bind([row, other], existing_owner=True)
    lab.install()
    assert lab.reader.program(row["id"])["cohort"] == row["cohort"]
    assert lab.reader.program(other["id"])["cohort"] == 2027


def test_undated_outline_does_not_hide_proven_disjointness(db):
    lab = Lab(db)
    row = dict(scoped(), cohort=None, coverage="outline", admission=[])
    with ExitStack() as stack:
        binder = dated(lab, stack, row, (START, CUT), (CUT, END))
        with pytest.raises(QuarantinedExtract) as failed:
            binder.bind([row], existing_owner=True)
    assert failed.value.receipt["issue"] == "academic_scope"


@pytest.mark.parametrize("partial", [True, False])
def test_organization_alias_must_apply_to_the_known_academic_chain(db, partial):
    lab = Lab(db)
    set_alias(lab, START, CUT)
    row = dict(scoped(), university="Short")
    with ExitStack() as stack:
        binder = dated(lab, stack, row, (CUT, END), (CUT, END))
        if partial:
            row.update(program="not-yet-created", name="Next", id="new-card")
        with pytest.raises(QuarantinedExtract) as failed:
            binder.bind([row], existing_owner=True)
    assert failed.value.receipt["issue"] == "owner_conflict"
    assert lab.importer.stage(lab.org, uuid4(), [row])["issue"] == "owner_conflict"
    with db.admin() as root:
        assert root.execute(
            """SELECT count(*) FROM ing.idempotency_record
            WHERE scope IN (%s,%s) AND idempotency_key IN (%s,%s)""",
            (
                "prg.create_program:" + lab.org,
                "prg.create_implementation:" + lab.org,
                "rc:program:not-yet-created",
                "rc:cohort:" + row["id"],
            ),
        ).fetchone() == (0,)


def test_cohort_implementation_must_intersect_both_parents(db):
    lab = Lab(db)
    row = scoped()
    with ExitStack() as stack:
        binder = dated(lab, stack, row, (START, CUT), (START, END))
        with db.admin() as root:
            pid = root.execute(
                """SELECT result_json->>'entity_id' FROM ing.idempotency_record
                WHERE scope=%s AND idempotency_key=%s""",
                ("prg.create_program:" + lab.org, "rc:program:" + row["program"]),
            ).fetchone()[0]
        anchor = binder.evidence(row)
        binder.editor.execute(
            """SELECT prg.create_implementation(p_token=>%s,p_organization_id=>%s,
                p_program_id=>%s,p_admission_year=>2026,p_valid_from=>%s,p_valid_to=>%s,
                p_observation_id=>%s,p_decision_id=>%s,p_idempotency_key=>%s)""",
            (
                lab.keys["editor"]["token"],
                lab.org,
                pid,
                CUT,
                END,
                *anchor,
                "rc:cohort:" + row["id"],
            ),
        )
        with pytest.raises(QuarantinedExtract) as failed:
            binder.bind([row], existing_owner=True)
    assert failed.value.receipt["issue"] == "academic_scope"


def test_invalid_active_catalogue_blocks_upgrade_until_withdrawn(legacy):
    _upgrade(legacy.migrator_dsn, legacy.database, "0030_registry_gate")
    lab = Lab(legacy)
    row = scoped()
    with ExitStack() as stack:
        binder = dated(lab, stack, row, (START, CUT), (CUT, END))
        lab.bound = binder.bind([row], existing_owner=True)
    base = lab.install()
    original = lab.reader.program(row["id"])
    with pytest.raises(AssertionError, match="academic_scope"):
        _upgrade(legacy.migrator_dsn, legacy.database, "0031_catalog_interval")
    with legacy.admin() as root:
        assert root.execute(
            "SELECT to_regprocedure('portal.require_common_period(portal.card,date,date)')"
        ).fetchone() == (None,)
    assert lab.reader.program(row["id"]) == original
    # The previous, 0030 server cannot accept a reason payload yet.
    old = lab.editor._activate("revoke", base, uuid4(), card=row["id"])
    _upgrade(legacy.migrator_dsn, legacy.database, "head")
    _upgrade(legacy.migrator_dsn, legacy.database, "head")
    error(404, lab.reader.program, row["id"])
    assert lab.editor.history(row["id"], base) == original
    event = lab.editor.withdrawal(row["id"], old["release_id"])
    assert event["reason_status"] == "legacy_unknown"
    assert event["reason"] is None
    assert lab.importer.stage(lab.org, uuid4(), [row])["issue"] == "academic_scope"


def test_prior_review_cannot_activate_a_disjoint_delivery_after_upgrade(legacy):
    _upgrade(legacy.migrator_dsn, legacy.database, "0030_registry_gate")
    lab = Lab(legacy)
    base = lab.install()
    original = lab.reader.program(lab.id)
    row = scoped()
    with ExitStack() as stack:
        binder = dated(lab, stack, row, (START, CUT), (CUT, END))
        lab.bound = binder.bind([row], existing_owner=True)
    pending = lab.approve()
    _upgrade(legacy.migrator_dsn, legacy.database, "head")
    error(422, lab.editor.install, lab.org, pending, base, uuid4())
    error(404, lab.reader.program, row["id"])
    assert lab.reader.program(lab.id) == lab.editor.history(lab.id, base) == original
    with legacy.admin() as root:
        assert root.execute("SELECT count(*) FROM portal.release").fetchone() == (1,)
