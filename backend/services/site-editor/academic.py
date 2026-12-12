import os
from urllib.parse import urlencode

from markupsafe import Markup
from sqladmin import ModelView
from sqlalchemy import URL, MetaData, Table, create_engine, func, select
from sqlalchemy.orm import registry

DATABASE_ROLE = "andromeda_studio_reader"
CATEGORY = "Академическая база"

# The displayed columns also drive search and sorting. Detail screens show the full record.
VIEWS = (
    (
        "educational_programs",
        "Программы",
        ("code", "name", "campus_scope"),
        ("code", "name"),
    ),
    (
        "study_plans",
        "Учебные планы",
        ("profile_code", "profile_name_in_plan", "education_year", "status"),
        ("profile_code", "profile_name_in_plan"),
    ),
    (
        "curriculum_items",
        "Дисциплины и часы",
        (
            "program_code",
            "discipline_name",
            "semester",
            "hours",
            "credits",
            "assessment_type",
        ),
        ("program_code", "program_name", "discipline_name"),
    ),
    (
        "catalog_courses",
        "Предметы из каталога",
        ("program_code", "name", "description_status"),
        ("program_code", "program_name", "name"),
    ),
    ("directions", "Направления", ("code", "name", "degree_label"), ("code", "name")),
    (
        "departments",
        "Кафедры",
        ("official_code", "name", "faculty_name"),
        ("official_code", "name"),
    ),
    (
        "educational_program_departments",
        "Кафедры программ",
        ("program_code", "department_code", "department_name", "verification_status"),
        ("program_code", "program_name", "department_code", "department_name"),
    ),
    (
        "admission_campaigns",
        "Приёмные кампании",
        ("year", "title", "education_level"),
        ("title",),
    ),
    (
        "program_offerings",
        "Предложения приёма",
        ("year", "direction_code", "department_code", "study_form"),
        ("direction_code", "department_code"),
    ),
    ("admission_exams", "Вступительные испытания", ("code", "name"), ("code", "name")),
    (
        "admission_requirement_sets",
        "Требования к поступлению",
        ("direction_code", "applicant_category_text", "validation"),
        ("direction_code", "applicant_category_text"),
    ),
    (
        "admission_requirement_nodes",
        "Предметы и минимальные баллы",
        ("direction_code", "subject_code", "minimum_score", "is_choice"),
        ("direction_code", "subject_code"),
    ),
    (
        "competition_pools",
        "Конкурсные группы",
        ("year", "direction_code", "funding_type_code", "quota_type_code", "places"),
        ("direction_code", "department_code", "funding_type_code"),
    ),
    (
        "place_quota_assertions",
        "Места и квоты",
        ("external_key", "places", "scope_level"),
        ("external_key",),
    ),
    (
        "admission_statistics",
        "Статистика приёма",
        ("admission_year", "direction_code", "score", "funding_type_code"),
        ("direction_code",),
    ),
    (
        "tuition_assertions",
        "Стоимость обучения",
        ("direction_code", "direction_name", "amount", "academic_year_label"),
        ("direction_code", "direction_name"),
    ),
    (
        "source_artifacts",
        "Источники",
        ("source_type", "final_url", "fetched_at", "status_code"),
        ("final_url",),
    ),
    (
        "source_evidence",
        "Подтверждения и ссылки на источники",
        ("field_path", "locator", "verification_status"),
        ("field_path",),
    ),
    (
        "active_release",
        "Активный выпуск",
        ("release_key", "committed_at", "schema_revision"),
        (),
    ),
)


def academic_engine(password):
    return create_engine(
        URL.create(
            "postgresql+psycopg",
            username=DATABASE_ROLE,
            password=password,
            host="127.0.0.1",
            database=os.environ["STUDIO_ACADEMIC_DATABASE"],
        ),
        connect_args={
            "options": "-c default_transaction_read_only=on -c statement_timeout=15000"
        },
        pool_size=3,
        max_overflow=0,
        pool_pre_ping=True,
    )


def with_program_context(tables):
    programs, plans = tables["educational_programs"], tables["study_plans"]
    items, courses = tables["curriculum_items"], tables["catalog_courses"]
    departments, memberships = (
        tables["departments"],
        tables["educational_program_departments"],
    )
    nodes, requirements = (
        tables["admission_requirement_nodes"],
        tables["admission_requirement_sets"],
    )
    return {
        "curriculum_items": select(
            items,
            func.coalesce(programs.c.code, plans.c.profile_code).label("program_code"),
            func.coalesce(programs.c.name, plans.c.profile_name_in_plan).label(
                "program_name"
            ),
        )
        .select_from(
            items.join(plans, items.c.study_plan_id == plans.c.id).outerjoin(
                programs, plans.c.program_id == programs.c.id
            )
        )
        .subquery(),
        "catalog_courses": select(
            courses,
            programs.c.code.label("program_code"),
            programs.c.name.label("program_name"),
        )
        .select_from(courses.outerjoin(programs, courses.c.program_id == programs.c.id))
        .subquery(),
        "educational_program_departments": select(
            memberships,
            programs.c.code.label("program_code"),
            programs.c.name.label("program_name"),
            departments.c.official_code.label("department_code"),
            departments.c.name.label("department_name"),
        )
        .select_from(
            memberships.outerjoin(
                programs, memberships.c.program_id == programs.c.id
            ).outerjoin(departments, memberships.c.department_id == departments.c.id)
        )
        .subquery(),
        "admission_requirement_nodes": select(
            nodes,
            requirements.c.direction_code,
        )
        .select_from(
            nodes.outerjoin(
                requirements, nodes.c.requirement_set_id == requirements.c.id
            )
        )
        .subquery(),
    }


def program_details(model, attribute):
    code = getattr(model, attribute)
    if not code:
        return ""
    query = urlencode({"search": code})
    return Markup(
        '{} · <a href="/study-plans/list?{}">Учебные планы</a> · '
        '<a href="/curriculum-items/list?{}">Дисциплины и часы</a> · '
        '<a href="/catalog-courses/list?{}">Предметы из каталога</a>'
    ).format(code, query, query, query)


def register_academic_views(admin, engine):
    metadata = MetaData(schema="academic_read")
    tables = {name: Table(name, metadata, autoload_with=engine) for name, *_ in VIEWS}
    with_context = with_program_context(tables)
    mapper = registry()
    for name, title, columns, searchable in VIEWS:
        selectable = with_context.get(name, tables[name])
        model = type("".join(word.title() for word in name.split("_")), (), {})
        mapper.map_imperatively(model, selectable, primary_key=[selectable.c.id])

        class AcademicView(ModelView, model=model):
            name_plural = title
            category = CATEGORY
            column_list = columns
            column_searchable_list = searchable
            column_sortable_list = columns
            can_create = False
            can_edit = False
            can_delete = False
            can_export = False

        if name == "educational_programs":
            AcademicView.column_formatters_detail = {"code": program_details}
        admin.add_view(AcademicView)
