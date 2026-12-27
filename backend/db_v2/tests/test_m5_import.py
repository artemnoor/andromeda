"""M5 real BMSTU import and release tests."""
from __future__ import annotations

import shutil
from pathlib import Path

import psycopg
import pytest

from andromeda_db2.adapters.bmstu import (
    PINNED_FILES,
    SOURCE_REVISION,
    SourceIntegrityError,
    import_academic_slice,
    load_bundle,
    roundtrip_check,
)


def test_real_import_counts_quarantine_idempotency_and_roundtrip(imported_db, imported_base):
    report = imported_base["report"]
    roles = imported_base["roles"]
    org_id = imported_base["organization_id"]
    counts = report["counts"]
    assert report["replayed"] is False
    # Reconciliation of the real academic slice.
    assert counts["source_rows_total"] == 1 + 77 + 53 + 152 + 127 == 410
    assert counts["observations_total"] == 410
    assert counts["families"]["universities"] == {"source_rows": 1, "observations": 1, "canonical": 1, "quarantined": 0}
    assert counts["families"]["departments"]["canonical"] == 77
    assert counts["families"]["directions"]["canonical"] == 53
    assert counts["families"]["educational_programs"]["canonical"] == 152
    assert counts["families"]["program_offerings"] == {"source_rows": 127, "observations": 127, "canonical": 106, "quarantined": 21}
    assert counts["quarantined_total"] == 21
    assert counts["quarantine_by_reason"] == {"missing_program_reference": 21}
    assert counts["canonical_total"] == 389
    assert counts["taxonomies"]["bmstu-subject-domain-16"]["category_count"] == 16
    assert counts["taxonomies"]["taxonomy-22"]["category_count"] == 22
    assert counts["site_relations"] == 72
    assert counts["unknown_admin_relations"] == 77
    assert counts["unknowns"]["unit_campus_unknown"] == 5
    assert counts["unknowns"]["implementation_language_not_stated"] == 106
    assert counts["unknowns"]["implementation_campus_unknown"] == 0
    assert counts["external_identifiers"] == 1 + 1 + 77 + 53 + 152 + 106 == 390
    assert report["bundle_digest"]
    assert report["source_revision"] == SOURCE_REVISION
    assert len(report["components"]) > 1400
    # Actual DB state.
    with imported_db.admin() as admin:
        assert admin.execute("SELECT count(*) FROM core.organization").fetchone()[0] == 1
        assert admin.execute("SELECT count(*) FROM core.org_unit").fetchone()[0] == 77
        assert admin.execute("SELECT count(*) FROM prg.direction").fetchone()[0] == 53
        assert admin.execute("SELECT count(*) FROM prg.program").fetchone()[0] == 152
        assert admin.execute("SELECT count(*) FROM prg.profile").fetchone()[0] == 152
        assert admin.execute("SELECT count(*) FROM prg.implementation").fetchone()[0] == 106
        assert admin.execute("SELECT count(*) FROM core.org_relation").fetchone()[0] == 226
        assert admin.execute("SELECT count(*) FROM ing.quarantine_item").fetchone()[0] == 21
        assert admin.execute("SELECT count(*) FROM prv.observation").fetchone()[0] == 410 + 2
        assert admin.execute("SELECT count(*) FROM cls.taxonomy").fetchone()[0] == 2
        assert admin.execute("SELECT count(*) FROM cls.taxonomy_category").fetchone()[0] == 38
        assert admin.execute("SELECT count(*) FROM idn.external_identifier").fetchone()[0] == 390
        # No invented standards/agreements/campuses.
        assert admin.execute("SELECT count(*) FROM prg.education_standard").fetchone()[0] == 0
        assert admin.execute("SELECT count(*) FROM core.joint_agreement").fetchone()[0] == 0
        assert admin.execute("SELECT count(*) FROM core.campus").fetchone()[0] == 1
        assert admin.execute("SELECT count(*) FROM prg.implementation_version WHERE standard_id IS NOT NULL").fetchone()[0] == 0
        # Explicit unknowns preserved.
        assert admin.execute(
            "SELECT count(*) FROM prg.implementation_version WHERE language IS NULL AND language_status='not_stated'"
        ).fetchone()[0] == 106
        assert admin.execute(
            "SELECT count(*) FROM prg.implementation_version WHERE standard_state='unverified' AND standard_id IS NULL"
        ).fetchone()[0] == 106
        assert admin.execute(
            "SELECT count(*) FROM core.campus_version WHERE name_status='unverified' AND organization_id=%s::uuid",
            (org_id,),
        ).fetchone()[0] == 1
        # quaternions/quarantine raw payload preserved
        q = admin.execute(
            "SELECT raw_payload, reason, observation_id FROM ing.quarantine_item ORDER BY source_line LIMIT 1"
        ).fetchone()
        assert q[1] == "missing_program_reference" and q[0].get("external_key") and q[2] is not None
        assert admin.execute("SELECT status FROM ing.ingestion_run WHERE run_key='bmstu-academic-core-v1'").fetchone()[0] == "partial"
        roundtrip = roundtrip_check(admin, org_id, load_bundle(), report)
    assert roundtrip["ok"] is True, roundtrip["errors"]
    assert roundtrip["checked"] > 400

    # Idempotent repeat returns stored counts and creates no duplicates.
    with imported_db.connect("importer", autocommit=True) as imp, \
         imported_db.connect("editor", autocommit=True) as ed, \
         imported_db.connect("reviewer", autocommit=True) as rev:
        replay = import_academic_slice(
            product_root=None,
            importer_conn=imp,
            importer_token=roles["importer"]["token"],
            editor_conn=ed,
            editor_token=roles["editor"]["token"],
            reviewer_conn=rev,
            reviewer_token=roles["reviewer"]["token"],
            org_id=org_id,
        )
    assert replay["replayed"] is True
    assert replay["counts"]["quarantined_total"] == 21
    assert replay["counts"]["families"]["program_offerings"]["canonical"] == 106
    with imported_db.admin() as admin:
        assert admin.execute("SELECT count(*) FROM prg.program").fetchone()[0] == 152
        assert admin.execute("SELECT count(*) FROM prg.implementation").fetchone()[0] == 106
        assert admin.execute("SELECT count(*) FROM ing.quarantine_item").fetchone()[0] == 21
        assert admin.execute("SELECT count(*) FROM core.org_relation").fetchone()[0] == 226
        assert admin.execute("SELECT count(*) FROM ing.ingestion_run").fetchone()[0] == 1
    # Conflicting repeat of the same idempotency key with a different payload digest is rejected.
    with imported_db.connect("importer", autocommit=True) as imp:
        with pytest.raises(psycopg.Error) as exc:
            imp.execute(
                "SELECT ing.begin_ingestion_run(%s,%s::uuid,%s,%s,%s)",
                (roles["importer"]["token"], org_id, "bmstu-academic-core-v1", SOURCE_REVISION, "f" * 64),
            )
        assert "idempotency_conflict" in exc.value.diag.message_primary


def test_tampered_pinned_source_is_rejected(tmp_path):
    root = tmp_path / "product"
    product_root = Path(__file__).resolve().parents[3]
    for rel in PINNED_FILES:
        dest = root / rel
        dest.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(product_root / rel, dest)
    # All pinned files unchanged with strict_git=False would pass; mutate one byte.
    target = root / "backend/data/bmstu-2026/data/universities.jsonl"
    target.write_bytes(target.read_bytes() + b"\n")
    with pytest.raises(SourceIntegrityError) as exc:
        load_bundle(root, strict_git=False)
    assert "source digest mismatch" in str(exc.value)


def test_installed_adapter_requires_explicit_pinned_root(monkeypatch, tmp_path):
    from andromeda_db2.adapters import bmstu

    checkout = Path(__file__).resolve().parents[3]
    wheel_module = tmp_path / "Lib/site-packages/andromeda_db2/adapters/bmstu.py"
    monkeypatch.setattr(bmstu, "__file__", str(wheel_module))
    monkeypatch.delenv("ANDROMEDA_DB2_PRODUCT_ROOT", raising=False)
    monkeypatch.chdir(checkout)
    with pytest.raises(SourceIntegrityError, match="product_root"):
        bmstu.default_product_root()
    monkeypatch.setenv("ANDROMEDA_DB2_PRODUCT_ROOT", ".")
    with pytest.raises(SourceIntegrityError, match="absolute"):
        bmstu.default_product_root()
    monkeypatch.setenv("ANDROMEDA_DB2_PRODUCT_ROOT", str(tmp_path))
    with pytest.raises(SourceIntegrityError, match="pinned source file is missing"):
        load_bundle()
    assert load_bundle(checkout).product_root == checkout
    monkeypatch.setenv("ANDROMEDA_DB2_PRODUCT_ROOT", str(checkout))
    assert load_bundle().product_root == checkout
