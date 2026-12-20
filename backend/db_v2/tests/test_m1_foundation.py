"""M1 foundation tests: deployment guard, temporal/provenance/auth primitives on PG 16.12."""
from __future__ import annotations

import os
import secrets
import uuid
from datetime import UTC, date, datetime, timedelta

import psycopg
import pytest
from helpers import run_migrations

from andromeda_db2.config import ROLE_OWNER, UnsafeMigrationTarget, target_from_env
from andromeda_db2.models import Base


def descriptor(desc: str) -> tuple[str, str | None]:
    if desc.startswith("explicit:"):
        return "explicit", desc.split(":", 1)[1]
    return desc, None


def insert_grant(
    admin: psycopg.Connection,
    *,
    organization_id: str,
    actor_id: str,
    permission: str = "read",
    operation: str | None = None,
    organization_scope: str | None = None,
    module_scope: str = "explicit:academic",
    object_scope: str = "unrestricted",
    operation_scope: str | None = None,
    release_scope: str = "not_applicable",
    data_status_scope: str = "unrestricted",
    valid_from: date | None = None,
    valid_to: date | None = None,
    valid_from_open: bool = False,
    valid_to_open: bool = True,
    status: str = "active",
    decision_id: str | None = None,
    granted_by: str | None = None,
    role_code: str | None = None,
) -> str:
    operation = operation or permission
    organization_scope = organization_scope or f"explicit:{organization_id}"
    operation_scope = operation_scope or f"explicit:{operation}"
    if decision_id is None:
        row = admin.execute(
            "INSERT INTO gov.editorial_decision(organization_id, decision_kind, actor_id, rationale) "
            "VALUES (%s,'accept',%s,'trusted test bootstrap grant') RETURNING id",
            (organization_id, actor_id),
        ).fetchone()
        decision_id = str(row[0])
    if granted_by is None:
        granted_by = actor_id
    if valid_from is None:
        valid_from = datetime.now(UTC).date() - timedelta(days=1)
    dims = [
        descriptor(organization_scope),
        descriptor(module_scope),
        descriptor(object_scope),
        descriptor(operation_scope),
        descriptor(release_scope),
        descriptor(data_status_scope),
    ]
    values = [
        actor_id, role_code, permission,
        dims[0][0], dims[0][1], dims[1][0], dims[1][1], dims[2][0], dims[2][1],
        dims[3][0], dims[3][1], dims[4][0], dims[4][1], dims[5][0], dims[5][1],
        valid_from, valid_to, valid_from_open, valid_to_open, status,
        granted_by, decision_id,
    ]
    placeholders = ",".join(["%s"] * len(values))
    row = admin.execute(
        f"""INSERT INTO gov.permission_grant(
            actor_id, role_code, permission_code,
            organization_scope_kind, organization_scope_value,
            module_scope_kind, module_scope_value,
            object_scope_kind, object_scope_value,
            operation_scope_kind, operation_scope_value,
            release_scope_kind, release_scope_value,
            data_status_scope_kind, data_status_scope_value,
            valid_from, valid_to, valid_from_open, valid_to_open, status,
            granted_by, decision_id)
        VALUES ({placeholders}) RETURNING id""",
        values,
    ).fetchone()
    return str(row[0])


def setup_security_actor(db, *, permissions=("read",), login_role="reader", roles=None, org="org"):
    org_id = str(uuid.uuid4()) if org == "org" else org
    token_key = secrets.token_hex(4)
    actor_id = None
    with db.admin() as admin:
        actor_id = db.create_actor(admin, f"actor-{token_key}", "editor")
        admin.commit()
    for perm in permissions:
        module = "ingestion" if perm in ("ingest", "edit") else ("access" if perm == "administer" else "academic")
        with db.admin() as admin:
            insert_grant(
                admin,
                organization_id=org_id,
                actor_id=actor_id,
                permission=perm,
                module_scope=f"explicit:{module}",
                data_status_scope="unrestricted",
            )
            admin.commit()
    roles = roles if roles is not None else [login_role]
    with db.admin() as admin:
        epoch = admin.execute("SELECT gov.current_epoch(%s::uuid)", (org_id,)).fetchone()[0]
        token, _ = db.issue_session(
            admin, login_role, actor_id, roles, authorization_version=int(epoch), organization_id=org_id
        )
        admin.commit()
    return {"org_id": org_id, "actor_id": actor_id, "token": token, "login_role": login_role}


def denial(fn):
    with pytest.raises(psycopg.Error) as exc:
        fn()
    return exc.value


def test_schema_models_and_security_posture(db):
    with db.connect() as conn:
        revision = conn.execute("SELECT version_num FROM db2_meta.alembic_version_db2").fetchone()[0]
        assert revision >= "0001_foundation"
        schemas = {r[0] for r in conn.execute(
            "SELECT schema_name FROM information_schema.schemata WHERE schema_name IN ('gov','ing','idn','prv')"
        ).fetchall()}
        assert schemas == {"gov", "ing", "idn", "prv"}
        db_tables = {
            (r[0], r[1]) for r in conn.execute(
                "SELECT table_schema, table_name FROM information_schema.tables "
                "WHERE table_schema NOT IN ('pg_catalog','information_schema') "
                "AND table_schema <> 'db2_meta' AND table_type='BASE TABLE'"
            ).fetchall()
        }
        model_tables = {(t.schema, t.name) for t in Base.metadata.tables.values()}
        assert model_tables
        assert model_tables <= db_tables
        owners = conn.execute(
            "SELECT DISTINCT tableowner FROM pg_tables WHERE schemaname NOT IN ('pg_catalog','information_schema','db2_meta')"
        ).fetchall()
        assert owners == [(ROLE_OWNER,)]
        # Every SECURITY DEFINER function has a trusted, explicit search_path and is not executable by PUBLIC.
        bad_paths = conn.execute(
            """
            SELECT p.proname FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
            WHERE n.nspname NOT IN ('pg_catalog','information_schema') AND n.nspname <> 'db2_meta' AND p.prosecdef
              AND NOT EXISTS (SELECT 1 FROM unnest(p.proconfig) c WHERE c LIKE 'search_path=pg_catalog%')
            """
        ).fetchall()
        assert bad_paths == []
        public_exec = conn.execute(
            """
            SELECT p.proname FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
            WHERE n.nspname NOT IN ('pg_catalog','information_schema') AND n.nspname <> 'db2_meta' AND p.prosecdef
              AND has_function_privilege('public', p.oid, 'EXECUTE')
            """
        ).fetchall()
        assert public_exec == []
        # RLS enabled on every base table; application roles have no direct table privileges.
        no_rls = conn.execute(
            """
            SELECT c.relname FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
            WHERE n.nspname NOT IN ('pg_catalog','information_schema') AND n.nspname <> 'db2_meta'
              AND c.relkind='r' AND NOT c.relrowsecurity
            """
        ).fetchall()
        assert no_rls == []
        for role in (
            "andromeda_db2_importer", "andromeda_db2_editor", "andromeda_db2_reviewer",
            "andromeda_db2_reader", "andromeda_db2_service",
        ):
            leaked = conn.execute(
                """
                SELECT c.relname FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
                WHERE n.nspname NOT IN ('pg_catalog','information_schema') AND n.nspname <> 'db2_meta'
                  AND c.relkind='r'
                  AND (has_table_privilege(%s, c.oid, 'SELECT') OR has_table_privilege(%s, c.oid, 'INSERT')
                       OR has_table_privilege(%s, c.oid, 'UPDATE') OR has_table_privilege(%s, c.oid, 'DELETE'))
                """,
                (role, role, role, role),
            ).fetchall()
            assert leaked == []
    # Direct SQL from application login roles must fail before RLS even applies.
    reader_dsn = db.role_dsns["reader"]
    with psycopg.connect(reader_dsn) as conn:
        for statement in (
            "SELECT count(*) FROM gov.actor",
            "SELECT count(*) FROM prv.observation",
            "INSERT INTO prv.source(source_key,name,source_type,authority_level) VALUES ('x','x','other','unknown')",
            "UPDATE prv.source SET name='x'",
            "DELETE FROM prv.source",
        ):
            err = denial(lambda s=statement: conn.execute(s))
            assert err.sqlstate == "42501"
            conn.rollback()
        # Internal helpers are not granted to application roles.
        err = denial(lambda: conn.execute("SELECT * FROM gov._resolve_session('x')"))
        assert err.sqlstate == "42501"
        conn.rollback()
        err = denial(lambda: conn.execute("SELECT ing.idempotent_lookup('a','b','" + "0" * 64 + "')"))
        assert err.sqlstate == "42501"
        conn.rollback()


def test_migration_repeat_and_guard(db, template_cluster):
    ok = run_migrations(db.migrator_dsn, db.database, "test")
    assert ok.returncode == 0, ok.stderr
    cluster = template_cluster["cluster"]
    admin_postgres = cluster.admin_dsn("postgres")
    unmarked = f"andromeda_db2_test_unmarked_{secrets.token_hex(3)}"
    with psycopg.connect(admin_postgres, autocommit=True) as admin:
        admin.execute(f'DROP DATABASE IF EXISTS "{unmarked}" WITH (FORCE)')
        admin.execute(f'CREATE DATABASE "{unmarked}" OWNER "{ROLE_OWNER}"')
        admin.execute(f'GRANT CONNECT ON DATABASE "{unmarked}" TO andromeda_db2_migrator')
    try:
        url = psycopg.conninfo.make_conninfo(
            host="127.0.0.1", port=str(cluster.port), user="andromeda_db2_migrator",
            password=template_cluster["migrator_password"], dbname=unmarked,
        )
        url = url.replace("user=", "postgresql+psycopg://x:x@127.0.0.1:" + str(cluster.port) + "/" + unmarked + "?user=")
        # Use a proper SQLAlchemy URL.
        from sqlalchemy.engine import URL
        url = URL.create(
            "postgresql+psycopg", username="andromeda_db2_migrator",
            password=template_cluster["migrator_password"], host="127.0.0.1",
            port=cluster.port, database=unmarked,
        ).render_as_string(hide_password=False)
        failed = run_migrations(url, unmarked, "test")
        assert failed.returncode != 0
        assert "unsafe_migration_target" in failed.stderr
    finally:
        with psycopg.connect(admin_postgres, autocommit=True) as admin:
            admin.execute(f'DROP DATABASE IF EXISTS "{unmarked}" WITH (FORCE)')
    # Environment/expected database mismatch and non-loopback refusal.
    env = os.environ.copy()
    saved = {k: env.get(k) for k in ("ANDROMEDA_DB2_ENVIRONMENT", "ANDROMEDA_DB2_EXPECTED_DATABASE", "ANDROMEDA_DB2_URL")}
    try:
        os.environ["ANDROMEDA_DB2_ENVIRONMENT"] = "production"
        os.environ["ANDROMEDA_DB2_EXPECTED_DATABASE"] = db.database
        os.environ["ANDROMEDA_DB2_URL"] = db.migrator_dsn
        with pytest.raises(UnsafeMigrationTarget):
            target_from_env()
        os.environ["ANDROMEDA_DB2_ENVIRONMENT"] = "test"
        os.environ["ANDROMEDA_DB2_EXPECTED_DATABASE"] = "andromeda_db2_test_other"
        with pytest.raises(UnsafeMigrationTarget):
            target_from_env()
        os.environ["ANDROMEDA_DB2_EXPECTED_DATABASE"] = db.database
        os.environ["ANDROMEDA_DB2_URL"] = "postgresql+psycopg://u:p@10.255.255.1:5432/" + db.database
        with pytest.raises(UnsafeMigrationTarget):
            target_from_env()
    finally:
        for k, v in saved.items():
            if v is None:
                os.environ.pop(k, None)
            else:
                os.environ[k] = v


def test_access_matrix_revoke_emit_and_security_definer(db):
    sec = setup_security_actor(db, permissions=("read", "administer"), login_role="reader")
    org = sec["org_id"]
    token = sec["token"]
    other_org = str(uuid.uuid4())
    with db.admin() as admin:
        admin.commit()
    with db.connect("reader") as conn:
        # Server session must be bound to session_user, token and current epoch.
        assert conn.execute("SELECT gov.access_decision(%s,'read',%s::uuid,'academic','program','global','not_applicable','canonical')",
                            (token, org)).fetchone()[0] == "allowed"
        assert conn.execute("SELECT gov.access_decision(%s,'read',%s::uuid,'academic','program','global','not_applicable','canonical')",
                            (token, other_org)).fetchone()[0] == "scope_denied"
        assert conn.execute("SELECT gov.access_decision(%s,'edit',%s::uuid,'academic','program','global','not_applicable','canonical')",
                            (token, org)).fetchone()[0] == "permission_denied"
        assert conn.execute("SELECT gov.access_decision('not-a-token','read',%s::uuid,'academic','program','global','not_applicable','canonical')",
                            (org,)).fetchone()[0] == "invalid_server_identity"
        assert conn.execute("SELECT gov.access_decision(%s,'read',%s::uuid,'unknown','program','global','not_applicable','canonical')",
                            (token, org)).fetchone()[0] == "missing_context_or_unknown_scope"
        # Request unknown/omitted scope denies even for unrestricted grant.
        assert conn.execute("SELECT gov.access_allowed(%s,'read',%s::uuid,'academic','program','global','not_applicable','omitted')",
                            (token, org)).fetchone()[0] is False

    # Actor mismatch: token issued to another login role cannot be used from this session.
    with db.connect("importer") as conn:
        assert conn.execute("SELECT gov.access_decision(%s,'read',%s::uuid,'academic','program','global','not_applicable','canonical')",
                            (token, org)).fetchone()[0] == "invalid_server_identity"

    # Expired, future, unknown-period, revoked grants deny fail-closed.
    with db.admin() as admin:
        expired_actor = db.create_actor(admin, "expired")
        future_actor = db.create_actor(admin, "future")
        unknown_actor = db.create_actor(admin, "unknown")
        revoked_actor = db.create_actor(admin, "revoked")
        admin.commit()
    # Leave a full day of margin if the assertions cross midnight UTC.
    today = datetime.now(UTC).date()
    cases = [
        (expired_actor, {"valid_from": today - timedelta(days=5), "valid_to": today - timedelta(days=1), "valid_to_open": False}, "grant_expired"),
        (future_actor, {"valid_from": today + timedelta(days=2), "valid_to": None, "valid_to_open": True}, "grant_not_yet_valid"),
        (unknown_actor, {"valid_from": None, "valid_to": None, "valid_from_open": False, "valid_to_open": False}, "grant_period_unknown"),
    ]
    for actor_id, kwargs, expected in cases:
        with db.admin() as admin:
            insert_grant(admin, organization_id=org, actor_id=actor_id, permission="read", **kwargs)
            admin.commit()
            epoch = admin.execute("SELECT gov.current_epoch(%s::uuid)", (org,)).fetchone()[0]
            tok, _ = db.issue_session(admin, "reader", actor_id, ["reader"], authorization_version=int(epoch), organization_id=org)
            admin.commit()
        # Bump epoch again so a fresh token carries current epoch after all earlier grants.
        with db.admin() as admin:
            epoch = admin.execute("SELECT gov.current_epoch(%s::uuid)", (org,)).fetchone()[0]
        # Reissue current session using actor but old actor grants only: current epoch is global for org.
        with db.admin() as admin:
            # Issue token after all grant persists; helper uses current epoch.
            tok, _ = db.issue_session(admin, "reader", actor_id, ["reader"], authorization_version=int(epoch), organization_id=org)
            admin.commit()
        with db.connect("reader") as conn:
            assert conn.execute("SELECT gov.access_decision(%s,'read',%s::uuid,'academic','program','global','not_applicable','canonical')",
                                (tok, org)).fetchone()[0] == expected

    with db.admin() as admin:
        revoked_grant = insert_grant(admin, organization_id=org, actor_id=revoked_actor, permission="read")
        admin.commit()
        epoch = admin.execute("SELECT gov.current_epoch(%s::uuid)", (org,)).fetchone()[0]
        tok, _ = db.issue_session(admin, "reader", revoked_actor, ["reader"], authorization_version=int(epoch), organization_id=org)
        admin.commit()
    with db.connect("reader") as conn:
        lease = conn.execute("SELECT gov.capture_lease(%s,%s::uuid)", (tok, org)).fetchone()[0]
        assert conn.execute("SELECT gov.emit_gate(%s,%s,'read',%s::uuid,'academic','program','global','not_applicable','canonical')",
                            (tok, lease, org)).fetchone()[0] is True
    # Revoke via service/admin path using direct SQL trigger semantics + new epoch.
    with db.admin() as admin:
        admin.execute("UPDATE gov.permission_grant SET status='revoked', revoked_at=clock_timestamp(), revoked_by=granted_by, revoke_reason='test revoke' WHERE id=%s", (revoked_grant,))
        admin.commit()
        new_epoch = admin.execute("SELECT gov.current_epoch(%s::uuid)", (org,)).fetchone()[0]
        assert new_epoch > epoch
        tok2, _ = db.issue_session(admin, "reader", revoked_actor, ["reader"], authorization_version=int(new_epoch), organization_id=org)
        admin.commit()
    with db.connect("reader") as conn:
        # Old token is stale by epoch; even new token is denied because grant revoked.
        assert conn.execute("SELECT gov.access_decision(%s,'read',%s::uuid,'academic','program','global','not_applicable','canonical')",
                            (tok, org)).fetchone()[0] == "authorization_version_mismatch"
        assert conn.execute("SELECT gov.access_decision(%s,'read',%s::uuid,'academic','program','global','not_applicable','canonical')",
                            (tok2, org)).fetchone()[0] == "grant_revoked"
        with pytest.raises(psycopg.Error) as exc:
            conn.execute("SELECT gov.emit_gate(%s,%s,'read',%s::uuid,'academic','program','global','not_applicable','canonical')",
                         (tok2, new_epoch, org))
        assert "emit_denied" in exc.value.diag.message_primary
        conn.rollback()

    # Repeatable-read snapshot cannot pass emit gate; fresh READ COMMITTED can.
    with db.connect("reader", autocommit=True) as rr_conn:
        rr_conn.execute("SET SESSION CHARACTERISTICS AS TRANSACTION ISOLATION LEVEL REPEATABLE READ")
        rr_conn.autocommit = False
        with pytest.raises(psycopg.Error) as exc:
            rr_conn.execute("SELECT gov.emit_gate(%s,%s,'read',%s::uuid,'academic','program','global','not_applicable','canonical')",
                            (token, 0, org))
        assert "emit_denied_isolation" in exc.value.diag.message_primary
        rr_conn.rollback()

    # Temporal interval checks fail closed.
    with db.admin() as admin:
        admin.execute("INSERT INTO gov.editorial_decision(id,organization_id,decision_kind,actor_id,rationale) VALUES (gen_random_uuid(),%s,'accept',%s,'x')",
                      (org, sec["actor_id"]))
        with pytest.raises(psycopg.Error) as exc:
            admin.execute(
                """INSERT INTO gov.permission_grant(actor_id,permission_code,
                   organization_scope_kind,module_scope_kind,object_scope_kind,operation_scope_kind,
                   release_scope_kind,data_status_scope_kind,valid_from,valid_from_open,granted_by,decision_id)
                   VALUES (%s,'read','unknown','unknown','unknown','unknown','unknown','unknown',
                           %s,true,%s,(SELECT id FROM gov.editorial_decision LIMIT 1))""",
                (sec["actor_id"], datetime.now(UTC).date(), sec["actor_id"]),
            )
        assert exc.value.sqlstate == "23514" or exc.value.sqlstate == "23503"
        admin.rollback()
