"""M6 G: backup and restore of the first physical academic release."""
from __future__ import annotations

import os
import secrets
import subprocess
import tempfile
from pathlib import Path

import psycopg

from andromeda_db2 import operations_publication as ops
from andromeda_db2.bootstrap import bootstrap_database

from helpers import pg_bin_dir


def _bin(name: str) -> str:
    return str(pg_bin_dir() / (name + (".exe" if os.name == "nt" else "")))


def _db_conninfo_with_db(dsn: str, database: str):
    info = psycopg.conninfo.conninfo_to_dict(dsn)
    info["dbname"] = database
    return psycopg.conninfo.make_conninfo(**info)


def test_pg_dump_restore_preserves_release_verification(imported_db, imported_base, template_cluster):
    cluster = template_cluster["cluster"]
    org_id = imported_base["organization_id"]
    roles = imported_base["roles"]
    report = imported_base["report"]
    refs = [(c["kind"], c["ref"]) for c in report["components"]]
    with imported_db.connect("editor", autocommit=True) as editor_conn, \
         imported_db.connect("reviewer", autocommit=True) as reviewer_conn, \
         imported_db.connect("reader", autocommit=True) as reader_conn:
        rel = ops.publish_release(
            editor_conn, roles["editor"]["token"], reviewer_conn, roles["reviewer"]["token"],
            org_id, "academic", "backup-release-v1", refs,
            source_bundle_digest=report["bundle_digest"], activate=True,
            reason="release for backup/restore acceptance",
        )
        assert rel["validation"]["status"] == "passed", rel["validation"]
        release_id = rel["release_id"]
        manifest_digest = rel["validation"]["manifest_digest"]
        before = ops.read_active_release(reader_conn, roles["reader"]["token"], org_id, "academic")
        verify_before = ops.verify_release(reader_conn, roles["reader"]["token"], release_id)
        assert verify_before["valid"] is True

    restored_name = f"andromeda_db2_test_restore_{secrets.token_hex(3)}"
    admin_postgres = cluster.admin_dsn("postgres")
    with tempfile.TemporaryDirectory(dir=os.environ.get("ANDROMEDA_DB2_TMP")) as tmp:
        dump_path = Path(tmp) / "db2.dump"
        env = os.environ.copy()
        env["PGPASSWORD"] = cluster.password
        source_dsn = imported_db.admin_dsn
        # pg_dump custom format
        subprocess.run(
            [_bin("pg_dump"), "--format=custom", "--file", str(dump_path), "--dbname", source_dsn],
            check=True, capture_output=True, timeout=180, env=env,
        )
        assert dump_path.exists() and dump_path.stat().st_size > 10000
        # Bootstrap a clean database in the same isolated cluster, then restore full dump.
        migrated = bootstrap_database(admin_postgres, restored_name, "test", secrets.token_urlsafe(16))
        restored_admin_dsn = cluster.admin_dsn(restored_name)
        try:
            # Drop marker schema created by bootstrap so pg_restore can recreate it cleanly.
            with psycopg.connect(restored_admin_dsn, autocommit=True) as admin:
                admin.execute("DROP SCHEMA db2_meta CASCADE")
            restore = subprocess.run(
                [_bin("pg_restore"), "--dbname", restored_admin_dsn, "--clean", "--if-exists", str(dump_path)],
                capture_output=True, timeout=300, env=env, text=True, encoding="utf-8", errors="replace",
            )
            # pg_restore may report harmless notices/exit code 1 for missing ownership on clean; require no fatal errors.
            assert restore.returncode in (0, 1), restore.stderr[-4000:]
            assert "FATAL" not in restore.stderr and "errors ignored" not in restore.stderr.lower(), restore.stderr[-4000:]
            with psycopg.connect(restored_admin_dsn, autocommit=True) as admin:
                admin.execute("SET ROLE andromeda_db2_owner")
                admin.execute("DELETE FROM db2_meta.environment")
                admin.execute(
                    "INSERT INTO db2_meta.environment(environment, database_name) VALUES ('test', current_database())"
                )
                admin.execute("RESET ROLE")
            # Use imported_base stored login passwords by rewriting DSNs for restored database.
            restored_roles = {}
            for key, dsn in imported_db.role_dsns.items():
                restored_roles[key] = _db_conninfo_with_db(dsn, restored_name)
            reader_dsn = restored_roles["reader"]
            editor_dsn = restored_roles["editor"]
            with psycopg.connect(reader_dsn, autocommit=True) as reader_conn:
                after = ops.read_active_release(reader_conn, roles["reader"]["token"], org_id, "academic")
                assert after["id"] == release_id
                assert after["manifest_digest"] == manifest_digest
                assert after == before
                ver = ops.verify_release(reader_conn, roles["reader"]["token"], release_id)
                assert ver["valid"] is True
                assert ver["manifest_digest"] == manifest_digest
                assert ver["entries_checked"] == len(refs)
            # Restored release remains atomically activatable/rollback-able for subsequent operation.
            with psycopg.connect(editor_dsn, autocommit=True) as editor_conn:
                act = ops.activate_release(editor_conn, roles["editor"]["token"], release_id,
                                           "post-restore reactivation", "post-restore-act")
                assert act["release_id"] == release_id
        finally:
            with psycopg.connect(admin_postgres, autocommit=True) as admin:
                admin.execute(f'DROP DATABASE IF EXISTS "{restored_name}" WITH (FORCE)')
