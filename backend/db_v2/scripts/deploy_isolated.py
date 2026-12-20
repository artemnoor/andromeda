"""Deploy DB 2.0 Stage 05.1 into an isolated, marked test/ci PostgreSQL 16.12 database.

Usage (PowerShell):
  $env:ANDROMEDA_DB2_ADMIN_DSN = 'postgresql://postgres:<local-only-pw>@127.0.0.1:55432/postgres'
  python backend/db_v2/scripts/deploy_isolated.py --database andromeda_db2_test_local

The script creates/updates cluster-level roles, creates a marked database,
runs the isolated Alembic chain as the migration role, and prints a JSON
summary without secrets. It refuses non-loopback hosts and non-test/ci
environments.
"""
from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
from pathlib import Path

import psycopg.conninfo

DB_V2_ROOT = Path(__file__).resolve().parents[1]
if str(DB_V2_ROOT) not in sys.path:
    sys.path.insert(0, str(DB_V2_ROOT))

from andromeda_db2.bootstrap import bootstrap_database
from andromeda_db2.config import ALLOWED_ENVIRONMENTS, DB_NAME_PATTERN, LOOPBACK_HOSTS


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--admin-dsn", default=os.environ.get("ANDROMEDA_DB2_ADMIN_DSN"))
    parser.add_argument("--database", required=True)
    parser.add_argument("--environment", default="test")
    args = parser.parse_args()
    if not args.admin_dsn:
        raise SystemExit("--admin-dsn or ANDROMEDA_DB2_ADMIN_DSN is required")
    if args.environment not in ALLOWED_ENVIRONMENTS:
        raise SystemExit("environment must be test or ci")
    if not DB_NAME_PATTERN.match(args.database):
        raise SystemExit("database name must match andromeda_db2_(test|ci)_<id>")
    info = psycopg.conninfo.conninfo_to_dict(args.admin_dsn)
    if (info.get("host") or "") not in LOOPBACK_HOSTS:
        raise SystemExit("admin host must be loopback for isolated deployment")
    boot = bootstrap_database(args.admin_dsn, args.database, args.environment)
    env = os.environ.copy()
    env.update(
        {
            "ANDROMEDA_DB2_ENVIRONMENT": args.environment,
            "ANDROMEDA_DB2_EXPECTED_DATABASE": args.database,
            "ANDROMEDA_DB2_URL": boot["migrator_dsn"],
            "PYTHONUTF8": "1",
            "PYTHONPATH": str(DB_V2_ROOT),
        }
    )
    result = subprocess.run(
        [sys.executable, "-m", "alembic", "-c", str(DB_V2_ROOT / "alembic.ini"), "upgrade", "head"],
        check=False,
        cwd=str(DB_V2_ROOT),
        env=env,
        capture_output=True,
        text=True,
        encoding="utf-8",
        errors="replace",
        timeout=300,
    )
    summary = {
        "database": args.database,
        "environment": args.environment,
        "migrator_role": boot["migrator_role"],
        "migration_exit_code": result.returncode,
        "migration_stderr_tail": result.stderr[-1200:],
    }
    print(json.dumps(summary, ensure_ascii=False, indent=2))
    return 0 if result.returncode == 0 else 1


if __name__ == "__main__":
    raise SystemExit(main())
