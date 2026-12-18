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
