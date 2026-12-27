"""Policy presence checks count kinds independently of manifest row flags."""

from remediation_helpers import add_full_dataset, make_org, publish_release
from test_0512_legacy import _upgrade
from test_0512_legacy import legacy as legacy  # noqa: PLC0414

from andromeda_db2 import operations_publication as pub


def test_validation_counts(db):
    org = make_org(db, "counts")
    refs = add_full_dataset(db, org, with_second_unit=True)["components"]
    units = [ref for ref in refs if ref[0] == "org_unit"]
    assert len(units) == 2
    with db.admin() as admin:
        admin.execute(
            """INSERT INTO pub.publication_policy
                   (policy_key,policy_version,channel,validator_version,required_components,sealed_digest,status)
               SELECT policy_key,'archived',channel,validator_version,required_components,
                      pub.compute_policy_digest(policy_key,'archived',channel,validator_version,required_components),
                      'archived'
                 FROM pub.publication_policy WHERE policy_key='academic-core-05.1' AND policy_version='1'"""
        )
    for key, entries, checked, present in (
        ("archived", units, 0, None),
        ("two-units", units, 15, 1),
        ("missing-unit", [ref for ref in refs if ref[0] != "org_unit"], 15, 14),
        ("empty", [], 0, None),
        ("complete", refs, 15, 15),
    ):
        version = "archived" if key == "archived" else "1"
        result = publish_release(db, org, entries, key=key, policy_version=version)
        release = result["release_id"]
        validation = result["validation"]
        assert validation["status"] == ("passed" if key == "complete" else "failed")
        with db.connect("reviewer", autocommit=True) as reviewer:
            assert (
                pub.validate_release(
                    reviewer,
                    org["roles"]["reviewer"]["token"],
                    release,
                    result["decision_id"],
                    policy_version=version,
                    idempotency_key=f"val:{key}",
                )
                == validation
            )
        with db.admin() as admin:
            rows = admin.execute(
                """SELECT manifest_entry_count, required_component_count, checks, errors,
                          (SELECT count(*) FROM pub.release_manifest_entry
                            WHERE release_id = v.release_id AND required)
                     FROM pub.release_validation v WHERE release_id = %s""",
                (release,),
            ).fetchall()
        assert len(rows) == 1
        total, count, checks, errors, required_rows = rows[0]
        assert total == len(entries)
        assert errors == validation["errors"]
        check = next(item for item in checks if item["check"] == "required_components")
        policy = set(check["policy_required"])
        assert check["policy_count"] == len(policy) == 15
        assert count == checked == check["checked_count"]
        assert check["present_count"] == present
        assert check["count"] == check["required_entry_count"] == required_rows
        missing = {
            err.removeprefix("manifest_incomplete:")
            for err in errors
            if err.startswith("manifest_incomplete:")
        }
        if present is None:
            assert (
                "manifest_empty" if key == "empty" else "policy_missing_or_inactive"
            ) in errors
            assert not missing
        else:
            assert missing == policy.difference(kind for kind, _ in entries)
            assert present == checked - len(missing)


def test_previous_validation_preserves_snapshot_and_receipt(legacy):
    _upgrade(legacy.migrator_dsn, legacy.database, "0035_taxonomy_order")
    org = make_org(legacy, "validation-before")
    refs = add_full_dataset(legacy, org, with_second_unit=True)["components"]
    old = publish_release(legacy, org, refs, key="previous")
    assert old["validation"]["status"] == "passed" and old["activation"]
    record = "SELECT to_jsonb(v) FROM pub.release_validation v WHERE release_id=%s"
    grant = """SELECT oid,proacl,proowner FROM pg_proc WHERE pronamespace IN
             ('prv'::regnamespace,'pub'::regnamespace)
             AND proname IN ('validate_release','_audit_receipts','accept_fact','assert_receipt',
                             'accepted_fact_guard','canonical_value_digest','accepted_fact_at')
             ORDER BY oid"""
    with legacy.admin() as root:
        before = root.execute(record, (old["release_id"],)).fetchone()[0]
        assert before["required_component_count"] == 17
        acl = root.execute(grant).fetchall()
        assert len(acl) >= 7
    _upgrade(legacy.migrator_dsn, legacy.database, "head")
    with legacy.admin() as root:
        assert before == root.execute(record, (old["release_id"],)).fetchone()[0]
        assert acl == root.execute(grant).fetchall()
    with legacy.connect("reviewer", autocommit=True) as reviewer:
        assert (
            pub.validate_release(
                reviewer,
                org["roles"]["reviewer"]["token"],
                old["release_id"],
                old["decision_id"],
                idempotency_key="val:previous",
            )
            == old["validation"]
        )
    with legacy.connect("reader", autocommit=True) as reader:
        proof = pub.verify_release(
            reader, org["roles"]["reader"]["token"], old["release_id"]
        )
        assert proof["valid"] and proof["receipt_snapshot_verified"]
