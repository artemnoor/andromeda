"""Private, read-only SQLAdmin for the active Andromeda academic release."""

import os
from hashlib import scrypt
from hmac import compare_digest
from pathlib import Path

from sqladmin import Admin, ModelView
from sqladmin.authentication import AuthenticationBackend
from sqlalchemy import URL, MetaData, Table, create_engine
from sqlalchemy.orm import registry
from starlette.applications import Starlette
from starlette.concurrency import run_in_threadpool
from starlette.middleware import Middleware
from starlette.middleware.trustedhost import TrustedHostMiddleware
from starlette.requests import Request

ADMIN_USER = "admin"
DATABASE_ROLE = "andromeda_sqladmin"

VIEWS = (
    (
        "active_release",
        "Выпуск",
        ("release_key", "committed_at", "schema_revision"),
        (),
    ),
    (
        "educational_programs",
        "Программы",
        ("code", "name", "campus_scope"),
        ("code", "name"),
    ),
    ("directions", "Направления", ("code", "name", "degree_label"), ("code", "name")),
    (
        "departments",
        "Кафедры",
        ("official_code", "name", "faculty_name"),
        ("official_code", "name"),
    ),
    (
        "admission_campaigns",
        "Кампании",
        ("year", "title", "education_level"),
        ("title",),
    ),
    (
        "program_offerings",
        "Предложения",
        ("year", "direction_code", "department_code", "study_form"),
        ("direction_code", "department_code"),
    ),
    (
        "admission_statistics",
        "Статистика приёма",
        ("admission_year", "direction_code", "score", "funding_type_code"),
        ("direction_code",),
    ),
    (
        "place_quota_assertions",
        "Места и квоты",
        ("external_key", "places", "scope_level"),
        ("external_key",),
    ),
    (
        "study_plans",
        "Учебные планы",
        ("profile_code", "profile_name_in_plan", "education_year", "status"),
        ("profile_code", "profile_name_in_plan"),
    ),
    (
        "source_artifacts",
        "Источники",
        ("source_type", "final_url", "fetched_at", "status_code"),
        ("final_url",),
    ),
)


def password_digest(password: str, salt: bytes) -> bytes:
    return scrypt(password.encode(), salt=salt, n=2**15, r=8, p=1, maxmem=64 * 1024**2)


class AdminLogin(AuthenticationBackend):
    def __init__(self, session_key: str, verifier: str):
        super().__init__(
            session_key,
            session_cookie="andromeda_admin_session",
            max_age=3600,
            same_site="strict",
            path="/console",
        )
        salt, digest = verifier.split(":")
        self.salt = bytes.fromhex(salt)
        self.digest = bytes.fromhex(digest)

    async def login(self, request: Request) -> bool:
        if (
            request.headers.get("origin")
            != f"{request.url.scheme}://{request.url.netloc}"
        ):
            return False

        async with request.form(max_fields=4) as form:
            username = form.get("username")
            password = form.get("password")
        if (
            not isinstance(username, str)
            or not isinstance(password, str)
            or len(password) > 256
        ):
            return False

        digest = await run_in_threadpool(password_digest, password, self.salt)
        if username != ADMIN_USER or not compare_digest(digest, self.digest):
            return False

        request.session.clear()
        request.session["user_id"] = ADMIN_USER
        return True

    async def logout(self, request: Request) -> bool:
        request.session.clear()
        return True

    async def authenticate(self, request: Request) -> bool:
        return request.session.get("user_id") == ADMIN_USER


def create_app() -> Starlette:
    mode = os.getenv("ANDROMEDA_DATA_MODE", "db1")
    dsn = os.getenv("ANDROMEDA_DB2_DSN", "").strip()
    if mode != "db1" and not (mode == "db2" and dsn):
        raise RuntimeError(
            "academic_read is a DB 1.0 view. Use the DB 2.0 catalog and history API."
        )
    credentials = Path(os.environ["CREDENTIALS_DIRECTORY"])
    app = Starlette(
        middleware=[
            Middleware(
                TrustedHostMiddleware,
                allowed_hosts=["localhost", "127.0.0.1"],
                www_redirect=False,
            )
        ]
    )

    def authentication():
        key = (credentials / "session-key").read_text().strip()
        if mode == "db2" and not key:
            raise RuntimeError("Empty SQLAdmin session key")
        return AdminLogin(key, (credentials / "password-verifier").read_text().strip())

    if mode == "db2":
        if __package__:
            from .db2_console import mount_console
        else:
            from db2_console import mount_console

        mount_console(app, authentication(), dsn, VIEWS)
        return app

    engine = create_engine(
        URL.create(
            "postgresql+psycopg",
            username=DATABASE_ROLE,
            database=os.environ["SQLADMIN_DATABASE"],
            query={"host": "/var/run/postgresql"},
        ),
        connect_args={
            "options": "-c default_transaction_read_only=on -c statement_timeout=15000"
        },
        pool_size=3,
        max_overflow=0,
        pool_pre_ping=True,
    )
    admin = Admin(
        app,
        engine,
        base_url="/console",
        title="Андромеда · Академические данные",
        authentication_backend=authentication(),
    )
    mapper = registry()
    metadata = MetaData(schema="academic_read")
    for view, title, columns, searchable in VIEWS:
        table = Table(view, metadata, autoload_with=engine)
        model = type("".join(word.title() for word in view.split("_")), (), {})
        mapper.map_imperatively(model, table, primary_key=[table.c.id])

        class ReadView(ModelView, model=model):
            name = title
            name_plural = title
            column_list = columns
            column_searchable_list = searchable
            column_sortable_list = columns
            can_create = False
            can_edit = False
            can_delete = False
            can_export = False

        admin.add_view(ReadView)

    return app
