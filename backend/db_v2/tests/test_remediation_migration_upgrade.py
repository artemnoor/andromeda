"""Remediation migration upgrade test: 0005 data -> 0006 backfill and report."""
from __future__ import annotations

import os
import secrets
import subprocess
import sys
from pathlib import Path

import psycopg

from andromeda_db2.bootstrap import bootstrap_database
from auth_helpers import create_org_with_provenance
from helpers import LOGIN_ROLES, TestDatabase as _TestDatabase

DB_V2_ROOT = Path(__file__).resolve().parents[1]


def _upgrade(migrator_dsn: str, database: str, target: str) -> None:
    env = os.environ.copy()
    env.update(
        {
            "ANDROMEDA_DB2_ENVIRONMENT": "test",
            "ANDROMEDA_DB2_EXPECTED_DATABASE": database,
            "ANDROMEDA_DB2_URL": migrator_dsn,
            "PYTHONUTF8": "1",
            "PYTHONPATH": str(DB_V2_ROOT),
        }
    )
    result = subprocess.run(
        [sys.executable, "-m", "alembic", "-c", str(DB_V2_ROOT / "alembic.ini"), "upgrade", target],
        cwd=str(DB_V2_ROOT), env=env, capture_output=True, text=True,
        encoding="utf-8", errors="replace", timeout=180,
    )
    assert result.returncode == 0, result.stdout[-2000:] + "\n" + result.stderr[-4000:]


def test_remediation_migration_0005_to_0006_backfill_report_and_legacy_coverage(template_cluster):
    cluster = template_cluster["cluster"]
    admin_postgres = cluster.admin_dsn("postgres")
    database = f"andromeda_db2_test_upgrade_{secrets.token_hex(4)}"
    migrated = bootstrap_database(
        admin_postgres, database, "test", secrets.token_urlsafe(24)
    )
    role_dsns = {
        key: psycopg.conninfo.make_conninfo(
            host="127.0.0.1", port=str(cluster.port),
            user=template_cluster["logins"][key][0],
            password=template_cluster["logins"][key][1],
            dbname=database,
        )
        for key in LOGIN_ROLES
    }
    db = _TestDatabase(
        admin_dsn=cluster.admin_dsn(database), database=database,
        role_dsns=role_dsns, migrator_dsn=migrated["migrator_dsn"],
    )
    try:
        _upgrade(migrated["migrator_dsn"], database, "0005_publication")
        org = create_org_with_provenance(db, label="upgrade-legacy")
        org_id = org["org_id"]
        prov = org["prov"]
        with db.connect("editor", autocommit=True) as ec:
            release_id = str(ec.execute(
                "SELECT pub.create_release(%s,%s::uuid,'academic','legacy-upgrade-release',NULL,NULL,%s)",
                (org["roles"]["editor"]["token"], org_id, "legacy-upgrade-create"),
            ).fetchone()[0])
            ec.execute(
                "SELECT pub.add_release_entry(%s,%s::uuid,'organization',%s::uuid)",
                (org["roles"]["editor"]["token"], release_id, org["organization"]["version_id"]),
            )
        with db.admin() as admin:
            before_counts = admin.execute(
                """SELECT (SELECT count(*) FROM core.organization),
                          (SELECT count(*) FROM prv.observation),
                          (SELECT count(*) FROM prv.source_artifact),
                          (SELECT count(*) FROM prv.source),
                          (SELECT count(*) FROM pub.release),
                          (SELECT count(*) FROM pub.release_manifest_entry)"""
            ).fetchone()

        _upgrade(migrated["migrator_dsn"], database, "head")

        with db.admin() as admin:
            after_counts = admin.execute(
                """SELECT (SELECT count(*) FROM core.organization),
                          (SELECT count(*) FROM prv.observation),
                          (SELECT count(*) FROM prv.source_artifact),
                          (SELECT count(*) FROM prv.source),
                          (SELECT count(*) FROM pub.release),
                          (SELECT count(*) FROM pub.release_manifest_entry)"""
            ).fetchone()
            assert after_counts == before_counts
            # Provenance organization_id backfill across observation/artifact/edition/document/source.
            orgs = admin.execute(
                """SELECT
                    (SELECT organization_id FROM prv.observation WHERE id=%s::uuid),
                    (SELECT organization_id FROM prv.source_artifact WHERE id=%s::uuid),
                    (SELECT organization_id FROM prv.document_edition WHERE id=%s::uuid),
                    (SELECT de.organization_id FROM prv.document d
                       JOIN prv.document_edition de ON de.document_id=d.id
                      WHERE de.id=%s::uuid),
                    (SELECT organization_id FROM prv.source WHERE id=%s::uuid)""",
                (prov["observation_id"], prov["artifact_id"], prov["edition_id"],
                 prov["edition_id"], prov["source_id"]),
            ).fetchone()
            assert all(str(x) == org_id for x in orgs), orgs
            # Structured migration report rows.
            report_rows = {
                (row[0], row[1]): row[2]
                for row in admin.execute(
                    """SELECT check_name, table_name, affected_rows
                         FROM db2_meta.remediation_0006_report
                        WHERE check_name = 'backfill_organization_id'"""
                ).fetchall()
            }
            for table in ("prv.observation", "prv.source_artifact", "prv.document_edition",
                          "prv.document", "prv.source"):
                assert report_rows[(f"backfill_organization_id", table)] >= 1, (table, report_rows)
            unresolved = admin.execute(
                """SELECT COALESCE(sum(affected_rows),0)
                     FROM db2_meta.remediation_0006_report
                    WHERE check_name='unresolved_organization_id'"""
            ).fetchone()[0]
            assert unresolved == 0, unresolved
            # Existing release is explicitly marked legacy undeclared coverage.
            legacy = admin.execute(
                "SELECT coverage_kind, coverage_criteria FROM pub.release WHERE id=%s::uuid",
                (release_id,),
            ).fetchone()
            assert legacy[0] == "legacy_undeclared" and legacy[1] == {}, legacy
            legacy_report = admin.execute(
                """SELECT affected_rows FROM db2_meta.remediation_0006_report
                    WHERE check_name='legacy_release_coverage_undeclared'"""
            ).fetchone()
            assert legacy_report is not None and legacy_report[0] >= 1
            errors = admin.execute(
                "SELECT pub._collect_coverage_errors(%s::uuid,'academic-core-05.1','1',clock_timestamp())",
                (release_id,),
            ).fetchone()[0]
            assert "coverage_undeclared" in errors
        # Explicit declaration is required and available through the editor API.
        with db.connect("editor", autocommit=True) as ec:
            declared = ec.execute(
                "SELECT pub.set_release_coverage(%s,%s::uuid,'full','{}'::jsonb)",
                (org["roles"]["editor"]["token"], release_id),
            ).fetchone()[0]
            assert declared["coverage_kind"] == "full"
        with db.admin() as admin:
            errors = admin.execute(
                "SELECT pub._collect_coverage_errors(%s::uuid,'academic-core-05.1','1',clock_timestamp())",
                (release_id,),
            ).fetchone()[0]
            assert "coverage_undeclared" not in errors
            # New deterministic UUID helper is present and stable after upgrade.
            values = admin.execute(
                "SELECT prv.deterministic_uuid('upgrade-ns','value-1'), prv.deterministic_uuid('upgrade-ns','value-1')"
            ).fetchone()
            assert values[0] == values[1]
    finally:
        with psycopg.connect(admin_postgres, autocommit=True) as admin:
            admin.execute(
                "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname=%s AND pid<>pg_backend_pid()",
                (database,),
            )
            admin.execute(f'DROP DATABASE IF EXISTS "{database}" WITH (FORCE)')
