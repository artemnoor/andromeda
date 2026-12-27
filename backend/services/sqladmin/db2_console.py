"""Private SQLAdmin list routes backed by the local BMSTU compatibility SDK."""

from decimal import Decimal
from pathlib import Path
from urllib.parse import urlencode

from andromeda_db2.compat import CompatibilityUnavailable, snapshot
from andromeda_db2.portal import check_local_dsn
from anyio import from_thread
from jinja2 import Environment, FileSystemLoader, StrictUndefined
from starlette.concurrency import run_in_threadpool
from starlette.requests import Request
from starlette.responses import HTMLResponse, RedirectResponse
from starlette.routing import Route, Router

KINDS = {
    "educational_programs": "programs",
    "directions": "directions",
    "departments": "departments",
    "admission_campaigns": "campaigns",
    "program_offerings": "offerings",
    "admission_statistics": "admission",
    "place_quota_assertions": "quotas",
    "study_plans": "plans",
}
LABELS = {
    "release_key": "Код выпуска",
    "activated_at": "Опубликован",
    "schema_revision": "Версия проекции",
    "source_bundle_sha256": "SHA-256 пакета",
    "reconciliation_status": "Сверка",
    "external_key": "Ключ записи",
    "code": "Код",
    "name": "Название",
    "campus_scope": "Кампус",
    "degree_label": "Степень",
    "official_code": "Код кафедры",
    "faculty_name": "Факультет",
    "year": "Год",
    "title": "Название",
    "education_level": "Уровень образования",
    "direction_code": "Направление",
    "department_code": "Кафедра",
    "study_form": "Форма обучения",
    "score": "Балл",
    "funding_type": "Финансирование",
    "places": "Места",
    "scope_level": "Область действия",
    "profile_code": "Код профиля",
    "profile_name_in_plan": "Профиль",
    "academic_year": "Учебный год",
    "status": "Статус",
}
ALIASES = {
    "committed_at": "activated_at",
    "admission_year": "year",
    "funding_type_code": "funding_type",
    "education_year": "academic_year",
}
PAGE = 50
TEMPLATE = Environment(
    loader=FileSystemLoader(Path(__file__).parent),
    autoescape=True,
    undefined=StrictUndefined,
).get_template("console.html")


def render(status=200, **context):
    return HTMLResponse(
        TEMPLATE.render(**context),
        status_code=status,
        headers={
            "Cache-Control": "private, no-store",
            "Content-Security-Policy": "default-src 'none'; style-src 'unsafe-inline'; frame-ancestors 'none'; form-action 'self'; base-uri 'none'",
            "Referrer-Policy": "no-referrer",
        },
    )


def records(reader, kind):
    """The SDK includes one lookahead row. Keep only the displayed fields later."""
    after = None
    while True:
        batch = reader.read(kind, {}, None, after, 100)["items"]
        yield from batch[:100]
        if len(batch) <= 100:
            return
        after = batch[99]["external_key"]


def rows_for(reader, view):
    if view == "active_release":
        yield reader.metadata
        return
    kind = KINDS[view]
    if kind == "offerings":
        # v1 carries campaign_key, not a denormalized year.
        years = {
            row["external_key"]: row["year"] for row in records(reader, "campaigns")
        }
        for row in records(reader, kind):
            yield dict(row, year=years.get(row["campaign_key"]))
    else:
        yield from records(reader, kind)


def listing(reader, view, fields, params):
    key = "release_key" if view == "active_release" else "external_key"
    columns = list(dict.fromkeys([key, *(ALIASES.get(f, f) for f in fields)]))
    if view == "active_release":
        columns.extend(["source_bundle_sha256", "reconciliation_status"])
    sort = params.get("sortBy", key)
    direction = params.get("sort", "asc")
    search = params.get("search", "").strip()
    page = params.get("page", "1")
    if (
        sort not in columns
        or direction not in ("asc", "desc")
        or len(search) > 200
        or not page.isdecimal()
        or len(page) > 6
        or int(page) < 1
    ):
        raise InvalidQuery
    page = int(page)
    needle = search.casefold()
    rows = []
    for row in rows_for(reader, view):
        values = {f: row[f] for f in columns}
        if not needle or any(
            needle in str(v).casefold() for v in values.values() if v is not None
        ):
            rows.append(values)

    def order(row):
        value = row[sort]
        if value is None:
            return (True, None)
        return (
            False,
            Decimal(str(value))
            if sort in ("places", "score", "year")
            else str(value).casefold(),
        )

    rows.sort(key=order, reverse=direction == "desc")
    offset = PAGE * (page - 1)

    def link(column, order, number=1):
        return "?" + urlencode(
            {"search": search, "sortBy": column, "sort": order, "page": number}
        )

    return {
        "columns": columns,
        "labels": LABELS,
        "rows": rows[offset : offset + PAGE],
        "total": len(rows),
        "page": page,
        "search": search,
        "sort": sort,
        "direction": direction,
        "previous": link(sort, direction, page - 1) if page > 1 else None,
        "following": link(sort, direction, page + 1)
        if offset + PAGE < len(rows)
        else None,
        "link": link,
    }


class InvalidQuery(Exception):
    pass


def mount_console(app, login, dsn, views):
    check_local_dsn(dsn)
    menu = {
        name.replace("_", "-"): (name, title, fields)
        for name, title, fields, _ in views
    }

    async def sign_in(request):
        if request.method == "POST":
            if await login.login(request):
                return RedirectResponse("/console/", 303)
            return render(401, login=True, error="Не удалось войти")
        return render(login=True, error=None)

    async def sign_out(request):
        await login.logout(request)
        return RedirectResponse("/console/login", 303)

    class Console:
        async def __call__(self, scope, receive, send):
            request = Request(scope)
            if not await login.authenticate(request):
                return await RedirectResponse("/console/login", 303)(
                    scope, receive, send
                )
            slug = request.path_params.get("identity", "active-release")
            if slug not in menu:
                return await HTMLResponse("Раздел не найден", 404)(scope, receive, send)
            view, title, fields = menu[slug]
            context = {"login": False, "title": title, "menu": menu, "slug": slug}

            def deliver():
                # Keep the transaction on one worker through the last ASGI send.
                sending = False
                try:
                    with snapshot(dsn) as reader:
                        table = (
                            None
                            if view == "source_artifacts"
                            else listing(reader, view, fields, request.query_params)
                        )
                        response = render(
                            **context,
                            release=reader.metadata["release_key"],
                            table=table,
                            error=None,
                        )
                        sending = True
                        return from_thread.run(response, scope, receive, send)
                except InvalidQuery:
                    response = render(
                        400, **context, error="Проверьте параметры поиска и сортировки."
                    )
                except CompatibilityUnavailable:
                    if sending:
                        raise
                    response = render(
                        503,
                        **context,
                        error="Выпуск МГТУ недоступен. Проверьте публикацию и подключение.",
                    )
                return from_thread.run(response, scope, receive, send)

            await run_in_threadpool(deliver)

    routes = [
        Route("/login", sign_in, methods=["GET", "POST"]),
        Route("/logout", sign_out, methods=["POST"]),
        Route("/", Console(), methods=["GET"]),
        Route("/{identity}/list", Console(), methods=["GET"]),
    ]
    app.mount("/console", Router(routes=routes, middleware=login.middlewares))
