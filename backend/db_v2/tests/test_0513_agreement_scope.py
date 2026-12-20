"""An agreement-only participant follows the applicable version, not its ancestor."""

import psycopg
import pytest
from remediation_helpers import _facts, add_full_dataset, make_org, publish_release
from test_0512_legacy import _upgrade
from test_0512_legacy import legacy as legacy  # noqa: PLC0414 - pytest fixture
from test_0513_audit import _joint, _sealed
from test_remediation_publication import _grant_all


@pytest.mark.parametrize("copied", [False, True])
def test_partner_leaves_implementation_after_non_contiguous_correction(db, copied):
    org, partner, program, _ = _joint(db)
    guest = make_org(db, "third")["org_id"]
    _grant_all(db, guest, org["roles"]["editor"]["actor_id"], "edit")
    creds = (org["roles"]["editor"]["token"], org["org_id"])
    prov = org["prov"]
    evidence = (prov["observation_id"], prov["decision_id"])
    with db.connect("editor", autocommit=True) as e:

        def add_signer(agreement, signer, role):
            e.execute(
                """SELECT core.add_joint_agreement_participant(
                    %s,%s,%s,%s,%s,'certificate',NULL,NULL,true,true,%s,%s,%s)""",
                (*creds, agreement, signer, role, *evidence, f"sign-{signer}"),
            )

        original = program["agreement_id"]
        other = e.execute(
            """SELECT core.create_joint_agreement(%s,%s,%s,'Other',%s,'active',
                NULL,NULL,true,true,%s,%s,'second-document')""",
            (*creds, program["entity_id"], prov["edition_id"], *evidence),
        ).fetchone()[0]["entity_id"]
        add_signer(other, org["org_id"], "lead")
        add_signer(other, partner["org_id"], "partner")
        if copied:
            add_signer(original, guest, "awarding")
        first = e.execute(
            """SELECT prg.create_implementation(%s,%s,%s,2026,
                p_joint_agreement_id=>%s,p_valid_from=>'2024-01-01',p_valid_to=>'2028-01-01',
                p_observation_id=>%s,p_decision_id=>%s,p_idempotency_key=>'initial')""",
            (*creds, program["entity_id"], original, *evidence),
        ).fetchone()[0]
        iid = first["entity_id"]

        def update(previous, agreement, year):
            return e.execute(
                """SELECT prg.add_implementation_version(%s,%s,%s,2026,
                    p_joint_agreement_id=>%s,p_supersedes_version_id=>%s,
                    p_valid_from=>%s,p_valid_to=>%s,
                    p_observation_id=>%s,p_decision_id=>%s,p_idempotency_key=>%s)""",
                (
                    *creds,
                    iid,
                    agreement,
                    previous["version_id"],
                    f"{year}-01-01",
                    f"{year + 1}-01-01",
                    *evidence,
                    str(year),
                ),
            ).fetchone()[0]

        middle = update(first, original, 2025)
        if not copied:
            add_signer(original, guest, "awarding")
        before = e.execute("SELECT clock_timestamp()").fetchone()[0]
        last = update(middle, other, 2026)
        after = e.execute("SELECT clock_timestamp()").fetchone()[0]
    with db.admin() as c:
        assert (
            bool(
                c.execute(
                    """SELECT FROM prg.implementation_participant
                WHERE implementation_id=%s AND organization_id=%s""",
                    (iid, guest),
                ).fetchall()
            )
            is copied
        )

        def included(school, year, cutoff):
            return [
                str(row[0])
                for row in c.execute(
                    """SELECT row_version_ref FROM pub._selection(%s,'academic',%s,%s)
                     WHERE component_kind='implementation' AND entity_id=%s""",
                    (school, f"{year}-01-01", cutoff, iid),
                )
            ]

        assert included(guest, 2025, after) == [middle["version_id"]]
        assert included(guest, 2026, before) == [first["version_id"]]
        assert included(org["org_id"], 2026, after) == [last["version_id"]]
        assert included(guest, 2027, after) == [first["version_id"]]
        assert included(guest, 2026, after) == []


def test_non_adjacent_transitive_replacements_preserve_earlier_snapshots(db):
    org = make_org(db, "names")
    tok, oid, prov = org["roles"]["editor"]["token"], org["org_id"], org["prov"]
    evidence = (prov["observation_id"], prov["decision_id"])
    with db.admin() as c:
        digest = c.execute(
            "SELECT sha256 FROM prv.source_artifact WHERE id=%s", (prov["artifact_id"],)
        ).fetchone()[0]
    with db.connect("editor", autocommit=True) as e:
        catalog = e.execute(
            """SELECT cls.create_taxonomy(%s,%s,'colors','Colors','Palette',NULL,'active',
                %s,%s,'tax')""",
            (tok, oid, *evidence),
        ).fetchone()[0]

        def create(prev, lo, hi):
            begin, end = f"{lo}-01-01", f"{hi}-01-01"
            d = e.execute(
                """SELECT core.add_designation(%s,%s,'organization',%s,%s,'official','ru',
                     %s,%s,false,false,'active',%s,%s,%s,%s)""",
                (
                    tok,
                    oid,
                    oid,
                    f"Office {lo}",
                    begin,
                    end,
                    prev[0],
                    *evidence,
                    f"label-{lo}",
                ),
            ).fetchone()[0]
            t = e.execute(
                """SELECT cls.create_taxonomy_version(%s,%s,%s,%s,%s,clock_timestamp(),
                    'published',%s,%s,false,false,%s,%s,%s,%s)""",
                (
                    tok,
                    oid,
                    catalog,
                    f"colors-{lo}",
                    digest,
                    begin,
                    end,
                    prev[1],
                    *evidence,
                    f"colors-{lo}",
                ),
            ).fetchone()[0]
            return d, t

        first = create([None, None], 2024, 2028)
        middle = create(first, 2025, 2026)
        before = e.execute("SELECT clock_timestamp()").fetchone()[0]
        last = create(middle, 2026, 2027)
        after = e.execute("SELECT clock_timestamp()").fetchone()[0]
    with db.admin() as c:
        for year, known, wanted in [
            (2025, after, middle),
            (2026, before, first),
            (2027, after, first),
            (2026, after, last),
        ]:
            selected = c.execute(
                """SELECT component_kind,entity_id FROM pub._selection(%s,'academic',%s,%s)
                     WHERE component_kind IN ('designation','taxonomy_version') ORDER BY 1,2""",
                (oid, f"{year}-01-01", known),
            ).fetchall()
            assert selected == [
                ("designation", wanted[0]),
                ("taxonomy_version", wanted[1]),
            ]


def test_published_agreement_upgrade_and_copy_after_new_scope(legacy):
    _upgrade(legacy.migrator_dsn, legacy.database, "0012_extension")
    lead, school, joint, _ = _joint(legacy)
    for role, permission in (
        ("editor", "edit"),
        ("editor", "publish"),
        ("reviewer", "decide"),
        ("reader", "read"),
    ):
        _grant_all(
            legacy, lead["org_id"], school["roles"][role]["actor_id"], permission
        )
    add_full_dataset(legacy, school, label="partner")
    oid, roles, prov = lead["org_id"], lead["roles"], lead["prov"]

    def publish(key):
        with legacy.admin() as c:
            refs = [
                (k, str(v))
                for k, v in c.execute(
                    "SELECT * FROM pub._required_full_snapshot(%s,clock_timestamp())",
                    (school["org_id"],),
                )
            ]
        assert sum(k == "implementation_participant" for k, _ in refs) == 2
        release = publish_release(legacy, school, refs, key=key)
        assert release["activation"], release["validation"]["errors"]
        return release["release_id"]

    def verified(rid):
        with legacy.connect("reader") as reader:
            return _sealed(reader, school["roles"]["reader"]["token"], rid)

    def revise(prev=None):
        with (
            legacy.connect("editor", autocommit=True) as e,
            legacy.connect("importer", autocommit=True) as i,
        ):
            if prev is None:
                _facts(
                    i,
                    e,
                    oid,
                    roles,
                    prov,
                    "program",
                    joint["entity_id"],
                    joint["version_id"],
                    {
                        "name": "Shared",
                        "program_kind": "joint",
                        "first_admission_year": 2026,
                        "status": "active",
                    },
                    "sharing",
                )
                query = """SELECT prg.create_implementation(%s,%s,%s,2026,
                    p_joint_agreement_id=>%s,p_observation_id=>%s,p_decision_id=>%s,
                    p_idempotency_key=>'primary')"""
                keys = [joint["entity_id"]]
            else:
                query = """SELECT prg.add_implementation_version(%s,%s,%s,2026,
                    p_supersedes_version_id=>%s,p_joint_agreement_id=>%s,p_observation_id=>%s,
                    p_decision_id=>%s,p_idempotency_key=>'secondary')"""
                keys = [prev["entity_id"], prev["version_id"]]
            outcome = e.execute(
                query,
                (
                    roles["editor"]["token"],
                    oid,
                    *keys,
                    joint["agreement_id"],
                    prov["observation_id"],
                    prov["decision_id"],
                ),
            ).fetchone()[0]
            _facts(
                i,
                e,
                oid,
                roles,
                prov,
                "implementation",
                outcome["entity_id"],
                outcome["version_id"],
                {"admission_year": 2026, "status": "active"},
                f"revision-{len(keys)}",
            )
            return outcome

    old = revise()

    def capture_rows():
        with legacy.admin() as c:
            return c.execute(
                """SELECT p.id,prv.json_digest(ing._snapshot(p.*))
                   FROM prg.implementation_participant p WHERE implementation_id=%s ORDER BY 1""",
                (old["entity_id"],),
            ).fetchall()

    old_digests = capture_rows()
    assert len(old_digests) == 2
    original = publish("before")
    frozen = verified(original)
    _upgrade(legacy.migrator_dsn, legacy.database, "head")
    assert verified(original) == frozen
    assert capture_rows() == old_digests
    assert verified(publish("repeat")) == frozen
    revise(old)
    publish_changed = publish("changed")
    after = verified(publish_changed)
    assert verified(original) == frozen
    with legacy.admin() as c:
        assigned = c.execute(
            """SELECT p.id,p.agreement_participant_id,
                      pub.manifest_content('implementation_participant',p.id)#>>'{fields,agreement_participant_id}'
                 FROM prg.implementation_participant p WHERE implementation_id=%s""",
            (old["entity_id"],),
        ).fetchall()
    assert len(assigned) == 4
    assert all(
        v is None and content is None or v is not None and str(v) == content
        for _, v, content in assigned
    )
    assert sum(v is not None for _, v, _ in assigned) == 2
    assert all(
        any(
            e["canonical"]["fields"].get("agreement_participant_id") == str(v)
            for e in after
        )
        for _, v, _ in assigned
        if v is not None
    )
    # A legacy copy without a signer FK must not reserve the direct slot.
    with legacy.admin() as c:
        role = c.execute(
            """SELECT role FROM prg.implementation_participant
                WHERE implementation_id=%s AND organization_id=%s AND agreement_participant_id IS NULL""",
            (old["entity_id"], school["org_id"]),
        ).fetchone()[0]
    with legacy.connect("editor", autocommit=True) as e:

        def direct(key):
            return e.execute(
                """SELECT prg.add_implementation_participant(
                    %s,%s,%s,%s,%s,'independent',%s,%s,%s)""",
                (
                    roles["editor"]["token"],
                    oid,
                    old["entity_id"],
                    school["org_id"],
                    role,
                    prov["observation_id"],
                    prov["decision_id"],
                    key,
                ),
            ).fetchone()[0]

        member = direct("independent")
        assert direct("independent") == member
        with pytest.raises(psycopg.errors.UniqueViolation):
            direct("duplicate-independent")
    assert verified(original) == frozen
    assert verified(publish_changed) == after


def test_two_signer_windows_and_a_separate_direct_role(db):
    org, _, joint, _ = _joint(db)
    guest = make_org(db, "periods")["org_id"]
    _grant_all(db, guest, org["roles"]["editor"]["actor_id"], "edit")
    creds = (org["roles"]["editor"]["token"], org["org_id"])
    evidence = (org["prov"]["observation_id"], org["prov"]["decision_id"])
    with db.connect("editor", autocommit=True) as e:

        def sign(label, start, end):
            return e.execute(
                """SELECT core.add_joint_agreement_participant(
                    %s,%s,%s,%s,'awarding',%s,%s,%s,false,false,%s,%s,%s)""",
                (
                    *creds,
                    joint["agreement_id"],
                    guest,
                    label,
                    start,
                    end,
                    *evidence,
                    label,
                ),
            ).fetchone()[0]

        old = sign("certificate", "2026-03-01", "2026-04-01")
        new = sign("degree", "2026-05-01", "2026-06-01")
        impl = e.execute(
            """SELECT prg.create_implementation(%s,%s,%s,2026,
                p_joint_agreement_id=>%s,p_observation_id=>%s,p_decision_id=>%s,
                p_idempotency_key=>'windows')""",
            (*creds, joint["entity_id"], joint["agreement_id"], *evidence),
        ).fetchone()[0]
        iid = impl["entity_id"]
        before = e.execute("SELECT clock_timestamp()").fetchone()[0]
        direct = e.execute(
            """SELECT prg.add_implementation_participant(
                %s,%s,%s,%s,'awarding','independent',%s,%s,'direct')""",
            (*creds, iid, guest, *evidence),
        ).fetchone()[0]
        after = e.execute("SELECT clock_timestamp()").fetchone()[0]
    with db.admin() as c:

        def members(day, cutoff):
            return c.execute(
                """SELECT p.agreement_participant_id,p.access_scope
                     FROM pub._selection(%s,'academic',%s,%s) s
                     JOIN prg.implementation_participant p ON p.id=s.row_version_ref
                    WHERE s.component_kind='implementation_participant'
                      AND p.organization_id=%s AND p.implementation_id=%s
                    ORDER BY 2""",
                (guest, day, cutoff, guest, iid),
            ).fetchall()

        assert members("2026-03-01", before) == [(old, "certificate")]
        assert members("2026-04-01", before) == []
        assert members("2026-05-01", before) == [(new, "degree")]
        assert members("2026-06-01", before) == []
        assert members("2026-06-01", after) == [(None, "independent")]
        assert members("2026-03-15", after) == [
            (old, "certificate"),
            (None, "independent"),
        ]
        assert c.execute(
            "SELECT agreement_participant_id FROM prg.implementation_participant WHERE id=%s",
            (direct,),
        ).fetchone() == (None,)
