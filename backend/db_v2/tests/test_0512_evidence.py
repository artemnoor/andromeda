"""Evidence role, chain integrity and completeness of structural publication evidence."""
import psycopg
import pytest
from remediation_helpers import make_org


@pytest.mark.parametrize("role,status", [
    ("contradicts", "available"), ("mentions", "available"),
    ("contextualizes", "available"), ("supports", "missing"),
])
def test_no_receipt_without_support(db, role, status):
    a = make_org(db, "evidence")
    org, obs = a["org_id"], a["prov"]["observation_id"]
    importer = a["roles"]["importer"]["token"]
    with db.connect("importer", autocommit=True) as ic, \
         db.connect("editor", autocommit=True) as ec, db.admin() as admin:
        claim = ic.execute(
            """SELECT prv.record_claim(%s,%s,'organization',%s,'organization.official_name',
                   'Audit Organization evidence',NULL,NULL,NULL,NULL,'known',%s,'v1')""",
            (importer, org, org, obs),
        ).fetchone()[0]

        def link(kind, availability):
            ic.execute("SELECT prv.link_evidence(%s,%s,%s,%s,NULL,%s,'primary',NULL,%s)",
                       (importer, org, claim, obs, kind, availability))

        def accept():
            return ec.execute(
                """SELECT prv.accept_fact(%s,%s,'organization',%s,%s,'organization.official_name',
                      ARRAY[%s]::uuid[],'organization',%s,%s,p_idempotency_key=>'evidence-test')""",
                (a["roles"]["editor"]["token"], org, org, a["org_version_id"],
                 claim, org, a["prov"]["decision_id"]),
            ).fetchone()[0]

        def count():
            return admin.execute("SELECT count(*) FROM prv.accepted_fact").fetchone()[0]

        link(role, status)
        before = count()
        with pytest.raises(psycopg.errors.CheckViolation, match="missing_evidence"):
            accept()
        assert count() == before
        link("supports", "available")
        result = accept()
        assert result["id"] == accept()["id"]
        assert count() == before + 1


def test_quarantine_observation_must_belong_to_run(db):
    org, other = make_org(db, "qa"), make_org(db, "qb")
    tok, oid = org["roles"]["importer"]["token"], org["org_id"]
    own, foreign = (x["prov"]["observation_id"] for x in (org, other))
    with db.connect("importer", autocommit=True) as conn, db.admin() as admin:
        run = conn.execute(
            "SELECT ing.begin_ingestion_run(%s,%s,'quarantine','fixture',%s)",
            (tok, oid, "d" * 64),
        ).fetchone()[0]["run_id"]

        conn.execute("SELECT ing.bind_run_artifacts(%s,%s,%s,ARRAY[%s]::uuid[])",
                     (tok, oid, run, org["prov"]["artifact_id"]))

        def add(line, observation, payload="{}"):
            return conn.execute(
                """SELECT ing.quarantine_row(%s,%s,%s,'family',%s,'key','reason',%s,%s)""",
                (tok, oid, run, line, payload, observation),
            ).fetchone()[0]

        def items():
            return admin.execute(
                "SELECT id, observation_id FROM ing.quarantine_item WHERE run_id=%s ORDER BY source_line",
                (run,),
            ).fetchall()

        with pytest.raises(psycopg.errors.CheckViolation, match="scope_mismatch"):
            add(1, foreign)
        assert not items()
        first = add(1, own)
        assert add(1, own) == first
        with pytest.raises(psycopg.errors.CheckViolation, match="requires_observation"):
            add(2, None)
        second = add(2, own)
        with pytest.raises(psycopg.errors.CheckViolation, match="scope_mismatch"):
            add(1, foreign)
        with pytest.raises(psycopg.errors.CheckViolation, match="quarantine_conflict"):
            add(1, own, '{"changed":true}')
        assert [(str(i), str(o) if o else None) for i, o in items()] == [
            (str(first), str(own)), (str(second), str(own))
        ]
