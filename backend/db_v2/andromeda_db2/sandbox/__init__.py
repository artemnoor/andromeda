"""Operator utilities for private, disposable PostgreSQL 16.12 environments only."""

from __future__ import annotations

import hashlib
import json
import os
import secrets
import socket
import subprocess
import time
from pathlib import Path
from uuid import uuid4

import psycopg
from alembic import command
from alembic.config import Config
from psycopg import sql

from .. import bootstrap, config
from ..portal import Portal


def need(ok, message):
    if not ok:
        raise RuntimeError(message)


def write_private(path: Path, text: str):
    """Exclusive creation. The workspace must be private to the operator."""
    fd = os.open(path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as out:
        out.write(text)


def _wait_for_log_writers(path: Path, timeout: float = 10.0):
    """Wait for the last Windows pg_ctl launcher inheriting a writable log."""
    if os.name != "nt":
        return
    import _winapi

    # Request a read handle that permits other readers but no remaining
    # writers. pg_ctl -w and the postmaster may both exit before the command
    # interpreter that launched the service drops its inherited handles.
    share_read = 1
    deadline = time.monotonic() + timeout
    while True:
        try:
            handle = _winapi.CreateFile(
                str(path),
                _winapi.GENERIC_READ,
                share_read,
                0,
                _winapi.OPEN_EXISTING,
                0,
                0,
            )
        except FileNotFoundError:
            return
        except PermissionError as exc:
            if exc.winerror != 32 or time.monotonic() >= deadline:
                raise
            time.sleep(0.02)
        else:
            _winapi.CloseHandle(handle)
            return


def reserve_port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


GROUPS = {role.removeprefix("andromeda_db2_"): role for role in config.APP_GROUPS}


_ATTEMPT = (
    "compat.save_attempt(text,text,text,text,text,timestamptz,timestamptz,timestamptz)"
)


_RESULT_FUNCTIONS = (
    "compat.resolve_result(text)",
    "compat.save_result(text,text,text)",
    _ATTEMPT,
    "compat.resolve_for_delivery(text)",
)


def _result_permissions(conn):
    # Older 0026/0027 archives lack later functions. Only fixed signatures
    # from the SDK are considered, never identifiers supplied by an archive.
    rows = conn.execute(
        """SELECT name, has_function_privilege(
               'andromeda_db2_reader', to_regprocedure(name), 'EXECUTE')
           FROM unnest(%s::text[]) AS functions(name)""",
        (list(_RESULT_FUNCTIONS),),
    ).fetchall()
    grants = {name: allowed for name, allowed in rows if allowed is not None}
    need(
        set(_RESULT_FUNCTIONS[:2]) <= grants.keys(),
        "Missing result store functions",
    )
    return grants


def _results_sealed(conn):
    grants = _result_permissions(conn)
    need(len(set(grants.values())) == 1, "Inconsistent result store permissions")
    return not any(grants.values())


def _set_result_seal(conn, *, sealed):
    current = _result_permissions(conn)
    names = [sql.SQL(sig) for sig in _RESULT_FUNCTIONS if sig in current]
    change = (
        "REVOKE EXECUTE ON FUNCTION {} FROM andromeda_db2_reader"
        if sealed
        else "GRANT EXECUTE ON FUNCTION {} TO andromeda_db2_reader"
    )
    conn.execute(sql.SQL(change).format(sql.SQL(", ").join(names)))
    need(_results_sealed(conn) == sealed, "Result store permission change failed")


def _has_attempts(conn):
    return conn.execute(
        "SELECT to_regprocedure(%s) IS NOT NULL", (_ATTEMPT,)
    ).fetchone()[0]


def _compare_publication(origin, recovered):
    """Compare release, withdrawal and immutable decisions before reopening links."""
    for query, label in (
        ("SELECT * FROM compat.publication ORDER BY release_key", "snapshot"),
        ("SELECT * FROM compat.withdrawal ORDER BY release_key", "withdrawal"),
    ):
        need(
            origin.execute(query).fetchall() == recovered.execute(query).fetchall(),
            f"Publication {label} changed. Do not reopen links.",
        )
    probe = "SELECT to_regclass('compat.decision_event') IS NOT NULL"
    has_events = origin.execute(probe).fetchone()[0]
    need(
        has_events == recovered.execute(probe).fetchone()[0],
        "Decision schema changed. Do not reopen links.",
    )
    if has_events:
        query = "SELECT * FROM compat.decision_event ORDER BY release_key,action"
        need(
            origin.execute(query).fetchall() == recovered.execute(query).fetchall(),
            "Publication decisions changed. Do not reopen links.",
        )


class Sandbox:
    """A laboratory cluster with a random identity and no configurable DSN."""

    def __init__(self, path: Path, *, creating=False):
        self.home = Path(path).resolve()
        self.pg = self.home / "pg"
        self.state = self.home / "private.json"
        self.bin = Path(os.environ["ANDROMEDA_DB2_PG_BIN"]).resolve(strict=True)
        for key in ("PGSERVICE", "PGHOSTADDR", "PGOPTIONS"):
            need(not os.getenv(key), "Remove inherited libpq routing settings")
        if creating:
            need(not self.home.exists(), "Use a new private sandbox directory")
            need(
                not any((root / ".git").exists() for root in self.home.parents),
                "Keep state outside Git",
            )
            self.home.mkdir(mode=0o700, parents=True)
            self.local = {
                "port": reserve_port(),
                "name": "andromeda_db2_test_rc_" + uuid4().hex[:12],
                "password": secrets.token_urlsafe(32),
                "migrator": secrets.token_urlsafe(32),
                "users": {k: secrets.token_urlsafe(32) for k in GROUPS},
                "actors": {},
                "tokens": {},
            }
            self.persist()
        else:
            need(
                self.state.is_file() and not self.state.is_symlink(),
                "Missing sandbox state",
            )
            self.local = json.loads(self.state.read_bytes())
        need(
            config.DB_NAME_PATTERN.fullmatch(self.local["name"])
            and self.local["name"].startswith("andromeda_db2_test_rc_")
            and type(self.local["port"]) is int
            and 1024 <= self.local["port"] <= 65535,
            "Unexpected sandbox identity",
        )
        need(self.pg.resolve() == self.pg, "Refuse redirected data directory")

    def persist(self):
        tmp = self.home / ("." + uuid4().hex)
        write_private(tmp, json.dumps(self.local, sort_keys=True))
        tmp.replace(self.state)

    @property
    def name(self):
        return self.local["name"]

    def dsn(self, role="admin", *, control=False):
        if role == "admin":
            user, pwd = "postgres", self.local["password"]
        elif role == "migrator":
            user, pwd = config.ROLE_MIGRATOR, self.local["migrator"]
        else:
            user, pwd = "rc_" + role, self.local["users"][role]
        return config.connection_url(
            {
                "host": "127.0.0.1",
                "port": str(self.local["port"]),
                "dbname": "postgres" if control else self.name,
                "user": user,
                "password": pwd,
            },
            sqlalchemy=role == "migrator",
        )

    def connect(self, role="admin", *, control=False, autocommit=False):
        return psycopg.connect(
            self.dsn(role, control=control),
            connect_timeout=4,
            autocommit=autocommit,
            application_name="andromeda-rc-" + role,
        )

    def verify(self, *, control=False):
        with self.connect(control=control) as conn:
            ver, host, port, db, folder = (
                conn.execute("""SELECT current_setting('server_version_num'),
                host(inet_server_addr()),inet_server_port(),current_database(),textsend(current_setting('data_directory'))""").fetchone()
            )
            try:
                folder = folder.decode("utf-8")
            except UnicodeDecodeError:
                if os.name != "nt":
                    raise
                folder = folder.decode("mbcs")
            need(
                (ver, host, port, db)
                == (
                    "160012",
                    "127.0.0.1",
                    self.local["port"],
                    "postgres" if control else self.name,
                )
                and Path(folder).resolve() == self.pg,
                "Local PostgreSQL identity mismatch",
            )
            if not control:
                need(
                    conn.execute(
                        "SELECT environment,database_name FROM db2_meta.environment"
                    ).fetchall()
                    == [("test", self.name)],
                    "Missing dedicated test marker",
                )

    def tool(self, program, *args, password=False, timeout=180):
        path = self.bin / (program + (".exe" if os.name == "nt" else ""))
        need(path.resolve().parent == self.bin, "Unexpected PostgreSQL tool")
        env = {
            k: v
            for k, v in os.environ.items()
            if not k.startswith(("PG", "ANDROMEDA_"))
        }
        if password:
            env["PGPASSWORD"] = self.local["password"]
        command_line = [str(path), *map(str, args)]
        if program == "pg_ctl":
            # A Windows postmaster inherits pipe handles. A file avoids waiting for
            # the lifetime of the daemon while the caller waits for EOF.
            with (self.home / "control.log").open("ab") as log:
                proc = subprocess.run(
                    command_line,
                    env=env,
                    check=False,
                    stdin=subprocess.DEVNULL,
                    stdout=log,
                    stderr=subprocess.STDOUT,
                    timeout=timeout,
                )
            need(proc.returncode == 0, "pg_ctl failed. See the private control log")
            return b""
        proc = subprocess.run(
            command_line, env=env, check=False, capture_output=True, timeout=timeout
        )
        if proc.returncode:
            log = self.home / (program + "-" + uuid4().hex[:8] + ".log")
            write_private(log, (proc.stdout + proc.stderr).decode("utf-8", "replace"))
            raise RuntimeError(
                f"{program} exited {proc.returncode}. See sandbox log {log.name}."
            )
        return proc.stdout

    def init_cluster(self):
        need(
            b"16.12" in self.tool("postgres", "--version").split(),
            "Require PostgreSQL 16.12",
        )
        secret = self.home / "setup.pw"
        write_private(secret, self.local["password"])
        try:
            self.tool(
                "initdb",
                "-D",
                self.pg,
                "-U",
                "postgres",
                "--no-locale",
                "-E",
                "UTF8",
                "--auth=scram-sha-256",
                "--pwfile=" + str(secret),
            )
        finally:
            secret.unlink()
        with (self.pg / "postgresql.conf").open("a", encoding="ascii") as conf:
            conf.write(
                "\nlisten_addresses = '127.0.0.1'\nport = "
                + str(self.local["port"])
                + "\nshared_buffers='64MB'\nmax_connections=90\nmax_wal_size='256MB'\n"
                "log_parameter_max_length_on_error=0\nlog_min_error_statement=panic\n"
                "log_line_prefix='%m [%p] %a %u %d '\n"
            )
        self.start()

    def start(self):
        need(
            (self.pg / "PG_VERSION").read_text().strip() == "16",
            "Invalid PostgreSQL data directory",
        )
        if not (self.pg / "postmaster.pid").exists():
            self.tool(
                "pg_ctl", "-D", self.pg, "-l", self.home / "postgres.log", "-w", "start"
            )
        self.verify(control=True)

    def stop(self):
        pid = self.pg / "postmaster.pid"
        if not pid.exists():
            return
        self.verify(control=True)
        args = ("pg_ctl", "-D", self.pg, "-m", "fast", "-w", "stop")
        if os.name != "nt":
            self.tool(*args)
            return
        # The postmaster removes its PID file before Windows releases its
        # inherited control log. Hold a wait-only handle across pg_ctl -w.
        # This also prevents a later process reusing the PID being mistaken
        # for the postmaster. The data directory was verified above.
        import _winapi

        with pid.open("rb") as stream:
            process_id = int(stream.readline())
        handle = _winapi.OpenProcess(_winapi.SYNCHRONIZE, False, process_id)
        try:
            self.tool(*args)
            need(
                _winapi.WaitForSingleObject(handle, 10000) == _winapi.WAIT_OBJECT_0,
                "PostgreSQL process still exiting",
            )
        finally:
            _winapi.CloseHandle(handle)
        for log in ("control.log", "postgres.log"):
            _wait_for_log_writers(self.home / log)

    def prepare_roles(self):
        self.verify(control=True)
        bootstrap.bootstrap_database(
            self.dsn(control=True), self.name, "test", self.local["migrator"]
        )
        for role, group in GROUPS.items():
            bootstrap.create_test_login(
                self.dsn(control=True),
                self.name,
                "rc_" + role,
                group,
                self.local["users"][role],
            )
        self.verify()

    def migrate(self, revision="head"):
        self.verify()
        lab_config = Config()
        lab_config.set_main_option(
            "script_location",
            str(config.PACKAGE_ROOT / "migrations").replace("%", "%%"),
        )
        options = {
            "ANDROMEDA_DB2_ENVIRONMENT": "test",
            "ANDROMEDA_DB2_EXPECTED_DATABASE": self.name,
            "ANDROMEDA_DB2_URL": self.dsn("migrator"),
        }
        old = {key: os.environ.get(key) for key in options}
        try:
            os.environ.update(options)
            command.upgrade(lab_config, revision)
        finally:
            for key, prior in old.items():
                if prior is not None:
                    os.environ[key] = prior
                else:
                    os.environ.pop(key, None)
        self.verify()

        return self.schema()

    def schema(self):
        with self.connect() as conn:
            return conn.execute(
                "SELECT version_num FROM db2_meta.alembic_version_db2"
            ).fetchone()[0]

    def _client_args(self):
        return [
            "-h",
            "127.0.0.1",
            "-p",
            self.local["port"],
            "-U",
            "postgres",
            "-w",
            "-d",
            self.name,
        ]

    def backup(self, archive: Path):
        self.verify()
        archive = archive.resolve()
        need(
            not archive.exists()
            and not archive.with_name(archive.name + ".sha256").exists()
            and not any((d / ".git").exists() for d in archive.parents),
            "Choose a new private archive path outside Git",
        )
        need(
            archive.parent.is_dir() and self.pg not in archive.parents,
            "Invalid backup folder",
        )
        started = time.perf_counter()
        self.tool(
            "pg_dump",
            *self._client_args(),
            "-Fc",
            "--file",
            archive,
            password=True,
            timeout=900,
        )
        with archive.open("rb") as source:
            digest = hashlib.file_digest(source, "sha256").hexdigest()
        write_private(archive.with_name(archive.name + ".sha256"), digest + "\n")
        return {
            "sha256": digest,
            "bytes": archive.stat().st_size,
            "seconds": time.perf_counter() - started,
        }

    def restore(self, archive: Path):
        """Only for this operator's trusted dumps. The destination must be new."""
        archive = archive.resolve(strict=True)
        digest = archive.with_name(archive.name + ".sha256").read_text().strip()
        with archive.open("rb") as source:
            need(
                hashlib.file_digest(source, "sha256").hexdigest() == digest,
                "Backup checksum mismatch",
            )
        start = time.perf_counter()
        self.init_cluster()
        # Bootstrap roles in a separate empty control DB. Restore into a new
        # database on this new cluster only. Existing databases are never dropped.
        self.verify(control=True)
        helper = self.name + "_control"
        bootstrap.bootstrap_database(
            self.dsn(control=True), helper, "test", self.local["migrator"]
        )
        for role, group in GROUPS.items():
            bootstrap.create_test_login(
                self.dsn(control=True),
                helper,
                "rc_" + role,
                group,
                self.local["users"][role],
            )
        with self.connect(control=True, autocommit=True) as db:
            db.execute(
                sql.SQL(
                    "CREATE DATABASE {} OWNER andromeda_db2_owner TEMPLATE template0"
                ).format(sql.Identifier(self.name))
            )
            db.execute(
                sql.SQL("REVOKE ALL ON DATABASE {} FROM PUBLIC").format(
                    sql.Identifier(self.name)
                )
            )
            for role in (*config.APP_GROUPS, config.ROLE_MIGRATOR):
                db.execute(
                    sql.SQL("GRANT CONNECT ON DATABASE {} TO {}").format(
                        sql.Identifier(self.name), sql.Identifier(role)
                    )
                )
        self.tool(
            "pg_restore",
            *self._client_args(),
            "--exit-on-error",
            "--single-transaction",
            archive,
            password=True,
            timeout=900,
        )
        with self.connect() as conn:
            need(
                conn.execute("SELECT environment FROM db2_meta.environment").fetchall()
                == [("test",)],
                "Backup is not a test sandbox",
            )
            self.local["recovery_source"] = conn.execute(
                "SELECT database_name FROM db2_meta.environment"
            ).fetchone()[0]
            conn.execute(
                "UPDATE db2_meta.environment SET database_name=current_database()"
            )
            # A backup can predate the erasure of a shared result. Fail closed
            # at DB level for all app credentials, even without the HTTP layer.
            self.local["results_sealed"] = False
            if (
                conn.execute(
                    "SELECT to_regclass('compat.result') IS NOT NULL"
                ).fetchone()[0]
                and conn.execute(
                    "SELECT EXISTS(SELECT FROM compat.result WHERE status='active')"
                ).fetchone()[0]
            ):
                _set_result_seal(conn, sealed=True)
                self.local["results_sealed"] = True
        self.persist()
        self.verify()
        return {
            "results_sealed": self.local["results_sealed"],
            "sha256": digest,
            "schema": self.schema(),
            "seconds": time.perf_counter() - start,
        }

    def reconcile_results(self, source: Sandbox):
        """Reconcile a sealed restore against its own quiescent origin.

        Only the workbench operator holds the privileges used here. Never copy
        token hashes, the links themselves, or payloads out of either cluster.
        """
        self.verify()
        source.verify()
        need(
            self.home != source.home
            and self.local.get("recovery_source") == source.name,
            "Use the sandbox that produced this backup",
        )
        need(self.local.get("results_sealed"), "No pending result reconciliation")
        columns = """SELECT result_id, status, revoked_at, release_key, policy_version,
                     algorithm_version, expires_at, payload_sha256, saved_at,
                     encode(sha256(convert_to(token_sha256,'UTF8')),'hex') FROM compat.result"""
        changed = 0
        with source.connect() as origin, self.connect() as recovered:
            for conn in (origin, recovered):
                conn.execute("SET LOCAL lock_timeout='3s'")
            origin.execute("LOCK TABLE compat.result,compat.publication,compat.withdrawal IN SHARE MODE")
            recovered.execute(
                "LOCK TABLE compat.result,compat.publication,compat.withdrawal IN SHARE ROW EXCLUSIVE MODE"
            )
            for conn in (origin, recovered):
                if conn.execute(
                    "SELECT to_regclass('compat.decision_event') IS NOT NULL"
                ).fetchone()[0]:
                    conn.execute("LOCK TABLE compat.decision_event IN SHARE MODE")
            need(_results_sealed(recovered), "Restored links must be sealed before reconciliation")
            need(not _results_sealed(origin), "Source links have not been reconciled")
            _compare_publication(origin, recovered)
            latest = {row[0]: row[1:] for row in origin.execute(columns)}
            copies = recovered.execute(columns).fetchall()
            for (
                rid,
                status,
                revoked,
                release,
                policy,
                algo,
                expiry,
                digest,
                saved,
                identity,
            ) in copies:
                observed = latest.get(rid)
                need(
                    observed is not None
                    and observed[2:6] == (release, policy, algo, expiry)
                    and observed[7:] == (saved, identity),
                    "Missing result or changed release/policy metadata",
                )
                desired, when = observed[:2]
                if status == desired:
                    need(
                        (digest, revoked) == (observed[6], when),
                        "Saved result differed",
                    )
                    continue
                need(
                    desired in ("revoked", "deleted", "expired"),
                    "Refusing to resurrect a result",
                )
                if status == "active" and desired == "deleted" and when is not None:
                    # Keep the intervening revocation and its original date.
                    recovered.execute(
                        """UPDATE compat.result SET status='revoked', revoked_at=%s,
                        payload=NULL, payload_sha256=NULL WHERE result_id=%s""",
                        (when, rid),
                    )
                recovered.execute(
                    """UPDATE compat.result SET status=%s, revoked_at=%s,
                        payload=NULL, payload_sha256=NULL WHERE result_id=%s""",
                    (desired, when, rid),
                )
                changed += 1
            # Only compare rows from this backup. The source may have
            # additional, newer shares. Deletions cascade before this check.
            if _has_attempts(recovered):
                need(_has_attempts(origin), "Missing questionnaire on origin")
                for connection in (origin, recovered):
                    connection.execute("SET LOCAL TIME ZONE 'UTC'")
                    connection.execute(
                        "LOCK TABLE compat.test_attempt,compat.test_result,"
                        "compat.recommendation IN SHARE MODE"
                    )
                ids = [row[0] for row in copies]
                for table in ("test_attempt", "test_result", "recommendation"):
                    query = sql.SQL(
                        "SELECT to_jsonb(d) FROM compat.{} d "
                        "WHERE result_id=ANY(%s::uuid[]) ORDER BY to_jsonb(d)"
                    ).format(sql.Identifier(table))
                    need(
                        origin.execute(query, (ids,)).fetchall()
                        == recovered.execute(query, (ids,)).fetchall(),
                        "Profile attribution differed. Shares remain sealed.",
                    )
            _set_result_seal(recovered, sealed=False)
        self.local["results_sealed"] = False
        self.persist()
        return {"matched": len(copies), "changed": changed, "reopened": True}

    def provision(self, owners):
        """Create artificial laboratory identities, then issue sessions at the final epoch."""
        self.verify()
        specs = {
            "importer": ("importer", ["ingest"], "unrestricted"),
            "reviewer": ("reviewer", ["decide"], "unrestricted"),
            "editor": ("editor", ["edit", "publish"], "unrestricted"),
            "reader": ("reader", ["read"], "unrestricted"),
            "public": ("reader", ["read"], "public"),
            "curator": ("editor", ["edit", "publish", "read"], "unrestricted"),
            "auditor": ("editor", ["read"], "history"),
        }
        with self.connect() as conn:
            for label, (role, permissions, status) in specs.items():
                subject = "sandbox:" + label
                actor = conn.execute(
                    "SELECT id FROM gov.actor WHERE external_subject_ref=%s", (subject,)
                ).fetchone()
                if actor is None:
                    actor = conn.execute(
                        """INSERT INTO gov.actor(actor_kind,display_name,external_subject_ref)
                        VALUES('editor',%s,%s) RETURNING id""",
                        (subject, subject),
                    ).fetchone()
                self.local["actors"][label] = str(actor[0])
                for owner in sorted(set(owners)):
                    for permission in permissions:
                        if conn.execute(
                            """SELECT 1 FROM gov.permission_grant
                            WHERE actor_id=%s AND permission_code=%s AND organization_scope_value=%s""",
                            (actor[0], permission, owner),
                        ).fetchone():
                            continue
                        decision = conn.execute(
                            """INSERT INTO gov.editorial_decision(organization_id,decision_kind,
                            actor_id,rationale) VALUES(%s,'accept',%s,'Isolated lab role grant') RETURNING id""",
                            (owner, actor[0]),
                        ).fetchone()[0]
                        portal_only = label in ("public", "curator", "auditor")
                        conn.execute(
                            """INSERT INTO gov.permission_grant(actor_id,permission_code,
                            organization_scope_kind,organization_scope_value,module_scope_kind,module_scope_value,
                            object_scope_kind,operation_scope_kind,operation_scope_value,release_scope_kind,
                            data_status_scope_kind,data_status_scope_value,valid_from,valid_to_open,status,granted_by,decision_id)
                            VALUES(%s,%s,'explicit',%s,%s,%s,'unrestricted','explicit',%s,'unrestricted',%s,%s,
                            current_date - 1,true,'active',%s,%s)""",
                            (
                                actor[0],
                                permission,
                                owner,
                                "explicit" if portal_only else "unrestricted",
                                "portal" if portal_only else None,
                                permission,
                                "explicit"
                                if status != "unrestricted"
                                else "unrestricted",
                                status if status != "unrestricted" else None,
                                actor[0],
                                decision,
                            ),
                        )
            for label, (role, _, _) in specs.items():
                token = secrets.token_urlsafe(32)
                actor = self.local["actors"][label]
                conn.execute(
                    """UPDATE gov.server_session SET revoked_at=clock_timestamp()
                    WHERE actor_id=%s AND revoked_at IS NULL""",
                    (actor,),
                )
                conn.execute(
                    """INSERT INTO gov.server_session(token_hash,principal_role,actor_id,roles,
                    authorization_version,expires_at) VALUES(sha256(convert_to(%s,'UTF8')),%s,%s,%s,
                    gov.ensure_global_epoch(),clock_timestamp()+interval '24 hours')""",
                    (token, "rc_" + role, actor, [role]),
                )
                self.local["tokens"][label] = token
        self.persist()

    def portal(self, label="public"):
        user = {"curator": "editor", "auditor": "editor", "public": "reader"}.get(
            label, label
        )
        return Portal(self.dsn(user), self.local["tokens"][label])

    def api_environment(self):
        return {
            "ANDROMEDA_DATA_MODE": "db2",
            "ANDROMEDA_DB2_DSN": self.dsn("reader"),
            "ANDROMEDA_DB2_EDITOR_DSN": self.dsn("editor"),
            "ANDROMEDA_DB2_PUBLIC_TOKEN": self.local["tokens"]["public"],
        }

    def browser_environment(self):
        return {
            "DB2_EDITOR_TOKEN": self.local["tokens"]["curator"],
            "DB2_REVIEWER_TOKEN": self.local["tokens"]["auditor"],
        }
