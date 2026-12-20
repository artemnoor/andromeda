"""Positive migration contracts. PostgreSQL clusters and historical adapter are local."""
from __future__ import annotations

import importlib.util
import secrets
import subprocess
import sys
import uuid
from pathlib import Path

import psycopg
import pytest
from auth_helpers import create_org_with_provenance, seed_provenance, setup_org_roles
from helpers import TestDatabase as _TestDatabase
from helpers import run_migrations
from remediation_helpers import _facts, add_full_dataset, publish_release
from test_m1_foundation import insert_grant
from test_m6_deployment import schema_fingerprint
from test_remediation_migration_upgrade import _upgrade

from andromeda_db2 import operations_publication as pub


@pytest.fixture
def legacy(template_cluster):
    cluster = template_cluster["cluster"]
    name = f"andromeda_db2_test_legacy_{secrets.token_hex(4)}"
    admin = cluster.admin_dsn("postgres")
    info = cluster.bootstrap(name)
    dsns = {
        k: psycopg.conninfo.make_conninfo(host="127.0.0.1", port=cluster.port,
                                         dbname=name, user=login, password=pw)
        for k, (login, pw) in template_cluster["logins"].items()
    }
    try:
        _upgrade(info["migrator_dsn"], name, "0005_publication")
        yield _TestDatabase(admin_dsn=cluster.admin_dsn(name), database=name,
                            role_dsns=dsns, migrator_dsn=info["migrator_dsn"])
    finally:
        with psycopg.connect(admin, autocommit=True) as conn:
            conn.execute(f'DROP DATABASE IF EXISTS "{name}" WITH (FORCE)')


def _upgrade_and_compare(legacy, clean):
    _upgrade(legacy.migrator_dsn, legacy.database, "head")
    _upgrade(legacy.migrator_dsn, legacy.database, "head")
    with legacy.admin() as old, clean.admin() as new:
        assert schema_fingerprint(old)[0] == schema_fingerprint(new)[0]
        assert old.execute(
            "SELECT count(*) FROM pg_trigger WHERE NOT tgisinternal AND tgenabled <> 'O'"
        ).fetchone()[0] == 0


def _snapshot(db):
    with db.admin() as c:
        return c.execute("""
            SELECT (SELECT md5(string_agg(to_jsonb(e)::text, ',' ORDER BY id))
                      FROM (SELECT id, release_id, component_kind, row_version_ref, scope_org_id,
                                   content_digest, entry_schema_version, required, recorded_at
                              FROM pub.release_manifest_entry) e),
                   (SELECT md5(string_agg(to_jsonb(a)::text, ',' ORDER BY id))
                      FROM pub.release_activation a),
                   (SELECT md5(string_agg(to_jsonb(r)::text, ',' ORDER BY id))
                      FROM (SELECT id, release_key, status, manifest_digest FROM pub.release) r),
                   (SELECT md5(string_agg(to_jsonb(v)::text, ',' ORDER BY id))
                      FROM (SELECT id, validation_status, manifest_digest FROM pub.release_validation) v),
                   (SELECT md5(string_agg(to_jsonb(p)::text, ',' ORDER BY version_id))
                      FROM prg.program_version p),
                   (SELECT count(*) FROM ing.quarantine_item),
                   (SELECT count(*) FROM prv.observation)
        """).fetchone()


def _successor(c, token, source, key):
    return str(c.execute("SELECT pub.create_successor(%s,%s,%s,%s)",
                         (token, source, key, key)).fetchone()[0])


def test_nf04_populated_0006_rollback_and_successor(legacy, db):
    # Synthetic 0005 organization, with its draft already containing an entry.
    org = create_org_with_provenance(legacy, label="mixed")
    oid, roles = org["org_id"], org["roles"]
    org["org_version_id"] = version = str(org["organization"]["version_id"])
    editor = roles["editor"]["token"]
    with legacy.connect("editor") as c:
        draft = pub.create_release(c, editor, oid, "academic", "draft-5")
        pub.add_manifest_entries(c, editor, draft, [("organization", version)])
    _upgrade(legacy.migrator_dsn, legacy.database, "0006_remediation")
    # Supply the new guarantees independently through 0006 APIs.
    with legacy.connect("importer", autocommit=True) as imp, legacy.connect("editor", autocommit=True) as ed:
        _facts(imp, ed, oid, roles, org["prov"], "organization", oid, version,
               {"official_name": "Organization mixed", "status": "active"}, "mixed-org")
        ed.execute("SELECT pub.set_release_coverage(%s,%s,'full','{}')", (editor, draft))
    components = add_full_dataset(legacy, org, label="mixed")["components"]
    current = publish_release(legacy, org, components, key="valid-6")
    assert current["validation"]["status"] == "passed"
    before = _snapshot(legacy)
    # Force a DDL error *after* entry classification; prove transactional rollback.
    with legacy.admin() as c:
        c.execute("CREATE TABLE db2_meta.legacy_claim_review (sentinel int)")
    failed = run_migrations(legacy.migrator_dsn, legacy.database, "test")
    assert failed.returncode != 0 and "legacy_claim_review" in failed.stderr
    with legacy.admin() as c:
        assert c.execute("SELECT version_num FROM db2_meta.alembic_version_db2").fetchone() == ("0006_remediation",)
        assert not c.execute("""SELECT 1 FROM information_schema.columns WHERE
            table_schema='pub' AND table_name='release_manifest_entry'
            AND column_name='canonicalization_version'""").fetchone()
        assert c.execute("""SELECT tgenabled FROM pg_trigger
            WHERE tgname='release_manifest_entry_mutation_guard'""").fetchone() == ("O",)
        c.execute("DROP TABLE db2_meta.legacy_claim_review")
    assert before == _snapshot(legacy)
    _upgrade_and_compare(legacy, db)
    assert before == _snapshot(legacy)
    with legacy.admin() as c:
        assert c.execute("""SELECT canonicalization_version,count(*) FROM pub.release_manifest_entry
                            GROUP BY 1 ORDER BY 1""").fetchall() == [(1, 1), (2, len(components))]
    readers = setup_org_roles(legacy, oid, ingest=False, edit=False, decide=False, read=True)
    reader = readers["reader"]["token"]
    editor = legacy.issue_token_for("editor", roles["editor"]["actor_id"], ["editor"], oid)
    reviewer = legacy.issue_token_for("reviewer", roles["reviewer"]["actor_id"], ["reviewer"], oid)
    with legacy.connect("reader") as rd:
        check = pub.verify_release(rd, reader, current["release_id"])
        assert check["valid"] and check["integrity_verified"] and check["canonicalization_versions"] == [2]
    with legacy.connect("editor", autocommit=True) as ec, legacy.connect("reviewer") as rc:
        pub.add_manifest_entries(ec, editor, draft, [("organization", version)])
        with pytest.raises(psycopg.Error, match="legacy_successor_required"):
            pub.add_manifest_entries(ec, editor, draft, components[1:2])
        successor = _successor(ec, editor, draft, "from-draft")
        assert successor == _successor(ec, editor, draft, "from-draft")
        pub.add_manifest_entries(ec, editor, successor, components[1:])
        dec = pub.create_decision(rc, reviewer, oid, "publish", "validate successor", [successor])
        assert pub.validate_release(rc, reviewer, successor, dec)["status"] == "passed"
    with legacy.connect("editor") as ec:
        pub.activate_release(ec, editor, successor, "approved successor")
    with legacy.connect("reader") as rd:
        assert pub.verify_release(rd, reader, successor)["valid"]
        assert pub.verify_release(rd, reader, current["release_id"])["valid"]


def _baseline_bundle(root):
    # 0005's two Python taxonomy files were pinned with Windows CRLF hashes.
    revision = "8d1da8f27a59a0ac05ca9dd5e997f64234e4b69a"

    def blob(path):
        return subprocess.check_output(
            ["git", "-C", str(Path(__file__).resolve().parents[3]), "show", f"{revision}:{path}"]
        )

    path = root / "adapter_0005.py"
    path.write_bytes(blob("backend/db_v2/andromeda_db2/adapters/bmstu.py"))
    spec = importlib.util.spec_from_file_location("bmstu_0005", path)
    adapter = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = adapter
    spec.loader.exec_module(adapter)
    for name in adapter.PINNED_FILES:
        data = blob(name)
        if name.endswith(".py"):
            data = data.replace(b"\r\n", b"\n").replace(b"\n", b"\r\n")
        dest = root / name
        dest.parent.mkdir(parents=True, exist_ok=True)
        dest.write_bytes(data)
    return adapter


def _claim(db, token, oid, program, obs):
    with db.connect("importer") as c:
        claim = c.execute(
            """SELECT prv.record_claim(%s,%s,'program',%s,'program.name','Fixture',
                NULL,NULL,NULL,NULL,'known',%s,'v1')""", (token, oid, program, obs)
        ).fetchone()[0]
        link = c.execute(
            "SELECT prv.link_evidence(%s,%s,%s,%s,NULL,'supports','primary',NULL,'available')",
            (token, oid, claim, obs),
        ).fetchone()[0]
        return str(claim), str(link)


def test_nf04_nf05_0005_bmstu_legacy_history(legacy, db, tmp_path):
    adapter = _baseline_bundle(tmp_path)
    oid = adapter.BMSTU_ORGANIZATION_ID
    roles = setup_org_roles(legacy, oid, read=True)
    ed, rv, reader, imp = (roles[k]["token"] for k in ("editor", "reviewer", "reader", "importer"))
    with legacy.connect("importer", autocommit=True) as ic, legacy.connect("editor", autocommit=True) as ec, \
            legacy.connect("reviewer", autocommit=True) as rc:
        report = adapter.import_academic_slice(
            product_root=tmp_path, importer_conn=ic, importer_token=imp, editor_conn=ec,
            editor_token=ed, reviewer_conn=rc, reviewer_token=rv, org_id=oid, strict_git=False,
        )
        refs = [(r["kind"], r["ref"]) for r in report["components"]]
        assert len(refs) == 1479 and report["counts"]["canonical_total"] == 389
        draft = pub.create_release(ec, ed, oid, "academic", "draft")
        pub.add_manifest_entries(ec, ed, draft, refs)
        ids = {}
        for key in ("validated", "historical", "retracted", "active"):
            release = pub.publish_release(ec, ed, rc, rv, oid, "academic", key, refs,
                                          activate=key != "validated")
            assert release["validation"]["status"] == "passed"
            ids[key] = release["release_id"]
            if key == "retracted":
                dec = pub.create_decision(rc, rv, oid, "retract", "test retraction", [key])
                pub.retract_release(ec, ed, ids[key], "test retraction", dec)

    # Synthetic conflict over a real observation. Do not mix it into import counts.
    with legacy.admin() as c:
        program, obs = c.execute(
            "SELECT entity_id, observation_id FROM prg.program_version ORDER BY version_id LIMIT 1"
        ).fetchone()
    claim, link = _claim(legacy, imp, oid, program, obs)
    partner = str(uuid.uuid4())
    with legacy.admin() as c:
        c.execute("INSERT INTO prv.claim_scope(claim_id,scope_kind,scope_id) VALUES (%s,'organization',%s)",
                  (claim, partner))
    before = _snapshot(legacy)
    assert before[-2:] == (21, 412)
    _upgrade_and_compare(legacy, db)
    assert before == _snapshot(legacy)

    with legacy.admin() as c:
        assert c.execute("""SELECT count(*) FROM pub.release_manifest_entry
                            WHERE canonicalization_version=1 AND content_digest=prv.json_digest(
                                pub._entry_content(release_manifest_entry))""").fetchone()[0] == 5 * len(refs)
        assert c.execute("SELECT organization_id FROM prv.observation WHERE id=%s", (obs,)).fetchone() == (None,)
        assert c.execute("SELECT organization_id FROM prv.claim WHERE id=%s", (claim,)).fetchone() == (None,)
        assert c.execute("SELECT organization_id FROM prv.evidence_link WHERE id=%s", (link,)).fetchone() == (None,)
        review = c.execute("""SELECT previous_assignment, candidate_orgs, previous_link_assignments
                              FROM db2_meta.legacy_claim_review WHERE claim_id=%s""", (claim,)).fetchone()
        assert set(map(str, review[1])) == {oid, partner}
        assert str(review[0]) == review[2][link]
        historical_time = c.execute("SELECT activated_at FROM pub.release_activation WHERE release_id=%s",
                                    (ids["historical"],)).fetchone()[0]
    with legacy.connect("reader") as rd:
        rd.execute("SET TimeZone TO 'America/New_York'")
        for rid in ids.values():
            check = pub.verify_release(rd, reader, rid)
            assert check["integrity_verified"] and check["canonicalization_versions"] == [1]
            assert not check["valid"] and not check["coverage_verified"]
            assert "coverage_unverified" in check["errors"]
            assert any(e.startswith("entry_missing_receipt:") for e in check["errors"])
        assert pub.read_release_at(rd, reader, oid, "academic", historical_time)["id"] == ids["historical"]
        assert pub.read_active_release(rd, reader, oid, "academic")["id"] == ids["active"]
    with legacy.connect("editor", autocommit=True) as ec, legacy.connect("reviewer", autocommit=True) as rc:
        ec.execute("SELECT pub.set_release_coverage(%s,%s,'full','{}')", (ed, draft))
        dec = pub.create_decision(rc, rv, oid, "publish", "draft revalidation", [draft])
        errors = pub.validate_release(rc, rv, draft, dec)["errors"]
        assert "legacy_successor_required" in errors
        assert not any(e.startswith("entry_digest_mismatch:") for e in errors)
        successor = _successor(ec, ed, ids["active"], "new-proof-needed")
        dec = pub.create_decision(rc, rv, oid, "publish", "check proof", [successor])
        validation = pub.validate_release(rc, rv, successor, dec)
        assert validation["status"] == "failed"
        assert any(e.startswith("entry_missing_receipt:") for e in validation["errors"])
        with pytest.raises(psycopg.Error, match="release_immutable"):
            ec.execute("SELECT pub.set_release_coverage(%s,%s,'full','{}')", (ed, ids["active"]))
    with legacy.admin() as c:
        assert c.execute("""SELECT count(*) FROM pub.release_manifest_entry e JOIN pub.release r
                            ON r.id=e.release_id WHERE r.id=%s AND r.supersedes_release_id=%s
                            AND e.canonicalization_version=2""", (successor, ids["active"])).fetchone()[0] == 1479
        with pytest.raises(psycopg.Error, match="manifest_immutable"):
            c.execute("""INSERT INTO pub.release_manifest_reference(entry_id,referenced_kind,referenced_ref)
                SELECT id,'program',gen_random_uuid() FROM pub.release_manifest_entry
                WHERE release_id=%s LIMIT 1""", (ids["active"],))
        c.rollback()
        # Isolated owner fault injection. No app-role trigger bypass.
        c.execute("ALTER TABLE pub.release_manifest_entry DISABLE TRIGGER release_manifest_entry_mutation_guard")
        c.execute("""UPDATE pub.release_manifest_entry SET content_digest=repeat('0',64) WHERE id=(
                     SELECT id FROM pub.release_manifest_entry WHERE release_id=%s LIMIT 1)""", (ids["validated"],))
        c.execute("ALTER TABLE pub.release_manifest_entry ENABLE TRIGGER release_manifest_entry_mutation_guard")
    with legacy.connect("reader") as rd:
        broken = pub.verify_release(rd, reader, ids["validated"])
        assert not broken["integrity_verified"] and "manifest_digest_mismatch" in broken["errors"]
        assert any(e.startswith("entry_digest_mismatch:") for e in broken["errors"])
    with (
        legacy.connect("editor", autocommit=True) as ec,
        pytest.raises(psycopg.Error, match="manifest_digest_mismatch"),
    ):
        _successor(ec, ed, ids["validated"], "bad-source")
    with legacy.admin() as c:
        assert not c.execute("SELECT 1 FROM pub.release WHERE release_key='bad-source'").fetchone()
    _resolve_claim(legacy, roles, oid, program, partner, claim)


def _resolve_claim(db, roles, oid, program, partner, claim):
    obs = seed_provenance(db, oid, roles, raw_value="Fixture", payload=b"Fixture")["observation_id"]
    token = roles["importer"]["token"]
    replacement, evidence = _claim(db, token, oid, program, obs)
    with (
        db.connect("importer", autocommit=True) as imp,
        pytest.raises(psycopg.Error, match="scope_mismatch"),
    ):
        imp.execute("SELECT prv.link_evidence(%s,%s,%s,%s,NULL,'supports')", (token, oid, claim, obs))
    with db.connect("reviewer", autocommit=True) as rc:
        rv = roles["reviewer"]["token"]
        dec = pub.create_decision(rc, rv, oid, "resolve", "review new source",
                                  [claim, replacement], evidence_refs=[evidence])
        sql = "SELECT prv.resolve_legacy_claim(%s,%s,%s,%s)"
        # Neither the queue nor a proposed replacement is an existence
        # oracle. An invalid identity is rejected before resolving either.
        for old_id in (claim, uuid.uuid4()):
            for new_id in (replacement, uuid.uuid4()):
                with pytest.raises(psycopg.errors.InvalidAuthorizationSpecification):
                    rc.execute(sql, ("invalid-session", old_id, new_id, dec))
                with pytest.raises(psycopg.errors.InsufficientPrivilege) as denied:
                    rc.execute(sql, (rv, old_id, new_id, dec))
                assert denied.value.diag.message_primary == "permission_denied"
                assert denied.value.diag.message_detail is None
        actor = roles["reviewer"]["actor_id"]
        with db.admin() as c:
            assert not c.execute("SELECT 1 FROM db2_meta.legacy_claim_resolution").fetchone()
            insert_grant(c, organization_id=partner, actor_id=actor, permission="decide",
                         module_scope="unrestricted", release_scope="unrestricted")
        rv = db.issue_token_for("reviewer", actor, ["reviewer"], oid)
        with pytest.raises(psycopg.Error, match="legacy_resolution_missing_basis"):
            rc.execute(sql, (rv, claim, replacement, uuid.uuid4()))
        assert str(rc.execute(sql, (rv, claim, replacement, dec)).fetchone()[0]) == replacement
    with db.admin() as c:
        assert c.execute("SELECT organization_id FROM prv.claim WHERE id=%s", (claim,)).fetchone() == (None,)
        assert c.execute("""SELECT count(*) FROM db2_meta.legacy_claim_resolution
                            WHERE claim_id=%s AND decision_id=%s""", (claim, dec)).fetchone() == (1,)


def test_nf05_already_backfilled_claim_review(legacy, db):
    # Simulate the persisted 0006 state with competing organization scopes
    # even when the observation itself still has a non-null assignment.
    from remediation_helpers import make_org

    _upgrade(legacy.migrator_dsn, legacy.database, "0006_remediation")
    org = make_org(legacy, "ambiguous")
    oid, roles = org["org_id"], org["roles"]
    program = add_full_dataset(legacy, org, label="ambiguous")["program"]["entity_id"]
    partner = str(uuid.uuid4())
    claim, link = _claim(legacy, roles["importer"]["token"], oid, program, org["prov"]["observation_id"])
    with legacy.admin() as c:
        c.execute("INSERT INTO prv.claim_scope(claim_id,scope_kind,scope_id) VALUES (%s,'organization',%s)",
                  (claim, partner))
        assert str(c.execute("SELECT organization_id FROM prv.claim WHERE id=%s", (claim,)).fetchone()[0]) == oid
    _upgrade_and_compare(legacy, db)
    with legacy.admin() as c:
        assert c.execute("SELECT organization_id FROM prv.evidence_link WHERE id=%s", (link,)).fetchone() == (None,)
        assert c.execute("SELECT claim_id::text FROM db2_meta.legacy_claim_review").fetchall() == [(claim,)]
    _resolve_claim(legacy, roles, oid, program, partner, claim)


def test_nf04_predecessor_contributors_and_revoked_proof(db):
    from remediation_helpers import make_org

    org = make_org(db, "predecessor")
    partner = make_org(db, "partner")
    ds = add_full_dataset(db, org, label="predecessor")
    source = publish_release(db, org, ds["components"], key="prior", activate=False)
    assert source["validation"]["status"] == "passed"
    rid = source["release_id"]
    ed, rd = (org["roles"][k]["token"] for k in ("editor", "reader"))
    with db.admin() as c:
        c.execute("""UPDATE pub.release_validation SET validation_status='revoked', revoked_at=clock_timestamp()
                     WHERE release_id=%s AND validation_status='passed'""", (rid,))
    with db.connect("reader") as reader:
        check = pub.verify_release(reader, rd, rid)
        assert not check["valid"] and not check["coverage_verified"]
        assert check["integrity_verified"] and "validation_revoked" in check["errors"]
        assert pub.read_release(reader, rd, rid)["id"] == rid
    with db.connect("reviewer", autocommit=True) as reviewer:
        rv = org["roles"]["reviewer"]["token"]
        dec = pub.create_decision(reviewer, rv, org["org_id"], "publish", "must rebuild", [rid])
        with pytest.raises(psycopg.Error, match="invalid_release_transition"):
            pub.validate_release(reviewer, rv, rid, dec)
    with db.connect("editor", autocommit=True) as ec:
        with pytest.raises(psycopg.Error, match="validation_missing"):
            pub.activate_release(ec, ed, rid, "must require valid proof")

        def reference_prior(key):
            return pub.create_release(ec, ed, org["org_id"], "academic", key,
                                      supersedes_release_id=rid, idempotency_key=key)

        assert reference_prior("permitted")
        with db.admin() as c:
            # Simulate another contributor in the persisted authorization floor.
            c.execute("INSERT INTO pub.release_contributor VALUES (%s,%s)", (rid, partner["org_id"]))
        for key in ("permitted", "denied"):
            with pytest.raises(psycopg.errors.InsufficientPrivilege):
                reference_prior(key)
        with pytest.raises(psycopg.errors.InsufficientPrivilege):
            _successor(ec, ed, rid, "denied-clone")
    with db.admin() as c:
        assert not c.execute("SELECT 1 FROM pub.release WHERE release_key LIKE 'denied%'").fetchone()
