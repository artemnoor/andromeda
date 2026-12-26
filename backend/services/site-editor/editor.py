import hashlib
import hmac
import json
import os
import sqlite3
from contextlib import closing, contextmanager
from pathlib import Path

from academic import academic_engine, register_academic_views
from sqladmin import Admin, BaseView, expose
from sqladmin.authentication import AuthenticationBackend, login_required
from starlette.applications import Starlette
from starlette.concurrency import run_in_threadpool
from starlette.middleware import Middleware
from starlette.middleware.base import BaseHTTPMiddleware
from starlette.requests import Request
from starlette.responses import (
    FileResponse,
    JSONResponse,
    PlainTextResponse,
    RedirectResponse,
)
from starlette.routing import Route

ROOT = Path(__file__).resolve().parent
DB2 = os.getenv("ANDROMEDA_DATA_MODE") == "db2"
HOST = "studio.localhost" if DB2 else "studio.andromedabmstu.ru"
PUBLIC_HOST = "localhost" if DB2 else "andromedabmstu.ru"
SITE_URL = "https://localhost/" if DB2 else "https://andromedabmstu.ru/"
if DB2 and "ANDROMEDA_DB2_WEB_PORT" in os.environ:
    web_port = int(os.environ["ANDROMEDA_DB2_WEB_PORT"])
    if not 1024 <= web_port <= 65535:
        raise RuntimeError("Invalid local web port")
    SITE_URL = f"http://127.0.0.1:{web_port}/"
ADMIN_USERNAME = "admin"
DEFAULTS = ROOT.parents[2] / "frontend/src/shared/site-content/defaults.json" if DB2 else ROOT / "defaults.json"
DEFAULT = json.loads(DEFAULTS.read_text(encoding="utf-8-sig"))
if DB2:
    copy = json.loads(DEFAULTS.with_name("db2.json").read_text(encoding="utf-8-sig"))
    DEFAULT["footer"].update(copy["footer"])
SECTIONS = {
    "comparison": "Пример сравнения",
    "guidance": "Индивидуальный подход",
    "finale": "Финальный экран",
    "custom": "Свой текстовый блок",
}
FIELDS = {
    "home": {
        "prefix": "Начало заголовка",
        "followup": "Вторая строка заголовка",
        "test": "Кнопка профтеста",
        "compare": "Кнопка сравнения",
        "comparisonTitle": "Заголовок блока сравнения",
        "guidanceTitle": "Заголовок блока подхода",
        "catalog": "Кнопка каталога",
        "customTitle": "Заголовок своего блока",
        "customBody": "Текст своего блока",
    },
    "footer": {
        "introFirst": "Первая строка",
        "introSecond": "Вторая строка",
        "description": "Описание сайта",
        "navigationTitle": "Заголовок ссылок",
        "aboutTitle": "Заголовок заметки",
        "about": "Текст заметки",
        "closing": "Заключительная строка",
    },
}
ROUTES = {item["to"]: item["label"] for item in DEFAULT["menu"]}


@contextmanager
def database():
    with (
        closing(
            sqlite3.connect(Path(os.environ["STATE_DIRECTORY"]) / "content.sqlite3")
        ) as connection,
        connection,
    ):
        connection.row_factory = sqlite3.Row
        yield connection


def secret(name):
    return (Path(os.environ["CREDENTIALS_DIRECTORY"]) / name).read_text().strip()


def password_hash(password, salt):
    return hashlib.scrypt(
        password.encode(), salt=salt, n=2**15, r=8, p=1, maxmem=64 * 1024**2
    )


class StudioBoundary(BaseHTTPMiddleware):
    async def dispatch(self, request, call_next):
        if request.url.path == "/data/site-content.json":
            return await call_next(request)
        if request.url.hostname != HOST or request.url.scheme != "https":
            return PlainTextResponse("Not found", 404)
        if (
            request.method not in ("GET", "HEAD")
            and request.headers.get("origin") != f"https://{request.url.netloc if DB2 else HOST}"
        ):
            return PlainTextResponse("Forbidden", 403)
        if (
            request.url.path == "/logout"
            and request.headers.get("sec-fetch-site") == "cross-site"
        ):
            return PlainTextResponse("Forbidden", 403)
        response = await call_next(request)
        if not request.url.path.startswith("/statics/"):
            response.headers["Cache-Control"] = "no-store"
        return response


class StudioLogin(AuthenticationBackend):
    async def login(self, request: Request) -> bool:
        async with request.form(max_fields=4) as form:
            username = form.get("username", "")
            password = form.get("password", "")
        if (
            username != ADMIN_USERNAME
            or not isinstance(password, str)
            or len(password) > 256
        ):
            return False
        salt, digest = secret("verifier").split(":")
        if not await run_in_threadpool(
            lambda: hmac.compare_digest(
                password_hash(password, bytes.fromhex(salt)).hex(), digest
            )
        ):
            return False
        request.session.clear()
        request.session["editor"] = True
        return True

    async def logout(self, request: Request) -> RedirectResponse:
        request.session.clear()
        return RedirectResponse("/login", 303)

    async def authenticate(self, request: Request) -> bool:
        return request.session.get("editor") is True


class StudioAdmin(Admin):
    @login_required
    async def index(self, request: Request):
        return RedirectResponse(request.url_for("admin:view-content"), 303)


def state():
    with database() as db:
        return db.execute("SELECT * FROM state WHERE id = 1").fetchone()


def parse_form(form):
    result = {"version": 1}
    for group, fields in FIELDS.items():
        result[group] = {}
        for key in fields:
            value = str(form.get(f"{group}.{key}", "")).strip()
            limit = 1800 if key == "customBody" else 240
            if len(value) > limit or (not value and not key.startswith("custom")):
                raise ValueError(f"Проверь длину поля «{fields[key]}».")
            result[group][key] = value

    sections = [key for key in form.getlist("section") if form.get(f"section-on.{key}")]
    if len(sections) != len(set(sections)) or any(
        key not in SECTIONS for key in sections
    ):
        raise ValueError("Проверь список блоков.")
    if "custom" in sections and not all(
        result["home"][key] for key in ("customTitle", "customBody")
    ):
        raise ValueError("Заполни заголовок и текст своего блока.")
    result["sections"] = sections

    for group in ("menu", "footerLinks"):
        paths = form.getlist(f"{group}.path")
        if len(paths) != len(ROUTES) or set(paths) != ROUTES.keys():
            raise ValueError("Проверь список ссылок.")
        result[group] = []
        for path in paths:
            if form.get(f"{group}.enabled.{path}"):
                label = str(form.get(f"{group}.label.{path}", "")).strip()
                if not 0 < len(label) <= 80:
                    raise ValueError(
                        "Подпись ссылки должна содержать от 1 до 80 символов."
                    )
                result[group].append({"to": path, "label": label})
        if not result[group]:
            raise ValueError("Оставь хотя бы одну ссылку в меню и подвале.")
    return json.dumps(result, ensure_ascii=False)


class SiteContentView(BaseView):
    name = "Содержимое сайта"
    icon = "fa-solid fa-pen-to-square"

    @expose("/content", methods=["GET", "POST"], identity="content")
    async def edit(self, request: Request):
        if request.method == "POST":
            return await self.save(request)
        return await self.form(request)

    async def form(self, request, error=None):
        row = state()
        return await self.templates.TemplateResponse(
            request,
            "editor.html",
            {
                "content": json.loads(row["draft"]),
                "fields": FIELDS,
                "sections": SECTIONS,
                "routes": ROUTES,
                "revision": row["revision"],
                "dirty": row["draft"] != row["published"],
                "site_url": SITE_URL,
                "undo": row["previous"] is not None,
                "message": request.query_params.get("status", ""),
                "error": error,
                "title": self.name,
            },
        )

    async def save(self, request: Request):
        async with request.form(max_fields=100) as form:
            try:
                revision = int(form.get("revision", ""))
                action = form.get("action")
                if action not in ("draft", "publish", "undo"):
                    raise ValueError("Неизвестное действие.")
                content = parse_form(form) if action != "undo" else None
            except ValueError as error:
                return await self.form(request, error=str(error))
        with database() as db:
            db.execute("BEGIN IMMEDIATE")
            row = db.execute("SELECT * FROM state WHERE id = 1").fetchone()
            if row["revision"] != revision:
                return PlainTextResponse(
                    "Содержимое уже изменилось. Открой редактор заново.", 409
                )
            if action == "draft":
                db.execute(
                    "UPDATE state SET draft = ?, revision = revision + 1", (content,)
                )
            elif action == "publish":
                db.execute(
                    "UPDATE state SET previous = CASE WHEN published <> ? THEN published ELSE previous END, "
                    "published = ?, draft = ?, revision = revision + 1",
                    (content, content, content),
                )
            elif row["previous"] is not None:
                db.execute(
                    "UPDATE state SET draft=previous, published=previous, previous=NULL, revision=revision+1"
                )
        return RedirectResponse(f"/content?status={action}", 303)


def public_content(request):
    if request.url.hostname != PUBLIC_HOST:
        return PlainTextResponse("Not found", 404)
    headers = {"Cache-Control": "no-cache"}
    if DB2:
        headers.update({"Cache-Control": "no-store", "X-Site-Content": "studio-db2"})
    return JSONResponse(json.loads(state()["published"]), headers=headers)


def editor_script(request):
    return FileResponse(ROOT / "editor.js", media_type="text/javascript")


def create_app():
    mode = os.getenv("ANDROMEDA_DATA_MODE", "db1")
    if mode not in {"db1", "db2"} or (mode == "db2") != DB2:
        raise RuntimeError("Invalid ANDROMEDA_DATA_MODE")
    with database() as db:
        db.execute(
            "CREATE TABLE IF NOT EXISTS state (id INTEGER PRIMARY KEY CHECK(id=1), "
            "revision INTEGER NOT NULL, draft TEXT NOT NULL, published TEXT NOT NULL, "
            "previous TEXT)"
        )
        initial = json.dumps(DEFAULT, ensure_ascii=False)
        db.execute(
            "INSERT OR IGNORE INTO state(id, revision, draft, published) VALUES (1, 0, ?, ?)",
            (initial, initial),
        )
    app = Starlette(
        middleware=[Middleware(StudioBoundary)],
        routes=[
            Route("/editor.js", editor_script),
            Route("/data/site-content.json", public_content),
        ],
    )
    if mode == "db1":
        engine = academic_engine(secret("academic-password"))
    else:
        # SQLAdmin still requires an engine for its non-academic BaseView.
        from sqlalchemy import create_engine

        engine = create_engine("sqlite://")
    admin = StudioAdmin(
        app,
        engine,
        base_url="",
        title="Андромеда",
        templates_dir=str(ROOT),
        authentication_backend=StudioLogin(
            secret("session"),
            session_cookie="__Host-andromeda-studio",
            https_only=True,
            same_site="strict",
            max_age=3600,
        ),
    )
    admin.templates.env.filters["link_labels"] = lambda links: {
        link["to"]: link["label"] for link in links
    }
    admin.add_view(SiteContentView)
    if mode == "db1":
        register_academic_views(admin, engine)
    return app
