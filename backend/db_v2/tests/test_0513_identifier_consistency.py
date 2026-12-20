"""One vocabulary for external ID periods and no artificial lineage depth limit."""

from itertools import pairwise

import psycopg
import pytest
from remediation_helpers import add_full_dataset, make_org
from test_0512_isolation import _decision


def _assign(c, org, subject, value, year, key):
    start = f"{year}-01-01" if year else None
    end = f"{year + 1}-01-01" if year else None
    return c.execute(
        """SELECT idn.register_external_identifier(
            %s,%s,'inventory','lab','organization',%s,%s,'program',%s,'program',%s,
            %s,%s,false,false,'verified',%s,NULL,%s)""",
        (
            org["roles"]["editor"]["token"],
            org["org_id"],
            org["org_id"],
            org["org_id"],
            value,
            subject,
            start,
            end,
            org["prov"]["observation_id"],
            key,
        ),
    ).fetchone()[0]


@pytest.mark.parametrize(
    ("unknown", "mixed", "expected"),
    [
        (True, False, "review_required_unknown_period"),
        (False, True, "reuse_after_period"),
        (False, False, "reuse_after_period"),
    ],
)
def test_direct_and_recode_agree_on_periods(db, unknown, mixed, expected):
    org = make_org(db, "recode-mixed")
    ds = add_full_dataset(db, org, with_extra_program=True)
    a, b = ds["program"]["entity_id"], ds["program2"]["program_entity_id"]
    token, oid = org["roles"]["editor"]["token"], org["org_id"]
    dec = _decision(db, org, "recode")
    with db.connect("editor", autocommit=True) as c:
        for code in ("direct", "renamed"):
            if mixed:
                _assign(c, org, a, code, 2020, code + "-first")
            _assign(c, org, b, code, 2021, code + "-last")
        year = None if unknown else 2022
        direct = _assign(c, org, a, "direct", year, "direct")
        assert direct["outcome"] == expected
        source = _assign(c, org, a, "original", year, "source")
        cmd = "SELECT idn.recode_external_identifier(%s,%s,%s,'renamed',%s,%s,'move')"
        args = (token, oid, source["id"], dec, org["prov"]["observation_id"])
        moved = c.execute(cmd, args).fetchone()[0]
        assert moved["resolution_kind"] == direct["outcome"]
        assert c.execute(cmd, args).fetchone()[0] == moved
        with db.admin() as admin:
            assert admin.execute(
                """SELECT DISTINCT resolution_kind, verification_status
                   FROM idn.external_identifier WHERE id IN (%s,%s)""",
                (moved["identifier_id"], direct["id"]),
            ).fetchall() == [(expected, "unverified" if unknown else "verified")]
            assert (
                admin.execute(
                    "SELECT supersedes_id::text FROM idn.external_identifier WHERE id=%s",
                    (moved["identifier_id"],),
                ).fetchone()[0]
                == source["id"]
            )


def _directions(conn, org, count):
    return [
        conn.execute(
            """SELECT prg.create_direction(%s,%s,'bachelor','02.03.01',%s,
                NULL,NULL,'active',NULL,NULL,false,false,%s,%s,%s)""",
            (
                org["roles"]["editor"]["token"],
                org["org_id"],
                f"Direction {n}",
                org["prov"]["observation_id"],
                org["prov"]["decision_id"],
                f"dir-{n}",
            ),
        ).fetchone()[0]["entity_id"]
        for n in range(count)
    ]


def test_long_acyclic_lineage_has_no_arbitrary_cutoff(db):
    org = make_org(db, "deep-lineage")
    editor, oid = org["roles"]["editor"]["token"], org["org_id"]
    merge = _decision(db, org, "merge")
    with db.connect("editor") as c:
        ids = _directions(c, org, 66)
        for n, (left, right) in enumerate(pairwise(ids)):
            c.execute(
                """SELECT idn.merge_identity(%s,%s,'direction',%s,'direction',%s,%s,
                   '2026-01-01 UTC'::timestamptz + %s*interval '1 second',%s)""",
                (editor, oid, left, right, merge, n, f"merge-{n}"),
            )
    with db.connect("reader", autocommit=True) as c:
        args = (org["roles"]["reader"]["token"], ids[0])
        last = ids[-1]
        assert c.execute(
            """SELECT idn.resolve_identity_targets_at_checked(%s,'direction',%s,
               '2026-01-01 00:01:04+00')::text[]""",
            args,
        ).fetchone()[0] == [last]
        read = "SELECT idn.resolve_identity_at_checked(%s,'direction',%s,%s)::text"
        assert (
            c.execute(read, (*args, "2026-01-01 00:01:03+00")).fetchone()[0] == ids[-2]
        )
        assert c.execute(read, (*args, "2026-01-01 00:01:04+00")).fetchone()[0] == last
        assert (
            c.execute(
                "SELECT idn.canonical_identity_checked(%s,'direction',%s)::text",
                args,
            ).fetchone()[0]
            == last
        )

    with (
        db.connect("editor", autocommit=True) as c,
        pytest.raises(psycopg.errors.CheckViolation, match="cycle_detected"),
    ):
        c.execute(
            """SELECT idn.merge_identity(%s,%s,'direction',%s,'direction',%s,%s,
               '2026-01-02 UTC','cycle')""",
            (editor, oid, last, ids[0], merge),
        )


def test_latest_applied_pointer_is_separate_from_effective_time(db):
    org = make_org(db, "scheduled-unmerge")
    editor, oid = org["roles"]["editor"]["token"], org["org_id"]
    merge, undo = (_decision(db, org, k) for k in ("merge", "unmerge"))
    with db.connect("editor", autocommit=True) as c:
        left, right = _directions(c, org, 2)
        joined = c.execute(
            """SELECT idn.merge_identity(%s,%s,'direction',%s,'direction',%s,%s,
               '2026-01-02 UTC','merge')""",
            (editor, oid, left, right, merge),
        ).fetchone()[0]
        c.execute(
            """SELECT idn.unmerge_identity(%s,%s,%s,%s,'2100-01-01 UTC','undo')""",
            (editor, oid, joined["change_id"], undo),
        )
    with db.connect("reader") as c:
        args = (org["roles"]["reader"]["token"], left)
        assert (
            c.execute(
                "SELECT idn.canonical_identity_checked(%s,'direction',%s)::text",
                args,
            ).fetchone()[0]
            == left
        )
        for at, expected in (
            ("2026-01-01 UTC", left),
            ("2026-01-02 UTC", right),
            ("2099-12-31 23:59:59.999999+00", right),
            ("2100-01-01 UTC", left),
        ):
            assert (
                c.execute(
                    "SELECT idn.resolve_identity_at_checked(%s,'direction',%s,%s)::text",
                    (*args, at),
                ).fetchone()[0]
                == expected
            )
            assert c.execute(
                "SELECT idn.resolve_identity_targets_at_checked(%s,'direction',%s,%s)::text[]",
                (*args, at),
            ).fetchone()[0] == [expected]
