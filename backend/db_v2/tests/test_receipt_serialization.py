"""Versioned canonical values and replay across the 0035/0036 boundary."""

import hashlib
import json
import uuid

import psycopg
import pytest
from auth_helpers import seed_provenance, setup_org_roles
from remediation_helpers import add_full_dataset, make_org, publish_release
from test_0512_legacy import _upgrade
from test_0512_legacy import legacy as legacy  # noqa: PLC0414
from test_m4_identity_provenance import make_decision

from andromeda_db2.receipts import receipt_value_bytes, receipt_value_digest


def snapshot(db, org, label):
    oid = org["org_id"]
    roles = org["roles"]
    with db.admin() as root:
        root.execute("SET LOCAL TimeZone = 'UTC'")
        raw = root.execute(
            "SELECT prv.canonical_value('organization',%s,'canonical.snapshot')::text",
            (org["org_version_id"],),
        ).fetchone()[0]
    with db.connect("importer", autocommit=True) as imp:
        claim = imp.execute(
            """SELECT prv.record_claim(
                %s,%s::uuid,'organization',%s::uuid,'canonical.snapshot',
                NULL,NULL,NULL,NULL,%s::jsonb,'known',%s::uuid,%s,NULL,NULL,true,true)""",
            (
                roles["importer"]["token"],
                oid,
                oid,
                raw,
                org["prov"]["observation_id"],
                label,
            ),
        ).fetchone()[0]
        imp.execute(
            """SELECT prv.link_evidence(
                    %s,%s::uuid,%s::uuid,%s::uuid,NULL,'supports','primary',NULL,'available')""",
            (roles["importer"]["token"], oid, claim, org["prov"]["observation_id"]),
        )
    decision = make_decision(db, oid, roles, "accept", label)
    return raw, claim, decision


def accept(db, org, basis, key):
    _, claim, decision = basis
    oid = org["org_id"]
    with db.connect("editor", autocommit=True) as editor:
        return editor.execute(
            """SELECT prv.accept_fact(
                %s,%s::uuid,'organization',%s::uuid,%s::uuid,'canonical.snapshot',
                ARRAY[%s::uuid],'organization',%s::uuid,%s::uuid,
                p_valid_from_open=>true,p_valid_to_open=>true,p_idempotency_key=>%s)""",
            (
                org["roles"]["editor"]["token"],
                oid,
                oid,
                org["org_version_id"],
                claim,
                oid,
                decision,
                key,
            ),
        ).fetchone()[0]


def sha(text):
    return hashlib.sha256(text.encode("utf-8")).hexdigest()


def wire(value):
    return json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(",", ":"))


def test_canonical_snapshot_digest_matches_compact_utf8(db):
    org = make_org(db, "Málaga / Университет")
    basis = snapshot(db, org, "snapshot")
    receipt = accept(db, org, basis, "one")
    assert accept(db, org, basis, "one") == receipt
    raw = basis[0]
    encoded = wire(json.loads(raw))
    assert encoded != raw
    assert receipt["value_digest"] == sha(encoded)


def test_canonical_snapshot_is_not_caller_timezone_dependent(db):
    org = make_org(db, "Контроль времени")
    responses = []
    with db.admin() as root:
        for zone in ("Pacific/Kiritimati", "America/Adak", "UTC"):
            root.execute("SELECT set_config('TimeZone',%s,true)", (zone,))
            raw, digest = root.execute(
                """SELECT prv.canonical_value('organization',%s,'canonical.snapshot')::text,
                          prv.canonical_value_digest('organization',%s,'canonical.snapshot')""",
                (org["org_version_id"], org["org_version_id"]),
            ).fetchone()
            responses.append((sha(raw), digest))
    assert len(set(responses)) == 1


@pytest.mark.parametrize(
    ("raw", "encoded"),
    [
        (
            '{"aa":true, "z":[null, false, 1, "1"]}',
            '{"aa":true,"z":[null,false,1,"1"]}',
        ),
        (
            '{"x": {}, "0":[], "🙂":-0.00, "Я": 2.1500}',
            '{"0":[],"x":{},"Я":2.15,"🙂":0}',
        ),
        (
            "[1e-20,1.0100,1e2,1.00000000000000000001]",
            "[0.00000000000000000001,1.01,100,1.00000000000000000001]",
        ),
        (
            r'{"b":"\u0001\/  ", "a":["foo:   , bar", "и\u0306", "\t\"\\"]}',
            r'{"a":["foo:   , bar","й","\t\"\\"],"b":"\u0001/  "}',
        ),
        ("null", "null"),
        ('"2025-01-01"', '"2025-01-01"'),
        ("false", "false"),
    ],
)
def test_independent_wire_examples(db, raw, encoded):
    with db.admin() as root:
        pg, text, d1, d2 = root.execute(
            """SELECT v::text,prv._wire_json(v),prv._fact_digest(v,'1'),
                      prv._fact_digest(v,'2') FROM (SELECT %s::jsonb AS v) src""",
            (raw,),
        ).fetchone()
    assert text == encoded
    assert (
        receipt_value_bytes(raw.encode(), canonicalization_version="2")
        == encoded.encode()
    )
    assert (
        d1 == sha(pg) == receipt_value_digest(pg.encode(), canonicalization_version="1")
    )
    assert (
        d2
        == sha(encoded)
        == receipt_value_digest(pg.encode(), canonicalization_version="2")
    )


@pytest.mark.parametrize(
    "data",
    [
        b'{"v":"42","v":42}',
        b"Infinity",
        b"NaN",
        b'"\\u0000"',
        b"1e999999999",
        b"1e999999999999999999999",
    ],
)
def test_invalid_wire_document(data):
    with pytest.raises(ValueError):
        receipt_value_bytes(data, canonicalization_version="2")


def test_unknown_version_is_not_inferred(db):
    with pytest.raises(ValueError):
        receipt_value_bytes(b"42", canonicalization_version="3")
    with (
        db.admin() as root,
        pytest.raises(psycopg.Error, match="invalid_canonicalization_version"),
    ):
        root.execute("SELECT prv._fact_digest('42','3')")


def visible_org(db):
    oid = str(uuid.uuid4())
    roles = setup_org_roles(db, oid)
    prov = seed_provenance(db, oid, roles, label="visible")
    with db.connect("editor", autocommit=True) as conn:
        result = conn.execute(
            """SELECT core.create_organization(%s,%s::uuid,'Fixture','university',NULL,
                'https://example.test','active',NULL,NULL,true,true,%s::uuid,%s::uuid,'open')""",
            (
                roles["editor"]["token"],
                oid,
                prov["observation_id"],
                prov["decision_id"],
            ),
        ).fetchone()[0]
    return {
        "org_id": oid,
        "roles": roles,
        "prov": prov,
        "org_version_id": result["version_id"],
    }


def answer(db, org, when=None):
    with db.admin() as root:
        root.execute("SET LOCAL TimeZone = 'UTC'")
        return root.execute(
            """SELECT prv.accepted_fact_at('canonical.snapshot','organization',%s::uuid,
            DATE '2026-06-05',coalesce(%s::timestamptz,clock_timestamp()))""",
            (org["org_id"], when),
        ).fetchone()[0]


def test_upgrade_preserves_old_receipt_and_mixed_read(legacy):
    _upgrade(legacy.migrator_dsn, legacy.database, "0035_taxonomy_order")
    org = visible_org(legacy)
    basis = snapshot(legacy, org, "before")
    old = accept(legacy, org, basis, "legacy")
    before = answer(legacy, org)
    assert before["status"] == "known" and before["digest"] == old[
        "value_digest"
    ] == sha(basis[0])
    with legacy.admin() as root:
        original, cutoff = root.execute(
            "SELECT to_jsonb(af), clock_timestamp() FROM prv.accepted_fact af WHERE id=%s",
            (old["id"],),
        ).fetchone()
    assert original["canonicalization_version"] == "1"
    for _ in range(2):
        _upgrade(legacy.migrator_dsn, legacy.database, "head")
        assert accept(legacy, org, basis, "legacy") == old
        assert answer(legacy, org) == before
    additional = accept(legacy, org, basis, "additional")
    assert additional["canonicalization_version"] == "2"
    assert additional["value_digest"] == sha(wire(json.loads(basis[0])))
    assert additional["value_digest"] != old["value_digest"]
    assert answer(legacy, org, cutoff) == before
    assert answer(legacy, org) == before
    with legacy.admin() as root:
        root.execute("SET LOCAL TimeZone = 'America/Adak'")
        assert (
            root.execute(
                "SELECT to_jsonb(af) FROM prv.accepted_fact af WHERE id=%s",
                (old["id"],),
            ).fetchone()[0]["value_digest"]
            == original["value_digest"]
        )
        for val in (old, additional):
            root.execute("SELECT prv.assert_receipt(%s::uuid)", (val["id"],))
        # Check all columns in the original session's timezone.
        root.execute("RESET TimeZone")
        assert (
            root.execute(
                "SELECT to_jsonb(af) FROM prv.accepted_fact af WHERE id=%s",
                (old["id"],),
            ).fetchone()[0]
            == original
        )


def test_mixed_versions_pass_publication_audit(legacy):
    _upgrade(legacy.migrator_dsn, legacy.database, "0035_taxonomy_order")
    org = make_org(legacy, "before")
    _upgrade(legacy.migrator_dsn, legacy.database, "head")
    refs = add_full_dataset(legacy, org)["components"]
    result = publish_release(legacy, org, refs, key="mixed")
    assert result["validation"]["status"] == "passed" and result["activation"]
    with legacy.admin() as root:
        versions = root.execute(
            """SELECT DISTINCT canonicalization_version
          FROM pub._audit_receipts(%s,clock_timestamp()) a
          JOIN prv.accepted_fact f ON f.id=ANY(a.receipt_ids)""",
            (result["release_id"],),
        ).fetchall()
        assert set(versions) == {("1",), ("2",)}


def test_jsonb_unicode_and_numeric_limits(db):
    keys = ["a", "Ω", "𐀀", "Ｚ", "".join(map(chr, range(1, 32))), "é", "é"]
    with db.admin() as root:
        for num in ["0.000", "1.230e123", "1e-16383", "-1.300e-15", "1e131071"]:
            raw = (
                json.dumps({key: [key, None, True, False] for key in keys})[:-1]
                + ',"number":'
                + num
                + "}"
            )
            pg = root.execute("SELECT prv._wire_json(%s::jsonb)", (raw,)).fetchone()[0]
            assert pg.encode() == receipt_value_bytes(
                raw.encode(), canonicalization_version="2"
            )
