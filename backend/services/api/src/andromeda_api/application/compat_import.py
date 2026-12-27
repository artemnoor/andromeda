"""Create the v1 publication from the approved offline bundle without a legacy DB."""

from __future__ import annotations

import argparse
import json
import os
import sys
from collections import defaultdict
from datetime import datetime, timezone
from decimal import Decimal
from pathlib import Path

from .compat_profiles import profiles, taxonomy
from .importer.mapping import BRIDGE_TARGETS, MappingResult, project_bundle
from .queries import AcademicDataQueries


class _MappedBundle:
    """Supply the application's existing DTO mappers with indexed source relations."""

    def __init__(self, mapped: MappingResult):
        self.active_release_id = mapped.release_id
        # Match the NUMERIC(...,2) v1 wire representation. Never round input.
        self.tables = {
            name: [_scaled(row) for row in rows]
            if name
            in {
                "curriculum_items",
                "admission_requirement_nodes",
                "tuition_assertions",
                "historical_admission_statistics",
                "admission_statistics",
                "individual_achievement_policies",
            }
            else rows
            for name, rows in mapped.table_rows.items()
        }
        self.by_id = {
            table: {row["id"]: row for row in rows}
            for table, rows in self.tables.items()
        }
        self.by_key = mapped.ids_by_table
        self.indexes = {}
        self.reviews = defaultdict(list)
        for row in sorted(
            self.tables["manual_review_items"], key=lambda r: r["external_key"]
        ):
            for key in {row["subject_key"], row["source_key"], row["target_key"]} - {
                None
            }:
                self.reviews[key].append(row)

    def get_by_id(self, table, row_id):
        return self.by_id[table].get(row_id)

    def get(self, table, key):
        return self.get_by_id(table, self.by_key[table].get(key))

    def related(self, table, column, value, *, filters=None):
        if (table, column) not in self.indexes:
            index = defaultdict(list)
            for row in sorted(
                self.tables.get(table, []), key=lambda r: r["external_key"]
            ):
                index[row[column]].append(row)
            self.indexes[table, column] = index
        rows = self.indexes[table, column].get(value, ())
        if not filters:
            return rows
        return [row for row in rows if all(row[k] == v for k, v in filters.items())]

    def related_count(self, table, column, value):
        return len(self.related(table, column, value))

    def evidence_for(self, table, row_id):
        bridge, column = BRIDGE_TARGETS[table]
        results = []
        for link in self.related(bridge, column, row_id):
            evidence = self.get_by_id("source_evidence", link["evidence_id"])
            artifact = self.get_by_id(
                "source_artifacts", evidence["source_artifact_id"]
            )
            results.append(
                {
                    **evidence,
                    "evidence_key": evidence["external_key"],
                    "source_artifact_key": artifact["external_key"],
                    **{
                        k: artifact[k]
                        for k in ("final_url", "requested_url", "fetched_at", "sha256")
                    },
                }
            )
        return sorted(results, key=lambda x: x["evidence_key"])

    def manual_reviews_for(self, key):
        return self.reviews[key]


def _scaled(row):
    row = row.copy()
    for field in (
        "credits",
        "minimum_score",
        "maximum_score",
        "average_score",
        "score",
        "amount",
        "additional_points",
    ):
        if isinstance(value := row.get(field), Decimal):
            row[field] = value.quantize(Decimal("0.01"))
            if row[field] != value:
                raise ValueError(f"{field} cannot be represented without rounding")
    return row


def project(mapped: MappingResult) -> list[dict]:
    records = _MappedBundle(mapped)
    queries = AcademicDataQueries(records)
    specs = (
        ("directions", "directions", queries._direction),
        ("departments", "departments", queries._department),
        ("programs", "educational_programs", queries._program),
        ("plans", "study_plans", queries._study_plan),
        ("items", "curriculum_items", queries._curriculum_item),
        ("campaigns", "admission_campaigns", queries._campaign),
        ("calendar", "campaign_calendar_events", queries._calendar_event),
        ("offerings", "program_offerings", queries._offering),
        ("requirements", "admission_requirement_sets", queries._requirement_tree),
        ("tuition", "tuition_assertions", queries._tuition),
        ("admission", "admission_statistics", queries._admission_statistic),
        (
            "historical",
            "historical_admission_statistics",
            queries._historical_statistic,
        ),
        ("exams", "admission_exams", queries._exam),
        ("achievements", "individual_achievement_policies", queries._achievement),
        ("pools", "competition_pools", queries._competition_pool),
        ("quotas", "place_quota_assertions", queries._place_quota),
        ("reviews", "manual_review_items", queries._manual_review),
    )
    data = {}
    started = datetime.now(timezone.utc)
    for kind, table, convert in specs:
        data[kind] = []
        for row in sorted(
            records.tables.get(table, []), key=lambda r: r["external_key"]
        ):
            if kind == "reviews" and row["status"] != "open":
                continue
            body = convert(dict(row, ingested_at=started)).model_dump(mode="json")
            # The DB stamps temporal DTOs atomically at installation. Keep
            # transaction time out of the reproducible projection digest.
            if "ingested_at" in body:
                body["ingested_at"] = None
            data[kind].append(body)
    data["taxonomy"] = [taxonomy()]
    data["profiles"] = [
        profiles(
            data["plans"],
            data["items"],
            len(data["programs"]),
            mapped.raw_file_hashes["data/curriculum_items.jsonl"],
        )
    ]
    return [
        {"kind": kind, "external_key": row.get("external_key", "current"), "body": row}
        for kind, rows in data.items()
        for row in rows
    ]


def publish_bundle(importer_dsn: str, input_path: Path | str) -> dict:
    from andromeda_db2.compat import install

    mapped = project_bundle(input_path)
    return install(importer_dsn, mapped.input_digest, project(mapped))


def main(argv: list[str] | None = None) -> int:
    if os.getenv("ANDROMEDA_DATA_MODE") != "db2":
        print("Invalid data mode.", file=sys.stderr)
        return 2
    parser = argparse.ArgumentParser(prog="andromeda-bmstu")
    parser.add_argument("command", choices=["db2-publish"])
    parser.add_argument("--input", type=Path, required=True)
    args = parser.parse_args(argv)
    try:
        receipt = publish_bundle(os.environ["ANDROMEDA_DB2_IMPORTER_DSN"], args.input)
    except Exception as error:  # noqa: BLE001 - prevent DSN and source contents in CLI output
        print(f"Publication rejected ({type(error).__name__}).", file=sys.stderr)
        return 1
    print(json.dumps(receipt))
    return 0
