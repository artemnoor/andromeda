"""One identifier namespace for direct writes and recodes, including new domains."""

import psycopg
import pytest
from extension_approvals import approve_types
from remediation_helpers import make_org
from test_0512_isolation import _decision
from test_0513_stale_snapshot import _snapshot


def _register(
    conn, org, kind, subject, value, key, *, token=None, start=None, end=None
):
    oid = org["org_id"]
    return conn.execute(
        """SELECT idn.register_external_identifier(
            %s,%s,'inventory','lab','organization',%s,%s,%s,%s,%s,%s,
            %s,%s,%s,%s,'verified',%s,NULL,%s)""",
        (
            token or org["roles"]["editor"]["token"],
            oid,
            oid,
            oid,
            kind,
            value,
            kind,
            subject,
            start,
            end,
            start is None,
            end is None,
            org["prov"]["observation_id"],
            key,
        ),
    ).fetchone()[0]


def test_stale_registration_must_retry(db):
    org = make_org(db, "snapshot-id")
    oid = org["org_id"]
    with (
        db.connect("editor", autocommit=True) as a,
        db.connect("editor", autocommit=True) as b,
    ):
        with pytest.raises(psycopg.errors.SerializationFailure), b.transaction():
            _snapshot(b)
            first = _register(a, org, "organization", oid, "alpha", "A")
            _register(b, org, "organization", oid, "alpha", "B")
        again = _register(b, org, "organization", oid, "alpha", "B")
        assert again == {"id": first["id"], "outcome": "idempotent_duplicate"}


def test_stale_recode_must_retry(db):
    org = make_org(db, "recode-id")
    oid = org["org_id"]
    decision = _decision(db, org, "recode")
    with (
        db.connect("editor", autocommit=True) as a,
        db.connect("editor", autocommit=True) as b,
    ):
        old = _register(a, org, "organization", oid, "beta", "A")

        def recode():
            return b.execute(
                "SELECT idn.recode_external_identifier(%s,%s,%s,'gamma',%s,%s,'C')",
                (
                    org["roles"]["editor"]["token"],
                    oid,
                    old["id"],
                    decision,
                    org["prov"]["observation_id"],
                ),
            ).fetchone()[0]

        with pytest.raises(psycopg.errors.SerializationFailure), b.transaction():
            _snapshot(b)
            _register(a, org, "organization", oid, "gamma", "B")
            recode()
        with pytest.raises(
            psycopg.errors.CheckViolation, match="external_identifier_conflict"
        ):
            recode()


def test_registered_kind_codes_and_matches_follow_its_own_channel(db):
    from test_0513_extensions import ASSET, _install
    from test_0513_split_extension import _limited

    from andromeda_db2.extensions import put_revision

    _install(db, ASSET)
    org = make_org(db, "equipment")
    approve_types(db, org, ASSET)
    oid = org["org_id"]
    kind = ASSET.kind
    token = _limited(db, oid, ASSET.channel, "editor", "edit")
    blocked = _limited(db, oid, "academic", "editor", "edit")
    obs = org["prov"]["observation_id"]
    decisions = {k: _decision(db, org, k) for k in ("accept", "reject", "recode")}

    with db.connect("editor", autocommit=True) as conn:

        def make_asset(label):
            return put_revision(
                conn,
                token,
                oid,
                kind,
                {"name": label},
                key=label,
                schema_version=1,
                observation_id=obs,
                decision_id=org["prov"]["decision_id"],
                valid_from_open=True,
                valid_to_open=True,
            )["entity_id"]

        first, second = make_asset("alpha"), make_asset("beta")
        with pytest.raises(psycopg.errors.InsufficientPrivilege):
            _register(conn, org, kind, first, "A", "k1", token=blocked)
        old = _register(
            conn, org, kind, first, "A", "k1", token=token, end="2025-01-01"
        )
        later = _register(
            conn, org, kind, second, "A", "k2", token=token, start="2025-01-01"
        )
        assert later["outcome"] == "reuse_after_period"
        with pytest.raises(psycopg.errors.CheckViolation, match="overlap_"):
            _register(
                conn, org, kind, second, "A", "k3", token=token, start="2024-12-31"
            )

        def recode(tok, key, value="B"):
            return conn.execute(
                "SELECT idn.recode_external_identifier(%s,%s,%s,%s,%s,%s,%s)",
                (tok, oid, old["id"], value, decisions["recode"], obs, key),
            ).fetchone()[0]

        with pytest.raises(psycopg.errors.InsufficientPrivilege):
            recode(blocked, "change")
        changed = recode(token, "change")
        assert changed["subject_id"] == first
        assert changed == recode(token, "change")
        with pytest.raises(
            psycopg.errors.CheckViolation, match="superseded_or_unchanged"
        ):
            recode(token, "fork", "C")

        def propose(tok, key):
            return conn.execute(
                """SELECT idn.propose_match(%s,%s,%s,%s,%s,%s,'manual',80,
                                  'external_identifier',%s,%s)""",
                (tok, oid, kind, first, kind, second, changed["identifier_id"], key),
            ).fetchone()[0]

        with pytest.raises(psycopg.errors.InsufficientPrivilege):
            propose(blocked, "proposal")
        for key, query in [
            ("accept", "SELECT idn.confirm_match(%s,%s,%s,%s)"),
            ("reject", "SELECT idn.reject_match(%s,%s,%s,%s)"),
        ]:
            match = propose(token, key)
            assert match == propose(token, key)
            with pytest.raises(psycopg.errors.InsufficientPrivilege):
                conn.execute(query, (blocked, oid, match, decisions[key]))
            assert conn.execute(
                query, (token, oid, match, decisions[key])
            ).fetchone() == (match,)
        with db.admin() as c:
            assert c.execute(
                "SELECT match_status FROM idn.identity_match WHERE target_id=%s ORDER BY 1",
                (first,),
            ).fetchall() == [("confirmed",), ("rejected",)]


@pytest.mark.parametrize("with_key", [False, True])
def test_natural_identifier_reuse_with_or_without_key(db, with_key):
    from test_0513_ingest import Intake

    from andromeda_db2.intake import RunWriter

    job = Intake(db)
    with (
        db.connect("importer", autocommit=True) as i,
        db.connect("editor", autocommit=True) as e,
    ):
        first = _register(e, job.org, "organization", job.oid, "number", "first")
        rid = job.begin_bound(i)
        writer = RunWriter(e, job.et, job.oid, rid, "edit")
        repeated = _register(
            writer,
            job.org,
            "organization",
            job.oid,
            "number",
            "second" if with_key else None,
        )
        assert repeated == {"id": first["id"], "outcome": "idempotent_duplicate"}
        with db.admin() as c:
            assert c.execute(
                """SELECT action,row_key->>'id' FROM ing.run_effect JOIN ing.run_command USING(transaction_id)
                   WHERE run_id=%s AND relation_name='idn.external_identifier'""",
                (rid,),
            ).fetchall() == [("REUSE", first["id"])]
        result = job.finish(e, rid, {"external_identifiers": 1}, "succeeded")
        assert result["receipt"]["effects"]["links"]["external_identifiers"] == 1
