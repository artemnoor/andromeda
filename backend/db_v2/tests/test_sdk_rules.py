"""Cross-row checks do not need a connection or real evidence identifiers."""

from dataclasses import replace
from datetime import date
from decimal import Decimal, localcontext
from uuid import uuid4

import pytest

from andromeda_db2.extensions import Contract, ContractError, Item, Ref
from andromeda_db2.extensions.rules import read_rules, validate_rules


def contract(kind, **fields):
    return Contract(
        {"kind": "ext_" + kind, "channel": "orchard", "version": 1, "fields": fields}
    )


SITE = contract("terrace", code={"type": "text"})
LOT = contract(
    "plot",
    code={"type": "text"},
    terrace={"type": "reference", "target": "ext_terrace"},
    starts={"type": "instant"},
    ends={"type": "instant"},
    cap={"type": "decimal"},
    allowed={"type": "references", "target": "ext_terrace"},
)
WATER = contract(
    "water",
    plot={"type": "reference", "target": "ext_plot"},
    site={"type": "reference", "target": "ext_terrace"},
    volume={"type": "decimal"},
)
UNIQUE = {"kind": "ext_plot", "op": "unique", "fields": ["terrace", "code"]}
OVERLAP = {
    "kind": "ext_plot",
    "op": "no_overlap",
    "group": ["terrace"],
    "start": "starts",
    "end": "ends",
}
MEMBER = {
    "kind": "ext_water",
    "op": "member",
    "via": "plot",
    "value": "site",
    "allowed": "allowed",
}
BUDGET = {
    "kind": "ext_water",
    "op": "budget",
    "via": "plot",
    "amount": "volume",
    "limit": "cap",
}
DURATION = {k: v for k, v in BUDGET.items() if k != "limit"} | {
    "start": "starts",
    "end": "ends",
}
ALL = [UNIQUE, OVERLAP, MEMBER, BUDGET, DURATION]


def row(contract, key, **fields):
    return Item(contract, key, fields, None, None)


def changed(item, **fields):
    return replace(item, fields={**item.fields, **fields})


@pytest.fixture
def orchard():
    plot = row(
        LOT,
        "x",
        code="secret",
        terrace=Ref("a"),
        starts="2026-04-04T22:00:00+02:00",
        ends="2026-04-04T20:00:01.000001Z",
        cap="1.000001",
        allowed=[Ref("a")],
    )
    water = row(WATER, "w", plot=Ref("x"), site=Ref("a"), volume="0.3")
    return [
        row(SITE, "a", code="A"),
        row(SITE, "b", code="B"),
        plot,
        water,
        replace(changed(water, volume="0.700001"), key="w2"),
    ]


def test_schedule_groups_and_equal_boundaries(orchard):
    a, b, p, *rest = orchard
    same_time = replace(changed(p, terrace=Ref("b")), key="p2")
    adjacent = replace(
        changed(p, starts=p.fields["ends"], ends="2026-04-05T02:00:00Z", code="c"),
        key="p3",
    )
    validate_rules(reversed([*rest, p, a, b, same_time, adjacent]), ALL)
    conflict = changed(adjacent, starts="2026-04-04T20:00:01Z")
    with pytest.raises(ContractError, match=r"rows 3 and 6 overlap"):
        validate_rules([*orchard, conflict], ALL)
    with pytest.raises(ContractError, match=r"duplicate.*3 and 6") as err:
        validate_rules([*orchard, changed(adjacent, code="secret")], ALL)
    assert "secret" not in str(err.value)
    with pytest.raises(ContractError, match="after"):
        validate_rules([a, changed(p, starts=p.fields["ends"])], [OVERLAP])


def test_date_boundaries_and_whole_day_units():
    day = contract(
        "day", start={"type": "date"}, end={"type": "date"}, site={"type": "text"}
    )
    visit = contract(
        "visit",
        day={"type": "reference", "target": "ext_day"},
        seconds={"type": "integer"},
    )
    rules = [
        dict(OVERLAP, kind=day.kind, start="start", end="end", group=["site"]),
        dict(
            DURATION,
            kind=visit.kind,
            via="day",
            amount="seconds",
            start="start",
            end="end",
        ),
    ]
    p = row(day, "a", start=date(2028, 2, 28), end="2028-03-01", site="a")
    q = row(visit, "b", day=Ref("a"), seconds=172800)
    validate_rules([p, q], rules)
    with pytest.raises(ContractError, match="exceeds"):
        validate_rules([p, changed(q, seconds=172801)], rules)


@pytest.mark.parametrize("rule", [BUDGET, DURATION], ids=["decimal", "seconds"])
def test_budget_uses_exact_totals(orchard, rule):
    *prefix, last = orchard
    with localcontext() as ctx:
        ctx.prec = 3
        validate_rules(orchard, [rule])
        with pytest.raises(ContractError, match="exceeds budget"):
            validate_rules(
                [
                    *prefix,
                    changed(last, volume=Decimal("0.700001000000000000000000001")),
                ],
                [rule],
            )
        with pytest.raises(ContractError, match="nonnegative"):
            validate_rules([*prefix, changed(last, volume="-0.1")], [rule])


def test_member_and_uuid_links(orchard):
    a, b, p, w, last = orchard
    uid = uuid4()
    p = replace(p, entity_id=uid)
    validate_rules([a, b, p, w, changed(last, plot=str(uid).upper())], ALL)
    with pytest.raises(ContractError, match="exceeds"):
        validate_rules([a, b, p, w, changed(last, plot=uid, volume=1)], [BUDGET])
    with pytest.raises(ContractError, match="not in"):
        validate_rules([a, b, p, changed(w, site=Ref("b"))], ALL)
    with pytest.raises(ContractError, match="candidate state"):
        validate_rules([a, b, p, changed(w, plot=uuid4())], ALL)
    with pytest.raises(ContractError, match="expected a ext_terrace"):
        validate_rules([a, b, p, changed(w, site=uid)], ALL)


@pytest.mark.parametrize(
    "rule,reason",
    [
        ({"kind": "ext_test", "op": "unknown"}, "op"),
        (dict(UNIQUE, fields=[]), "fields"),
        (dict(UNIQUE, fields=["code", "code"]), "fields"),
        (dict(UNIQUE, fields=["missing"]), "unknown field"),
        (dict(MEMBER, allowed="starts"), "requires references"),
        (dict(MEMBER, value="plot"), "same type"),
        (dict(OVERLAP, start="cap"), "date or instant"),
        (dict(OVERLAP, start="ends"), "different start"),
        (dict(DURATION, limit="cap"), "unknown"),
        (dict(BUDGET, amount="plot"), "decimal or integer"),
        (dict(BUDGET, limt="other"), "did you mean"),
        (dict(BUDGET, via=[]), "via"),
        (None, "object"),
    ],
)
def test_bad_definition_checked_without_data(rule, reason):
    with pytest.raises(ContractError, match=reason):
        validate_rules([], [rule], contracts=[SITE, LOT, WATER])


def test_values_normalized_and_fields_do_not_disappear():
    event = contract(
        "event",
        at={"type": "instant"},
        n={"type": "decimal"},
        tag={"type": "uuid", "required": False},
    )
    check = dict(UNIQUE, kind=event.kind, fields=["at", "n", "tag"])
    uid = uuid4()
    a = row(event, "a", at="2026-04-01T22:00:00+02:00", n="1.000", tag=uid)
    b = row(event, "b", at="2026-04-01T20:00:00Z", n=1, tag=str(uid).upper())
    with pytest.raises(ContractError, match="duplicate"):
        validate_rules([a, b], [check])
    with pytest.raises(ContractError, match="requires tag"):
        validate_rules([replace(a, fields={"at": a.fields["at"], "n": 1})], [check])


def test_read_rules(tmp_path, orchard):
    path = tmp_path / "rules.toml"
    path.write_text(
        '[[rules]]\nop="unique"\nkind="ext_plot"\nfields=["terrace","code"]',
        encoding="utf-8",
    )
    assert read_rules(path) == [UNIQUE]
    validate_rules(orchard, read_rules(path))
    json_path = path.with_suffix(".json")
    json_path.write_text('{"rules":[]}', encoding="utf-8")
    assert read_rules(json_path) == []
    for data in [
        "[]",
        '{"rules":[{}]}',
        '{"rules":null}',
        '{"rules":[],"rules":[]}',
        '{"rules":[],"oops":0}',
    ]:
        json_path.write_text(data, encoding="utf-8")
        with pytest.raises(ContractError):
            read_rules(json_path)
