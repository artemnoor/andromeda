"""Synthetic counterexamples on role-separated PostgreSQL 16.12 databases."""

import threading
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
from copy import deepcopy
from datetime import date
from uuid import uuid4

import psycopg
import pytest
from auth_helpers import setup_org_roles
from test_m1_foundation import insert_grant

from andromeda_db2.catalog_intake import AcademicBinder, QuarantinedExtract
from andromeda_db2.portal import Portal, PortalError
from andromeda_db2.transport import LocalPool


def sample(slug, key="a"):
    source = {
        "id": "edition",
        "url": "https://example.test/plan",
        "sha256": "0" * 64,
        "observed_at": "2026-03-29T01:30:00+02:00",
        "locator": "row 17",
    }
    exam = {
        "basis": "СОО",
        "funding": None,
        "subject": "Тест",
        "slot": 1,
        "minimum": 0,
        "minimum_state": "known",
        "applicability": "documented",
    }
    exams = [
        exam,
        dict(exam, subject="Вариант", minimum_state="unknown", minimum=None),
        dict(
            exam,
            subject="Особое",
            slot=None,
            minimum_state="not_applicable",
            minimum=None,
        ),
    ]
    return {
        "id": slug + "-" + key,
        "organization": slug,
        "university": "Вуз " + slug,
        "program": "course-" + key,
        "name": "Обработка данных " + key,
        "code": "01.03.02",
        "campus": None,
        "level": "bachelor",
        "direction": "Прикладная математика",
        "cohort": 2026,
        "coverage": "catalog",
        "source": source,
        "admission": [
            {"year": 2026, "source": source, "statement": "Test basis", "exams": exams}
        ],
    }


def error(code, method, *args, **kwargs):
    with pytest.raises(PortalError) as caught:
        method(*args, **kwargs)
    assert caught.value.status_code == code, caught.value.code


def compete(*actions):
    gate = threading.Barrier(len(actions))

    def run(action):
        gate.wait(10)
        try:
            return action()
        except PortalError as e:
            return e.status_code

    with ThreadPoolExecutor(max_workers=len(actions)) as workers:
        return list(workers.map(run, actions))


class Lab:
    def __init__(self, db, slug="first", rows=None):
        self.db = db
        self.org = str(uuid4())
        self.keys = setup_org_roles(db, self.org, read=True)
        with db.admin() as root:
            insert_grant(
                root,
                organization_id=self.org,
                actor_id=self.keys["editor"]["actor_id"],
                module_scope="explicit:portal",
                release_scope="unrestricted",
            )
        self.importer = self.client("importer")
        self.reader = self.client("reader")
        self.reviewer = self.client("reviewer")
        self.editor = self.client("editor")
        self.rows = rows or [sample(slug, "a"), sample(slug, "b")]
        with ExitStack() as stack:
            roles = ["importer", "reviewer", "editor"]
            conns = [stack.enter_context(db.connect(r, autocommit=True)) for r in roles]
            binder = AcademicBinder(
                self.org, *conns, {r: self.keys[r]["token"] for r in roles}
            )
            self.bound = binder.bind(self.rows)
        self.id = self.bound[0]["id"]
        self.correction = {
            "locator": "page 8",
            "source_sha256": "0" * 64,
            "note": "Rectified page reference",
        }

    def client(self, role):
        return Portal(self.db.role_dsns[role], self.keys[role]["token"])

    def approve(self, batch=None):
        batch = batch or uuid4()
        result = self.importer.stage(self.org, batch, self.bound)
        assert not result["issue"], result["issue"]
        self.reviewer.review(self.org, batch, result["sha256"], "Checked both versions")
        return batch

    def install(self, base=None):
        self.batch = self.approve()
        self.command = uuid4()
        return self.editor.install(self.org, self.batch, base, self.command)[
            "release_id"
        ]


def test_native_references_quarantine_and_review(db):
    lab = Lab(db)
    for field in (
        "campus",
        "organization",
        "program",
        "name",
        "cohort",
        "code",
        "direction",
        "university",
        "academic_decision_id",
        "observation_id",
        "program_version_id",
        "implementation_version_id",
    ):
        mismatch = deepcopy(lab.bound[0])
        mismatch[field] = (
            lab.bound[1][field]
            if field.endswith("_id")
            else (2025 if field == "cohort" else "unexpected")
        )
        key = uuid4()
        rejection = lab.importer.stage(lab.org, key, [mismatch])
        assert rejection["issue"] and not rejection["replayed"], field
        assert lab.importer.stage(lab.org, key, [mismatch]) == dict(
            rejection, replayed=True
        )
        error(
            422,
            lab.reviewer.review,
            lab.org,
            key,
            rejection["sha256"],
            "Ignore mismatch",
        )
        error(409, lab.importer.stage, lab.org, key, lab.bound)
    with db.admin() as dbconn:
        assert dbconn.execute("select count(*) from portal.card").fetchone() == (0,)
    error(503, lab.reader.catalog)
    key = uuid4()
    ticket = lab.importer.stage(lab.org, key, lab.bound)
    error(422, lab.editor.install, lab.org, key, None, uuid4())
    error(422, lab.reviewer.review, lab.org, key, "f" * 64, "Forged")
    assert lab.approve(key) == key
    error(409, lab.reviewer.review, lab.org, key, ticket["sha256"], "Different review")
    error(403, lab.reader.install, lab.org, key, None, uuid4())


@pytest.mark.parametrize(
    "change",
    [
        "decimal",
        "text",
        "negative",
        "out_of_range",
        "wrong_year",
        "mixed_states",
        "dup",
        "extra",
    ],
)
def test_typed_exams_validate_even_reviewed_observations(db, change):
    row = sample("first")
    fact = row["admission"][0]
    test = fact["exams"][0]
    if change == "wrong_year":
        fact["year"] = 2025
    elif change == "mixed_states":
        test["minimum_state"] = "unknown"
    elif change == "dup":
        fact["exams"].append(test)
    elif change == "extra":
        test["extra"] = True
    else:
        test["minimum"] = {
            "decimal": 0.0,
            "text": "0",
            "negative": -1,
            "out_of_range": 101,
        }[change]
    lab = Lab(db)
    with pytest.raises(QuarantinedExtract) as exc:
        rebind(lab, [row])
    assert exc.value.receipt["issue"] and not exc.value.receipt["replayed"]
    with pytest.raises(QuarantinedExtract) as repeated:
        rebind(lab, [row])
    assert repeated.value.receipt == dict(exc.value.receipt, replayed=True)
    tested = dict(lab.bound[0], admission=row["admission"])
    ticket = lab.importer.stage(lab.org, uuid4(), [tested])
    assert ticket["issue"]
    with db.admin() as check:
        assert check.execute("select count(*) from portal.exam").fetchone() == (0,)


def test_zones_local_search_absence_and_provenance(db):
    lab = Lab(db)
    base = lab.install()
    assert (
        lab.reader.catalog(q="ОБРАБОТКА", organization="first", year=2026, limit=1)[
            "items"
        ][0]["id"]
        == lab.id
    )
    assert lab.reader.catalog(q="%")["items"] == []
    assert lab.reader.catalog(year=2024)["items"] == []
    for inputs in [
        {"year": True},
        {"limit": False},
        {"limit": 0},
        {"year": 1899},
        {"q": "a" * 321},
    ]:
        error(422, lab.reader.catalog, **inputs)
    with db.connect("reader") as conn:
        conn.execute("SET LOCAL timezone='Pacific/Honolulu'")
        card = Portal(conn, lab.keys["reader"]["token"]).program(lab.id)
    assert card == lab.reader.program(lab.id) == lab.editor.history(lab.id, base)
    assert card["plan"] is None and card["campus"] is None
    assert card["source"]["observed_at"] == "2026-03-28T23:30:00+00:00"
    assert card["admission"][0]["exams"] == lab.rows[0]["admission"][0]["exams"]
    assert card["program_version_id"] == lab.bound[0]["program_version_id"]
    assert card["review_decision_id"]
    error(409, lab.reader.evaluate, lab.id, {}, base)
    error(403, lab.reader.history, lab.id, base)
    error(
        401, Portal(db.role_dsns["editor"], lab.keys["reader"]["token"]).program, lab.id
    )


def test_scoped_discovery_matches_single_object_and_expiry(db):
    first = Lab(db)
    base = first.install()
    other = Lab(db, "second")
    current = other.install(base)
    assert {v["organization"] for v in first.reader.catalog()["items"]} == {"first"}
    assert other.reader.catalog()["facets"]["organizations"] == [
        {"organization": "second", "university": "Вуз second"}
    ]
    assert first.reader.catalog(organization="second")["items"] == []
    error(403, first.reader.program, other.id)
    error(403, first.editor.publish, other.id, current, uuid4(), other.correction)
    error(403, other.importer.stage, first.org, uuid4(), first.bound)
    for kwargs in (
        {"object_scope": "explicit:catalog:" + first.id},
        {
            "valid_to": date(2000, 1, 1),
            "valid_from": date(1999, 1, 1),
            "valid_to_open": False,
        },
        {"module_scope": "explicit:academic"},
        {"data_status_scope": "explicit:history"},
        {"release_scope": "explicit:" + base},
    ):
        with db.admin() as root:
            user = db.create_actor(root, "limited")
            opts = {"module_scope": "explicit:portal", "release_scope": "unrestricted"}
            insert_grant(
                root, organization_id=first.org, actor_id=user, **(opts | kwargs)
            )
        scoped = Portal(
            db.role_dsns["reader"],
            db.issue_token_for("reader", user, ["reader"], first.org),
        )
        error(403, scoped.catalog)
        error(403, scoped.program, first.bound[1]["id"])
        if "object_scope" in kwargs:
            assert scoped.program(first.id)["release_id"] == current
        else:
            error(403, scoped.program, first.id)
    with db.admin() as root:
        root.execute(
            "UPDATE gov.permission_grant SET status='expired' WHERE actor_id=%s",
            (first.keys["reader"]["actor_id"],),
        )
    error(403, first.reader.catalog)
    error(403, first.reader.program, first.id)
    error(403, other.reader.catalog)
    fresh = Portal(
        db.role_dsns["reader"],
        db.issue_token_for(
            "reader", other.keys["reader"]["actor_id"], ["reader"], other.org
        ),
    )
    assert fresh.program(other.id)["id"] == other.id


def test_same_delivery_and_global_compare_and_swap(db):
    lab = Lab(db)
    key, token = uuid4(), uuid4()

    def stage():
        return lab.importer.stage(lab.org, key, lab.bound)

    results = compete(stage, stage, stage)
    assert (
        len({r["sha256"] for r in results}) == 1
        and sum(r["replayed"] for r in results) == 2
    )
    assert lab.approve(key) == key

    def activate():
        return lab.editor.install(lab.org, key, None, token)

    first, second = compete(activate, activate)
    assert first == dict(second, replayed=not second["replayed"])
    base = first["release_id"]
    other = Lab(db, "second")
    new_batch = other.approve()
    a, b = compete(
        lambda: lab.editor.publish(lab.id, base, uuid4(), lab.correction),
        lambda: other.editor.install(other.org, new_batch, base, uuid4()),
    )
    assert [a, b].count(409) == 1
    assert lab.reader.catalog()["release_id"] == (b if a == 409 else a)["release_id"]
    with db.admin() as conn:
        assert conn.execute("SELECT count(*) FROM portal.outbox").fetchone() == (2,)


def test_abort_late_command_rollback_history_and_stale_retries(db):
    lab = Lab(db)
    base = lab.install()
    original = lab.reader.program(lab.id)
    key = uuid4()
    for correction in (
        {},
        dict(lab.correction, source_sha256="1" * 64),
        dict(lab.correction, note="  "),
        dict(lab.correction, locator=None),
        dict(lab.correction, name="extra"),
        dict(lab.correction, note=42),
    ):
        error(422, lab.editor.publish, lab.id, base, key, correction)
    with (
        pytest.raises(RuntimeError, match="cancel"),
        db.connect("editor") as conn,
        conn.transaction(),
    ):
        portal = Portal(conn, lab.keys["editor"]["token"])
        receipt = portal.publish(lab.id, base, key, lab.correction)
        assert receipt["release_id"] != base
        raise RuntimeError("cancel")
    assert lab.reader.program(lab.id) == original

    def correct():
        return lab.editor.publish(lab.id, base, key, lab.correction)

    a, b = compete(correct, correct)
    assert a == dict(b, replayed=not b["replayed"])
    changed = a["release_id"]
    updated = lab.reader.program(lab.id)
    assert updated["source"]["locator"] == lab.correction["locator"]
    assert original == lab.editor.history(lab.id, base)
    error(
        409,
        lab.editor.publish,
        lab.id,
        base,
        key,
        dict(lab.correction, note="conflict"),
    )
    error(409, lab.editor.revoke, lab.id, base, uuid4(), "Conflicting change")
    error(422, lab.editor.install, lab.org, lab.approve(), changed, uuid4())
    rolled = lab.editor.rollback(lab.id, changed, uuid4(), base)
    assert rolled["release_id"] not in (base, changed)
    assert lab.reader.program(lab.id) == dict(original, release_id=rolled["release_id"])
    assert updated == lab.editor.history(lab.id, changed)
    assert correct() == dict(a, replayed=True)
    assert lab.reader.program(lab.id)["editorial"] is None
    with db.admin() as conn:
        assert conn.execute("SELECT count(*) FROM portal.release").fetchone() == (3,)
        assert conn.execute("SELECT count(*) FROM portal.outbox").fetchone() == (3,)


def test_withdrawal_serializes_readers_and_invalidates_current(db):
    lab = Lab(db)
    base = lab.install()
    original = lab.reader.program(lab.id)
    pool = LocalPool(db.role_dsns["reader"], 4)
    consumer = Portal(pool, lab.keys["reader"]["token"])
    try:
        assert consumer.program(lab.id) == original
        with ThreadPoolExecutor(max_workers=4) as threads:
            with db.connect("editor") as conn, conn.transaction():
                receipt = Portal(conn, lab.keys["editor"]["token"]).revoke(
                    lab.id, base, uuid4(), "Evidence under review"
                )
                pending = threads.submit(error, 404, consumer.program, lab.id)
                with db.connect("reader") as blocked:
                    blocked.execute("SET LOCAL lock_timeout='80ms'")
                    error(
                        503,
                        Portal(blocked, lab.keys["reader"]["token"]).program,
                        lab.id,
                    )
                assert not pending.done()
            pending.result(timeout=5)
            list(
                threads.map(lambda _: error(404, consumer.program, lab.id), range(100))
            )
        assert [x["id"] for x in consumer.catalog()["items"]] == ["first-b"]
        assert lab.editor.history(lab.id, base) == original
        error(404, lab.editor.rollback, lab.id, receipt["release_id"], uuid4(), base)
        error(
            422,
            lab.editor.install,
            lab.org,
            lab.approve(),
            receipt["release_id"],
            uuid4(),
        )
        assert lab.editor.install(lab.org, lab.batch, None, lab.command)["replayed"]
        error(404, consumer.program, lab.id)
    finally:
        pool.close()


def test_no_direct_read_or_write_and_invalid_session(db):
    lab = Lab(db)
    lab.install()
    for key in ["reader", "reviewer", "editor", "importer"]:
        for sql in [
            "SELECT * FROM portal.delivery",
            "SELECT * FROM portal.plan_projection",
            "UPDATE portal.current_card SET revision=revision",
            "DELETE FROM portal.exam",
        ]:
            with (
                db.connect(key) as conn,
                pytest.raises(psycopg.errors.InsufficientPrivilege),
            ):
                conn.execute(sql)
    error(401, Portal(db.role_dsns["reader"], "expired").catalog)
    with db.connect("reader") as conn:
        conn.execute("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ")
        error(503, Portal(conn, lab.keys["reader"]["token"]).catalog)


def rebind(lab, rows):
    with ExitStack() as stack:
        roles = ["importer", "reviewer", "editor"]
        conns = [stack.enter_context(lab.db.connect(r, autocommit=True)) for r in roles]
        tokens = {r: lab.keys[r]["token"] for r in roles}
        return AcademicBinder(lab.org, *conns, tokens).bind(rows)


def test_late_admission_revision_pins_review_and_keeps_academic_identity(db):
    lab = Lab(db)
    base = lab.install()
    delayed = lab.approve()
    old = lab.bound
    rows = deepcopy(lab.rows)
    rows[0]["admission"][0]["exams"][0]["minimum"] = 42
    # The plan and exams share a document key. Only the admission changed.
    rows[0]["admission"][0]["source"] = dict(
        rows[0]["source"], sha256="2" * 64, observed_at="2026-04-04T00:00:00Z"
    )
    lab.bound = rebind(lab, rows)
    assert lab.bound[0]["observation_id"] != old[0]["observation_id"]
    for field in (
        "implementation_version_id",
        "direction_version_id",
        "program_version_id",
    ):
        assert old[0][field] == lab.bound[0][field]
    latest = lab.install(base)

    def minimum(card):
        return card["admission"][0]["exams"][0]["minimum"]

    assert minimum(lab.reader.program(lab.id)) == 42
    error(409, lab.editor.install, lab.org, delayed, latest, uuid4())
    same = lab.install(latest)
    lab.bound = old
    error(422, lab.install, same)
    assert minimum(lab.reader.program(lab.id)) == 42
    assert minimum(lab.editor.history(lab.id, base)) == 0
    assert minimum(lab.editor.history(lab.id, latest)) == 42


def rename(lab, conn):
    with lab.db.admin() as root:
        pid = root.execute(
            "select entity_id from prg.program_version where version_id=%s",
            (lab.bound[0]["program_version_id"],),
        ).fetchone()[0]
    with lab.db.connect("reviewer") as reviewer:
        decision = reviewer.execute(
            """SELECT gov.create_decision(%s,%s,'rename',%s,'Correction',
                     %s,NULL,NULL,%s)""",
            (
                lab.keys["reviewer"]["token"],
                lab.org,
                [str(pid)],
                [str(lab.bound[0]["observation_id"])],
                "rename-a",
            ),
        ).fetchone()[0]
    return conn.execute(
        """SELECT prg.rename_program(p_token=>%s,p_organization_id=>%s::uuid,
            p_program_id=>%s::uuid,p_new_name=>%s,p_decision_id=>%s::uuid,
            p_observation_id=>%s::uuid,p_idempotency_key=>%s)""",
        (
            lab.keys["editor"]["token"],
            lab.org,
            pid,
            "Renamed",
            decision,
            lab.bound[0]["observation_id"],
            "ren-a",
        ),
    ).fetchone()[0]


def test_academic_supersession_serializes_activation_and_requires_fresh_review(db):
    lab = Lab(db)
    base = lab.install()
    reviewed = lab.approve()
    with ThreadPoolExecutor(max_workers=1) as pool:
        with db.connect("editor") as conn:
            replacement = rename(lab, conn)
            pending = pool.submit(
                error, 422, lab.editor.install, lab.org, reviewed, base, uuid4()
            )
            # The superseding row is uncommitted. A release must not pass a pre-race check.
            with db.connect("editor") as other:
                other.execute("SET LOCAL lock_timeout='140ms'")
                error(
                    503,
                    Portal(other, lab.keys["editor"]["token"]).install,
                    lab.org,
                    reviewed,
                    base,
                    uuid4(),
                )
            assert not pending.done()
        pending.result(timeout=5)
    assert lab.importer.stage(lab.org, uuid4(), lab.bound)["issue"] == "academic_scope"
    error(422, lab.editor.install, lab.org, reviewed, base, uuid4())
    error(422, lab.editor.publish, lab.id, base, uuid4(), lab.correction)
    lab.rows[0]["name"] = "Renamed"
    lab.bound = rebind(lab, lab.rows)
    assert lab.bound[0]["program_version_id"] == replacement["version_id"]
    new = lab.install(base)
    assert new != base and lab.reader.program(lab.id)["name"] == "Renamed"
    assert lab.editor.history(lab.id, base)["name"] != "Renamed"


def test_continuation_does_not_mix_releases(db):
    lab = Lab(db)
    base = lab.install()
    first = lab.reader.catalog(limit=1)
    assert first["next_after"] == "first-a"
    second = lab.reader.catalog(
        limit=1, after=first["next_after"], expected_release_id=base
    )
    assert second["next_after"] is None
    assert [r["id"] for r in first["items"] + second["items"]] == ["first-a", "first-b"]
    error(422, lab.reader.catalog, after=first["next_after"])
    error(422, lab.reader.catalog, after="?", expected_release_id=base)
    lab.editor.publish(lab.id, base, uuid4(), lab.correction)
    error(409, lab.reader.catalog, after=first["next_after"], expected_release_id=base)


def test_new_joint_owner_changes_access_even_for_unmodified_published_data(db):
    first = Lab(db)
    base = first.install()
    other = Lab(db, "second")
    other.install(base)
    with db.admin() as root:
        pid = root.execute(
            "select entity_id from prg.program_version where version_id=%s",
            (first.bound[0]["program_version_id"],),
        ).fetchone()[0]
        insert_grant(
            root,
            organization_id=other.org,
            actor_id=first.keys["editor"]["actor_id"],
            permission="edit",
            module_scope="explicit:academic",
        )

    def attach(conn):
        conn.execute(
            """SELECT prg.add_program_owner(%s,%s,%s,%s,'partner',%s,%s,%s)""",
            (
                first.keys["editor"]["token"],
                first.org,
                pid,
                other.org,
                first.bound[0]["observation_id"],
                first.bound[0]["academic_decision_id"],
                "attach-partner",
            ),
        )

    # Each entry point must hold its authorization window through emission.
    for action in ("program", "history", "catalog"):
        role = "editor" if action == "history" else "reader"
        with ExitStack() as stack:
            portal = Portal(
                db.role_dsns[role], first.keys[role]["token"], read_lifetime=stack
            )
            if action == "catalog":
                assert len(portal.catalog()["items"]) == 2
            elif action == "history":
                assert portal.history(first.id, base)["id"] == first.id
            else:
                assert portal.program(first.id)["id"] == first.id
            with db.connect("editor") as conn:
                conn.execute("SET LOCAL lock_timeout='250ms'")
                with pytest.raises(psycopg.errors.LockNotAvailable):
                    attach(conn)
                conn.rollback()
    with db.connect("editor") as conn:
        attach(conn)
    error(403, first.reader.program, first.id)
    error(403, first.editor.history, first.id, base)
    error(403, first.importer.stage, first.org, uuid4(), first.bound)
    assert [r["id"] for r in first.reader.catalog()["items"]] == ["first-b"]
    with db.admin() as root:
        insert_grant(
            root,
            organization_id=other.org,
            actor_id=first.keys["reader"]["actor_id"],
            module_scope="explicit:portal",
            release_scope="unrestricted",
            data_status_scope="explicit:public",
        )
    assert first.reader.program(first.id)["id"] == first.id
    assert {r["id"] for r in first.reader.catalog()["items"]} == {
        "first-a",
        "first-b",
        "second-a",
        "second-b",
    }


def test_incremental_listing_matches_recomputation_and_historical_versions(db):
    from andromeda_db2.sandbox.integrity import verify_projections

    lab = Lab(db)
    original = lab.install()

    def compare():
        with db.admin() as root:
            verify_projections(root)
        for row in lab.reader.catalog()["items"]:
            actual = lab.reader.program(row["id"])
            actual.pop("plan")
            assert actual == row

    compare()
    assert len(lab.reader.catalog(q="ДАННЫХ")["items"]) == 2
    release = lab.editor.publish(lab.id, original, uuid4(), lab.correction)[
        "release_id"
    ]
    compare()
    revision = lab.editor.rollback(lab.id, release, uuid4(), original)["release_id"]
    compare()
    assert lab.reader.program(lab.id)["editorial"] is None
    assert (
        lab.editor.history(lab.id, release)["editorial"]["note"]
        == lab.correction["note"]
    )
    lab.editor.revoke(lab.id, revision, uuid4(), "Superseded source")
    compare()
    with db.admin() as root:
        root.execute("UPDATE portal.list_item SET body=body - 'name'")
        with pytest.raises(RuntimeError, match="projection mismatch"):
            verify_projections(root)
        root.rollback()
    with db.admin() as root:
        root.execute("DELETE FROM portal.list_facet")
        with pytest.raises(RuntimeError, match="projection mismatch"):
            verify_projections(root)
        root.rollback()
    compare()


def test_like_named_programs_bind_to_the_exact_entities(db):
    rows = [dict(sample("first", key), name="Same", campus=key) for key in ["a", "z"]]
    lab = Lab(db, rows=rows)
    base = lab.install()
    a, z = lab.bound
    for changes in (
        {"program_version_id": z["program_version_id"]},
        {"implementation_version_id": z["implementation_version_id"]},
        {k: z[k] for k in ("program_version_id", "implementation_version_id")},
    ):
        wrong = dict(a, **changes)
        assert (
            lab.importer.stage(lab.org, uuid4(), [wrong])["issue"] == "academic_scope"
        )
    renamed = dict(rows[0], university="Other university")
    with pytest.raises(QuarantinedExtract) as failed:
        rebind(lab, [renamed])
    assert failed.value.receipt["issue"] == "owner_conflict"
    assert (
        lab.importer.stage(
            lab.org, uuid4(), [dict(a, university=renamed["university"])]
        )["issue"]
        == "owner_conflict"
    )
    assert lab.reader.program(a["id"])["release_id"] == base
    assert lab.reader.program(a["id"])["program_version_id"] == a["program_version_id"]
    changed = lab.editor.revoke(
        lab.id, base, uuid4(), "Correcting the program identity"
    )["release_id"]
    with pytest.raises(QuarantinedExtract) as duplicate:
        rebind(lab, [dict(rows[0], id="second-key")])
    assert duplicate.value.status_code == 422
    assert duplicate.value.receipt["issue"] == "identity_conflict"
    assert lab.reader.program(z["id"])["release_id"] == changed
    assert [r["id"] for r in lab.reader.catalog()["items"]] == [z["id"]]


def test_empty_campaign_cannot_reset_document_history(db):
    lab = Lab(db)
    base = lab.install()
    old = lab.bound
    fresh = deepcopy(lab.rows)
    fact = fresh[0]["admission"][0]
    fact["source"] = dict(
        fact["source"], observed_at="2026-04-04T00:00:00Z", sha256="2" * 64
    )
    fact["exams"][0]["minimum"] = 75
    lab.bound = rebind(lab, fresh)
    published = lab.install(base)
    combined = deepcopy(fresh)
    combined[0]["admission"].extend(lab.rows[0]["admission"])
    with pytest.raises(QuarantinedExtract) as mixed:
        rebind(lab, combined)
    assert mixed.value.receipt["issue"] == "mixed_editions"
    conflicting = deepcopy(combined)
    conflicting[0]["admission"][1]["source"] = dict(
        conflicting[0]["admission"][1]["source"], id="other"
    )
    with pytest.raises(QuarantinedExtract) as collision:
        rebind(lab, conflicting)
    assert collision.value.receipt["issue"] == "conflicting_exams"
    lab.bound = rebind(lab, [dict(lab.rows[0], admission=[])])
    interim = lab.install(published)
    lab.bound = old
    error(422, lab.install, interim)
    assert lab.reader.program(lab.id)["admission"] == []
    assert (
        lab.editor.history(lab.id, published)["admission"][0]["exams"][0]["minimum"]
        == 75
    )


def test_rejected_batch_cannot_reserve_a_canonical_programme(db):
    lab = Lab(db)
    row = sample("first", "quarantined")
    valid = sample("first", "initially-valid")
    broken = deepcopy(row)
    broken["admission"][0]["exams"][0]["minimum"] = 123
    with pytest.raises(QuarantinedExtract) as exc:
        rebind(lab, [valid, broken])
    assert exc.value.receipt["issue"] == "invalid_exam"
    with db.admin() as root:
        assert root.execute(
            """SELECT count(*) FROM ing.idempotency_record
            WHERE scope=%s AND idempotency_key=ANY(%s)""",
            (
                "prg.create_program:" + lab.org,
                ["rc:program:" + x["program"] for x in [row, valid]],
            ),
        ).fetchone() == (0,)
    lab.bound = rebind(lab, [dict(row, name="Corrected programme")])
    lab.install()
    assert lab.reader.program(row["id"])["name"] == "Corrected programme"


def test_admission_period_must_intersect_intake_year(db):
    lab = Lab(db)
    row = dict(lab.rows[0], id="expired")
    with ExitStack() as stack:
        conns = [
            stack.enter_context(db.connect(r, autocommit=True))
            for r in ("importer", "reviewer", "editor")
        ]
        tokens = {r: lab.keys[r]["token"] for r in ("importer", "reviewer", "editor")}
        anchor = AcademicBinder(lab.org, *conns, tokens).evidence(row)
        with db.admin() as root:
            pid = root.execute(
                "select entity_id from prg.program_version where version_id=%s",
                (lab.bound[0]["program_version_id"],),
            ).fetchone()[0]
        conns[-1].execute(
            """SELECT prg.create_implementation(p_token=>%s,p_organization_id=>%s,
           p_program_id=>%s,p_admission_year=>2026,p_valid_from=>'2000-01-01'::date,p_valid_to=>'2001-01-01'::date,
           p_observation_id=>%s,p_decision_id=>%s,p_idempotency_key=>'rc:cohort:expired')""",
            (tokens["editor"], lab.org, pid, *anchor),
        )
    with pytest.raises(QuarantinedExtract) as expired:
        rebind(lab, [row])
    assert expired.value.receipt["issue"] == "academic_scope"
    assert lab.importer.stage(lab.org, uuid4(), [row])["issue"] == "academic_scope"
    with db.admin() as root:
        assert root.execute("""SELECT portal.applies(NULL,NULL,2026),
            portal.applies(NULL,'2026-01-01',2026),portal.applies('2027-01-01',NULL,2026),
            portal.applies('2026-12-31','2027-01-01',2026)""").fetchone() == (
            True,
            False,
            False,
            True,
        )


def test_typed_routes_share_only_an_explicit_parent_programme(db):
    rows = [
        dict(
            sample("first", key),
            route={
                "scope": "program",
                "program": "parent",
                "code": "01.03.02_03",
                "name": "Course",
                "study_form": "очно-заочная",
                "duration_months": months,
                "delivery_mode": "online",
            },
        )
        for key, months in [("s", 36), ("t", 30)]
    ]
    lab = Lab(db, rows=rows)
    assert lab.bound[0]["program_version_id"] == lab.bound[1]["program_version_id"]
    assert (
        lab.bound[0]["implementation_version_id"]
        != lab.bound[1]["implementation_version_id"]
    )
    lab.install()
    assert [x["route"] for x in lab.reader.catalog()["items"]] == [
        x["route"] for x in rows
    ]
    changed = deepcopy(rows)
    changed[0]["route"]["duration_months"] = 50
    with pytest.raises(QuarantinedExtract) as wrong:
        rebind(lab, changed)
    assert wrong.value.receipt["issue"] == "academic_scope"
    assert lab.importer.stage(lab.org, uuid4(), changed)["issue"] == "academic_scope"


def test_same_instant_means_one_source_version_throughout_owner(db):
    lab = Lab(db)
    original, other = deepcopy(lab.rows)
    changed = deepcopy(other)
    changed["source"] = dict(
        changed["source"], sha256="7" * 64, observed_at="2026-03-28T23:30:00Z"
    )
    with pytest.raises(QuarantinedExtract) as mixed:
        rebind(lab, [changed])
    assert mixed.value.receipt["issue"] == "ambiguous_source"
    changed["admission"][0]["source"] = changed["source"]
    with pytest.raises(QuarantinedExtract) as ambiguous:
        rebind(lab, [original, changed])
    assert ambiguous.value.receipt["issue"] == "ambiguous_source"

    # Review a competing observation before either is live. A rejected
    # observation must not reserve the owner's source key.
    lab.bound = rebind(lab, [changed])
    other_batch = lab.approve()
    lab.bound = rebind(lab, [original])
    base = lab.install()
    error(422, lab.editor.install, lab.org, other_batch, base, uuid4())
    with pytest.raises(QuarantinedExtract) as conflict:
        rebind(lab, [changed])
    assert conflict.value.receipt["issue"] == "ambiguous_source"
    assert lab.reader.program(original["id"])["source"]["sha256"] == "0" * 64
    changed["source"]["observed_at"] = "2026-04-04T00:00:00Z"
    lab.bound = rebind(lab, [changed])
    latest = lab.install(base)
    assert lab.reader.program(other["id"])["release_id"] == latest
    assert lab.editor.history(original["id"], base)["source"]["sha256"] == "0" * 64


def test_exam_conflicts_ignore_casing_spacing_and_composition(db):
    lab = Lab(db)
    first = deepcopy(lab.rows[0])
    fact = first["admission"][0]
    fact["exams"][0].update(subject="Русский язык", funding="Бюджет")
    duplicate = dict(
        fact["exams"][0],
        subject=" РУССКИИ\u0306\u00a0  язык ",
        basis="соо",
        funding="Бюджет ",
        minimum=75,
    )
    for position in ("same", "other"):
        card = deepcopy(first)
        if position == "same":
            card["admission"][0]["exams"].append(duplicate)
        else:
            card["admission"].append(
                dict(fact, source=dict(fact["source"], id="rules-2"), exams=[duplicate])
            )
        with pytest.raises(QuarantinedExtract) as exc:
            rebind(lab, [card])
        assert exc.value.receipt["issue"] == (
            "invalid_exam" if position == "same" else "conflicting_exams"
        )


def test_route_cannot_change_direction_identity(db):
    lab = Lab(db)
    row = sample("first", "new-direction")
    row["route"] = {
        "scope": "direction",
        "program": "different",
        "name": "Химия",
        "code": "04.03.01",
        "study_form": "очная",
        "duration_months": None,
        "delivery_mode": None,
    }
    with pytest.raises(QuarantinedExtract) as exc:
        rebind(lab, [row])
    assert exc.value.receipt["issue"] == "invalid_route"
    row["route"].update(scope="program", code="04.03.01_03")
    with pytest.raises(QuarantinedExtract) as unrelated:
        rebind(lab, [row])
    assert unrelated.value.receipt["issue"] == "invalid_route"
    row["route"].update(scope="direction", name=row["direction"], code=row["code"])
    lab.bound = rebind(lab, [row])
    lab.install()
    assert lab.reader.program(row["id"])["route"] == row["route"]

    # A legitimate direction cannot be grafted onto an existing card key,
    # even if it is in the same discipline and year.
    existing = dict(lab.rows[0], route=row["route"])
    with pytest.raises(QuarantinedExtract) as wrong:
        rebind(lab, [existing])
    assert wrong.value.receipt["issue"] == "academic_scope"
    assert lab.importer.stage(lab.org, uuid4(), [existing])["issue"] == "academic_scope"


def test_rejected_draft_does_not_reserve_an_observation(db):
    lab = Lab(db)
    draft = deepcopy(lab.rows[0])
    draft["source"]["url"] = "https://example.test/typo"
    lab.bound = rebind(lab, [draft])
    pending = lab.approve()
    lab.bound = rebind(lab, lab.rows)
    base = lab.install()
    assert lab.reader.program(lab.id)["source"]["url"] == lab.rows[0]["source"]["url"]
    error(409, lab.editor.install, lab.org, pending, base, uuid4())
    with pytest.raises(QuarantinedExtract) as exc:
        rebind(lab, [draft])
    assert exc.value.receipt["issue"] == "ambiguous_source"


def _published_plan(db):
    import json
    from datetime import datetime
    from hashlib import sha256

    from andromeda_db2.curriculum import BinarySource, CurriculumClient

    row = sample("first", "typed")
    original = json.dumps(
        {
            "plan": row["program"] + ":plan",
            "coverage": "parsed",
            "cohort": row["cohort"],
            "groups": [],
            "elements": [
                {
                    "locator": "p.2.1",
                    "kind": "item",
                    "scope": "mandatory",
                    "block": "B1",
                    "title": "Control",
                    "terms": [
                        {
                            "semester": 1,
                            "control_state": "observed",
                            "controls": [{"kind": "credit", "locator": "p.2.1e"}],
                            "quantities": [
                                {
                                    "measure": "credits",
                                    "unit": "ECTS",
                                    "state": "known",
                                    "value": 2,
                                }
                            ],
                        }
                    ],
                }
            ],
        }
    ).encode()
    doc = row["source"]
    doc["sha256"] = sha256(original).hexdigest()
    row.update(
        coverage="parsed",
        route={
            "scope": "program",
            "program": row["program"],
            "name": row["name"],
            "code": row["code"],
            "study_form": "очная",
            "duration_months": 48,
            "delivery_mode": None,
        },
    )
    lab = Lab(db, rows=[row])
    card = lab.bound[0]

    class Adapter:
        version = "typed-control-1"

        def parse(self, blob):
            return [
                dict(
                    json.loads(blob.payload),
                    implementation_version=card["implementation_version_id"],
                )
            ]

    source = BinarySource(
        source_key=doc["id"],
        edition="1",
        publisher=row["university"],
        origin=doc["url"],
        observed_at=datetime.fromisoformat(doc["observed_at"]),
        media_type="application/json",
        expected_sha256=doc["sha256"],
        payload=original,
    )
    with db.connect("importer", autocommit=True) as conn:
        receipt = CurriculumClient(
            conn, lab.keys["importer"]["token"], lab.org
        ).deliver("plan", source, Adapter())
    assert receipt["status"] == "accepted"
    with db.connect("editor", autocommit=True) as conn:
        published = CurriculumClient(
            conn, lab.keys["editor"]["token"], lab.org
        ).publish(1)
    assert published["status"] == "published"
    assert lab.importer.stage(lab.org, uuid4(), [card])["issue"]
    card.update(
        edition_id=receipt["editions"][0]["id"], curriculum_release=published["release"]
    )
    lab.initial = lab.install()
    return lab, source


def test_published_curriculum_belongs_to_a_typed_program_route(db):
    lab, _ = _published_plan(db)
    row = lab.rows[0]
    doc = row["source"]
    release = lab.initial
    answer = lab.reader.program(lab.id)
    assert answer == lab.editor.history(lab.id, release)
    assert answer["route"] == row["route"]
    assert answer["plan"]["elements"][0]["title"] == "Control"
    assert answer["source"]["sha256"] == doc["sha256"]
    invalid = dict(
        row, route=dict(row["route"], scope="direction", name=row["direction"])
    )
    with pytest.raises(QuarantinedExtract) as mismatch:
        rebind(lab, [invalid])
    assert mismatch.value.receipt["issue"] == "invalid_route"


@pytest.mark.parametrize("restricted", [False, True])
def test_catalog_never_silently_drops_a_plan_from_issued_pages(db, restricted):
    from dataclasses import replace
    from hashlib import sha256

    from andromeda_db2.curriculum import CurriculumClient

    lab, source = _published_plan(db)
    other = Lab(db, "before")
    prior = other.install(lab.initial)
    if restricted:
        Lab(db, "hidden")
    with db.admin() as root:
        insert_grant(
            root,
            organization_id=other.org,
            actor_id=lab.keys["reader"]["actor_id"],
            module_scope="explicit:portal",
            release_scope="unrestricted",
            data_status_scope="explicit:public",
        )
    complete = lab.reader.catalog()
    assert [r["id"] for r in complete["items"]] == ["before-a", "before-b", lab.id]
    first = lab.reader.catalog(limit=2)
    cursor = {"after": first["next_after"], "expected_release_id": prior, "limit": 2}
    assert [r["id"] for r in lab.reader.catalog(**cursor)["items"]] == [lab.id]
    unaffected = other.reader.catalog()
    original = lab.reader.program(lab.id)
    data = b"New evidence awaiting review"
    document = replace(
        source,
        source_key="evidence",
        payload=data,
        expected_sha256=sha256(data).hexdigest(),
    )
    with db.connect("importer", autocommit=True) as conn:
        intake = CurriculumClient(conn, lab.keys["importer"]["token"], lab.org)
        with ExitStack() as stack:
            portal = Portal(
                db.role_dsns["reader"], lab.keys["reader"]["token"], read_lifetime=stack
            )
            assert portal.catalog(**cursor)["release_id"] == prior
            conn.execute("SET lock_timeout='250ms'")
            with pytest.raises(psycopg.errors.LockNotAvailable):
                intake.deliver("evidence", document)
        assert intake.deliver("evidence", document)["status"] == "accepted"
    # No stale rows or partial facets may masquerade as the original release.
    for params in (cursor, {}, {"organization": "before"}, {"q": "absent"}):
        error(503, lab.reader.catalog, **params)
    error(409, lab.reader.program, lab.id)
    error(409, lab.reader.catalog, expected_release_id=uuid4())
    assert lab.editor.history(lab.id, prior) == original
    assert other.reader.catalog() == unaffected
    assert lab.reader.publication_base(prior)["release_id"] == prior
    error(409, lab.reader.publication_base, uuid4())
    with db.connect("editor", autocommit=True) as conn:
        next_plan = CurriculumClient(
            conn, lab.keys["editor"]["token"], lab.org
        ).publish(2)
    assert next_plan["status"] == "published"
    error(503, lab.reader.catalog, **cursor)
    lab.bound[0]["curriculum_release"] = next_plan["release"]
    current = lab.install(prior)
    assert lab.reader.catalog()["release_id"] == current
    assert [r["id"] for r in lab.reader.catalog()["items"]] == [
        "before-a",
        "before-b",
        lab.id,
    ]
    assert (
        lab.reader.program(lab.id)["plan"]["elements"] == original["plan"]["elements"]
    )
    assert lab.editor.history(lab.id, prior) == original
    error(409, lab.reader.catalog, **cursor)
    revoked = lab.editor.revoke(lab.id, current, uuid4(), "Plan pending review")[
        "release_id"
    ]
    assert lab.reader.catalog()["release_id"] == revoked
    assert [r["id"] for r in lab.reader.catalog()["items"]] == ["before-a", "before-b"]
    error(404, lab.reader.program, lab.id)
    assert lab.editor.history(lab.id, prior) == original


@pytest.mark.parametrize("reason", ["invalid_exam", "unknown_education_level"])
def test_first_invalid_delivery_quarantines_before_organization_registration(
    db, reason
):
    org = str(uuid4())
    keys = setup_org_roles(db, org, read=True)
    row = sample("newowner", "a")
    bad = deepcopy(row)
    if reason == "unknown_education_level":
        bad["level"] = "baccalaureate"
    else:
        bad["admission"][0]["exams"][0]["minimum"] = -1
    with ExitStack() as stack:
        roles = ["importer", "reviewer", "editor"]
        conns = [stack.enter_context(db.connect(r, autocommit=True)) for r in roles]
        binder = AcademicBinder(org, *conns, {r: keys[r]["token"] for r in roles})
        with pytest.raises(QuarantinedExtract) as first:
            binder.bind([bad])
        receipt = first.value.receipt
        assert receipt["issue"] == reason and not receipt["replayed"]
        with db.admin() as root:
            assert (
                root.execute(
                    "SELECT id FROM core.organization WHERE id=%s", (org,)
                ).fetchone()
                is None
            )
            assert root.execute(
                "SELECT organization_id::text,registered_organization_id,issue FROM portal.delivery"
            ).fetchall() == [(org, None, reason)]
            assert root.execute("SELECT count(*) FROM prv.observation").fetchone() == (
                0,
            )
        with pytest.raises(QuarantinedExtract) as again:
            binder.bind([bad])
        assert again.value.receipt == dict(receipt, replayed=True)
        bound = binder.bind([row])
        valid = Portal(conns[0], keys["importer"]["token"]).stage(org, uuid4(), bound)
        assert not valid["issue"]
        with db.admin() as root:
            assert root.execute(
                "SELECT registered_organization_id::text FROM portal.delivery WHERE id=%s",
                (valid["id"],),
            ).fetchone() == (org,)
        with pytest.raises(QuarantinedExtract) as after:
            binder.bind([bad])
        assert after.value.receipt == again.value.receipt


def test_existing_academic_conflict_rejects_all_unregistered_rows(db):
    lab = Lab(db)
    base = lab.install()
    row = sample("first", "new")
    prior = dict(lab.rows[0], name="Transient error")
    for conflict in [[row, prior], [prior, row]]:
        with pytest.raises(QuarantinedExtract) as failed:
            rebind(lab, conflict)
        assert failed.value.receipt["issue"] == "academic_scope"
        with db.admin() as root:
            assert root.execute(
                """SELECT count(*) FROM ing.idempotency_record
                WHERE scope=%s AND idempotency_key=%s""",
                ("prg.create_program:" + lab.org, "rc:program:course-new"),
            ).fetchone() == (0,)
    lab.bound = rebind(lab, [dict(row, name="Corrected title")])
    final = lab.install(base)
    assert lab.reader.program(row["id"])["name"] == "Corrected title"
    assert lab.reader.program(lab.id)["release_id"] == final


def test_programme_and_direction_cannot_share_a_parent_identifier(db):
    lab = Lab(db)
    base = lab.install()
    rows = []
    for scope in ("direction", "program"):
        row = sample("first", scope)
        rows.append(
            dict(
                row,
                route={
                    "scope": scope,
                    "program": "parent",
                    "name": row["direction"],
                    "code": row["code"],
                    "study_form": "очная",
                    "duration_months": 48,
                    "delivery_mode": None,
                },
            )
        )
    for order in [rows, rows[::-1]]:
        with pytest.raises(QuarantinedExtract) as failed:
            rebind(lab, order)
        assert failed.value.receipt["issue"] == "inconsistent_batch"
    lab.bound = rebind(lab, rows[:1])
    lab.install(base)
    with pytest.raises(QuarantinedExtract) as failed:
        rebind(lab, rows[1:])
    assert failed.value.receipt["issue"] == "academic_scope"


def test_rejected_blank_evidence_and_decision_link_to_restored_locator(db):
    lab = Lab(db)
    base = lab.install()
    changed = lab.editor.publish(lab.id, base, uuid4(), lab.correction)["release_id"]
    rolled = lab.editor.rollback(lab.id, changed, uuid4(), base)["release_id"]
    with db.admin() as root:
        assert root.execute(
            """SELECT evidence_refs[2] FROM gov.editorial_decision e
        JOIN portal.release r ON r.decision_id=e.id WHERE r.id=%s""",
            (rolled,),
        ).fetchone() == ("row 17",)
    for blank in ["\t", " \n\r ", "\u00a0", "\u200b"]:
        for key in ["locator", "note"]:
            error(
                422,
                lab.editor.publish,
                lab.id,
                rolled,
                uuid4(),
                dict(lab.correction, **{key: blank}),
            )
    for field in ("campus", "university", "name", "code", "direction", "level"):
        with pytest.raises(QuarantinedExtract) as invalid:
            rebind(lab, [dict(lab.rows[0], **{field: "\t\n"})])
        assert invalid.value.receipt["issue"] == "invalid_card"
    assert lab.reader.program(lab.id)["source"]["locator"] == "row 17"


def change_direction(lab, *, supersedes=False, period=(2026, 2027), conn=None):
    before = lab.bound[0]["direction_version_id"]
    revised = deepcopy(lab.rows)
    for row in revised:
        row["direction"] = "Revised subject"
        row["source"].update(sha256="3" * 64, observed_at="2026-03-30T00:00:00Z")
    with lab.db.admin() as root:
        direction = root.execute(
            "SELECT entity_id FROM prg.direction_version WHERE version_id=%s", (before,)
        ).fetchone()[0]
    with ExitStack() as stack:
        roles = ["importer", "reviewer", "editor"]
        conns = [stack.enter_context(lab.db.connect(r, autocommit=True)) for r in roles]
        tokens = {r: lab.keys[r]["token"] for r in roles}
        binder = AcademicBinder(lab.org, *conns, tokens)
        anchor = binder.evidence(revised[0])
        lo, hi = (date(j, 1, 1) if isinstance(j, int) else j for j in period)
        version = (
            (conn or conns[-1])
            .execute(
                """SELECT prg.add_direction_version(
                p_token=>%s,p_organization_id=>%s::uuid,p_entity_id=>%s::uuid,
                p_level_code=>'bachelor',p_official_code=>'01.03.02',p_name=>%s,
                p_valid_from=>%s::date,p_valid_to=>%s::date,
                p_supersedes_version_id=>%s::uuid,
                p_observation_id=>%s::uuid,p_decision_id=>%s::uuid,
                p_idempotency_key=>'revised-direction')""",
                (
                    tokens["editor"],
                    lab.org,
                    direction,
                    revised[0]["direction"],
                    lo,
                    hi,
                    before if supersedes else None,
                    *anchor,
                ),
            )
            .fetchone()[0]
        )
    return revised, str(version["version_id"])


@pytest.mark.parametrize("supersedes", [True, False])
def test_review_against_academic_versions_and_rebind_renamed_direction(db, supersedes):
    lab = Lab(db)
    initial = lab.install()
    reviewed = lab.approve()
    old = lab.reader.program(lab.id)
    changes, expected = change_direction(
        lab, supersedes=supersedes, period=(None, None) if supersedes else (2026, 2027)
    )
    error(422, lab.editor.install, lab.org, reviewed, initial, uuid4())
    assert lab.editor.history(lab.id, initial) == old
    with pytest.raises(QuarantinedExtract) as stale:
        rebind(lab, lab.rows)
    assert stale.value.receipt["issue"] == "academic_scope"
    fresh = deepcopy(changes[0])
    fresh.update(id="a-comes-first", program="new-course", name="A new programme")
    lab.bound = rebind(lab, [fresh, *changes])
    assert {v["direction_version_id"] for v in lab.bound} == {expected}
    lab.install(initial)
    assert lab.reader.program(lab.id)["direction"] == changes[0]["direction"]
    assert lab.editor.history(lab.id, initial) == old
    assert (
        rebind(lab, [dict(fresh, id="another", program="another")])[0][
            "direction_version_id"
        ]
        == expected
    )
    with db.admin() as root:
        assert root.execute(
            "SELECT count(*) FROM prg.direction WHERE organization_id=%s", (lab.org,)
        ).fetchone() == (1,)


def test_disjoint_academic_root_does_not_change_this_cohort(db):
    lab = Lab(db)
    initial = lab.install()
    reviewed = lab.approve()
    change_direction(lab, period=(2027, 2028))
    assert (
        rebind(lab, lab.rows)[0]["direction_version_id"]
        == lab.bound[0]["direction_version_id"]
    )
    assert (
        lab.editor.install(lab.org, reviewed, initial, uuid4())["release_id"] != initial
    )


def test_parallel_academic_root_commit_is_serialized_before_activation(db):
    lab = Lab(db)
    initial = lab.install()
    reviewed = lab.approve()
    with ThreadPoolExecutor(max_workers=1) as pool, db.connect("editor") as pending:
        change_direction(lab, conn=pending)
        task = pool.submit(lab.editor.install, lab.org, reviewed, initial, uuid4())
        try:
            task.result(timeout=0.25)
        except TimeoutError:
            pass
        pending.commit()
        error(422, task.result, timeout=10)


def test_a_cohort_with_two_temporal_slices_requires_resolution(db):
    lab = Lab(db)
    initial = lab.install()
    reviewed = lab.approve()
    old = lab.reader.program(lab.id)
    changes, _ = change_direction(lab, period=(date(2026, 6, 30), date(2026, 7, 2)))
    error(422, lab.editor.install, lab.org, reviewed, initial, uuid4())
    for proposed in (lab.rows, changes):
        with pytest.raises(QuarantinedExtract) as ambiguous:
            rebind(lab, proposed)
        assert ambiguous.value.receipt["issue"] == "academic_scope"
    assert lab.reader.program(lab.id) == lab.editor.history(lab.id, initial) == old


@pytest.mark.parametrize("fully_replaced", [True, False])
def test_undated_outline_accepts_only_unambiguous_replacement(db, fully_replaced):
    row = dict(sample("outline"), cohort=None, coverage="outline", admission=[])
    lab = Lab(db, rows=[row])
    initial = lab.install()
    old = lab.reader.program(lab.id)
    changes, expected = change_direction(
        lab, supersedes=True, period=(None, None) if fully_replaced else (2026, 2027)
    )
    with pytest.raises(QuarantinedExtract):
        rebind(lab, lab.rows)
    if fully_replaced:
        lab.bound = rebind(lab, changes)
        assert lab.bound[0]["direction_version_id"] == expected
        lab.install(initial)
        assert lab.reader.program(lab.id)["direction"] == changes[0]["direction"]
    else:
        with pytest.raises(QuarantinedExtract):
            rebind(lab, changes)
    assert lab.editor.history(lab.id, initial) == old


@pytest.mark.parametrize("field", ["subject", "funding", "basis"])
@pytest.mark.parametrize("mark", ["\u200b", "\ufeff", "\u2060"])
def test_conflicting_minima_with_invisible_formatting(db, field, mark):
    lab = Lab(db)
    row = deepcopy(lab.rows[0])
    entry = row["admission"][0]
    exam = entry["exams"][0]
    exam.update(subject="Русский язык", funding="Бюджет", minimum=60)
    other = dict(exam, minimum=75)
    other[field] = other[field][:7] + mark + other[field][7:]
    row["admission"].append(
        dict(entry, source=dict(entry["source"], id="rules-2"), exams=[other])
    )
    with pytest.raises(QuarantinedExtract) as exc:
        rebind(lab, [row])
    assert exc.value.receipt["issue"] == "conflicting_exams"


def test_future_short_designation_preserves_previous_cohort(db):
    lab = Lab(db)

    def alias(year, previous):
        with db.connect("editor") as conn:
            return conn.execute(
                """SELECT core.add_designation(%s,%s,'organization',%s,%s,'short','ru',
                make_date(%s,1,1),make_date(%s,1,1),false,false,'active',%s,%s,%s,%s)""",
                (
                    lab.keys["editor"]["token"],
                    lab.org,
                    lab.org,
                    f"Short {year}",
                    year,
                    year + 1,
                    previous,
                    lab.bound[0]["observation_id"],
                    lab.bound[0]["academic_decision_id"],
                    str(uuid4()),
                ),
            ).fetchone()[0]

    prior = alias(2026, None)
    updated = [dict(lab.rows[0], university="Short 2026")]
    lab.bound = rebind(lab, updated)
    base = lab.install()
    original = lab.reader.program(lab.id)
    alias(2027, prior)
    assert lab.editor.history(lab.id, base) == original == lab.reader.program(lab.id)
    assert (
        rebind(lab, updated)[0]["program_version_id"]
        == lab.bound[0]["program_version_id"]
    )
    lab.editor.publish(lab.id, base, uuid4(), lab.correction)
    assert lab.reader.program(lab.id)["university"] == "Short 2026"
    assert lab.editor.history(lab.id, base) == original


def test_known_direction_versions_allow_one_multi_cohort_delivery(db):
    lab = Lab(db)
    base = lab.install()
    revised, new = change_direction(lab, supersedes=True, period=(2027, 2028))
    old_card = lab.rows[0]
    new_card = dict(revised[0], id="first-2027", cohort=2027, admission=[])
    lab.bound = rebind(lab, [new_card])
    current = lab.install(base)
    before = lab.reader.catalog()["items"]
    expected = {
        row["id"]: rebind(lab, [row])[0]["direction_version_id"]
        for row in (old_card, new_card)
    }
    assert expected[new_card["id"]] == new
    assert expected[old_card["id"]] != new
    for rows in ([old_card, new_card], [new_card, old_card]):
        lab.bound = rebind(lab, rows)
        assert {v["id"]: v["direction_version_id"] for v in lab.bound} == expected
        current = lab.install(current)
        assert [(v["id"], v["direction"]) for v in lab.reader.catalog()["items"]] == [
            (v["id"], v["direction"]) for v in before
        ]


def test_new_joint_owner_requires_a_review_covering_the_partner(db):
    first = Lab(db)
    other = Lab(db, "second")
    base = other.install()
    pending = first.approve()
    with db.admin() as root:
        pid = root.execute(
            "SELECT entity_id FROM prg.program_version WHERE version_id=%s",
            (first.bound[0]["program_version_id"],),
        ).fetchone()[0]
        for permission, module in [("edit", "academic"), ("publish", "portal")]:
            insert_grant(
                root,
                organization_id=other.org,
                actor_id=first.keys["editor"]["actor_id"],
                permission=permission,
                module_scope="explicit:" + module,
                release_scope="unrestricted",
            )
        fingerprint = root.execute(
            "SELECT fingerprint FROM portal.delivery WHERE id=%s", (pending,)
        ).fetchone()[0]
    with db.connect("editor") as conn:
        conn.execute(
            "SELECT prg.add_program_owner(%s,%s,%s,%s,'partner',%s,%s,%s)",
            (
                first.keys["editor"]["token"],
                first.org,
                pid,
                other.org,
                first.bound[0]["observation_id"],
                first.bound[0]["academic_decision_id"],
                "attach-partner",
            ),
        )
    error(
        403,
        first.reviewer.review,
        first.org,
        pending,
        fingerprint,
        "Checked both versions",
    )
    with pytest.raises(PortalError) as caught:
        first.editor.install(first.org, pending, base, uuid4())
    assert caught.value.status_code in (403, 409, 422)
    assert other.reader.catalog()["release_id"] == base


def test_offer_batch_identity_quarantines_before_binding(db):
    lab = Lab(db)
    base = lab.install()
    row = sample("first", "fresh")
    twin = dict(row, id="second-key")
    for pos, group in enumerate(([row, twin], [twin, row])):
        with pytest.raises(QuarantinedExtract) as failed:
            rebind(lab, group)
        assert failed.value.receipt["issue"] == "identity_conflict"
        with pytest.raises(QuarantinedExtract) as retried:
            rebind(lab, group)
        assert retried.value.receipt == dict(failed.value.receipt, replayed=True)
        assert (
            lab.importer.stage(lab.org, uuid4(), group)["issue"] == "identity_conflict"
        )
        with db.admin() as root:
            assert root.execute(
                """SELECT count(*) FROM ing.idempotency_record
                   WHERE scope IN (%s,%s) AND idempotency_key=ANY(%s)""",
                (
                    "prg.create_program:" + lab.org,
                    "prg.create_implementation:" + lab.org,
                    [
                        "rc:program:course-fresh",
                        "rc:cohort:first-fresh",
                        "rc:cohort:second-key",
                    ],
                ),
            ).fetchone() == (0,), pos
    lab.bound = rebind(lab, [row, dict(twin, program="course-new", name="Other")])
    corrected = lab.install(base)
    assert lab.reader.program("second-key")["release_id"] == corrected


def test_offer_batch_semantic_aliases_do_not_merge_raw_values(db):
    lab = Lab(db)
    base = lab.install()
    original = dict(sample("first", "north"), campus="Северный")
    original["admission"][0]["exams"][0]["minimum"] = 60
    twin = dict(deepcopy(original), id="north2", campus="Северный ")
    twin["admission"][0]["exams"][0]["minimum"] = 75
    twin["admission"][0]["source"] = dict(
        original["source"], id="other-north", sha256="2" * 64
    )
    with pytest.raises(QuarantinedExtract) as failed:
        rebind(lab, [original, twin])
    assert failed.value.receipt["issue"] == "identity_conflict"
    # Both separate reviews may predate the first publication. Activation has
    # to decide against the current head even if both preflight checks passed.
    lab.bound = rebind(lab, [twin])
    competing = lab.approve()
    lab.bound = rebind(lab, [original])
    release = lab.install(base)
    error(422, lab.editor.install, lab.org, competing, release, uuid4())
    assert lab.reader.program(original["id"])["campus"] == "Северный"
    assert (
        lab.reader.program(original["id"])["admission"][0]["exams"][0]["minimum"] == 60
    )
    error(404, lab.reader.program, "north2")
    withdrawn = lab.editor.revoke(
        original["id"], release, uuid4(), "Conflicting title"
    )["release_id"]
    error(422, lab.editor.install, lab.org, competing, withdrawn, uuid4())
    for label in (
        "Северный",
        " Северный",
        "СЕВЕРНЫЙ\u00a0",
        "Се\ufe0fверный",
        "Северныи\u0306",
        "\tСеверный\r\n",
    ):
        with pytest.raises(QuarantinedExtract) as collision:
            rebind(lab, [dict(original, id="north3", campus=label)])
        assert collision.value.receipt["issue"] == "identity_conflict"
    error(404, lab.reader.program, original["id"])
    assert lab.editor.history(original["id"], release)["campus"] == "Северный"
    # Genuine distinct campus and year, with the original attributed text intact.
    southern = dict(original, id="south", campus=" Южный ")
    later = dict(original, id="later", cohort=2027, admission=[])
    lab.bound = rebind(lab, [southern, later])
    lab.install(withdrawn)
    assert lab.reader.program("south")["campus"] == " Южный "
    assert lab.reader.program("later")["cohort"] == 2027


def test_offer_batch_all_default_ignorables(db):
    # Unicode 16.0 DerivedCoreProperties: Default_Ignorable_Code_Point.
    ranges = [
        (0xAD, 0xAD),
        (0x34F, 0x34F),
        (0x61C, 0x61C),
        (0x115F, 0x1160),
        (0x17B4, 0x17B5),
        (0x180B, 0x180F),
        (0x200B, 0x200F),
        (0x202A, 0x202E),
        (0x2060, 0x206F),
        (0x3164, 0x3164),
        (0xFE00, 0xFE0F),
        (0xFEFF, 0xFEFF),
        (0xFFA0, 0xFFA0),
        (0xFFF0, 0xFFF8),
        (0x1BCA0, 0x1BCA3),
        (0x1D173, 0x1D17A),
        (0xE0000, 0xE0FFF),
    ]
    points = [p for lo, hi in ranges for p in range(lo, hi + 1)]
    with db.admin() as root:
        assert root.execute(
            """SELECT count(*), count(*) FILTER(WHERE
                portal.label_key('Русски'||chr(cp)||'й язык')='русский язык'
                AND NOT portal.with_text(chr(cp),320))
               FROM unnest(%s::integer[]) AS n(cp)""",
            (points,),
        ).fetchone() == (4174, 4174)
    lab = Lab(db)
    for mark in ("\ufe0f", "\U000e0100", "\u180f", "\U0001d173"):
        row = deepcopy(lab.rows[0])
        entry = row["admission"][0]
        exam = entry["exams"][0]
        exam.update(subject="Русский язык", minimum=60)
        other = dict(exam, subject="Русский" + mark + " язык", minimum=75)
        row["admission"].append(
            dict(entry, source=dict(entry["source"], id="rules-2"), exams=[other])
        )
        with pytest.raises(QuarantinedExtract) as exc:
            rebind(lab, [row])
        assert exc.value.receipt["issue"] == "conflicting_exams"


def test_offer_batch_upgrade_refuses_ambiguous_live_rows_and_pending_reviews(
    template_cluster,
):
    from conftest import _make_test_database
    from test_remediation_migration_upgrade import _upgrade

    cluster = template_cluster["cluster"]
    name = "andromeda_db2_test_upgrade_" + uuid4().hex[:8]
    cluster.bootstrap(name)
    db = _make_test_database(template_cluster, name)
    with db.admin() as root:
        assert root.execute("SELECT current_database()").fetchone() == (name,)
    _upgrade(db.migrator_dsn, name, "0027_review")
    first = dict(sample("first", "north"), campus="Северный")
    twin = dict(first, id="second", campus=" Северный")
    keep = sample("first", "east")
    lab = Lab(db, rows=[first, twin, keep])
    old = lab.install()
    original = lab.reader.program("second")
    retained = lab.reader.program(keep["id"])
    rejected = lab.importer.stage(lab.org, uuid4(), {"not": "an array"})
    assert rejected["issue"]
    # Reviewed but still pending when the migration runs.
    contest = sample("first", "pending")
    rules = contest["admission"][0]
    rules["exams"][0].update(subject="Русский язык", minimum=60)
    contest["admission"].append(
        dict(
            rules,
            source=dict(rules["source"], id="rules-2"),
            exams=[dict(rules["exams"][0], subject="Русский\ufe0f язык", minimum=75)],
        )
    )
    lab.bound = rebind(lab, [contest])
    pending = lab.approve()
    # A previous release that violates the new key rule must not be certified.
    with pytest.raises(AssertionError, match="identity_conflict"):
        _upgrade(db.migrator_dsn, name, "0028_offer_identity")
    with db.admin() as root:
        assert root.execute(
            "SELECT version_num FROM db2_meta.alembic_version_db2"
        ).fetchone() == ("0027_review",)
        assert root.execute(
            "SELECT to_regprocedure('portal.require_offer_keys(uuid,jsonb)')"
        ).fetchone() == (None,)
    assert lab.reader.program("second") == original
    # Both withdrawals are issued before the reason field exists (0027).
    after = lab.editor._activate("revoke", old, uuid4(), card="second")["release_id"]
    # With one conflicting tombstone still in use, the other ID cannot be
    # treated as a legitimate continuation of that offer.
    with pytest.raises(AssertionError, match="identity_conflict"):
        _upgrade(db.migrator_dsn, name, "0028_offer_identity")
    after = lab.editor._activate("revoke", after, uuid4(), card=first["id"])[
        "release_id"
    ]
    current = lab.reader.program(keep["id"])
    for _ in range(2):
        _upgrade(db.migrator_dsn, name, "0028_offer_identity")
    assert lab.reader.program(keep["id"]) == current
    assert lab.editor.history(keep["id"], old) == retained
    assert lab.editor.history("second", old) == original
    for key in ["second", first["id"]]:
        error(404, lab.reader.program, key)
    # No previously approved invalid admissions may be activated.
    error(422, lab.editor.install, lab.org, pending, after, uuid4())
    error(404, lab.reader.program, contest["id"])
    assert lab.reader.catalog()["release_id"] == after
    with db.admin() as root:
        assert root.execute("SELECT count(*) FROM portal.release").fetchone() == (3,)
        assert root.execute(
            "SELECT version_num FROM db2_meta.alembic_version_db2"
        ).fetchone() == ("0028_offer_identity",)
        # No new function is callable outside its privileged wrapper.
        assert root.execute("""
            SELECT count(*) FROM pg_proc p CROSS JOIN
            (VALUES('andromeda_db2_reader'),('andromeda_db2_importer'),
                   ('andromeda_db2_editor'),('andromeda_db2_reviewer')) roles(name)
            WHERE p.pronamespace='portal'::regnamespace
              AND p.proname IN ('require_offer_keys','require_install_keys','require_batch_fields','require_batch')
              AND has_function_privilege(roles.name,p.oid,'EXECUTE')
        """).fetchone() == (0,)


def test_offer_batch_authorized_resupply_retains_each_source_spelling(db):
    first = dict(sample("first", "spacing"), campus="Верхний Город ")
    lab = Lab(db, rows=[first])
    old = lab.install()
    original = lab.reader.program(lab.id)
    assert original["admission"][0]["exams"][0]["minimum"] == 0
    latest = deepcopy(first)
    latest["source"].update(sha256="7" * 64, observed_at="2026-04-04T00:00:00Z")
    latest["admission"][0]["exams"][0]["minimum"] = 65
    latest["campus"] = "Верхний Город"
    with pytest.raises(QuarantinedExtract) as moved:
        rebind(lab, [dict(latest, campus="Нижний Город")])
    assert moved.value.receipt["issue"] == "identity_conflict"
    lab.bound = rebind(lab, [latest])
    new = lab.install(old)
    current = lab.reader.program(lab.id)
    assert current["campus"] == latest["campus"]
    assert current["admission"][0]["exams"][0]["minimum"] == 65
    assert current["release_id"] == new
    assert lab.editor.history(lab.id, old) == original
    assert original["campus"] == first["campus"]
    with pytest.raises(QuarantinedExtract) as rival:
        rebind(lab, [dict(latest, id="fresh-spacing")])
    assert rival.value.receipt["issue"] == "identity_conflict"
    # An equivalent spelling is not evidence that a withdrawn source was corrected.
    withdrawn = lab.editor.revoke(lab.id, new, uuid4(), "Reconciliation in progress")[
        "release_id"
    ]
    lab.bound = rebind(lab, [dict(latest, campus="ВЕРХНИЙ\u00a0ГОРОД")])
    error(422, lab.install, withdrawn)
    error(404, lab.reader.program, lab.id)
    assert lab.editor.history(lab.id, new) == current
