"""Upgrade actual 0015 rows and compare individual and grouped dependency reads."""

from uuid import uuid4

import psycopg
import pytest
from remediation_helpers import add_full_dataset, make_org, publish_release
from test_0512_legacy import _upgrade
from test_0512_legacy import legacy as legacy  # noqa: PLC0414 - pytest fixture
from test_0513_audit import _joint, _sealed
from test_remediation_publication import _grant_all


def _complete_graph(db):
    org, partner, program, _ = _joint(db)
    guest = make_org(db, "late-signer")["org_id"]
    _grant_all(db, guest, org["roles"]["editor"]["actor_id"], "edit")
    scope = org["roles"]["editor"]["token"], org["org_id"]
    proof = org["prov"]["observation_id"], org["prov"]["decision_id"]
    with db.connect("editor", autocommit=True) as c:

        def create(statement, *values):
            return c.execute(statement, (*scope, *values, *proof)).fetchone()[0]

        create(
            """SELECT core.create_external_organization(%s,%s,'Outside',NULL,NULL,NULL,
                ARRAY['partner'],'active',p_observation_id=>%s,p_decision_id=>%s)"""
        )
        standard = create(
            """SELECT prg.create_education_standard(%s,%s,'ED-1','v1','Before','bachelor',
                p_observation_id=>%s,p_decision_id=>%s)"""
        )
        entry = create(
            """SELECT prg.create_classifier_entry(%s,%s,'okso','2026','01.03.02',
                'Applied math','bachelor',%s,%s,%s)""",
            standard["entity_id"],
        )
        direction = create(
            """SELECT prg.create_direction(%s,%s,'bachelor','01.03.02','Applied math',%s,
                p_observation_id=>%s,p_decision_id=>%s)""",
            entry,
        )
        other = create(
            """SELECT prg.create_program(%s,%s,%s,'Another','main','active',2026,
                'Test',NULL,NULL,true,true,%s,%s)""",
            direction["entity_id"],
        )
        create(
            """SELECT prg.create_program_relation(%s,%s,%s,%s,'successor',
                p_observation_id=>%s,p_decision_id=>%s)""",
            other["entity_id"],
            program["entity_id"],
        )
        create(
            """SELECT prg.create_implementation(%s,%s,%s,2026,
                p_joint_agreement_id=>%s,p_valid_from=>'2024-01-01',p_valid_to=>'2028-01-01',
                p_observation_id=>%s,p_decision_id=>%s,p_idempotency_key=>'joint-impl')""",
            program["entity_id"],
            program["agreement_id"],
        )
        create(
            """SELECT core.add_joint_agreement_participant(
                %s,%s,%s,%s,'awarding','certificate',NULL,NULL,true,true,%s,%s,'late')""",
            program["agreement_id"],
            guest,
        )
    return org["org_id"], partner["org_id"], guest


def _point(c, refs):
    return c.execute(
        f"""SELECT kind,version_id,e.ref_kind,e.ref_id FROM ({refs}) r
            CROSS JOIN LATERAL pub.entry_references(r.kind,r.version_id) e
            ORDER BY 1,2,3,4"""
    ).fetchall()


def _grouped(c, refs):
    return c.execute(
        f"""SELECT r.kind,e.source_ref,e.ref_kind,e.ref_id FROM (
                SELECT kind,array_agg(DISTINCT version_id) ids
                FROM ({refs}) keys GROUP BY 1
            ) r CROSS JOIN LATERAL pub._academic_edge_batch(r.kind,r.ids) e
            ORDER BY 1,2,3,4"""
    ).fetchall()


def _selected(c, orgs, cutoff):
    return c.execute(
        """SELECT org,day,v.* FROM unnest(%s::uuid[]) org
           CROSS JOIN (VALUES ('2025-12-31'::date),('2026-01-01'),('2028-01-01')) dates(day)
           CROSS JOIN LATERAL pub._selection(org,'academic',day,%s) v
           ORDER BY 1,2,3,4,5,6""",
        (list(orgs), cutoff),
    ).fetchall()


def test_upgrade_preserves_every_academic_dependency(legacy):
    _upgrade(legacy.migrator_dsn, legacy.database, "0015_receipts")
    independent = make_org(legacy, "independent")
    data = add_full_dataset(legacy, independent, label="unchanged")
    rid = publish_release(legacy, independent, data["components"], key="old")[
        "release_id"
    ]
    token = independent["roles"]["reader"]["token"]
    orgs = _complete_graph(legacy)
    refs = "SELECT kind,version_id FROM pub.academic_period"
    missing = """SELECT DISTINCT kind,'00000000-0000-0000-0000-000000000000'::uuid version_id
                 FROM pub.academic_period WHERE kind<>'joint_agreement'"""
    with legacy.admin() as c, legacy.connect("reader", autocommit=True) as reader:
        assert c.execute(
            "SELECT count(DISTINCT kind) FROM pub.academic_period"
        ).fetchone() == (21,)
        old = _point(c, refs)
        assert not any(
            k == "joint_agreement" and str(t) == orgs[2] for k, _, _, t in old
        )
        assert any(k == "joint_agreement" and str(t) == orgs[1] for k, _, _, t in old)
        incomplete = _point(c, missing)
        assert incomplete and all(edge[-1] is None for edge in incomplete)
        cutoff = c.execute("SELECT clock_timestamp()").fetchone()[0]
        members = _selected(c, orgs, cutoff)
        assert members
        payload = _sealed(reader, token, rid)

    _upgrade(legacy.migrator_dsn, legacy.database, "head")
    with legacy.admin() as c, legacy.connect("reader", autocommit=True) as reader:
        assert _point(c, refs) == _grouped(c, refs) == old
        assert _point(c, missing) == _grouped(c, missing) == incomplete
        assert _selected(c, orgs, cutoff) == members
        assert _sealed(reader, token, rid) == payload


@pytest.mark.parametrize(
    ("kind", "message", "code"),
    [
        ("joint_agreement", "canonical_entry_missing", "23503"),
        ("unknown", "manifest_unknown_component", "22023"),
        (None, "manifest_unknown_component", "22023"),
    ],
)
def test_invalid_edge_is_not_an_empty_set(db, kind, message, code):
    with db.admin() as c:
        for query in (
            "SELECT * FROM pub.entry_references(%s,%s)",
            "SELECT * FROM pub._academic_edge_batch(%s,ARRAY[%s])",
        ):
            with pytest.raises(psycopg.Error, match=message) as err, c.transaction():
                c.execute(query, (kind, uuid4())).fetchall()
            assert err.value.sqlstate == code


def test_domain_point_read_checks_a_leaf_even_with_no_dependencies(db):
    org = make_org(db, "leaf")
    ref = uuid4()
    lookup = "SELECT * FROM pub.entry_references('ext_leaf',%s)"
    with db.admin() as c, c.transaction(force_rollback=True):
        c.execute("""
            SET LOCAL ROLE andromeda_db2_owner;
            CREATE TABLE pub.leaf_fixture (LIKE pub.domain_revision);
            CREATE OR REPLACE VIEW pub.domain_revision WITH (security_invoker=true)
                AS SELECT * FROM pub.leaf_fixture;
        """)

        def rejected():
            with (
                pytest.raises(
                    psycopg.errors.CheckViolation, match="invalid_domain_revision"
                ),
                c.transaction(),
            ):
                c.execute(lookup, (ref,)).fetchall()

        rejected()
        c.execute(
            """INSERT INTO pub.leaf_fixture(
                kind,channel,version_id,entity_id,root_org,owners,recorded_at,
                valid_from_open,valid_to_open,observation_id,decision_id,fields,dependencies
            ) VALUES ('ext_leaf','books',%s,gen_random_uuid(),%s,ARRAY[%s::uuid],now(),
                      true,true,%s,%s,'{}','[]')""",
            (
                ref,
                org["org_id"],
                org["org_id"],
                org["prov"]["observation_id"],
                org["prov"]["decision_id"],
            ),
        )
        rejected()
        c.execute("""UPDATE pub.leaf_fixture SET fields='{"value":1}'""")
        assert c.execute(lookup, (ref,)).fetchall() == []
        c.execute("INSERT INTO pub.leaf_fixture SELECT * FROM pub.leaf_fixture")
        rejected()
