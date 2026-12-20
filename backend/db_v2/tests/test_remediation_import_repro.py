"""Remediation regressions for import reproducibility/provenance and portability.

Covers F-10, F-11, F-12 and F-19.
"""
from __future__ import annotations

import hashlib
import secrets
import subprocess
from pathlib import Path

import psycopg
import pytest
from auth_helpers import setup_org_roles
from helpers import LOGIN_ROLES, clone_from_template
from helpers import TestDatabase as _TestDatabase

from andromeda_db2 import operations_publication as ops
from andromeda_db2.adapters.bmstu import (
    BMSTU_ORGANIZATION_ID,
    PINNED_FILES,
    SOURCE_REVISION,
    SourceIntegrityError,
    import_academic_slice,
    load_bundle,
)

PRODUCT_ROOT = Path(__file__).resolve().parents[3]


def test_remediation_f10_f19_pinned_source_lf_crlf_and_portability(tmp_path):
    # Pinned constants are git blob hashes of the pinned commit (LF canonical bytes).
    for rel, pinned in PINNED_FILES.items():
        blob = subprocess.check_output(["git", "show", f"{SOURCE_REVISION}:{rel}"], cwd=str(PRODUCT_ROOT))
        assert hashlib.sha256(blob).hexdigest() == pinned, rel
        assert b"\r" not in blob, rel
    # Both LF and CRLF checkouts of the same canonical bytes pass verification.
    lf_root = tmp_path / "lf"
    crlf_root = tmp_path / "crlf"
    for rel in PINNED_FILES:
        blob = subprocess.check_output(["git", "show", f"{SOURCE_REVISION}:{rel}"], cwd=str(PRODUCT_ROOT))
        for root, data in ((lf_root, blob), (crlf_root, blob.replace(b"\n", b"\r\n"))):
            dest = root / rel
            dest.parent.mkdir(parents=True, exist_ok=True)
            dest.write_bytes(data)
    original = load_bundle(PRODUCT_ROOT, strict_git=False)
    lf_bundle = load_bundle(lf_root, strict_git=False)
    crlf_bundle = load_bundle(crlf_root, strict_git=False)
    assert lf_bundle.bundle_digest == original.bundle_digest == crlf_bundle.bundle_digest
    # Tampering one byte is still rejected.
    target = lf_root / "backend/data/bmstu-2026/data/universities.jsonl"
    target.write_bytes(target.read_bytes() + b"\n")
    with pytest.raises(SourceIntegrityError) as exc:
        load_bundle(lf_root, strict_git=False)
    assert "source digest mismatch" in str(exc.value)
    # F-19 portability: no hardcoded workstation path remains in tests/helpers.
    test_src = (PRODUCT_ROOT / "backend/db_v2/tests/test_m5_import.py").read_text(encoding="utf-8")
    helpers_src = (PRODUCT_ROOT / "backend/db_v2/tests/helpers.py").read_text(encoding="utf-8")
    assert "D:\\andromeda-product-stage05" not in test_src
    assert "D:\\andromeda-stage04-lab" not in helpers_src
    gitattributes = (PRODUCT_ROOT / ".gitattributes").read_text(encoding="utf-8")
    assert "taxonomy.py text eol=lf" in gitattributes
    assert "discipline.py text eol=lf" in gitattributes


def _fresh_db_from_template(template_cluster, name: str) -> _TestDatabase:
    cluster = template_cluster["cluster"]
    admin_postgres = cluster.admin_dsn("postgres")
    clone_from_template(admin_postgres, template_cluster["template_db"], name, "test")
    role_dsns = {
        key: psycopg.conninfo.make_conninfo(
            host="127.0.0.1", port=str(cluster.port),
            user=template_cluster["logins"][key][0],
            password=template_cluster["logins"][key][1],
            dbname=name,
        )
        for key in LOGIN_ROLES
    }
    return _TestDatabase(
        admin_dsn=cluster.admin_dsn(name), database=name, role_dsns=role_dsns,
        migrator_dsn="", environment="test",
    )


def _fresh_import_and_release(template_cluster, name: str):
    db = _fresh_db_from_template(template_cluster, name)
    roles = setup_org_roles(
        db, BMSTU_ORGANIZATION_ID, ingest=True, edit=True, decide=True, read=True,
    )
    with db.connect("importer", autocommit=True) as imp, \
         db.connect("editor", autocommit=True) as ed, \
         db.connect("reviewer", autocommit=True) as rev:
        report = import_academic_slice(
            product_root=PRODUCT_ROOT,
            importer_conn=imp, importer_token=roles["importer"]["token"],
            editor_conn=ed, editor_token=roles["editor"]["token"],
            reviewer_conn=rev, reviewer_token=roles["reviewer"]["token"],
            org_id=BMSTU_ORGANIZATION_ID, activate_reader=False,
        )
    refs = [(c["kind"], c["ref"]) for c in report["components"]]
    with db.connect("editor", autocommit=True) as ed, db.connect("reviewer", autocommit=True) as rev:
        release_id = str(ed.execute(
            "SELECT pub.create_release(%s,%s::uuid,'academic','repro-academic',%s,NULL,%s)",
            (roles["editor"]["token"], BMSTU_ORGANIZATION_ID,
             report["bundle_digest"], "repro-create"),
        ).fetchone()[0])
        ops.add_manifest_entries(ed, roles["editor"]["token"], release_id, refs)
        dec = ops.create_decision(
            rev, roles["reviewer"]["token"], BMSTU_ORGANIZATION_ID, "publish",
            "repro decision", [release_id], idempotency_key="repro-decision",
        )
        validation = ops.validate_release(
            rev, roles["reviewer"]["token"], release_id, dec,
            idempotency_key="repro-validate",
        )
    with db.admin() as admin:
        chain = admin.execute(
            """SELECT
                 (SELECT count(*) FROM prv.observation),
                 (SELECT count(*) FROM prv.claim),
                 (SELECT count(*) FROM prv.evidence_link),
                 (SELECT count(*) FROM prv.accepted_fact),
                 (SELECT count(*) FROM prv.accepted_fact af
                   JOIN prv.accepted_fact_claim ac ON ac.accepted_fact_id=af.id
                   JOIN prv.claim c ON c.id=ac.claim_id
                   JOIN prv.evidence_link el ON el.claim_id=c.id AND el.observation_id=c.observation_id
                   JOIN prv.observation o ON o.id=c.observation_id
                  WHERE o.extraction_status='ok' AND af.status='accepted')"""
        ).fetchone()
    return {
        "report": report,
        "refs": refs,
        "validation": validation,
        "chain": chain,
        "bundle_digest": report["bundle_digest"],
    }


def test_remediation_f11_f12_two_fresh_imports_are_reproducible_with_receipts(template_cluster):
    names = [f"andromeda_db2_test_repro_{secrets.token_hex(3)}" for _ in range(2)]
    admin_postgres = template_cluster["cluster"].admin_dsn("postgres")
    try:
        r1 = _fresh_import_and_release(template_cluster, names[0])
        r2 = _fresh_import_and_release(template_cluster, names[1])
        for res in (r1, r2):
            counts = res["report"]["counts"]
            assert counts["source_rows_total"] == 410
            assert counts["canonical_total"] == 389
            assert counts["quarantined_total"] == 21
            assert counts["external_identifiers"] == 390
            assert counts["relations"] == 226
            assert counts["taxonomies"]["bmstu-subject-domain-16"]["category_count"] == 16
            assert counts["taxonomies"]["taxonomy-22"]["category_count"] == 22
            assert len(res["refs"]) == 1479
            assert res["validation"]["status"] == "passed", res["validation"]
            observations, claims, links, receipts, receipt_chain = res["chain"]
            assert observations == 412
            assert claims > 0 and links > 0 and receipts > 0
            assert receipt_chain == receipts
            assert counts["provenance"]["accepted_facts"] == receipts
        assert r1["bundle_digest"] == r2["bundle_digest"]
        assert r1["refs"] == r2["refs"]
        assert r1["validation"]["manifest_digest"] == r2["validation"]["manifest_digest"]
        assert r1["report"]["counts"] == r2["report"]["counts"]
    finally:
        with psycopg.connect(admin_postgres, autocommit=True) as admin:
            for name in names:
                admin.execute(
                    "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname=%s AND pid<>pg_backend_pid()",
                    (name,),
                )
                admin.execute(f'DROP DATABASE IF EXISTS "{name}" WITH (FORCE)')
