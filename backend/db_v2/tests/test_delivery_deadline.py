"""Delivery boundaries on a disposable cluster, with synthetic sessions and results."""

from datetime import UTC, datetime, time, timedelta

import psycopg
import pytest
from helpers import LOGIN_ROLES
from test_compat import _request
from test_compat import profile_db as profile_db  # noqa: PLC0414

from andromeda_db2.compat import ResultStore, revoke_result

DEADLINE = "SELECT portal.delivery_deadline(%s)"
RESOLVE = "SELECT payload, expires_at FROM compat.resolve_for_delivery(%s)"


def issue(db, role="reader", *, lifetime="1 hour", revoked=False, stale=False):
    with db.admin() as root:
        actor = db.create_actor(
            root, "deadline fixture", "user" if role == "reader" else role
        )
        epoch = root.execute("SELECT gov.ensure_global_epoch()").fetchone()[0]
        token, _ = db.issue_session(
            root,
            role,
            actor,
            [role],
            authorization_version=epoch - 1 if stale else epoch,
            expires_in=lifetime,
            revoked=revoked,
        )
        expires = root.execute(
            "SELECT expires_at FROM gov.server_session WHERE actor_id=%s", (actor,)
        ).fetchone()[0]
    return actor, token, expires


def test_delivery_function_privileges(db):
    with db.admin() as root:
        for signature, allowed in (
            ("portal.delivery_deadline(text)", {"reader", "editor"}),
            ("compat.resolve_for_delivery(text)", {"reader"}),
        ):
            oid, definer = root.execute(
                "SELECT oid, prosecdef FROM pg_proc WHERE oid=%s::regprocedure",
                (signature,),
            ).fetchone()
            assert definer
            for role, login in LOGIN_ROLES.items():
                assert root.execute(
                    "SELECT has_function_privilege(%s,%s::oid,'EXECUTE')",
                    (login, oid),
                ).fetchone()[0] == (role in allowed)


@pytest.mark.parametrize(
    "role,lifetime", [("reader", "5 minutes"), ("editor", "3 days")]
)
def test_session_expiration_capped_at_utc_midnight(db, role, lifetime):
    _, token, expires = issue(db, role, lifetime=lifetime)
    with db.connect(role) as conn:
        conn.execute("SET LOCAL TIME ZONE 'Asia/Kathmandu'")
        start, deadline = conn.execute(
            "SELECT transaction_timestamp(), portal.delivery_deadline(%s)",
            (token,),
        ).fetchone()
    midnight = datetime.combine(
        start.astimezone(UTC).date() + timedelta(days=1), time.min, UTC
    )
    assert deadline == min(expires, midnight)


def test_session_rejects_repeatable_read(db):
    _, token, _ = issue(db)
    with db.connect("reader") as reader:
        reader.execute("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ")
        with pytest.raises(psycopg.errors.ActiveSqlTransaction):
            reader.execute(DEADLINE, (token,))


def test_session_bound_to_principal_actor_and_epoch(db):
    actor, token, _ = issue(db)
    _, revoked, _ = issue(db, revoked=True)
    _, stale, _ = issue(db, stale=True)
    with db.connect("editor") as editor, pytest.raises(psycopg.Error) as denied:
        editor.execute(DEADLINE, (token,))
    assert denied.value.sqlstate in ("28000", "42501")
    with db.connect("reader", autocommit=True) as reader:
        for bad in (None, "", revoked, stale):
            with pytest.raises(psycopg.Error) as denied:
                reader.execute(DEADLINE, (bad,))
            assert denied.value.sqlstate in ("28000", "42501")
        with db.admin() as root:
            root.execute("UPDATE gov.actor SET status='blocked' WHERE id=%s", (actor,))
        with pytest.raises(psycopg.Error) as denied:
            reader.execute(DEADLINE, (token,))
        assert denied.value.sqlstate in ("28000", "42501")


def test_session_expires_inside_transaction(db):
    with db.connect("reader") as reader:
        reader.execute("SELECT transaction_timestamp()")
        _, token, expires = issue(db, lifetime="2 seconds")
        assert reader.execute(DEADLINE, (token,)).fetchone()[0] <= expires
        reader.execute(
            "SELECT pg_sleep(greatest(0,extract(epoch FROM %s - clock_timestamp())) + 0.02)",
            (expires,),
        )
        with pytest.raises(psycopg.Error) as denied:
            reader.execute(DEADLINE, (token,))
        assert denied.value.sqlstate in ("28000", "42501")


@pytest.mark.parametrize(
    "change",
    [
        "UPDATE gov.actor SET status='blocked' WHERE id=%s",
        "UPDATE gov.server_session SET revoked_at=clock_timestamp() WHERE actor_id=%s",
    ],
    ids=["actor", "session"],
)
def test_session_and_actor_pinned_until_reader_finishes(db, change):
    actor, token, _ = issue(db)
    with db.admin(autocommit=True) as writer:
        writer.execute("SET lock_timeout='250ms'")
        with db.connect("reader") as reader:
            assert reader.execute(DEADLINE, (token,)).fetchone()[0]
            with pytest.raises(psycopg.errors.LockNotAvailable):
                writer.execute(change, (actor,))
        assert writer.execute(change, (actor,)).rowcount == 1
    with db.connect("reader") as reader, pytest.raises(psycopg.Error) as denied:
        reader.execute(DEADLINE, (token,))
    assert denied.value.sqlstate in ("28000", "42501")


def test_result_deadline_and_one_audit_event_per_resolution(profile_db):
    db = profile_db
    request = _request()
    key = request["token_sha256"]
    assert ResultStore(db.role_dsns["reader"]).save(**request) == "created"
    expired = _request("expired")["token_sha256"]
    with db.admin() as root:
        # Insert a valid historical row with the original policy and duration.
        root.execute(
            """INSERT INTO compat.result
               (token_sha256,release_key,policy_version,algorithm_version,schema_version,
                retention_seconds,saved_at,expires_at,payload,payload_sha256)
               SELECT %s,release_key,policy_version,algorithm_version,schema_version,
                      retention_seconds,saved_at-interval '2 hours',expires_at-interval '2 hours',
                      payload,payload_sha256 FROM compat.result WHERE token_sha256=%s""",
            (expired, key),
        )
        expires = root.execute(
            "SELECT expires_at FROM compat.result WHERE token_sha256=%s", (key,)
        ).fetchone()[0]
    with db.connect("reader") as reader:
        assert reader.execute(RESOLVE, (key,)).fetchall() == [
            (request["payload"], expires)
        ]
        for invalid in (expired, _request("missing")["token_sha256"]):
            assert reader.execute(RESOLVE, (invalid,)).fetchall() == [(None, None)]
    assert revoke_result(db.role_dsns["editor"], token_sha256=key)
    with db.connect("reader") as reader:
        assert reader.execute(RESOLVE, (key,)).fetchall() == [(None, None)]
    with db.admin() as root:
        assert dict(
            root.execute(
                """SELECT token_sha256, array_agg(action ORDER BY action)
               FROM compat.result_event LEFT JOIN compat.result USING(result_id)
               GROUP BY token_sha256"""
            ).fetchall()
        ) == {
            key: ["access_denied", "created", "resolved", "revoked"],
            expired: ["access_denied", "created"],
            None: ["access_denied"],
        }
