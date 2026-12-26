"""Compose pure ingestion commands with the canonical API application use cases."""

from __future__ import annotations

import hashlib
import os
import sys
from pathlib import Path
from typing import Any

from andromeda_parser.cli import main as ingestion_main

from andromeda_ingestion_cli.proposal_workflow import (
    apply_candidate_diff,
    publication_commands,
    register_candidate_bundle,
    review_candidate_bundle,
)


class ApiIngestionOperations:
    """Adapter from ingestion's operator port to existing application services."""

    def assert_empty_active_slot(self) -> None:
        from andromeda_api.application.publication import assert_empty_active_slot

        assert_empty_active_slot()

    def get_release_status(self) -> dict[str, Any]:
        from andromeda_api.application.publication import get_release_status

        return get_release_status()

    def export_active_release_bundle(self, output_path: Path) -> dict[str, Any]:
        from andromeda_api.application.publication import export_active_release_bundle

        return export_active_release_bundle(output_path)

    def validate_import_bundle(self, input_path: Path) -> dict[str, Any]:
        from andromeda_api.application.publication import validate_import_bundle

        return validate_import_bundle(input_path)

    def project_bundle(self, input_path: Path) -> Any:
        from andromeda_api.application.importer.mapping import project_bundle

        return project_bundle(str(input_path))

    def dry_run_bundle(self, input_path: Path) -> dict[str, Any]:
        from andromeda_api.application.publication import dry_run_bundle

        return dry_run_bundle(input_path)

    def register_candidate_bundle(self, input_path: Path, *, actor: str) -> list[dict[str, Any]]:
        return register_candidate_bundle(input_path, actor=actor)

    def apply_candidate_diff(
        self,
        input_path: Path,
        report: dict[str, Any],
        *,
        actor: str,
    ) -> None:
        apply_candidate_diff(input_path, report, actor=actor)

    def review_candidate_bundle(
        self,
        candidate_path: Path,
        decisions_path: Path,
        reviewed_path: Path,
        *,
        actor: str,
    ) -> list[dict[str, Any]]:
        return review_candidate_bundle(
            candidate_path,
            decisions_path,
            reviewed_path,
            actor=actor,
        )

    def publish_reviewed_bundle(self, input_path: Path) -> dict[str, Any]:
        from getpass import getuser

        from andromeda_api.application.publication import publish_reviewed_bundle

        actor = getuser()
        proposals, idempotency_key, expected_active_release_id = publication_commands(
            input_path,
            actor=actor,
        )
        return publish_reviewed_bundle(
            input_path,
            actor=actor,
            expected_active_release_id=expected_active_release_id,
            proposals=proposals,
            idempotency_key=idempotency_key,
        )


class OfflineBundleOperations:
    """Preview the same compatibility data as db2-publish, without a writer."""

    @staticmethod
    def validate_import_bundle(input_path: Path) -> dict[str, Any]:
        from andromeda_parser.bundle import CANDIDATE_FILE
        from andromeda_release_bundles import validate_bundle

        report = validate_bundle(input_path)
        # Directory preflight cannot see the candidate marker inside a ZIP.
        if any(item["path"] == CANDIDATE_FILE for item in report["files"]):
            raise ValueError("unreviewed candidate bundle is not importer-mappable")
        return report

    @staticmethod
    def dry_run_bundle(input_path: Path) -> dict[str, Any]:
        from andromeda_api.application.compat_import import project
        from andromeda_api.application.importer.mapping import project_bundle
        from andromeda_db2.compat import canonical

        mapped = project_bundle(input_path)
        records = project(mapped)
        return {
            "outcome": "dry_run",
            "database_connection_opened": False,
            "network_requests": 0,
            "active_release_compared": False,
            "input_digest": mapped.input_digest,
            "release_key": mapped.release_key,
            "mapping": mapped.report,
            "dto_rows": len(records),
            "dto_sha256": hashlib.sha256(canonical(records).encode()).hexdigest(),
        }


def main(argv: list[str] | None = None) -> int:
    """Run the compatible command grammar through its outer application adapter."""

    args = sys.argv[1:] if argv is None else argv
    if args and args[0] == "db2-catalog":
        from andromeda_ingestion_cli.catalog_workflow import main as catalog_main

        return catalog_main(args[1:])

    mode = os.getenv("ANDROMEDA_DATA_MODE", "db1")
    if mode == "db1":
        return ingestion_main(argv, application=ApiIngestionOperations())
    if mode != "db2":
        print("Invalid data mode.", file=sys.stderr)
        return 2

    if args and args[0] not in {"list", "parse", "ingest", "-h", "--help"}:
        # Preserve the existing publication grammar, including options first.
        from andromeda_api.application.compat_import import main as db2_main

        return db2_main(args)
    return ingestion_main(
        args,
        application=OfflineBundleOperations(),
        local_only=True,
        epilog=(
            "DB 2.0: local file commands. Use db2-catalog for bound catalogue updates. "
            "Publish the approved compatibility bundle separately with andromeda-bmstu db2-publish --input PATH."
        ),
    )
