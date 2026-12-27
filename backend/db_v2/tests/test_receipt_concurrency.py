"""Two writers issuing the same accepted-fact receipt under one operation key."""

from concurrent.futures import ThreadPoolExecutor

import psycopg
import pytest
from remediation_helpers import make_org
from test_registry_order import wait_for_lock


@pytest.mark.parametrize("commit", [True, False])
@pytest.mark.parametrize("changed", [True, False])
def test_one_key_acceptance(db, commit, changed):
    entry = make_org(db, "evidence")
    org = entry["org_id"]
    observation = entry["prov"]["observation_id"]
    importer = entry["roles"]["importer"]["token"]
    with db.connect("importer", autocommit=True) as conn:
        claim = conn.execute(
            """SELECT prv.record_claim(%s,%s,'organization',%s,'organization.official_name',
                   'Audit Organization evidence',NULL,NULL,NULL,NULL,'known',%s,'v1')""",
            (importer, org, org, observation),
        ).fetchone()[0]
        conn.execute(
            """SELECT prv.link_evidence(%s,%s,%s,%s,NULL,'supports','primary',NULL,'available')""",
            (importer, org, claim, observation),
        )

    def accept(conn, alternate):
        return conn.execute(
            """SELECT prv.accept_fact(%s,%s,'organization',%s,%s,'organization.official_name',
                ARRAY[%s]::uuid[],'organization',%s,%s,p_valid_from=>%s,
                p_idempotency_key=>'repeated-acceptance')""",
            (
                entry["roles"]["editor"]["token"],
                org,
                org,
                entry["org_version_id"],
                claim,
                org,
                entry["prov"]["decision_id"],
                "2025-01-01" if alternate else None,
            ),
        ).fetchone()[0]

    def count(conn):
        return conn.execute(
            """SELECT (SELECT count(*) FROM prv.accepted_fact),
                      (SELECT count(*) FROM prv.accepted_fact_claim),
                      (SELECT count(*) FROM prv.accepted_fact_scope)"""
        ).fetchone()

    with db.admin() as root:
        before = count(root)
    with (
        db.connect("editor", autocommit=False) as one,
        db.connect("editor", autocommit=False) as two,
        ThreadPoolExecutor(max_workers=1) as pool,
    ):
        two.execute("SET LOCAL lock_timeout='30s'")
        first = accept(one, False)
        pending = pool.submit(accept, two, changed)
        try:
            wait_for_lock(db, two.info.backend_pid, one.info.backend_pid, pending)
            if commit:
                one.commit()
        finally:
            one.rollback()
        if commit and changed:
            with pytest.raises(
                psycopg.errors.CheckViolation, match="idempotency_conflict"
            ):
                pending.result(timeout=15)
            two.rollback()
            winner = first
        else:
            winner = pending.result(timeout=15)
            two.commit()
            if commit:
                assert winner == first
            else:
                assert winner["id"] != first["id"]
    alternate = changed and not commit
    with db.connect("editor", autocommit=True) as agent:
        assert accept(agent, alternate) == winner
        with pytest.raises(psycopg.errors.CheckViolation, match="idempotency_conflict"):
            accept(agent, not alternate)
    with db.admin() as root:
        assert count(root) == tuple(n + 1 for n in before)
        assert root.execute(
            """SELECT (f.valid_from = date '2025-01-01') IS TRUE, s.scope_kind
            FROM prv.accepted_fact f
            JOIN prv.accepted_fact_claim c ON f.id=c.accepted_fact_id
            JOIN prv.accepted_fact_scope s ON f.id=s.accepted_fact_id
            WHERE f.id=%s AND c.claim_id=%s AND s.scope_id=%s""",
            (winner["id"], claim, org),
        ).fetchall() == [(alternate, "organization")]
