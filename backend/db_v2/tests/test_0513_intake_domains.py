"""User fields can share names with ingestion and provenance metadata."""

import psycopg
import pytest
from auth_helpers import seed_provenance
from extension_approvals import approve_types
from psycopg.types.json import Jsonb
from test_0513_ingest import Intake
from test_0513_intake import campus

from andromeda_db2.intake import RunWriter


def test_typed_payload_never_supplies_the_ingestion_scope(db):
    job = Intake(db)
    outside = seed_provenance(db, job.oid, job.org["roles"], label="outside")
    prov = job.org["prov"]
    fields = {
        "organization_id": "external organization code",
        "provenance_organization_id": "archive code",
        "artifact_id": outside["artifact_id"],
        "observation_id": outside["observation_id"],
        "decision_id": "local decision",
        "run_id": "external-run",
        "id": "local-key",
    }
    spec = {
        "kind": "ext_archive",
        "channel": "archive",
        "version": 1,
        "fields": {
            **{name: {"type": "text", "evidence": "row"} for name in fields},
            "parent": {
                "type": "reference",
                "target": "organization",
                "evidence": "row",
            },
        },
    }
    with db.admin(autocommit=True) as c:
        c.execute("set role andromeda_db2_owner")
        c.execute("select ext.install(%s)", (Jsonb(spec),))
    approve_types(db, job.org, spec["kind"])

    def insert(writer, source):
        return writer.execute(
            """SELECT ext.put_revision(%s,%s,'ext_archive',%s,%s,%s,'new',1,
                p_valid_from_open=>true,p_valid_to_open=>true)""",
            (
                job.et,
                job.oid,
                Jsonb(dict(fields, parent=job.oid)),
                source["observation_id"],
                source["decision_id"],
            ),
        ).fetchone()[0]

    with (
        db.connect("importer", autocommit=True) as i,
        db.connect("editor", autocommit=True) as e,
        db.admin() as c,
    ):
        rid = job.begin_bound(i)
        writer = RunWriter(e, job.et, job.oid, rid, "edit")
        with pytest.raises(psycopg.errors.CheckViolation, match="effect_artifact"):
            insert(writer, outside)
        with writer.transaction() as bound:
            previous = campus(bound, job, "neighbor")
            actual = insert(bound, prov)
        assert insert(writer, prov) == actual
        receipt = job.finish(e, rid, {"canonical_total": 1})["receipt"]["effects"]
        assert receipt["by_table"]["core.campus_version"] == {"INSERT": 1}
        assert receipt["by_table"]["ext.ext_archive_v1"] == {"INSERT": 1, "REUSE": 1}
        keys = c.execute(
            """SELECT idempotency_key,capture_tx,effect_refs FROM ing.idempotency_record
               WHERE (scope,idempotency_key) IN ((%s,'neighbor'),(%s,'new'))
               ORDER BY idempotency_key""",
            (
                f"core.create_campus:{job.oid}",
                f"ext.put_revision:{job.oid}:ext_archive",
            ),
        ).fetchall()
        assert len(keys) == 2 and keys[0][1] == keys[1][1]
        for (_, _, refs), result, expected in zip(
            keys,
            (previous, actual),
            (
                {"core.campus", "idn.identity", "core.campus_version"},
                {
                    "ext.subject",
                    "idn.identity",
                    "ext.revision",
                    "ext.edge",
                    "ext.ext_archive_v1",
                },
            ),
            strict=True,
        ):
            assert {ref["rel"] for ref in refs} == expected
            for ref in refs:
                pk = ref["pk"]
                assert pk.get("version_id") or pk.get("id") or pk.get("entity_id")
                if "version_id" in pk:
                    assert pk["version_id"] == result["version_id"]
                else:
                    assert pk.get("id", pk.get("entity_id")) == result["entity_id"]
        for name in ("ext.revision", "ext.edge"):
            assert receipt["by_table"][name] == {"INSERT": 1, "REUSE": 1}
        assert c.execute(
            """select e.action, count(*) from ing.run_effect e
               join ing.run_command rc using(transaction_id)
               join ext.ext_archive_v1 v on v.version_id=(e.row_key->>'version_id')::uuid
              where rc.run_id=%s and e.relation_name='ext.ext_archive_v1'
                and e.observation_id=%s and e.artifact_id=%s
                and v.observation_id=%s and v.artifact_id=%s and v.organization_id=%s
                and v.version_id=%s and e.row_digest=prv.json_digest(ing._snapshot(v))
              group by e.action order by e.action""",
            (
                rid,
                prov["observation_id"],
                prov["artifact_id"],
                fields["observation_id"],
                fields["artifact_id"],
                fields["organization_id"],
                actual["version_id"],
            ),
        ).fetchall() == [("INSERT", 1), ("REUSE", 1)]
