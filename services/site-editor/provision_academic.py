import os
import secrets
import subprocess
from pathlib import Path

from academic import DATABASE_ROLE, VIEWS

if __name__ == "__main__":
    os.umask(0o077)
    path = Path("/etc/andromeda-studio/academic-password")
    password = path.read_text().strip() if path.exists() else secrets.token_urlsafe(32)
    if (
        not all(
            char.isascii() and (char.isalnum() or char in "-_") for char in password
        )
        or len(password) != 43
    ):
        raise SystemExit("Invalid academic database credential")
    tables = ", ".join(f"academic_read.{name}" for name, *_ in VIEWS)
    sql = f"""
    BEGIN;
    SET LOCAL password_encryption = 'scram-sha-256';
    DO $$
    BEGIN
        IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = '{DATABASE_ROLE}') THEN
            CREATE ROLE {DATABASE_ROLE} LOGIN;
        END IF;
    END
    $$;
    ALTER ROLE {DATABASE_ROLE} LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS PASSWORD '{password}';
    ALTER ROLE {DATABASE_ROLE} SET default_transaction_read_only TO on;
    GRANT CONNECT ON DATABASE academic_data_2026 TO {DATABASE_ROLE};
    GRANT USAGE ON SCHEMA academic_read TO {DATABASE_ROLE};
    GRANT SELECT ON {tables} TO {DATABASE_ROLE};
    COMMIT;
    """
    pg = subprocess.run(
        [
            "runuser",
            "-u",
            "postgres",
            "--",
            "psql",
            "-Xq",
            "-v",
            "ON_ERROR_STOP=1",
            "-d",
            "academic_data_2026",
        ],
        input=sql,
        text=True,
        capture_output=True,
        check=False,
    )
    if pg.returncode:
        raise SystemExit("Could not provision the academic reader")
    if not path.exists():
        with path.open("x") as handle:
            handle.write(password + "\n")
