"""Exact source priority, absence of evidence and independent resolution."""

from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
from datetime import date
from types import SimpleNamespace
from uuid import UUID, uuid4

import psycopg
import pytest
from auth_helpers import seed_provenance, setup_org_roles
from psycopg.rows import dict_row

from andromeda_db2.resolution import Review

DAY = date(2026, 6, 6)
UNTIL = date(2027, 1, 1)
KIND = "organization"
PROP = "organization.official_name"


def make_case(db, connections, name="Example University"):
    org = uuid4()
    roles = setup_org_roles(db, str(org), read=True)
    records = [
        seed_provenance(
            db, str(org), roles, label=str(uuid4()), payload=(n + "\n").encode()
        )
        for n in (name, "Other name", name)
    ]
    clients = {}
    for role in ("editor", "reviewer", "importer", "reader"):
        conn = connections.enter_context(db.connect(role, autocommit=True))
        clients[role] = Review(conn, roles[role]["token"], org)
    editor = clients["editor"]
    base = editor.connection.execute(
        """SELECT core.create_organization(%s,%s,%s,'university',NULL,NULL,'active',
            NULL,NULL,true,true,%s,%s,%s)""",
        (
            editor.token,
            org,
            name,
            records[0]["observation_id"],
            records[0]["decision_id"],
            str(uuid4()),
        ),
    ).fetchone()[0]["version_id"]

    def claim(index, *, linked=True, unknown=False, start=DAY, end=UNTIL):
        im = clients["importer"]
        obs = records[index]["observation_id"]
        key = im.connection.execute(
            """SELECT prv.record_claim(%s,%s,'organization',%s,'organization.official_name',
                   %s,NULL,NULL,NULL,NULL,%s,%s,%s,p_valid_from=>%s,p_valid_to=>%s)""",
            (
                im.token,
                org,
                org,
                None if unknown else name if index != 1 else "Other name",
                "unknown" if unknown else "known",
                obs,
                str(uuid4()),
                start,
                end,
            ),
        ).fetchone()[0]
        if linked:
            im.connection.execute(
                """SELECT prv.link_evidence(%s,%s,%s,%s,NULL,'supports','primary',NULL,'available')""",
                (im.token, org, key, obs),
            )
        return key

    task = uuid4()
    sources = [UUID(r["source_id"]) for r in records]

    def policy(priorities=(1, 2), ver=0, cmd=None):
        return clients["reviewer"].approve_policy(
            KIND,
            PROP,
            ver,
            DAY,
            UNTIL,
            dict(zip(sources, priorities)),
            "Test source approval",
            cmd or uuid4(),
        )

    def propose(expected=0, cmd=None, day=DAY, client=editor):
        return client.propose(
            task,
            KIND,
            org,
            PROP,
            day,
            UUID(base),
            expected,
            "Source comparison",
            cmd or uuid4(),
        )

    return SimpleNamespace(
        **clients,
        org=org,
        task=task,
        base=base,
        claim=claim,
        policy=policy,
        propose=propose,
        records=records,
        sources=sources,
    )


@pytest.fixture
def case(db):
    with ExitStack() as stack:
        yield make_case(db, stack)


@pytest.mark.parametrize("order", [(0, 1), (1, 0)])
def test_receipt_is_order_independent_and_pinned_to_reviewed_day(db, case, order):
    c = case
    ids = {j: c.claim(j) for j in order}
    cmd = uuid4()
    approved = c.policy(cmd=cmd)
    assert c.policy(cmd=cmd) == approved
    with pytest.raises(psycopg.Error, match="idempotency_conflict"):
        c.policy((2, 1), cmd=cmd)
    command = uuid4()
    if order == (1, 0):
        c.editor.connection.row_factory = dict_row
        c.reviewer.connection.row_factory = dict_row
    before = c.propose(cmd=command)
    assert before["outcome"] == "ready" and before["contradiction"] is True
    assert before["policy_id"] == approved["policy_id"]
    assert c.propose(cmd=command) == before
    if order == (1, 0):
        assert c.editor.connection.row_factory is dict_row
    view = c.reviewer.history(c.task, operation="decide")
    evidence = view["revisions"][0]["candidates"]
    assert {x["claim_id"] for x in evidence} == {str(x) for x in ids.values()}
    assert all(
        len(x["artifact_sha256"]) == 64 and x["locator"] == "1" for x in evidence
    )
    with pytest.raises(psycopg.Error, match="stale_proposal"):
        c.editor.apply(c.task, 1, uuid4())
    approval = uuid4()
    decision = c.reviewer.review(c.task, 1, True, "Inspect primary evidence", approval)
    assert (
        c.reviewer.review(c.task, 1, True, "Inspect primary evidence", approval)
        == decision
    )
    with pytest.raises(psycopg.Error, match="stale_proposal"):
        c.propose(1)
    final = uuid4()
    applied = c.editor.apply(c.task, 2, final)
    assert c.editor.apply(c.task, 2, final) == applied
    assert applied["decision_id"] == decision["decision_id"]
    assert c.editor.history(c.task, operation="edit", through_event=1) == view
    with db.admin() as conn:
        result = conn.execute(
            """SELECT f.policy_ref,f.valid_from,f.valid_to,ac.claim_id
            FROM prv.accepted_fact f JOIN prv.accepted_fact_claim ac ON ac.accepted_fact_id=f.id
            WHERE f.id=%s""",
            (applied["receipt_id"],),
        ).fetchall()
        assert result == [
            ("review:" + approved["policy_id"], DAY, date(2026, 6, 7), ids[0])
        ]

    def known(day):
        return c.reader.connection.execute(
            """SELECT prv.accepted_fact_at_checked(%s,'organization.official_name',
             'organization',%s,%s,clock_timestamp())""",
            (c.reader.token, c.org, day),
        ).fetchone()[0]

    assert known(DAY)["value"] == "Example University"
    assert known(date(2026, 6, 7))["status"] == "unknown"
    with pytest.raises(psycopg.Error, match="reviewed_receipt_required"):
        c.editor.connection.execute(
            """SELECT prv.accept_fact(%s,%s,'organization',%s,%s,'organization.official_name',
            ARRAY[%s]::uuid[],'organization',%s,%s,p_valid_from=>%s,p_valid_to=>%s)""",
            (
                c.editor.token,
                c.org,
                c.org,
                c.base,
                ids[0],
                c.org,
                c.records[0]["decision_id"],
                DAY,
                UNTIL,
            ),
        )


def test_tie_requires_a_revision_and_cannot_be_approved_by_position(case):
    c = case
    c.claim(0)
    c.claim(1)
    c.policy((1, 1))
    first = c.propose()
    assert first["outcome"] == "indeterminate"
    with pytest.raises(psycopg.Error, match="unresolved_evidence"):
        c.reviewer.review(c.task, 1, True, "First in source order", uuid4())
    c.reviewer.review(
        c.task, 1, False, "Equal sources. Need independent confirmation.", uuid4()
    )
    with pytest.raises(psycopg.Error, match="stale_policy"):
        c.policy((1, 2))
    c.policy((1, 2), ver=1)
    revised = c.propose(2)
    assert revised["outcome"] == "ready" and revised["revision"] == 2
    history = c.reviewer.history(c.task, operation="decide")
    assert [r["policy"]["version"] for r in history["revisions"]] == [1, 2]
    assert history["revisions"][1]["prior_id"] == first["revision_id"]
    assert [e["action"] for e in history["events"]] == [
        "proposed",
        "returned",
        "revised",
    ]


@pytest.mark.parametrize(
    "gap",
    ["missing_evidence", "unranked", "indeterminate", "not_canonical", "no_candidates"],
)
def test_gaps_do_not_let_an_incomplete_primary_elect_a_winner(case, gap):
    c = case
    c.policy((2, 1) if gap == "not_canonical" else (1, 2))
    if gap != "no_candidates":
        c.claim(
            0,
            linked=gap != "missing_evidence",
            start=None if gap == "indeterminate" else DAY,
        )
        c.claim(1)
    if gap == "unranked":
        c.claim(2)
    assert c.propose()["outcome"] == gap
    with pytest.raises(psycopg.Error, match="unresolved_evidence"):
        c.reviewer.review(c.task, 1, True, "Attempt approval", uuid4())


def test_changes_between_steps_require_new_revision(case):
    c = case
    c.claim(0)
    c.policy()
    c.propose()
    c.claim(1)
    with pytest.raises(psycopg.Error, match="stale_evidence"):
        c.reviewer.review(c.task, 1, True, "Old candidate set", uuid4())
    c.propose(1)
    c.reviewer.review(c.task, 2, True, "Complete set", uuid4())
    c.policy((1, 2, 1), ver=1)
    with pytest.raises(psycopg.Error, match="stale_evidence"):
        c.editor.apply(c.task, 3, uuid4())
    c.claim(2)
    assert c.propose(3)["outcome"] == "ready"
    c.reviewer.review(c.task, 4, True, "Recheck", uuid4())
    assert c.editor.apply(c.task, 5, uuid4())["receipt_id"]


def test_role_scope_bounds_and_immutable_review(case, db):
    c = case
    c.claim(0)
    with pytest.raises(psycopg.Error, match="invalid_source_rank"):
        c.reviewer.approve_policy(
            KIND, PROP, 0, DAY, UNTIL, {uuid4(): 1}, "Wrong source", uuid4()
        )
    with pytest.raises(psycopg.Error, match="invalid_source_rank"):
        c.policy((0, 1))
    with pytest.raises(ValueError):
        c.policy((True, 2))
    c.policy()
    with pytest.raises(psycopg.Error, match="missing_priority_policy"):
        c.propose(day=UNTIL)
    c.propose()
    with pytest.raises(psycopg.errors.InsufficientPrivilege):
        c.reader.history(c.task, operation="edit")
    with pytest.raises(psycopg.errors.InsufficientPrivilege):
        c.editor.review(c.task, 1, True, "Self", uuid4())
    with pytest.raises(psycopg.Error):
        Review(c.editor.connection, c.editor.token, uuid4()).history(
            c.task, operation="edit"
        )
    with pytest.raises(psycopg.Error, match="immutable_decision"), db.admin() as admin:
        admin.execute(
            "UPDATE gov.proposal_revision SET note='revision' WHERE task_id=%s",
            (c.task,),
        )


def test_two_reviewers_cannot_commit_opposite_decisions(case, db):
    c = case
    c.policy()
    c.claim(0)
    c.propose()

    def vote(approve):
        with db.connect("reviewer", autocommit=True) as conn:
            reviewer = Review(conn, c.reviewer.token, c.org)
            try:
                return reviewer.review(c.task, 1, approve, "Review", uuid4())["action"]
            except psycopg.Error as error:
                assert error.diag.message_primary == "stale_proposal"
                return "stale"

    with ThreadPoolExecutor(max_workers=2) as pool:
        results = list(pool.map(vote, [True, False]))
    assert results.count("stale") == 1


def test_all_decision_consumers_check_the_review_scope(db):
    from andromeda_db2.models import Base

    # These typed tables own the decisions they create in the same transaction.
    issuers = {
        "ext.vocabulary",
        "ext.extension_definition",
        "prv.source_priority_policy",
        "gov.proposal_event",
        "adm.detail_revision",
    }
    expected = {
        (table.fullname, fk.parent.name)
        for table in Base.metadata.tables.values()
        for fk in table.foreign_keys
        if fk.column.table.fullname == "gov.editorial_decision"
        and table.fullname not in issuers
    }
    with db.admin() as conn:
        actual = conn.execute(
            """SELECT n.nspname||'.'||c.relname,a.attname, t.tgargs
            FROM pg_catalog.pg_trigger t
            JOIN pg_catalog.pg_class c ON c.oid=t.tgrelid
            JOIN pg_catalog.pg_namespace n ON n.oid=c.relnamespace
            JOIN pg_catalog.pg_attribute a ON a.attrelid=c.oid AND a.attnum=t.tgattr[0]
            WHERE t.tgname='review_decision_use' AND t.tgtype=23
                AND t.tgfoid='gov._check_decision_use()'::regprocedure
                AND t.tgenabled='O' AND t.tgnargs=1"""
        ).fetchall()
    assert len(actual) == len(expected) >= 50
    assert {(table, field) for table, field, _ in actual} == expected
    assert all(arg == field.encode() + b"\x00" for _, field, arg in actual)


@pytest.mark.parametrize("role", ["contradicts", "mentions", "contextualizes"])
def test_new_evidence_is_part_of_the_historical_basis_and_requires_review(case, role):
    c = case
    c.policy()
    claim = c.claim(0)
    assert c.propose()["outcome"] == "ready"
    c.reviewer.review(c.task, 1, True, "First pass", uuid4())
    previous = c.editor.history(c.task, operation="edit")
    im = c.importer
    im.connection.execute(
        """SELECT prv.link_evidence(%s,%s,%s,%s,NULL,%s,'primary',NULL,'available')""",
        (im.token, c.org, claim, c.records[1]["observation_id"], role),
    )
    with pytest.raises(psycopg.Error, match="stale_evidence"):
        c.editor.apply(c.task, 2, uuid4())
    fresh = c.propose(2)
    assert fresh["contradiction"] is (role == "contradicts")
    assert fresh["outcome"] == ("indeterminate" if role == "contradicts" else "ready")
    assert c.editor.history(c.task, operation="edit", through_event=2) == previous
    revisions = c.editor.history(c.task, operation="edit")["revisions"]
    first, second = [revision["candidates"][0] for revision in revisions]
    assert [e["role"] for e in first["evidence"]] == ["supports"]
    assert {e["role"] for e in second["evidence"]} == {"supports", role}
    evidence = next(e for e in second["evidence"] if e["role"] == role)
    assert evidence["source_id"] == str(c.sources[1])
    assert evidence["locator"] == "1" and len(evidence["artifact_sha256"]) == 64
    if role == "contradicts":
        assert second["gap"] == "contradictory_evidence"
        with pytest.raises(psycopg.Error, match="unresolved_evidence"):
            c.reviewer.review(c.task, 3, True, "Unresolved", uuid4())


@pytest.mark.parametrize(
    "blank", ["\n\t", "\u00a0", "\u200b\u200d", "\ufeff", "\u2029"]
)
def test_empty_editorial_text_cannot_authorize_a_transition(case, blank):
    c = case
    c.claim(0)
    with pytest.raises(psycopg.Error, match="invalid_policy"):
        c.reviewer.approve_policy(
            KIND, PROP, 0, DAY, UNTIL, {c.sources[0]: 1}, blank, uuid4()
        )
    c.policy()
    with pytest.raises(psycopg.Error, match="invalid_proposal"):
        c.editor.propose(
            c.task, KIND, c.org, PROP, DAY, UUID(c.base), 0, blank, uuid4()
        )
    c.propose()
    with pytest.raises(psycopg.Error, match="invalid_review"):
        c.reviewer.review(c.task, 1, True, blank, uuid4())
    assert len(c.editor.history(c.task, operation="edit")["events"]) == 1


def test_typed_review_workflow_and_task_priority_are_pinned_to_the_command(case):
    c = case
    c.claim(0)
    c.policy()
    args = (c.task, KIND, c.org, PROP, DAY, UUID(c.base))
    command = uuid4()
    for urgency, kind in [("P0", "update"), ("P1", "split")]:
        with pytest.raises(psycopg.Error, match="invalid_proposal"):
            c.editor.propose(
                *args, 0, "Update", command, priority=urgency, proposal_type=kind
            )
    c.editor.propose(*args, 0, "Update", command, priority="P1", proposal_type="update")
    with pytest.raises(psycopg.Error):
        c.editor.propose(
            *args, 0, "Update", command, priority="P2", proposal_type="update"
        )
    with pytest.raises(psycopg.Error, match="changed_resolution_target"):
        c.editor.propose(*args, 1, "Correction", uuid4(), priority="P4")
    with pytest.raises(psycopg.Error, match="invalid_review"):
        c.reviewer.review(
            c.task, 1, True, "Not authorized here", uuid4(), review_kind="legal"
        )
    c.reviewer.review(
        c.task, 1, False, "Needs correction", uuid4(), review_kind="editorial"
    )
    c.propose(2)
    c.reviewer.review(c.task, 3, True, "Fact checked", uuid4())
    c.editor.apply(c.task, 4, uuid4())
    state = c.editor.history(c.task, operation="edit")
    assert state["target"]["priority"] == "P1"
    assert [r["proposal_type"] for r in state["revisions"]] == ["update", "correct"]
    assert [r["review_kind"] for r in state["events"]] == [
        None,
        "editorial",
        None,
        "factual",
        None,
    ]
