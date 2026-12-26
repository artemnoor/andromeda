"""Transparent, provisional BMSTU profiles, independent of the missing label archive.

Each defined subject title contributes only its observed semester hours. Unknown
titles and missing hours do not contribute. The counts distinguish exclusions
from unclassified rows. These title matches are not approved classifications.
"""

from __future__ import annotations

from collections import Counter, defaultdict

from andromeda_contracts.api.v1.models import SubjectTaxonomyRecord

from .classification.taxonomy import CATEGORIES, TAXONOMY_KEY, TAXONOMY_VERSION

METHOD = "title-rules-v1"
TITLES = {
    "01": (
        "Математический анализ",
        "Аналитическая геометрия",
        "Начертательная геометрия",
        "Кратные интегралы, теория поля и ряды",
        "Интегралы и дифференциальные уравнения",
        "Линейная алгебра и функции нескольких переменных",
        "Вычислительная математика",
        "Теория вероятностей и математическая статистика",
        "Дискретная математика",
        "Линейная алгебра",
        "Уравнения математической физики",
        "Теория вероятностей",
    ),
    "02": ("Физика", "Химия", "Общая физика", "Основы оптики", "Квантовая физика"),
    "03": (
        "Информатика",
        "Спецглавы по информатике",
        "Алгоритмы и структуры данных",
        "Основы программирования",
        "Программирование",
        "Объектно-ориентированное программирование",
    ),
    "04": (
        "Базы данных",
        "Машинное обучение",
        "Анализ данных",
        "Математическое моделирование",
    ),
    "05": ("Операционные системы", "Компьютерные сети", "Сети и телекоммуникации"),
    "06": ("Информационная безопасность", "Основы информационной безопасности"),
    "07": ("Электротехника", "Электроника", "Электротехника и электроника"),
    "08": ("Теория автоматического управления", "Основы робототехники"),
    "09": (
        "Теоретическая механика",
        "Сопротивление материалов",
        "Теория механизмов и машин",
        "Прикладная механика и основы конструирования",
        "Детали машин",
        "Детали машин. Курсовой проект",
    ),
    "10": (
        "Материаловедение",
        "Технология конструкционных материалов",
        "Технология машиностроения",
    ),
    "11": ("Основы ракетной техники", "Конструкция автомобилей"),
    "12": (
        "Инженерная и компьютерная графика",
        "Инженерная графика",
        "Компьютерная графика",
    ),
    "13": (
        "Производственный менеджмент",
        "Управление техническими проектами",
        "Экономическая теория и финансовая грамотность",
        "Экономика",
        "Менеджмент",
    ),
    "14": (
        "Иностранный язык",
        "История России",
        "Философия",
        "История науки и техники",
        "Основы российской государственности",
        "Русский язык в деловой коммуникации",
        "Основы эффективной коммуникации и конфликтологии",
    ),
    "15": (
        "Безопасность жизнедеятельности",
        "Основы современного права России",
        "Экологическая и производственная безопасность",
        "Правоведение",
    ),
    "16": (
        "Научно-исследовательская работа",
        "Подготовка и защита ВКР",
        "Преддипломная практика",
        "Научно-исследовательская практика",
        "Эксплуатационная практика",
        "Проектно-конструкторская практика",
        "Технологическая практика",
        "Проектно-технологическая практика",
        "Непрерывная научно-производственная практика",
    ),
}
CATEGORY = {title: code for code, titles in TITLES.items() for title in titles}
ACTIVITIES = ("lecture_hours", "practice_hours", "lab_hours", "self_study_hours")


def taxonomy() -> dict:
    return SubjectTaxonomyRecord(
        taxonomy_key=TAXONOMY_KEY,
        taxonomy_version=TAXONOMY_VERSION,
        name="Предметные категории МГТУ",
        description=(
            "Дополнительная предметная классификация по 16 категориям, "
            "заданным пользователем; не заменяет taxonomy-22.v1 Andromeda."
        ),
        categories=[
            {
                "category_code": code,
                "ordinal": index,
                "name": name,
                "definition": definition,
            }
            for index, (code, name, definition) in enumerate(CATEGORIES, 1)
        ],
    ).model_dump(mode="json")


def _aggregate(plan: dict, rows: list[dict]) -> dict:
    hours = Counter()
    activity = Counter()
    complete = True
    assigned = unknown = 0
    for row in rows:
        if (
            row["workload_scope"] in {"optional", "non_credit"}
            or row["general_education_category"]
        ):
            continue
        category = CATEGORY.get(row["discipline_name"])
        value = row["hours"]
        if not category or value is None or float(value) <= 0:
            unknown += 1
            continue
        hours[category] += float(value)
        assigned += 1
        for field in ACTIVITIES:
            amount = row[field]
            if amount is None or float(amount) < 0:
                complete = False
            else:
                activity[field] += float(amount)
    if not assigned or len(rows) != plan["item_count"]:
        raise ValueError("unscorable or incomplete BMSTU profile")
    total = sum(hours.values())
    denominator = sum(activity.values())
    return {
        "program_key": plan["program_key"],
        "plan_key": plan["external_key"],
        "plan_item_count": len(rows),
        "excluded_rows": len(rows) - assigned,
        "unmapped_rows": unknown,
        "total_hours": total,
        "assigned_hours": total,
        "classified_rows": 0,
        "assigned_rows": assigned,
        "review_rows": assigned,
        "category_hours": dict(hours),
        "activity_shares": {k: v / denominator for k, v in activity.items()}
        if complete and denominator
        else {},
    }


def profiles(plan_rows, items, count, source_digest) -> dict:
    by_plan = defaultdict(list)
    for row in items:
        by_plan[row["study_plan_key"]].append(row)
    result = [
        _aggregate(plan, by_plan[plan["external_key"]])
        for plan in plan_rows
        if plan["status"] == "parsed" and plan["profile_link_status"] == "verified"
    ]
    if len({p["program_key"] for p in result}) != len(result):
        raise ValueError("the BMSTU compatibility bundle requires unique plans")
    return {
        "schema_version": 2,
        "method": METHOD,
        "taxonomy": {
            "taxonomy_key": TAXONOMY_KEY,
            "taxonomy_version": TAXONOMY_VERSION,
        },
        "source_curriculum_sha256": source_digest,
        "program_count": count,
        "selected_plan_count": len(result),
        "unavailable_program_count": count - len(result),
        "total_curriculum_rows": sum(p["plan_item_count"] for p in result),
        **{
            k: sum(p[k] for p in result)
            for k in (
                "classified_rows",
                "assigned_rows",
                "review_rows",
                "unmapped_rows",
            )
        },
        "profiles": result,
    }
