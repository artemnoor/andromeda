"""Reproducible BMSTU public academic core adapter for Stage 05.1.

Source: artemnoor/andromeda commit 70d780f3d0c59f3ca2b6b8428136d039af93cfd7.
Pinned files (SHA-256 verified before any database write):
  * universities.jsonl, departments.jsonl, directions.jsonl,
    educational_programs.jsonl, program_offerings.jsonl
  * classification/taxonomy.py and ontology/discipline.py (two separate taxonomies)
The adapter only imports the Stage 05.1 academic slice; other bundle families
(admission plans, pools, tuition, curriculum items, statistics, etc.) are left
untouched for later stages.
"""
from __future__ import annotations

import ast
import hashlib
import json
import os
import subprocess
import uuid
from contextlib import ExitStack
from dataclasses import dataclass
from datetime import UTC, datetime
from pathlib import Path
from typing import Any

from psycopg.pq import TransactionStatus
from psycopg.types.json import Jsonb

from andromeda_db2._query import query_rows
from andromeda_db2.intake import RunWriter, claim_run

SOURCE_REVISION = "70d780f3d0c59f3ca2b6b8428136d039af93cfd7"
SOURCE_COMMIT_TIME = datetime(2026, 12, 12, 9, 2, 52, tzinfo=UTC)
ADAPTER_VERSION = "bmstu-academic-core-05.1.1-v1"
BMSTU_ORGANIZATION_ID = str(uuid.uuid5(uuid.NAMESPACE_DNS, "bmstu.ru"))
UNIVERSITY_EXTERNAL_KEY = "university:bmstu"
CAMPUS_EXTERNAL_KEY = "location-scope:bmstu:head-moscow"

PINNED_FILES = {
    "backend/data/bmstu-2026/data/universities.jsonl": "3566b20c41116409fd66a8b16a35e6241fdafc58ac4c097cc57fbd52747ca053",
    "backend/data/bmstu-2026/data/departments.jsonl": "10abbd29a41bf4f6e67f8010563eee03937b707b0b5bbe7c606ae6fa4f4e6922",
    "backend/data/bmstu-2026/data/directions.jsonl": "72288c051e0b662903d6fd823385d8c92dc056b75efcb8f5b7b2f937940974af",
    "backend/data/bmstu-2026/data/educational_programs.jsonl": "bb80c9335e33a5f0072692836eb574d91a002286ab298451bbc39530cab0bf71",
    "backend/data/bmstu-2026/data/program_offerings.jsonl": "fbd7315407cf7fe80b4bc66f3ceccc6543339777a0448c6c41bab44cc964fc2a",
    "backend/services/api/src/andromeda_api/application/classification/taxonomy.py": "d15936465b20051c57655de7755f9f4172e3a54702fa39dcc675e169c1607f8c",
    "backend/domain/src/andromeda_ontology/ontology/discipline.py": "26e19848f6d711d2e558f7d367fd9bbc08b6470e823baf83479a34cb7e1b5059",
}

DATA_PATHS = {
    "universities": "backend/data/bmstu-2026/data/universities.jsonl",
    "departments": "backend/data/bmstu-2026/data/departments.jsonl",
    "directions": "backend/data/bmstu-2026/data/directions.jsonl",
    "educational_programs": "backend/data/bmstu-2026/data/educational_programs.jsonl",
    "program_offerings": "backend/data/bmstu-2026/data/program_offerings.jsonl",
}
TAXONOMY_PATHS = {
    "bmstu-subject-domain-16": "backend/services/api/src/andromeda_api/application/classification/taxonomy.py",
    "taxonomy-22": "backend/domain/src/andromeda_ontology/ontology/discipline.py",
}
PUBLIC_URL = f"https://github.com/artemnoor/andromeda/blob/{SOURCE_REVISION}/"


class SourceIntegrityError(RuntimeError):
    pass


@dataclass
class LoadedBundle:
    product_root: Path
    file_bytes: dict[str, bytes]
    file_hashes: dict[str, str]
    rows: dict[str, list[tuple[int, dict[str, Any], str]]]
    keyed: dict[str, dict[str, tuple[int, dict[str, Any], str]]]
    taxonomies: dict[str, dict[str, Any]]
    bundle_digest: str


def default_product_root() -> Path:
    """Resolve the pinned checkout explicitly when the SDK lives in a wheel."""
    configured = os.environ.get("ANDROMEDA_DB2_PRODUCT_ROOT")
    if configured is not None:
        root = Path(configured)
        if not root.is_absolute() or not root.is_dir():
            raise SourceIntegrityError("ANDROMEDA_DB2_PRODUCT_ROOT must be an absolute directory")
        return root.resolve()
    module = Path(__file__).resolve()
    if module.parent.parent.parent.parts[-2:] != ("backend", "db_v2"):
        raise SourceIntegrityError(
            "pass product_root or set ANDROMEDA_DB2_PRODUCT_ROOT for the installed SDK"
        )
    return module.parents[4]


def _parse_time(value: str | None) -> datetime:
    if not value:
        return SOURCE_COMMIT_TIME
    try:
        dt = datetime.fromisoformat(value)
    except (TypeError, ValueError):
        return SOURCE_COMMIT_TIME
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=UTC)
    return dt.astimezone(UTC)


def parse_taxonomies(taxonomy16_bytes: bytes, taxonomy22_bytes: bytes) -> dict[str, dict[str, Any]]:
    tree16 = ast.parse(taxonomy16_bytes.decode("utf-8"))
    key = "bmstu-subject-domain-16"
    version = "v1"
    categories16 = None
    for node in tree16.body:
        target = None
        value = None
        if isinstance(node, ast.Assign):
            target = node.targets[0] if len(node.targets) == 1 else None
            value = node.value
        elif isinstance(node, ast.AnnAssign):
            target = node.target
            value = node.value
        if isinstance(target, ast.Name):
            if target.id == "TAXONOMY_KEY":
                key = ast.literal_eval(value)
            elif target.id == "TAXONOMY_VERSION":
                version = ast.literal_eval(value)
            elif target.id == "CATEGORIES":
                categories16 = ast.literal_eval(value)
    if not categories16 or len(categories16) != 16:
        raise SourceIntegrityError("taxonomy-16 CATEGORIES parse failed")
    cat16 = [
        {"code": code, "name": name, "definition": definition, "ordinal": idx}
        for idx, (code, name, definition) in enumerate(categories16, 1)
    ]
    tree22 = ast.parse(taxonomy22_bytes.decode("utf-8"))
    enum_map: dict[str, str] = {}
    definitions = None
    for node in tree22.body:
        if isinstance(node, ast.ClassDef) and node.name == "DisciplineAreaCode":
            for item in node.body:
                if isinstance(item, ast.Assign) and isinstance(item.targets[0], ast.Name):
                    enum_map[item.targets[0].id] = ast.literal_eval(item.value)
        target = None
        value = None
        if isinstance(node, ast.Assign):
            target = node.targets[0] if len(node.targets) == 1 else None
            value = node.value
        elif isinstance(node, ast.AnnAssign):
            target = node.target
            value = node.value
        if isinstance(target, ast.Name) and target.id == "_AREA_DEFINITIONS":
            definitions = value
    if not definitions or len(definitions.elts) != 22:
        raise SourceIntegrityError("taxonomy-22 definitions parse failed")
    cat22 = []
    for call in definitions.elts:
        if not isinstance(call, ast.Call) or len(call.args) < 4:
            raise SourceIntegrityError("taxonomy-22 definition shape invalid")
        code_attr = call.args[0].attr  # DisciplineAreaCode.MEMBER
        code = enum_map[code_attr]
        name = ast.literal_eval(call.args[1])
        definition = ast.literal_eval(call.args[2])
        ordinal = ast.literal_eval(call.args[3])
        cat22.append({"code": code, "name": name, "definition": definition, "ordinal": ordinal})
    return {
        "bmstu-subject-domain-16": {
            "key": key,
            "version": version,
            "categories": cat16,
        },
        "taxonomy-22": {
            "key": "taxonomy-22",
            "version": "taxonomy-22.v1",
            "categories": cat22,
        },
    }


def load_bundle(product_root: Path | str | None = None, *, strict_git: bool = True) -> LoadedBundle:
    root = Path(product_root) if product_root is not None else default_product_root()
    if strict_git and (root / ".git").exists():
        try:
            head = subprocess.check_output(
                ["git", "rev-parse", "HEAD"], cwd=str(root), text=True, stderr=subprocess.DEVNULL
            ).strip()
            ancestor = subprocess.run(
                ["git", "merge-base", "--is-ancestor", SOURCE_REVISION, head],
                cwd=str(root),
                check=False,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            ).returncode == 0
        except Exception as exc:
            raise SourceIntegrityError(f"cannot inspect product git HEAD: {exc}") from exc
        if not ancestor:
            # The implementation branch must descend from the pinned source revision.
            has_pinned = subprocess.run(
                ["git", "cat-file", "-e", f"{SOURCE_REVISION}^{{commit}}"],
                cwd=str(root),
                check=False,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            ).returncode == 0
            if not has_pinned:
                raise SourceIntegrityError(
                    f"product repository does not contain pinned source revision {SOURCE_REVISION}"
                )
    file_bytes: dict[str, bytes] = {}
    file_hashes: dict[str, str] = {}
    for rel, expected in PINNED_FILES.items():
        path = root / rel
        if not path.exists():
            raise SourceIntegrityError(f"pinned source file is missing: {rel}")
        raw = path.read_bytes()
        # Canonical pinned source bytes are LF-normalized git blob bytes of SOURCE_REVISION.
        # A git checkout on Windows may represent the same blob as CRLF; normalize only
        # complete CRLF pairs and reject lone CR bytes, never arbitrary content changes.
        if b"\r" in raw:
            if raw.count(b"\r") != raw.count(b"\r\n"):
                raise SourceIntegrityError(f"pinned source contains lone CR: {rel}")
            data = raw.replace(b"\r\n", b"\n")
        else:
            data = raw
        actual = hashlib.sha256(data).hexdigest()
        if actual != expected:
            raise SourceIntegrityError(f"source digest mismatch for {rel}: {actual} != {expected}")
        file_bytes[rel] = data
        file_hashes[rel] = actual
    rows: dict[str, list[tuple[int, dict[str, Any], str]]] = {}
    keyed: dict[str, dict[str, tuple[int, dict[str, Any], str]]] = {}
    for family, rel in DATA_PATHS.items():
        parsed: list[tuple[int, dict[str, Any], str]] = []
        mapping: dict[str, tuple[int, dict[str, Any], str]] = {}
        text = file_bytes[rel].decode("utf-8-sig")
        for line_no, line in enumerate(text.splitlines(), 1):
            if not line.strip():
                continue
            obj = json.loads(line)
            item = (line_no, obj, line)
            parsed.append(item)
            key = obj.get("external_key")
            if not key:
                raise SourceIntegrityError(f"missing external_key in {family} line {line_no}")
            if key in mapping:
                raise SourceIntegrityError(f"duplicate external_key {key} in {family}")
            mapping[key] = item
        rows[family] = parsed
        keyed[family] = mapping
    taxonomies = parse_taxonomies(
        file_bytes[TAXONOMY_PATHS["bmstu-subject-domain-16"]],
        file_bytes[TAXONOMY_PATHS["taxonomy-22"]],
    )
    manifest_text = "".join(f"{rel}:{file_hashes[rel]}\n" for rel in sorted(file_hashes))
    bundle_digest = hashlib.sha256(manifest_text.encode("utf-8")).hexdigest()
    return LoadedBundle(
        product_root=root,
        file_bytes=file_bytes,
        file_hashes=file_hashes,
        rows=rows,
        keyed=keyed,
        taxonomies=taxonomies,
        bundle_digest=bundle_digest,
    )


def _quarantine_reason(family: str, row: dict[str, Any], bundle: LoadedBundle) -> str | None:
    if family in {"departments", "directions"} and row.get("university_key") not in bundle.keyed["universities"]:
        return "missing_university_reference"
    if family == "educational_programs":
        if row.get("direction_key") not in bundle.keyed["directions"]:
            return "missing_direction_reference"
        if row.get("department_key") not in bundle.keyed["departments"]:
            return "missing_department_reference"
    if family == "program_offerings":
        if not row.get("educational_program_key"):
            return "missing_program_reference"
        if row["educational_program_key"] not in bundle.keyed["educational_programs"]:
            return "unknown_program_reference"
        for unit_key in row.get("department_keys_in_document") or []:
            if unit_key not in bundle.keyed["departments"]:
                return "missing_department_reference"
    return None


def _idem(revision: str, *parts: str) -> str:
    return "bmstu:" + revision + ":" + ":".join(str(p) for p in parts)


SUPPORTED_PREDICATES: dict[str, list[tuple[str, str, str]]] = {
    "organization": [
        ("organization.official_name", "text", "official_name"),
        ("organization.status", "text", "status"),
    ],
    "external_organization": [
        ("external_organization.legal_name", "text", "legal_name"),
    ],
    "org_unit": [
        ("org_unit.name", "text", "name"),
        ("org_unit.official_code", "text", "official_code"),
        ("org_unit.status", "text", "status"),
    ],
    "campus": [
        ("campus.name", "text", "name"),
        ("campus.status", "text", "status"),
    ],
    "direction": [
        ("direction.official_code", "text", "official_code"),
        ("direction.name", "text", "name"),
        ("direction.status", "text", "status"),
    ],
    "education_standard": [
        ("education_standard.standard_code", "text", "standard_code"),
    ],
    "program": [
        ("program.name", "text", "name"),
        ("program.program_kind", "text", "program_kind"),
        ("program.status", "text", "status"),
        ("program.first_admission_year", "number", "first_admission_year"),
    ],
    "profile": [
        ("profile.name", "text", "name"),
        ("profile.profile_code", "text", "profile_code"),
    ],
    "implementation": [
        ("implementation.study_form", "text", "study_form"),
        ("implementation.language", "text", "language"),
        ("implementation.admission_year", "number", "admission_year"),
        ("implementation.status", "text", "status"),
    ],
    "taxonomy_version": [
        ("taxonomy_version.version_label", "text", "version_label"),
    ],
    "taxonomy_category": [
        ("taxonomy_category.code", "text", "code"),
    ],
}


class _CommandWindow:
    """Bound transaction size, preserving every SQL command and its receipt.

    One role at a time holds the run row. Flush before handing work to
    another role. On exception ExitStack rolls back just the open window.
    The preceding windows are durable and replayable with the original keys.
    """

    def __init__(self, cleanup: ExitStack, writer: RunWriter):
        self._writer = writer
        self._pending = cleanup.enter_context(ExitStack())
        self._used = 0

    def execute(self, query, params):
        if self._used == 64:
            self.flush()
        if not self._used:
            self._connection = self._pending.enter_context(self._writer.transaction())
        self._used += 1
        return self._connection.execute(query, params)

    def atomic(self):
        """Keep a whole published hierarchy in one run transaction."""
        self.flush()
        return self._writer.transaction()

    def flush(self):
        self._pending.close()
        self._used = 0


def _claim_version_facts(
    *,
    importer_conn,
    importer_token: str,
    editor_token: str,
    org_id: str,
    decision_id: str,
    observation_id: str,
    kind: str,
    entity_id: str,
    version_id: str,
    fields: dict[str, Any],
    key: str,
    resumable: bool = False,
):
    """Yield receipt arguments after creating each observation-bound claim and link."""
    for predicate, value_type, field_name in SUPPORTED_PREDICATES.get(kind, []):
        value = fields.get(field_name)
        if value is None:
            continue
        text_value = str(value) if value_type == "text" else None
        number_value = value if value_type == "number" else None
        boolean_value = value if value_type == "boolean" else None
        date_value = value if value_type == "date" else None
        json_value = Jsonb(value) if value_type == "json" else None
        params = (
            importer_token, org_id, kind, entity_id, predicate,
            text_value, number_value, boolean_value, date_value, json_value,
            observation_id,
        )
        if resumable:
            claim_id = str(query_rows(importer_conn,
                """SELECT prv.ensure_primary_claim(
                    %s,%s::uuid,%s,%s::uuid,%s,%s,%s,%s,%s,%s,%s::uuid,'v1',%s)""",
                (*params, f"{key}:{predicate}"),
            ).fetchone()[0])
        else:
            # Standalone evidence fixtures exercise the original commands,
            # including migration tests against schemas older than 0011.
            claim_id = str(query_rows(importer_conn,
                """SELECT prv.record_claim(
                    %s,%s::uuid,%s,%s::uuid,%s,%s,%s,%s,%s,%s,'known',%s::uuid,'v1')""",
                params,
            ).fetchone()[0])
            importer_conn.execute(
                """SELECT prv.link_evidence(
                    %s,%s::uuid,%s::uuid,%s::uuid,NULL,'supports','primary',NULL,'available')""",
                (importer_token, org_id, claim_id, observation_id),
            )
        yield (
            editor_token, org_id, kind, entity_id, version_id, predicate,
            claim_id, org_id, decision_id, f"{ADAPTER_VERSION}:{key}",
            f"{key}:{predicate}",
        )


def _accept_fact(editor_conn, params):
    editor_conn.execute(
        """SELECT prv.accept_fact(
            p_token=>%s, p_organization_id=>%s::uuid,
            p_canonical_target_kind=>%s, p_canonical_target_id=>%s::uuid,
            p_canonical_version_id=>%s::uuid, p_predicate=>%s,
            p_claim_ids=>ARRAY[%s::uuid], p_scope_kind=>'organization',
            p_scope_id=>%s::uuid, p_decision_id=>%s::uuid,
            p_policy_ref=>%s, p_idempotency_key=>%s)""",
        params,
    )


def _record_version_facts(*, editor_conn, **version) -> dict[str, int]:
    """Standalone single-version adapter, also used with pre-0012 schemas."""
    count = 0
    for args in _claim_version_facts(**version):
        _accept_fact(editor_conn, args)
        count += 1
    return {"claims": count, "evidence_links": count, "accepted_facts": count}


def import_academic_slice(
    *,
    product_root: str | Path | None,
    importer_conn,
    importer_token: str,
    editor_conn,
    editor_token: str,
    reviewer_conn,
    reviewer_token: str,
    org_id: str = BMSTU_ORGANIZATION_ID,
    run_key: str = "bmstu-academic-core-v1",
    strict_git: bool = True,
    activate_reader: bool = False,
) -> dict[str, Any]:
    """Import the pinned BMSTU academic core slice through application roles.

    Connections must be psycopg3 connections with autocommit=True. The caller
    must have issued tokens with appropriate permissions (ingest/edit/decide)
    for org_id (and read if activate_reader is used).
    """
    sessions = (importer_conn, editor_conn, reviewer_conn)
    if any(not c.autocommit or c.info.transaction_status != TransactionStatus.IDLE for c in sessions):
        raise ValueError("import requires idle autocommit sessions for all three roles")
    if len({c.info.backend_pid for c in sessions}) != len(sessions):
        raise ValueError("import requires dedicated sessions for all three roles")
    with ExitStack() as cleanup:
        return _import_academic_slice(
            cleanup=cleanup, product_root=product_root, importer_conn=importer_conn,
            importer_token=importer_token, editor_conn=editor_conn, editor_token=editor_token,
            reviewer_conn=reviewer_conn, reviewer_token=reviewer_token, org_id=org_id,
            run_key=run_key, strict_git=strict_git, activate_reader=activate_reader,
        )


def _import_academic_slice(
    *, cleanup: ExitStack, product_root, importer_conn, importer_token, editor_conn,
    editor_token, reviewer_conn, reviewer_token, org_id, run_key, strict_git, activate_reader,
) -> dict[str, Any]:
    bundle = load_bundle(product_root, strict_git=strict_git)
    revision = SOURCE_REVISION
    payload_digest = hashlib.sha256(f"{ADAPTER_VERSION}:{bundle.bundle_digest}".encode()).hexdigest()

    # Stage immutable input artifacts before claiming this run.
    source_id = str(
        query_rows(importer_conn,
            """SELECT prv.register_source(p_token=>%s, p_organization_id=>%s::uuid,
                p_source_key=>'bmstu-public-2026-bundle', p_name=>'BMSTU public 2026 bundle',
                p_source_type=>'document_repository', p_authority_level=>'official_primary',
                p_publisher_kind=>'organization', p_publisher_id=>%s::uuid)""",
            (importer_token, org_id, org_id),
        ).fetchone()[0]
    )
    artifacts: dict[str, str] = {}
    editions: dict[str, str] = {}
    for family, rel in DATA_PATHS.items():
        data = bundle.file_bytes[rel]
        artifact_id = str(
            query_rows(importer_conn,
                """SELECT prv.ingest_artifact(p_token=>%s, p_organization_id=>%s::uuid,
                    p_source_id=>%s::uuid, p_requested_url=>%s, p_final_url=>%s,
                    p_fetched_at=>%s, p_content_type=>'application/x-ndjson', p_payload=>%s,
                    p_storage_status=>'stored', p_artifact_kind=>'bmstu-jsonl')""",
                (
                    importer_token,
                    org_id,
                    source_id,
                    PUBLIC_URL + rel,
                    PUBLIC_URL + rel,
                    SOURCE_COMMIT_TIME,
                    data,
                ),
            ).fetchone()[0]
        )
        artifacts[family] = artifact_id

    taxonomy_artifacts: dict[str, str] = {}
    taxonomy_editions: dict[str, str] = {}
    taxonomy_observations: dict[str, str] = {}
    for tax_key, rel in TAXONOMY_PATHS.items():
        data = bundle.file_bytes[rel]
        art = str(
            query_rows(importer_conn,
                """SELECT prv.ingest_artifact(p_token=>%s, p_organization_id=>%s::uuid,
                    p_source_id=>%s::uuid, p_requested_url=>%s, p_final_url=>%s,
                    p_fetched_at=>%s, p_content_type=>'text/x-python', p_payload=>%s,
                    p_storage_status=>'stored', p_artifact_kind=>'taxonomy-source')""",
                (
                    importer_token,
                    org_id,
                    source_id,
                    PUBLIC_URL + rel,
                    PUBLIC_URL + rel,
                    SOURCE_COMMIT_TIME,
                    data,
                ),
            ).fetchone()[0]
        )
        taxonomy_artifacts[tax_key] = art

    # All preceding commands have stable identities. Resume by replaying the
    # same deterministic operations, including any committed quarantine rows.
    run = cleanup.enter_context(claim_run(
        importer_conn, importer_token, org_id, run_key, revision, payload_digest,
        [*artifacts.values(), *taxonomy_artifacts.values()],
    ))
    run_id = run.run_id
    if run.result is not None:
        return {
            "replayed": True,
            "run_id": run_id,
            "run_key": run_key,
            "status": run.result.get("status"),
            "counts": run.result.get("counts"),
            "errors": run.result.get("errors", []),
            "finish_result": run.result,
            "bundle_digest": bundle.bundle_digest,
            "source_revision": revision,
            "organization_id": org_id,
        }

    # Source and files are staged independently. Everything derived from
    # these inputs (including the first observation and decision) joins the
    # run before its write. Leave the actual handoff outside this scope.
    editor_session = editor_conn
    importer_conn = run.writer(importer_conn, importer_token, "ingest")
    editor_conn = run.writer(editor_session, editor_token, "edit")
    reviewer_conn = run.writer(reviewer_conn, reviewer_token, "decide")
    for family, artifact_id in artifacts.items():
        edition_id = str(
            query_rows(importer_conn,
                """SELECT prv.register_document_edition(p_token=>%s, p_organization_id=>%s::uuid,
                    p_artifact_id=>%s::uuid, p_issuer_kind=>'organization', p_issuer_id=>%s::uuid,
                    p_title=>%s, p_document_type=>'dataset', p_document_number=>%s,
                    p_series=>NULL, p_language=>'ru', p_edition_label=>%s, p_publication_date=>'2026-12-12')""",
                (
                    importer_token,
                    org_id,
                    artifact_id,
                    org_id,
                    f"BMSTU 2026 {family} dataset",
                    f"{revision}:{family}",
                    revision,
                ),
            ).fetchone()[0]
        )
        editions[family] = edition_id

    for tax_key, rel in TAXONOMY_PATHS.items():
        art = taxonomy_artifacts[tax_key]
        data = bundle.file_bytes[rel]
        ed = str(
            query_rows(importer_conn,
                """SELECT prv.register_document_edition(p_token=>%s, p_organization_id=>%s::uuid,
                    p_artifact_id=>%s::uuid, p_issuer_kind=>'organization', p_issuer_id=>%s::uuid,
                    p_title=>%s, p_document_type=>'source_code', p_document_number=>%s,
                    p_series=>NULL, p_language=>'ru', p_edition_label=>%s, p_publication_date=>'2026-12-12')""",
                (
                    importer_token,
                    org_id,
                    art,
                    org_id,
                    f"BMSTU taxonomy source {Path(rel).name}",
                    rel,
                    revision,
                ),
            ).fetchone()[0]
        )
        taxonomy_editions[tax_key] = ed
        obs = str(
            query_rows(importer_conn,
                """SELECT prv.record_observation(p_token=>%s, p_organization_id=>%s::uuid,
                    p_artifact_id=>%s::uuid, p_edition_id=>%s::uuid, p_locator_type=>'file',
                    p_locator_value=>%s, p_raw_value=>%s, p_dataset_name=>'bmstu-taxonomy',
                    p_extraction_method=>'parser', p_observed_at=>%s,
                    p_extraction_status=>'ok', p_epistemic_status=>'known',
                    p_adapter_version=>%s)""",
                (
                    importer_token,
                    org_id,
                    art,
                    ed,
                    rel,
                    data.decode("utf-8"),
                    SOURCE_COMMIT_TIME,
                    ADAPTER_VERSION,
                ),
            ).fetchone()[0]
        )
        taxonomy_observations[tax_key] = obs

    # First row observation (university) + import decision + organization canonicalization.
    uni_line, uni_row, uni_raw = bundle.rows["universities"][0]
    uni_observed = _parse_time(uni_row.get("source_retrieved_at"))
    uni_obs = str(
        query_rows(importer_conn,
            """SELECT prv.record_observation(p_token=>%s, p_organization_id=>%s::uuid,
                p_artifact_id=>%s::uuid, p_edition_id=>%s::uuid, p_locator_type=>'line',
                p_locator_value=>%s, p_raw_value=>%s, p_dataset_name=>'bmstu-2026:universities',
                p_extraction_method=>'import', p_observed_at=>%s, p_extraction_status=>'ok',
                p_epistemic_status=>'known', p_adapter_version=>%s)""",
            (
                importer_token,
                org_id,
                artifacts["universities"],
                editions["universities"],
                str(uni_line),
                uni_raw,
                uni_observed,
                ADAPTER_VERSION,
            ),
        ).fetchone()[0]
    )
    decision_id = str(
        query_rows(reviewer_conn,
            """SELECT gov.create_decision(%s,%s::uuid,'accept',ARRAY[%s]::text[],%s,ARRAY[%s]::text[],NULL,NULL,%s)""",
            (
                reviewer_token,
                org_id,
                f"import:{revision}:academic-core",
                f"Accept BMSTU public academic core slice at {revision}",
                f"sha256:{bundle.bundle_digest}",
                f"bmstu-import:{revision}:decision",
            ),
        ).fetchone()[0]
    )
    org_result = query_rows(editor_conn,
        """SELECT core.create_organization(p_token=>%s, p_organization_id=>%s::uuid,
            p_official_name=>%s, p_organization_kind=>'university', p_legal_form=>NULL,
            p_official_site=>%s, p_status=>'unknown', p_observation_id=>%s::uuid,
            p_decision_id=>%s::uuid, p_idempotency_key=>%s)""",
        (
            editor_token,
            org_id,
            uni_row["name"],
            uni_row.get("official_site"),
            uni_obs,
            decision_id,
            _idem(revision, "core", "organization", UNIVERSITY_EXTERNAL_KEY),
        ),
    ).fetchone()[0]

    versions = []

    def record_facts(**version) -> None:
        versions.append(version)

    record_facts(
        observation_id=uni_obs,
        kind="organization",
        entity_id=str(org_result["entity_id"]),
        version_id=str(org_result["version_id"]),
        fields={"official_name": uni_row["name"], "status": "unknown"},
        key=_idem(revision, "fact", "organization", UNIVERSITY_EXTERNAL_KEY),
    )

    # Record observations for all remaining rows with explicit quarantine status.
    intake = _CommandWindow(cleanup, importer_conn)
    observations: dict[str, dict[str, str]] = {family: {} for family in DATA_PATHS}
    for family, rel in DATA_PATHS.items():
        obs_map = observations[family]
        for line_no, row, raw in bundle.rows[family]:
            if family == "universities" and line_no == uni_line:
                obs_map[row["external_key"]] = uni_obs
                continue
            reason = _quarantine_reason(family, row, bundle)
            observed = _parse_time(row.get("source_retrieved_at"))
            status = "quarantined" if reason else "ok"
            epistemic = "unverified" if reason else "known"
            obs_id = str(
                query_rows(intake,
                    """SELECT prv.record_observation(p_token=>%s, p_organization_id=>%s::uuid,
                        p_artifact_id=>%s::uuid, p_edition_id=>%s::uuid, p_locator_type=>'line',
                        p_locator_value=>%s, p_raw_value=>%s, p_dataset_name=>%s,
                        p_extraction_method=>'import', p_observed_at=>%s,
                        p_extraction_status=>%s, p_epistemic_status=>%s,
                        p_adapter_version=>%s)""",
                    (
                        importer_token,
                        org_id,
                        artifacts[family],
                        editions[family],
                        str(line_no),
                        raw,
                        f"bmstu-2026:{family}",
                        observed,
                        status,
                        epistemic,
                        ADAPTER_VERSION,
                    ),
                ).fetchone()[0]
            )
            obs_map[row["external_key"]] = obs_id

    intake.flush()
    editor_conn = _CommandWindow(cleanup, editor_conn)
    components: list[dict[str, str]] = []
    relations_count = 0
    ext_ids_count = 0

    def add_component(kind: str, ref: str) -> None:
        components.append({"kind": kind, "ref": str(ref)})

    # organization/campus/designation
    add_component("organization", org_result["version_id"])
    org_desig = str(
        query_rows(editor_conn,
            """SELECT core.add_designation(p_token=>%s, p_organization_id=>%s::uuid,
                p_subject_kind=>'organization', p_subject_id=>%s::uuid,
                p_designation_value=>%s, p_designation_kind=>'official', p_language=>'ru',
                p_valid_from=>NULL::date, p_valid_to=>NULL::date, p_valid_from_open=>false,
                p_valid_to_open=>false, p_status=>'active', p_supersedes_id=>NULL::uuid,
                p_observation_id=>%s::uuid, p_decision_id=>%s::uuid, p_idempotency_key=>%s)""",
            (
                editor_token,
                org_id,
                org_id,
                uni_row["name"],
                uni_obs,
                decision_id,
                _idem(revision, "designation", "organization", UNIVERSITY_EXTERNAL_KEY),
            ),
        ).fetchone()[0]
    )
    add_component("designation", org_desig)
    campus_result = query_rows(editor_conn,
        """SELECT core.create_campus(p_token=>%s, p_organization_id=>%s::uuid,
            p_name=>'head_moscow', p_name_status=>'unverified', p_address=>NULL,
            p_city=>%s, p_region=>NULL, p_coordinates=>NULL, p_status=>'unknown',
            p_valid_from=>NULL::date, p_valid_to=>NULL::date,
            p_valid_from_open=>false, p_valid_to_open=>false,
            p_observation_id=>%s::uuid, p_decision_id=>%s::uuid, p_idempotency_key=>%s)""",
        (
            editor_token,
            org_id,
            uni_row.get("city"),
            uni_obs,
            decision_id,
            _idem(revision, "core", "campus", "head-moscow"),
        ),
    ).fetchone()[0]
    campus_id = str(campus_result["entity_id"])
    add_component("campus", campus_result["version_id"])
    record_facts(
        observation_id=uni_obs,
        kind="campus",
        entity_id=str(campus_result["entity_id"]),
        version_id=str(campus_result["version_id"]),
        fields={"name": "head_moscow", "status": "unknown"},
        key=_idem(revision, "fact", "campus", CAMPUS_EXTERNAL_KEY),
    )
    editor_conn.execute(
        """SELECT core.add_campus_organization(p_token=>%s, p_organization_id=>%s::uuid,
            p_campus_id=>%s::uuid, p_target_organization_id=>%s::uuid, p_role=>'operator',
            p_valid_from=>NULL::date, p_valid_to=>NULL::date, p_valid_from_open=>false,
            p_valid_to_open=>false, p_observation_id=>%s::uuid, p_decision_id=>%s::uuid,
            p_idempotency_key=>%s)""",
        (
            editor_token,
            org_id,
            campus_id,
            org_id,
            uni_obs,
            decision_id,
            _idem(revision, "campus_organization", "head-moscow"),
        ),
    )
    # external identifiers for org and campus
    for label, kind, subject_id, value, obs_id in (
        ("organization", "organization", org_id, UNIVERSITY_EXTERNAL_KEY, uni_obs),
        ("campus", "campus", campus_id, CAMPUS_EXTERNAL_KEY, uni_obs),
    ):
        editor_conn.execute(
            """SELECT idn.register_external_identifier(p_token=>%s, p_organization_id=>%s::uuid,
                p_scheme=>'bmstu-bundle-key', p_issuer=>%s, p_publisher_kind=>'organization',
                p_publisher_id=>%s::uuid, p_organization_scope_id=>%s::uuid,
                p_entity_type=>%s, p_value=>%s, p_subject_kind=>%s, p_subject_id=>%s::uuid,
                p_verification_status=>'unverified', p_observation_id=>%s::uuid,
                p_idempotency_key=>%s)""",
            (
                editor_token,
                org_id,
                revision,
                org_id,
                org_id,
                kind,
                value,
                kind,
                subject_id,
                obs_id,
                _idem(revision, "external", kind, value),
            ),
        )
        ext_ids_count += 1

    mappings: dict[str, dict[str, dict[str, Any]]] = {}
    # Directions
    directions_map: dict[str, dict[str, Any]] = {}
    for key, (line_no, row, raw) in bundle.keyed["directions"].items():
        if _quarantine_reason("directions", row, bundle):
            continue
        obs = observations["directions"][key]
        res = query_rows(editor_conn,
            """SELECT prg.create_direction(p_token=>%s, p_organization_id=>%s::uuid,
                p_level_code=>'not_stated', p_official_code=>%s, p_name=>%s,
                p_classifier_entry_id=>NULL::uuid, p_qualification_label_observed=>%s,
                p_status=>'unknown', p_observation_id=>%s::uuid, p_decision_id=>%s::uuid,
                p_idempotency_key=>%s)""",
            (
                editor_token,
                org_id,
                row["code"],
                row["name"],
                row.get("qualification_label"),
                obs,
                decision_id,
                _idem(revision, "prg", "direction", key),
            ),
        ).fetchone()[0]
        directions_map[key] = {"entity_id": str(res["entity_id"]), "version_id": str(res["version_id"]), "row": row, "line": line_no, "obs": obs}
        add_component("direction", res["version_id"])
        record_facts(
            observation_id=obs,
            kind="direction",
            entity_id=str(res["entity_id"]),
            version_id=str(res["version_id"]),
            fields={"official_code": row["code"], "name": row["name"], "status": "unknown"},
            key=_idem(revision, "fact", "direction", key),
        )
        editor_conn.execute(
            """SELECT idn.register_external_identifier(p_token=>%s, p_organization_id=>%s::uuid,
                p_scheme=>'bmstu-bundle-key', p_issuer=>%s, p_publisher_kind=>'organization',
                p_publisher_id=>%s::uuid, p_organization_scope_id=>%s::uuid,
                p_entity_type=>'direction', p_value=>%s, p_subject_kind=>'direction',
                p_subject_id=>%s::uuid, p_verification_status=>'unverified',
                p_observation_id=>%s::uuid, p_idempotency_key=>%s)""",
            (editor_token, org_id, revision, org_id, org_id, key, res["entity_id"], obs,
             _idem(revision, "external", "direction", key)),
        )
        ext_ids_count += 1
    mappings["directions"] = directions_map

    # Units (departments) + org relations
    units_map: dict[str, dict[str, Any]] = {}
    site_relations = 0
    unknown_admin_relations = 0
    unknown_unit_campus = 0
    for key, (line_no, row, raw) in bundle.keyed["departments"].items():
        if _quarantine_reason("departments", row, bundle):
            continue
        obs = observations["departments"][key]
        code = row.get("code")
        res = query_rows(editor_conn,
            """SELECT core.create_org_unit(p_token=>%s, p_organization_id=>%s::uuid,
                p_unit_type_code=>'department', p_name=>%s, p_official_code=>%s,
                p_official_code_status=>%s, p_status=>'unknown', p_branch_status=>'unknown',
                p_description=>%s, p_observation_id=>%s::uuid, p_decision_id=>%s::uuid,
                p_idempotency_key=>%s)""",
            (
                editor_token,
                org_id,
                row["name"],
                code if code else None,
                "known" if code else "not_stated",
                row.get("description"),
                obs,
                decision_id,
                _idem(revision, "core", "org_unit", key),
            ),
        ).fetchone()[0]
        unit_id = str(res["entity_id"])
        units_map[key] = {"entity_id": unit_id, "version_id": str(res["version_id"]), "row": row, "line": line_no, "obs": obs}
        add_component("org_unit", res["version_id"])
        record_facts(
            observation_id=obs,
            kind="org_unit",
            entity_id=str(res["entity_id"]),
            version_id=str(res["version_id"]),
            fields={"name": row["name"], "official_code": code if code else None, "status": "unknown"},
            key=_idem(revision, "fact", "org_unit", key),
        )
        editor_conn.execute(
            """SELECT idn.register_external_identifier(p_token=>%s, p_organization_id=>%s::uuid,
                p_scheme=>'bmstu-bundle-key', p_issuer=>%s, p_publisher_kind=>'organization',
                p_publisher_id=>%s::uuid, p_organization_scope_id=>%s::uuid,
                p_entity_type=>'org_unit', p_value=>%s, p_subject_kind=>'org_unit',
                p_subject_id=>%s::uuid, p_verification_status=>'unverified',
                p_observation_id=>%s::uuid, p_idempotency_key=>%s)""",
            (editor_token, org_id, revision, org_id, org_id, key, unit_id, obs,
             _idem(revision, "external", "org_unit", key)),
        )
        ext_ids_count += 1
        # legal membership unit -> organization
        rel_id = query_rows(editor_conn,
            """SELECT core.create_org_relation(p_token=>%s, p_organization_id=>%s::uuid,
                p_relation_kind=>'legal_membership', p_from_kind=>'org_unit', p_from_id=>%s::uuid,
                p_to_kind=>'organization', p_to_id=>%s::uuid, p_target_unknown=>false,
                p_verification_status=>'verified', p_valid_from=>NULL::date, p_valid_to=>NULL::date,
                p_valid_from_open=>false, p_valid_to_open=>false, p_note=>NULL,
                p_supersedes_id=>NULL::uuid, p_observation_id=>%s::uuid, p_decision_id=>%s::uuid,
                p_idempotency_key=>%s)""",
            (
                editor_token,
                org_id,
                unit_id,
                org_id,
                obs,
                decision_id,
                _idem(revision, "org_relation", "legal", key),
            ),
        ).fetchone()[0]
        add_component("org_relation", rel_id)
        relations_count += 1
        # site location only when campus_scope is explicitly head_moscow
        if row.get("campus_scope") == "head_moscow":
            rel_site = query_rows(editor_conn,
                """SELECT core.create_org_relation(p_token=>%s, p_organization_id=>%s::uuid,
                    p_relation_kind=>'site_location', p_from_kind=>'org_unit', p_from_id=>%s::uuid,
                    p_to_kind=>'campus', p_to_id=>%s::uuid, p_target_unknown=>false,
                    p_verification_status=>'verified', p_valid_from=>NULL::date, p_valid_to=>NULL::date,
                    p_valid_from_open=>false, p_valid_to_open=>false, p_note=>'campus_scope=head_moscow',
                    p_supersedes_id=>NULL::uuid, p_observation_id=>%s::uuid, p_decision_id=>%s::uuid,
                    p_idempotency_key=>%s)""",
                (
                    editor_token,
                    org_id,
                    unit_id,
                    campus_id,
                    obs,
                    decision_id,
                    _idem(revision, "org_relation", "site", key),
                ),
            ).fetchone()[0]
            add_component("org_relation", rel_site)
            relations_count += 1
            site_relations += 1
        else:
            unknown_unit_campus += 1
        # explicit unknown administrative parent (faculty label retained in note, no invented identity)
        note = f"faculty_observed:{row.get('faculty_name')}" if row.get("faculty_name") else None
        rel_unknown = query_rows(editor_conn,
            """SELECT core.create_org_relation(p_token=>%s, p_organization_id=>%s::uuid,
                p_relation_kind=>'administrative_subordination', p_from_kind=>'org_unit',
                p_from_id=>%s::uuid, p_to_kind=>NULL, p_to_id=>NULL::uuid,
                p_target_unknown=>true, p_verification_status=>'unverified',
                p_valid_from=>NULL::date, p_valid_to=>NULL::date, p_valid_from_open=>false,
                p_valid_to_open=>false, p_note=>%s, p_supersedes_id=>NULL::uuid,
                p_observation_id=>%s::uuid, p_decision_id=>%s::uuid, p_idempotency_key=>%s)""",
            (
                editor_token,
                org_id,
                unit_id,
                note,
                obs,
                decision_id,
                _idem(revision, "org_relation", "unknown_admin", key),
            ),
        ).fetchone()[0]
        add_component("org_relation", rel_unknown)
        relations_count += 1
        unknown_admin_relations += 1
    mappings["org_units"] = units_map

    # Programs + profiles + program_unit + designation
    programs_map: dict[str, dict[str, Any]] = {}
    for key, (line_no, row, raw) in bundle.keyed["educational_programs"].items():
        if _quarantine_reason("educational_programs", row, bundle):
            continue
        obs = observations["educational_programs"][key]
        direction = directions_map[row["direction_key"]]
        unit = units_map[row["department_key"]]
        prog_res = query_rows(editor_conn,
            """SELECT prg.create_program(p_token=>%s, p_organization_id=>%s::uuid,
                p_direction_id=>%s::uuid, p_name=>%s, p_program_kind=>'main', p_status=>'unknown',
                p_first_admission_year=>NULL, p_description=>%s, p_observation_id=>%s::uuid,
                p_decision_id=>%s::uuid, p_idempotency_key=>%s)""",
            (
                editor_token,
                org_id,
                direction["entity_id"],
                row["name"],
                row.get("description"),
                obs,
                decision_id,
                _idem(revision, "prg", "program", key),
            ),
        ).fetchone()[0]
        program_id = str(prog_res["entity_id"])
        add_component("program", prog_res["version_id"])
        add_component("program_owner", prog_res["owner_id"])
        code = row.get("code")
        record_facts(
            observation_id=obs,
            kind="program",
            entity_id=str(prog_res["entity_id"]),
            version_id=str(prog_res["version_id"]),
            fields={"name": row["name"], "program_kind": "main", "status": "unknown",
                    "first_admission_year": None},
            key=_idem(revision, "fact", "program", key),
        )
        prof_res = query_rows(editor_conn,
            """SELECT prg.create_profile(p_token=>%s, p_organization_id=>%s::uuid,
                p_program_id=>%s::uuid, p_name=>%s, p_profile_code=>%s,
                p_profile_code_status=>%s, p_profile_kind=>'profile', p_status=>'unknown',
                p_observation_id=>%s::uuid, p_decision_id=>%s::uuid, p_idempotency_key=>%s)""",
            (
                editor_token,
                org_id,
                program_id,
                row["name"],
                code if code else None,
                "known" if code else "not_stated",
                obs,
                decision_id,
                _idem(revision, "prg", "profile", key),
            ),
        ).fetchone()[0]
        add_component("profile", prof_res["version_id"])
        record_facts(
            observation_id=obs,
            kind="profile",
            entity_id=str(prof_res["entity_id"]),
            version_id=str(prof_res["version_id"]),
            fields={"name": row["name"], "profile_code": code if code else None},
            key=_idem(revision, "fact", "profile", key),
        )
        pu_id = query_rows(editor_conn,
            """SELECT prg.add_program_unit(p_token=>%s, p_organization_id=>%s::uuid,
                p_program_id=>%s::uuid, p_org_unit_id=>%s::uuid, p_relation_type=>'delivery',
                p_observation_id=>%s::uuid, p_decision_id=>%s::uuid, p_idempotency_key=>%s)""",
            (
                editor_token,
                org_id,
                program_id,
                unit["entity_id"],
                obs,
                decision_id,
                _idem(revision, "prg", "program_unit", key),
            ),
        ).fetchone()[0]
        add_component("program_unit", pu_id)
        desig_id = query_rows(editor_conn,
            """SELECT core.add_designation(p_token=>%s, p_organization_id=>%s::uuid,
                p_subject_kind=>'program', p_subject_id=>%s::uuid, p_designation_value=>%s,
                p_designation_kind=>'official', p_language=>'ru', p_valid_from=>NULL::date,
                p_valid_to=>NULL::date, p_valid_from_open=>false, p_valid_to_open=>false,
                p_status=>'active', p_supersedes_id=>NULL::uuid, p_observation_id=>%s::uuid,
                p_decision_id=>%s::uuid, p_idempotency_key=>%s)""",
            (
                editor_token,
                org_id,
                program_id,
                row["name"],
                obs,
                decision_id,
                _idem(revision, "designation", "program", key),
            ),
        ).fetchone()[0]
        add_component("designation", desig_id)
        editor_conn.execute(
            """SELECT idn.register_external_identifier(p_token=>%s, p_organization_id=>%s::uuid,
                p_scheme=>'bmstu-bundle-key', p_issuer=>%s, p_publisher_kind=>'organization',
                p_publisher_id=>%s::uuid, p_organization_scope_id=>%s::uuid,
                p_entity_type=>'program', p_value=>%s, p_subject_kind=>'program',
                p_subject_id=>%s::uuid, p_verification_status=>'unverified',
                p_observation_id=>%s::uuid, p_idempotency_key=>%s)""",
            (editor_token, org_id, revision, org_id, org_id, key, program_id, obs,
             _idem(revision, "external", "program", key)),
        )
        ext_ids_count += 1
        programs_map[key] = {
            "entity_id": program_id,
            "version_id": str(prog_res["version_id"]),
            "profile_id": str(prof_res["entity_id"]),
            "profile_version_id": str(prof_res["version_id"]),
            "program_unit_id": str(pu_id),
            "designation_id": str(desig_id),
            "direction_id": direction["entity_id"],
            "org_unit_id": unit["entity_id"],
            "row": row,
            "line": line_no,
            "obs": obs,
        }
    mappings["programs"] = programs_map

    # Implementations from program_offerings
    implementations_map: dict[str, dict[str, Any]] = {}
    unknown_form = 0
    unknown_language = 0
    unknown_standard = 0
    unknown_campus = 0
    impl_units_total = 0
    impl_campus_total = 0
    for key, (line_no, row, raw) in bundle.keyed["program_offerings"].items():
        reason = _quarantine_reason("program_offerings", row, bundle)
        if reason:
            continue
        obs = observations["program_offerings"][key]
        program_key = row["educational_program_key"]
        program = programs_map[program_key]
        form = row.get("study_form")
        language = row.get("language")
        campus_scope = row.get("campus_scope")
        if form is None:
            unknown_form += 1
        if language is None:
            unknown_language += 1
        unknown_standard += 1
        if campus_scope != "head_moscow":
            unknown_campus += 1
        impl_res = query_rows(editor_conn,
            """SELECT prg.create_implementation(p_token=>%s, p_organization_id=>%s::uuid,
                p_program_id=>%s::uuid, p_admission_year=>%s, p_profile_id=>%s::uuid,
                p_study_form=>%s, p_study_form_status=>%s, p_language=>%s,
                p_language_status=>%s, p_duration_months=>NULL, p_duration_text=>%s,
                p_campus_state=>%s, p_standard_id=>NULL::uuid, p_standard_state=>'unverified',
                p_joint_agreement_id=>NULL::uuid, p_status=>'unknown',
                p_observation_id=>%s::uuid, p_decision_id=>%s::uuid, p_idempotency_key=>%s)""",
            (
                editor_token,
                org_id,
                program["entity_id"],
                int(row["campaign_year"]),
                program["profile_id"],
                form,
                "known" if form is not None else "not_stated",
                language,
                "known" if language is not None else "not_stated",
                row.get("study_duration_label"),
                "known" if campus_scope == "head_moscow" else "unverified",
                obs,
                decision_id,
                _idem(revision, "prg", "implementation", key),
            ),
        ).fetchone()[0]
        impl_id = str(impl_res["entity_id"])
        add_component("implementation", impl_res["version_id"])
        record_facts(
            observation_id=obs,
            kind="implementation",
            entity_id=str(impl_res["entity_id"]),
            version_id=str(impl_res["version_id"]),
            fields={"study_form": form, "language": language,
                    "admission_year": int(row["campaign_year"]), "status": "unknown"},
            key=_idem(revision, "fact", "implementation", key),
        )
        unit_ids = []
        for unit_key in row.get("department_keys_in_document") or []:
            unit = units_map[unit_key]
            iu_id = query_rows(editor_conn,
                """SELECT prg.add_implementation_unit(p_token=>%s, p_organization_id=>%s::uuid,
                    p_implementation_id=>%s::uuid, p_org_unit_id=>%s::uuid, p_relation_type=>'delivery',
                    p_observation_id=>%s::uuid, p_decision_id=>%s::uuid, p_idempotency_key=>%s)""",
                (
                    editor_token,
                    org_id,
                    impl_id,
                    unit["entity_id"],
                    obs,
                    decision_id,
                    _idem(revision, "prg", "implementation_unit", key, unit_key),
                ),
            ).fetchone()[0]
            add_component("implementation_unit", iu_id)
            impl_units_total += 1
            unit_ids.append(str(iu_id))
        campus_link_id = None
        if campus_scope == "head_moscow":
            campus_link_id = str(
                query_rows(editor_conn,
                    """SELECT prg.add_implementation_campus(p_token=>%s, p_organization_id=>%s::uuid,
                        p_implementation_id=>%s::uuid, p_campus_id=>%s::uuid,
                        p_relation_role=>'delivery', p_observation_id=>%s::uuid,
                        p_decision_id=>%s::uuid, p_idempotency_key=>%s)""",
                    (
                        editor_token,
                        org_id,
                        impl_id,
                        campus_id,
                        obs,
                        decision_id,
                        _idem(revision, "prg", "implementation_campus", key),
                    ),
                ).fetchone()[0]
            )
            add_component("implementation_campus", campus_link_id)
            impl_campus_total += 1
        editor_conn.execute(
            """SELECT idn.register_external_identifier(p_token=>%s, p_organization_id=>%s::uuid,
                p_scheme=>'bmstu-bundle-key', p_issuer=>%s, p_publisher_kind=>'organization',
                p_publisher_id=>%s::uuid, p_organization_scope_id=>%s::uuid,
                p_entity_type=>'implementation', p_value=>%s, p_subject_kind=>'implementation',
                p_subject_id=>%s::uuid, p_verification_status=>'unverified',
                p_observation_id=>%s::uuid, p_idempotency_key=>%s)""",
            (editor_token, org_id, revision, org_id, org_id, key, impl_id, obs,
             _idem(revision, "external", "implementation", key)),
        )
        ext_ids_count += 1
        implementations_map[key] = {
            "entity_id": impl_id,
            "version_id": str(impl_res["version_id"]),
            "program_id": program["entity_id"],
            "profile_id": program["profile_id"],
            "implementation_unit_ids": unit_ids,
            "implementation_campus_id": campus_link_id,
            "row": row,
            "line": line_no,
            "obs": obs,
            "program_key": program_key,
        }
    mappings["implementations"] = implementations_map

    # Taxonomies (16 and 22 kept separate)
    taxonomies_report: dict[str, Any] = {}
    for tax_key, rel in TAXONOMY_PATHS.items():
        info = bundle.taxonomies[tax_key]
        tax_obs = taxonomy_observations[tax_key]
        file_digest = bundle.file_hashes[rel]
        with editor_conn.atomic() as taxonomy_conn:
            tax_id = query_rows(taxonomy_conn,
                """SELECT cls.create_taxonomy(p_token=>%s, p_organization_id=>%s::uuid,
                    p_taxonomy_key=>%s, p_name=>%s, p_purpose=>'BMSTU public taxonomy source',
                    p_publisher_ref=>%s, p_status=>'active', p_observation_id=>%s::uuid,
                    p_decision_id=>%s::uuid, p_idempotency_key=>%s)""",
                (
                    editor_token,
                    org_id,
                    info["key"],
                    f"{info['key']} ({len(info['categories'])} categories)",
                    f"github.com/artemnoor/andromeda@{revision}",
                    tax_obs,
                    decision_id,
                    _idem(revision, "cls", "taxonomy", tax_key),
                ),
            ).fetchone()[0]
            tax_version_id = query_rows(taxonomy_conn,
                """SELECT cls.create_taxonomy_version(p_token=>%s, p_organization_id=>%s::uuid,
                    p_taxonomy_id=>%s::uuid, p_version_label=>%s, p_definition_digest=>%s,
                    p_published_at=>%s, p_status=>'published', p_observation_id=>%s::uuid,
                    p_decision_id=>%s::uuid, p_idempotency_key=>%s)""",
                (
                    editor_token,
                    org_id,
                    tax_id,
                    info["version"],
                    file_digest,
                    SOURCE_COMMIT_TIME,
                    tax_obs,
                    decision_id,
                    _idem(revision, "cls", "taxonomy_version", tax_key, info["version"]),
                ),
            ).fetchone()[0]
            add_component("taxonomy_version", tax_version_id)
            record_facts(
                observation_id=tax_obs,
                kind="taxonomy_version",
                entity_id=str(tax_version_id),
                version_id=str(tax_version_id),
                fields={"version_label": info["version"]},
                key=_idem(revision, "fact", "taxonomy_version", tax_key, info["version"]),
            )
            for cat in info["categories"]:
                cat_id = query_rows(taxonomy_conn,
                    """SELECT cls.create_taxonomy_category(p_token=>%s, p_organization_id=>%s::uuid,
                        p_taxonomy_version_id=>%s::uuid, p_code=>%s, p_name=>%s, p_definition=>%s,
                        p_ordinal=>%s, p_parent_category_id=>NULL::uuid, p_observation_id=>%s::uuid,
                        p_decision_id=>%s::uuid, p_idempotency_key=>%s)""",
                    (
                        editor_token,
                        org_id,
                        tax_version_id,
                        cat["code"],
                        cat["name"],
                        cat["definition"],
                        cat["ordinal"],
                        tax_obs,
                        decision_id,
                        _idem(revision, "cls", "taxonomy_category", tax_key, cat["code"]),
                    ),
                ).fetchone()[0]
                add_component("taxonomy_category", cat_id)
                record_facts(
                    observation_id=tax_obs,
                    kind="taxonomy_category",
                    entity_id=str(cat_id),
                    version_id=str(cat_id),
                    fields={"code": cat["code"]},
                    key=_idem(revision, "fact", "taxonomy_category", tax_key, cat["code"]),
                )
        taxonomies_report[tax_key] = {
            "taxonomy_id": str(tax_id),
            "version_id": str(tax_version_id),
            "version": info["version"],
            "category_count": len(info["categories"]),
            "categories": info["categories"],
            "definition_digest": file_digest,
        }
    mappings["taxonomies"] = {
        tax_key: {"taxonomy_id": str(info["taxonomy_id"]), "version_id": str(info["version_id"]),
                  "version": info["version"], "category_count": info["category_count"]}
        for tax_key, info in taxonomies_report.items()
    }

    # Do not let a role read uncommitted results from another session.
    # This pinned slice fits in memory. Keep the claim order and the
    # original stable keys, including across a crash between these phases.
    editor_conn.flush()
    receipts = [
        params
        for version in versions
        for params in _claim_version_facts(
            resumable=True, importer_conn=intake, importer_token=importer_token,
            editor_token=editor_token, org_id=org_id, decision_id=decision_id,
            **version,
        )
    ]
    intake.flush()
    for params in receipts:
        _accept_fact(editor_conn, params)
    editor_conn.flush()
    provenance_counts = {
        "claims": len(receipts), "evidence_links": len(receipts), "accepted_facts": len(receipts)
    }

    # Quarantine items (preserve raw observations)
    quarantine_ids: list[str] = []
    quarantine_by_reason: dict[str, int] = {}
    quarantine_by_family: dict[str, int] = {}
    for family in DATA_PATHS:
        for line_no, row, raw in bundle.rows[family]:
            reason = _quarantine_reason(family, row, bundle)
            if not reason:
                continue
            obs = observations[family][row["external_key"]]
            qid = str(
                query_rows(importer_conn,
                    """SELECT ing.quarantine_row(%s,%s::uuid,%s::uuid,%s,%s,%s,%s,%s,%s::uuid)""",
                    (importer_token, org_id, run_id, family, line_no, row.get("external_key"),
                     reason, Jsonb(row), obs),
                ).fetchone()[0]
            )
            quarantine_ids.append(qid)
            quarantine_by_reason[reason] = quarantine_by_reason.get(reason, 0) + 1
            quarantine_by_family[family] = quarantine_by_family.get(family, 0) + 1

    family_counts: dict[str, Any] = {}
    total_source = 0
    total_obs = 0
    for family in DATA_PATHS:
        src = len(bundle.rows[family])
        quarantined = quarantine_by_family.get(family, 0)
        total_source += src
        total_obs += sum(1 for _ in observations[family])
        canonical = 0
        if family == "universities":
            canonical = 1
        elif family == "departments":
            canonical = len(units_map)
        elif family == "directions":
            canonical = len(directions_map)
        elif family == "educational_programs":
            canonical = len(programs_map)
        elif family == "program_offerings":
            canonical = len(implementations_map)
        family_counts[family] = {
            "source_rows": src,
            "observations": len(observations[family]),
            "canonical": canonical,
            "quarantined": quarantined,
        }
    counts = {
        "families": family_counts,
        "source_rows_total": total_source,
        "observations_total": total_obs,
        "canonical_total": sum(v["canonical"] for v in family_counts.values()),
        "quarantined_total": len(quarantine_ids),
        "quarantine_by_reason": quarantine_by_reason,
        "quarantine_by_family": quarantine_by_family,
        "relations": relations_count,
        "site_relations": site_relations,
        "unknown_admin_relations": unknown_admin_relations,
        "implementation_units": impl_units_total,
        "implementation_campus_links": impl_campus_total,
        "external_identifiers": ext_ids_count,
        "taxonomies": {k: {kk: vv for kk, vv in v.items() if kk != "categories"} for k, v in taxonomies_report.items()},
        "unknowns": {
            "unit_campus_unknown": unknown_unit_campus,
            "implementation_study_form_not_stated": unknown_form,
            "implementation_language_not_stated": unknown_language,
            "implementation_standard_unverified": unknown_standard,
            "implementation_campus_unknown": unknown_campus,
        },
        "provenance": dict(provenance_counts),
        "bundle_digest": bundle.bundle_digest,
        "source_revision": revision,
        "adapter_version": ADAPTER_VERSION,
    }
    finish_status = "partial" if quarantine_ids else "succeeded"
    finished = run.finish(editor_session, editor_token, finish_status, counts)
    return {
        "replayed": False,
        "resumed": run.resumed,
        "run_id": run_id,
        "run_key": run_key,
        "status": finish_status,
        "counts": counts,
        "errors": [],
        "bundle_digest": bundle.bundle_digest,
        "source_revision": revision,
        "organization_id": org_id,
        "decision_id": decision_id,
        "source_id": source_id,
        "artifacts": artifacts,
        "editions": editions,
        "taxonomy_observations": taxonomy_observations,
        "taxonomies": taxonomies_report,
        "quarantine_ids": quarantine_ids,
        "mappings": mappings,
        "components": components,
        "finish_result": finished,
        "organization": org_result,
        "campus_id": campus_id,
    }


def roundtrip_check(admin_conn, org_id: str, bundle: LoadedBundle, report: dict[str, Any]) -> dict[str, Any]:
    """Verify available source fields against canonical tables using an admin read connection."""
    errors: list[str] = []
    checked = 0
    # organization
    row = bundle.keyed["universities"][UNIVERSITY_EXTERNAL_KEY][1]
    actual = query_rows(admin_conn,
        "SELECT official_name, official_site FROM core.organization_version WHERE entity_id=%s::uuid ORDER BY recorded_at DESC LIMIT 1",
        (org_id,),
    ).fetchone()
    checked += 1
    if actual != (row["name"], row["official_site"]):
        errors.append(f"organization mismatch: {actual}")
    # units
    for key, info in report["mappings"]["org_units"].items():
        row = info["row"]
        actual = query_rows(admin_conn,
            "SELECT name, official_code FROM core.org_unit_version WHERE entity_id=%s::uuid ORDER BY recorded_at DESC LIMIT 1",
            (info["entity_id"],),
        ).fetchone()
        checked += 1
        if actual != (row["name"], row.get("code") or None):
            errors.append(f"unit mismatch {key}: {actual}")
    # directions
    for key, info in report["mappings"]["directions"].items():
        row = info["row"]
        actual = query_rows(admin_conn,
            "SELECT official_code, name, level_code, qualification_label_observed FROM prg.direction_version WHERE entity_id=%s::uuid ORDER BY recorded_at DESC LIMIT 1",
            (info["entity_id"],),
        ).fetchone()
        checked += 1
        expected = (row["code"], row["name"], "not_stated", row.get("qualification_label"))
        if actual != expected:
            errors.append(f"direction mismatch {key}: {actual} != {expected}")
    # programs / profiles / programs units / designations
    for key, info in report["mappings"]["programs"].items():
        row = info["row"]
        pv = query_rows(admin_conn,
            "SELECT name FROM prg.program_version WHERE version_id=%s::uuid", (info["version_id"],)
        ).fetchone()
        prof = query_rows(admin_conn,
            "SELECT name, profile_code, profile_code_status FROM prg.profile_version WHERE version_id=%s::uuid",
            (info["profile_version_id"],),
        ).fetchone()
        pu = query_rows(admin_conn,
            "SELECT program_id, org_unit_id, relation_type FROM prg.program_unit WHERE id=%s::uuid",
            (info["program_unit_id"],),
        ).fetchone()
        checked += 4
        if pv != (row["name"],):
            errors.append(f"program mismatch {key}: {pv}")
        if prof != (row["name"], row.get("code") or None, "known" if row.get("code") else "not_stated"):
            errors.append(f"profile mismatch {key}: {prof}")
        if str(pu[0]) != info["entity_id"] or str(pu[1]) != info["org_unit_id"] or pu[2] != "delivery":
            errors.append(f"program_unit mismatch {key}: {pu}")
    # implementations
    for key, info in report["mappings"]["implementations"].items():
        row = info["row"]
        iv = query_rows(admin_conn,
            """SELECT admission_year, study_form, study_form_status, language, language_status,
                      duration_text, campus_state, standard_state, standard_id
               FROM prg.implementation_version WHERE version_id=%s::uuid""",
            (info["version_id"],),
        ).fetchone()
        units = query_rows(admin_conn,
            "SELECT count(*) FROM prg.implementation_unit WHERE implementation_id=%s::uuid",
            (info["entity_id"],),
        ).fetchone()[0]
        campus_link = query_rows(admin_conn,
            "SELECT count(*) FROM prg.implementation_campus WHERE implementation_id=%s::uuid",
            (info["entity_id"],),
        ).fetchone()[0]
        checked += 3
        expected_form = row.get("study_form")
        expected_lang = row.get("language")
        if iv != (
            int(row["campaign_year"]), expected_form, "known" if expected_form is not None else "not_stated",
            expected_lang, "known" if expected_lang is not None else "not_stated",
            row.get("study_duration_label"),
            "known" if row.get("campus_scope") == "head_moscow" else "unverified",
            "unverified", None,
        ):
            errors.append(f"implementation mismatch {key}: {iv}")
        if units != len(row.get("department_keys_in_document") or []):
            errors.append(f"implementation units mismatch {key}: {units}")
        if campus_link != (1 if row.get("campus_scope") == "head_moscow" else 0):
            errors.append(f"implementation campus mismatch {key}: {campus_link}")
    # taxonomies
    for tax_key, info in report["taxonomies"].items():
        cats = query_rows(admin_conn,
            "SELECT code, name, definition, ordinal FROM cls.taxonomy_category WHERE taxonomy_version_id=%s::uuid ORDER BY ordinal",
            (info["version_id"],),
        ).fetchall()
        checked += len(cats)
        expected = [(c["code"], c["name"], c["definition"], c["ordinal"]) for c in info["categories"]]
        if [tuple(x) for x in cats] != expected:
            errors.append(f"taxonomy mismatch {tax_key}")
    # quarantine count reconciliation
    qcount = query_rows(admin_conn,
        "SELECT count(*) FROM ing.quarantine_item WHERE run_id=%s::uuid", (report["run_id"],)
    ).fetchone()[0]
    checked += 1
    if qcount != report["counts"]["quarantined_total"]:
        errors.append(f"quarantine count mismatch: {qcount}")
    return {"checked": checked, "errors": errors, "ok": not errors}
