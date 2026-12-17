"""Remediation scaling benchmark/regression for finding F-14.

Uses the real BMSTU imported template plus synthetic designations created through
the application API to measure publication scaling on >10,000 manifest entries.
"""
from __future__ import annotations

import json
import os
import time
from pathlib import Path

from andromeda_db2.adapters.bmstu import BMSTU_ORGANIZATION_ID

DESIGNATION_PREFIX = "Bench remediation perf"
TOTAL_ENTRIES = 10479


def _add_designations(db, roles, org_obs: str, decision_id: str, start: int, count: int) -> None:
    token = roles["editor"]["token"]
    with db.connect("editor", autocommit=True) as ec:
        for i in range(start, start + count):
            ec.execute(
                """SELECT core.add_designation(%s,%s::uuid,'organization',%s::uuid,%s,
                    'official','en',NULL,NULL,false,false,'active',NULL,%s::uuid,%s::uuid,%s)""",
                (
                    token, BMSTU_ORGANIZATION_ID, BMSTU_ORGANIZATION_ID,
                    f"{DESIGNATION_PREFIX} {i}", org_obs, decision_id,
                    f"bench-remediation-perf-{i}",
                ),
            )


def test_remediation_f14_publication_scaling_over_10k_entries(imported_db, imported_base):
    roles = imported_base["roles"]
    report = imported_base["report"]
    refs = [(c["kind"], c["ref"]) for c in report["components"]]
    assert len(refs) == 1479
    editor_token = roles["editor"]["token"]
    reviewer_token = roles["reviewer"]["token"]
    reader_token = roles["reader"]["token"]
    with imported_db.admin() as admin:
        org_obs = str(admin.execute(
            "SELECT observation_id FROM prv.version_catalog WHERE kind='organization' AND version_id=%s::uuid",
            (report["organization"]["version_id"],),
        ).fetchone()[0])
        server_version = admin.execute("SHOW server_version").fetchone()[0]

    timings: dict[str, float] = {}
    metrics: dict = {
        "server_version": server_version,
        "base_entries": len(refs),
        "target_entries": TOTAL_ENTRIES,
        "timings_s": timings,
        "validations": {},
    }

    with imported_db.connect("editor", autocommit=True) as ec, \
         imported_db.connect("reviewer", autocommit=True) as rc, \
         imported_db.connect("reader", autocommit=True) as rd, \
         imported_db.admin() as admin:
        t = time.perf_counter()
        base_release = str(ec.execute(
            "SELECT pub.create_release(%s,%s::uuid,'academic','remediation-perf-base',%s,NULL,NULL)",
            (editor_token, BMSTU_ORGANIZATION_ID, report["bundle_digest"]),
        ).fetchone()[0])
        timings["create_release_1479"] = time.perf_counter() - t
        t = time.perf_counter()
        for kind, ref in refs:
            ec.execute(
                "SELECT pub.add_release_entry(%s,%s::uuid,%s,%s::uuid)",
                (editor_token, base_release, kind, ref),
            )
        timings["manifest_build_1479"] = time.perf_counter() - t
        base_dec = str(rc.execute(
            """SELECT gov.create_decision(%s,%s::uuid,'publish',ARRAY['remediation-perf-base']::text[],
                'remediation perf decision','{}'::text[],NULL,NULL,'remediation-perf-base-dec')""",
            (reviewer_token, BMSTU_ORGANIZATION_ID),
        ).fetchone()[0])
        t = time.perf_counter()
        base_val = rc.execute(
            "SELECT pub.validate_release(%s,%s::uuid,'academic-core-05.1','1',%s::uuid,NULL)",
            (reviewer_token, base_release, base_dec),
        ).fetchone()[0]
        timings["validate_1479"] = time.perf_counter() - t
        assert base_val["status"] == "passed", base_val
        assert base_val["coverage_kind"] == "full"
        metrics["validations"]["1479"] = {
            "status": base_val["status"],
            "entry_count": base_val["entry_count"],
        }
        t = time.perf_counter()
        ec.execute(
            "SELECT pub.activate_release(%s,%s::uuid,'remediation perf activation',NULL)",
            (editor_token, base_release),
        ).fetchone()
        timings["activate_1479"] = time.perf_counter() - t
        t = time.perf_counter()
        rd.execute(
            "SELECT pub.read_release(%s,%s::uuid)", (reader_token, base_release)
        ).fetchone()
        timings["read_1479"] = time.perf_counter() - t
        t = time.perf_counter()
        verified = rd.execute(
            "SELECT pub.verify_release(%s,%s::uuid)", (reader_token, base_release)
        ).fetchone()[0]
        timings["verify_1479"] = time.perf_counter() - t
        assert verified["valid"] is True and verified["entries_checked"] == 1479, verified
        t = time.perf_counter()
        admin.execute("SELECT pub.compute_manifest_digest(%s::uuid)", (base_release,)).fetchone()
        timings["digest_1479"] = time.perf_counter() - t

        created = 0
        for target, add_count in ((3479, 2000), (TOTAL_ENTRIES, 7000)):
            t = time.perf_counter()
            _add_designations(
                imported_db, roles, org_obs, report["decision_id"], created, add_count
            )
            timings[f"create_designations_{target}"] = time.perf_counter() - t
            created += add_count
            designation_ids = [str(r[0]) for r in admin.execute(
                "SELECT id FROM core.entity_designation WHERE designation_value LIKE %s ORDER BY id",
                (DESIGNATION_PREFIX + " %",),
            ).fetchall()]
            assert len(designation_ids) == created
            release_key = f"remediation-perf-{target}"
            t = time.perf_counter()
            release_id = str(ec.execute(
                "SELECT pub.create_release(%s,%s::uuid,'academic',%s,%s,NULL,NULL)",
                (editor_token, BMSTU_ORGANIZATION_ID, release_key, report["bundle_digest"]),
            ).fetchone()[0])
            timings[f"create_release_{target}"] = time.perf_counter() - t
            t = time.perf_counter()
            for kind, ref in refs:
                ec.execute(
                    "SELECT pub.add_release_entry(%s,%s::uuid,%s,%s::uuid)",
                    (editor_token, release_id, kind, ref),
                )
            for designation_id in designation_ids:
                ec.execute(
                    "SELECT pub.add_release_entry(%s,%s::uuid,'designation',%s::uuid)",
                    (editor_token, release_id, designation_id),
                )
            timings[f"manifest_build_{target}"] = time.perf_counter() - t
            decision = str(rc.execute(
                """SELECT gov.create_decision(%s,%s::uuid,'publish',ARRAY[%s]::text[],
                    'remediation perf scaled decision','{}'::text[],NULL,NULL,%s)""",
                (reviewer_token, BMSTU_ORGANIZATION_ID, release_key, f"remediation-perf-{target}-dec"),
            ).fetchone()[0])
            t = time.perf_counter()
            validation = rc.execute(
                "SELECT pub.validate_release(%s,%s::uuid,'academic-core-05.1','1',%s::uuid,NULL)",
                (reviewer_token, release_id, decision),
            ).fetchone()[0]
            timings[f"validate_{target}"] = time.perf_counter() - t
            assert validation["status"] == "passed", (
                target, validation.get("errors", [])[:10]
            )
            assert validation["entry_count"] == target
            assert validation["coverage_kind"] == "full"
            metrics["validations"][str(target)] = {
                "status": validation["status"],
                "entry_count": validation["entry_count"],
            }
            t = time.perf_counter()
            admin.execute(
                "SELECT pub.compute_manifest_digest(%s::uuid)", (release_id,)
            ).fetchone()
            timings[f"digest_{target}"] = time.perf_counter() - t

    # Budgets catch quadratic or accidental repeated-scan regressions while allowing CI noise.
    assert timings["validate_1479"] < 30.0, timings
    assert timings["validate_3479"] < 45.0, timings
    assert timings["validate_10479"] < 60.0, timings
    # 3x more entries (3479 -> 10479) must not show quadratic growth (would be ~9x+).
    assert timings["validate_10479"] <= max(15.0, timings["validate_3479"] * 6.0), timings
    assert timings["manifest_build_10479"] < 90.0, timings
    assert timings["digest_10479"] < 5.0, timings
    assert all(v["status"] == "passed" for v in metrics["validations"].values())

    output = os.environ.get("ANDROMEDA_DB2_BENCHMARK_OUTPUT")
    if output:
        Path(output).parent.mkdir(parents=True, exist_ok=True)
        Path(output).write_text(
            json.dumps(metrics, indent=2, sort_keys=True), encoding="utf-8"
        )
