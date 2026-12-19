"""Acceptance checks for NF-06/07. All data are synthetic, in disposable PG16."""
from concurrent.futures import ThreadPoolExecutor
from threading import Barrier
from uuid import uuid4

import psycopg
import pytest
from remediation_helpers import add_full_dataset, make_org
from test_m1_foundation import insert_grant
from test_remediation_security import _decision


def _state(db):
    """Include audit paths and idempotency reservations in atomic rejection checks."""
    tables = (
        "idn.external_identifier", "idn.identity", "idn.identity_change",
        "idn.identity_redirect", "idn.identity_change_source", "idn.identity_change_target",
        "idn.identity_match", "idn.identity_match_evidence", "ing.idempotency_record",
        "prg.implementation", "prg.implementation_version",
        "core.joint_agreement", "core.joint_agreement_version",
    )
    with db.admin() as admin:
        return admin.execute("SELECT " + ", ".join(
            f"(SELECT jsonb_agg(to_jsonb(t) ORDER BY to_jsonb(t)) FROM {name} t)" for name in tables
        )).fetchone()


def _denied(db, call):
    snapshot = _state(db)
    with pytest.raises(psycopg.errors.InsufficientPrivilege) as exc:
        call()
    assert exc.value.diag.message_primary == "permission_denied"
    assert exc.value.diag.message_detail != "authorization_version_mismatch"
    assert _state(db) == snapshot


def _grant(db, a, b):
    with db.admin() as c:
        grant = insert_grant(c, organization_id=b["org_id"],
                             actor_id=a["roles"]["editor"]["actor_id"], permission="edit")
        c.commit()
    return grant


def _revoke(db, grant):
    with db.admin() as c:
        c.execute("""UPDATE gov.permission_grant SET status='revoked', revoked_at=clock_timestamp(),
                     revoked_by=granted_by, revoke_reason='test expiry' WHERE id=%s""", (grant,))
        c.commit()


@pytest.mark.parametrize("foreign", ["subject", "publisher", "namespace"])
def test_nf06_external_link_replay_and_recode(db, foreign):
    a, b = make_org(db, "a"), make_org(db, "b")
    aid, bid = a["org_id"], b["org_id"]
    tok, obs = a["roles"]["editor"]["token"], a["prov"]["observation_id"]
    decision = _decision(db, a, "recode")
    publisher, namespace, subject = [bid if x == foreign else aid
                                     for x in ("publisher", "namespace", "subject")]
    with db.connect("editor", autocommit=True) as ec:
        def register():
            return ec.execute(
                """SELECT idn.register_external_identifier(%s,%s,'scheme','issuer',
                   'organization',%s,%s,'organization','v1','organization',%s,
                   '2024-01-01','2025-01-01',false,false,'unverified',%s,NULL,'ext')""",
                (tok, aid, publisher, namespace, subject, obs),
            ).fetchone()[0]

        _denied(db, register)
        grant = _grant(db, a, b)
        first = register()
        assert first["outcome"] == "new_scope" and register() == first

        def recode():
            return ec.execute(
                "SELECT idn.recode_external_identifier(%s,%s,%s,'v2',%s,%s,'rec')",
                (tok, aid, first["id"], decision, obs),
            ).fetchone()[0]

        _revoke(db, grant)
        tok = db.issue_token_for("editor", a["roles"]["editor"]["actor_id"], ["editor"], aid)
        _denied(db, register)
        _denied(db, recode)
        grant = _grant(db, a, b)
        assert recode()["identifier_id"] != first["id"]
        _revoke(db, grant)
        tok = db.issue_token_for("editor", a["roles"]["editor"]["actor_id"], ["editor"], aid)
        _denied(db, recode)


@pytest.mark.parametrize("kind", ["implementation", "joint_agreement"])
def test_nf06_linked_version_create_append_and_replay(db, kind):
    a, b = make_org(db, "lead"), make_org(db, "partner")
    ds = add_full_dataset(db, a)
    aid, bid = a["org_id"], b["org_id"]
    tok = a["roles"]["editor"]["token"]
    obs, dec = a["prov"]["observation_id"], a["prov"]["decision_id"]
    program = ds["program"]["entity_id"]
    with db.connect("editor", autocommit=True) as ec:
        if kind == "implementation":
            link = ec.execute(
                """SELECT prg.create_education_standard(%s,%s,'STD','v1','B standard',
                   'bachelor',%s,'active',NULL,NULL,false,false,%s,%s,'std')""",
                (b["roles"]["editor"]["token"], bid, b["prov"]["edition_id"],
                 b["prov"]["observation_id"], b["prov"]["decision_id"]),
            ).fetchone()[0]["entity_id"]
            base = ds["implementation"]

            def create():
                return ec.execute(
                    """SELECT prg.create_implementation(%s,%s,%s,2026,
                       p_standard_id=>%s,p_standard_state=>'known',p_observation_id=>%s,
                       p_decision_id=>%s,p_idempotency_key=>'create-impl')""",
                    (tok, aid, program, link, obs, dec),
                ).fetchone()[0]

            def append():
                return ec.execute(
                    """SELECT prg.add_implementation_version(%s,%s,%s,2026,
                       p_standard_id=>%s,p_standard_state=>'known',p_supersedes_version_id=>%s,
                       p_observation_id=>%s,p_decision_id=>%s,p_idempotency_key=>'append-impl')""",
                    (tok, aid, base["entity_id"], link, base["version_id"], obs, dec),
                ).fetchone()[0]
        else:
            link = b["prov"]["edition_id"]

            def create(doc=link, key="create-agreement"):
                return ec.execute(
                    """SELECT core.create_joint_agreement(%s,%s,%s,'Agreement',%s,'active',
                       NULL,NULL,false,false,%s,%s,%s)""",
                    (tok, aid, program, doc, obs, dec, key),
                ).fetchone()[0]

            base = create(a["prov"]["edition_id"], "base-agreement")

            def append():
                return ec.execute(
                    """SELECT core.add_joint_agreement_version(%s,%s,%s,'Revised',%s,'active',
                       NULL,NULL,false,false,%s,%s,%s,'append-agreement')""",
                    (tok, aid, base["entity_id"], link, base["version_id"], obs, dec),
                ).fetchone()[0]

        _denied(db, create)
        _denied(db, append)
        grant = _grant(db, a, b)
        created, amended = create(), append()
        assert created["entity_id"] != base["entity_id"]
        assert amended["entity_id"] == base["entity_id"]
        assert create() == created and append() == amended
        with db.admin() as admin:
            for entity in (created, amended):
                orgs = admin.execute("SELECT prv.canonical_owner_orgs(%s,%s)",
                                     (kind, entity["entity_id"])).fetchone()[0]
                assert set(map(str, orgs)) == {aid, bid}
        _revoke(db, grant)
        tok = db.issue_token_for("editor", a["roles"]["editor"]["actor_id"], ["editor"], aid)
        _denied(db, create)
        _denied(db, append)


def test_nf06_match_checks_target_candidate_and_evidence(db):
    a, b = make_org(db, "proposer"), make_org(db, "target")
    aid, bid = a["org_id"], b["org_id"]
    ds = add_full_dataset(db, a)
    tok = a["roles"]["editor"]["token"]
    accept = _decision(db, a, "accept")
    reject = _decision(db, a, "reject")
    with db.connect("editor", autocommit=True) as ec:
        def propose(kind, target, candidate, evidence):
            return ec.execute(
                """SELECT idn.propose_match(%s,%s,%s,%s,'organization',%s,
                   'manual',90,'observation',%s,'match')""",
                (tok, aid, kind, target, candidate, evidence),
            ).fetchone()[0]

        obs = a["prov"]["observation_id"]
        _denied(db, lambda: propose("organization", bid, aid, obs))
        _denied(db, lambda: propose("organization", aid, bid, obs))
        _denied(db, lambda: propose("program", ds["program"]["entity_id"], aid,
                                    b["prov"]["observation_id"]))
        grant = _grant(db, a, b)
        match = propose("organization", bid, aid, obs)
        _revoke(db, grant)
        tok = db.issue_token_for("editor", a["roles"]["editor"]["actor_id"], ["editor"], aid)
        _denied(db, lambda: ec.execute("SELECT idn.confirm_match(%s,%s,%s,%s)",
                                       (tok, aid, match, accept)))
        _denied(db, lambda: ec.execute("SELECT idn.reject_match(%s,%s,%s,%s)",
                                       (tok, aid, match, reject)))
        _grant(db, a, b)
        assert ec.execute("SELECT idn.confirm_match(%s,%s,%s,%s)",
                          (tok, aid, match, accept)).fetchone()[0] == match


def _split(db, org, source, targets, decision, key, barrier=None):
    with db.connect("editor", autocommit=True) as ec:
        if barrier:
            barrier.wait(timeout=20)
        return ec.execute(
            """SELECT idn.split_identity(%s,%s,'program',%s,%s::uuid[],%s,
               '2026-12-15 00:00:00+00',%s)""",
            (org["roles"]["editor"]["token"], org["org_id"], source, targets, decision, key),
        ).fetchone()[0]


def test_nf07_split_new_only_history_replay(db):
    org = make_org(db)
    ds = add_full_dataset(db, org, with_extra_program=True)
    source, existing = ds["program"]["entity_id"], ds["program2"]["program_entity_id"]
    decision = _decision(db, org, "split")
    x, y = str(uuid4()), str(uuid4())
    before = _state(db)
    for targets, message in [
        ([x, existing], "split_target_exists"), ([x, x], "split_duplicate_targets"),
        ([x, None], "split_duplicate_targets"), ([source, x], "split_self_target"),
    ]:
        with pytest.raises(psycopg.errors.CheckViolation) as exc:
            _split(db, org, source, targets, decision, "split")
        assert exc.value.diag.message_primary == message
        assert _state(db) == before

    result = _split(db, org, source, [x, y], decision, "split")
    after = _state(db)
    assert _split(db, org, source, [x, y], decision, "split") == result
    for targets, key, message in [([x, existing], "split", "idempotency_conflict"),
                                  ([x, y], "again", "already_split")]:
        with pytest.raises(psycopg.errors.CheckViolation) as exc:
            _split(db, org, source, targets, decision, key)
        assert exc.value.diag.message_primary == message
    assert _state(db) == after
    with db.admin() as c:
        for instant, expected in [("2026-12-14 23:59:59+00", {source}),
                                  ("2026-12-15 00:00:00+00", {x, y})]:
            rows = c.execute("SELECT idn.resolve_identity_targets_at('program',%s,%s)",
                             (source, instant)).fetchone()[0]
            assert set(map(str, rows)) == expected
        assert c.execute("SELECT count(*) FROM idn.identity_redirect WHERE change_id=%s",
                         (result["change_id"],)).fetchone()[0] == 2


def test_nf07_concurrent_split_overlapping_targets(db):
    org = make_org(db)
    ds = add_full_dataset(db, org, with_extra_program=True)
    sources = [ds["program"]["entity_id"], ds["program2"]["program_entity_id"]]
    decisions = [_decision(db, org, "split", f"s{i}") for i in range(2)]
    x, y, z = [str(uuid4()) for _ in range(3)]
    targets = [[x, y], [z, y]]
    gate = Barrier(2)

    def attempt(i):
        try:
            return _split(db, org, sources[i], targets[i], decisions[i], f"race{i}", gate)
        except psycopg.errors.CheckViolation as exc:
            return exc.diag.message_primary

    with ThreadPoolExecutor(max_workers=2) as pool:
        results = list(pool.map(attempt, range(2)))
    assert results.count("split_target_exists") == 1
    winner = 1 - results.index("split_target_exists")
    with db.admin() as c:
        ids = c.execute("SELECT entity_id FROM idn.identity WHERE entity_id=ANY(%s::uuid[])",
                        ([x, y, z],)).fetchall()
        assert {str(row[0]) for row in ids} == set(targets[winner])
        assert c.execute("SELECT count(*) FROM idn.identity_change WHERE change_kind='split'").fetchone()[0] == 1
        assert c.execute("SELECT count(*) FROM idn.identity_redirect WHERE relation_kind='split'").fetchone()[0] == 2
        assert c.execute("SELECT idempotency_key FROM ing.idempotency_record WHERE idempotency_key LIKE 'race%'"
                         ).fetchall() == [(f"race{winner}",)]


def test_nf06_unknown_publisher_is_not_an_unchecked_reference(db):
    org = make_org(db)
    aid, tok = org["org_id"], org["roles"]["editor"]["token"]
    with db.connect("editor", autocommit=True) as ec:
        def issue(publisher, namespace):
            return ec.execute(
                """SELECT idn.register_external_identifier(%s,%s,'scheme','issuer',
                   'unknown',%s,%s,'organization','unknown-publisher','organization',%s,
                   p_observation_id=>%s,p_idempotency_key=>'unknown')""",
                (tok, aid, publisher, namespace, aid, org["prov"]["observation_id"]),
            ).fetchone()[0]

        before = _state(db)
        with pytest.raises(psycopg.errors.ForeignKeyViolation) as exc:
            issue(None, None)
        assert exc.value.diag.message_primary == "organization_scope_not_found"
        with pytest.raises(psycopg.errors.CheckViolation) as exc:
            issue(str(uuid4()), aid)
        assert exc.value.diag.message_primary == "invalid_external_identifier_scope"
        assert _state(db) == before
        assert issue(None, aid)["outcome"] == "review_required_unknown_period"


def test_nf06_resolved_read_checks_redirect_owners(db):
    a, b = make_org(db, "from"), make_org(db, "to")
    aid, bid = a["org_id"], b["org_id"]
    tok = a["roles"]["editor"]["token"]
    _grant(db, a, b)
    decision = _decision(db, a, "merge")
    with db.connect("editor", autocommit=True) as ec:
        ec.execute(
            """SELECT idn.merge_identity(%s,%s,'organization',%s,'organization',%s,
               %s,'2026-01-01 00:00:00+00','merge')""", (tok, aid, aid, bid, decision),
        )
    reader = a["roles"]["reader"]
    with db.connect("reader", autocommit=True) as rc:
        def resolve(function, at=None):
            query = f"SELECT idn.{function}(%s,'organization',%s" + (",%s)" if at else ")")
            return rc.execute(query, (reader["token"], aid) + ((at,) if at else ())).fetchone()[0]

        before, after = "2025-12-31 23:59:59+00", "2026-01-01 00:00:00+00"
        assert str(resolve("resolve_identity_at_checked", before)) == aid
        _denied(db, lambda: resolve("canonical_identity_checked"))
        _denied(db, lambda: resolve("resolve_identity_at_checked", after))
        _denied(db, lambda: resolve("resolve_identity_targets_at_checked", after))
        with db.admin() as c:
            insert_grant(c, organization_id=bid, actor_id=reader["actor_id"], permission="read")
            c.commit()
        assert str(resolve("canonical_identity_checked")) == bid
        assert str(resolve("resolve_identity_at_checked", after)) == bid
        assert list(map(str, resolve("resolve_identity_targets_at_checked", after))) == [bid]


def test_nf06_dependency_inventory(db):
    """Unexpected UUID edges or edit routes demand a scope policy and denial test."""
    common = {"version_id", "entity_id", "organization_id", "supersedes_version_id",
              "observation_id", "decision_id"}
    expected = {
        "prg.implementation_version": common | {
            "program_id", "profile_id", "standard_id", "joint_agreement_id",
        },
        "core.joint_agreement_version": common | {"document_edition_id"},
        "idn.external_identifier": {
            "id", "organization_id", "publisher_id", "organization_scope_id", "subject_id",
            "resolution_decision_id", "supersedes_id", "observation_id",
        },
    }
    endpoints = [
        "p_standard_id", "p_document_edition_id", "p_subject_id", "p_publisher_id",
        "p_organization_scope_id", "p_candidate_id", "p_match_id", "p_identifier_id",
        "p_target_ids", "p_joint_agreement_id",
    ]
    reviewed = {
        "core.add_designation", "core.create_joint_agreement", "core.add_joint_agreement_version",
        "prg.create_classifier_entry", "prg.create_education_standard", "prg.create_implementation",
        "prg.add_implementation_version", "prg.create_joint_program", "idn.register_external_identifier",
        "idn.recode_external_identifier", "idn.propose_match", "idn.confirm_match", "idn.reject_match",
        "idn.split_identity", "idn.rename_entity",
        "core.materialize_split_joint_agreement", "prg.materialize_split_education_standard",
        "prg.materialize_split_implementation", "prg.materialize_split_joint_program",
    }
    with db.admin() as c:
        for table, columns in expected.items():
            rows = c.execute(
                """SELECT attname FROM pg_attribute WHERE attrelid=%s::regclass
                   AND attnum > 0 AND NOT attisdropped AND atttypid IN ('uuid'::regtype, 'uuid[]'::regtype)""",
                (table,),
            ).fetchall()
            assert {row[0] for row in rows} == columns
        rows = c.execute(
            """SELECT n.nspname || '.' || p.proname FROM pg_proc p
               JOIN pg_namespace n ON n.oid=p.pronamespace
               WHERE n.nspname IN ('idn','core','prg') AND p.proargnames && %s::text[]
                 AND has_function_privilege('andromeda_db2_editor',p.oid,'execute')""",
            (endpoints,),
        ).fetchall()
        assert sorted(row[0] for row in rows) == sorted(reviewed)
        for signature in (
            "prv.linked_orgs(text,uuid)", "prv.authorize_linked_edit(text,uuid[],text,text)",
            "prv.canonical_owner_orgs(text,uuid)", "prv._canonical_direct_orgs(text,uuid)",
            "idn._lineage_orgs(text,uuid,timestamptz)",
        ):
            assert not c.execute(
                """SELECT bool_or(has_function_privilege('andromeda_db2_'||role, %s, 'execute'))
                   FROM unnest(ARRAY['importer','editor','reviewer','reader','service']) AS t(role)""",
                (signature,),
            ).fetchone()[0]
