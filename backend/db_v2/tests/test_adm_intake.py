"""Source preflight never guesses identity or a winner of concurrent edits."""

from datetime import datetime
from uuid import UUID

import pytest

from andromeda_db2.adm import Binding, Change, materialize, resolve_binding

NOW = datetime.fromisoformat("2026-07-01T10:00:00Z")
START = datetime.fromisoformat("2026-06-01T10:00:00Z")
ORG, EPOCH, APP, ROOT, A, B, C, D = [UUID(int=n) for n in range(1, 9)]


def test_binding_interval_and_scope():
    bindings = [
        Binding(ORG, "local", EPOCH, "application", "001", START, NOW, A, D),
        Binding(ORG, "local", EPOCH, "application", "001", NOW, None, B, D),
    ]
    args = {
        "owner": ORG,
        "namespace": "local",
        "epoch": EPOCH,
        "kind": "application",
        "at": NOW,
    }
    assert resolve_binding(bindings, raw="001", **args).target == B
    with pytest.raises(ValueError, match="binding_review"):
        resolve_binding(bindings, raw="1", **args)
    with pytest.raises(ValueError, match="binding_review"):
        resolve_binding(bindings + bindings, raw="001", **args)


INITIAL = Change(
    ROOT,
    APP,
    START,
    (),
    {"consent": (None, True), "preferences": (None, []), "scores": (None, [])},
)
WITHDRAW = Change(A, APP, NOW, (ROOT,), {"consent": (ROOT, False)})
CLEAR = Change(B, APP, NOW, (ROOT,), {"consent": (ROOT, None)})


def test_atomic_replay():
    ranked = Change(C, APP, NOW, (ROOT,), {"preferences": (ROOT, [2, 1])})
    result, versions = materialize(
        APP, [ranked, WITHDRAW, INITIAL, WITHDRAW], decisions={}
    )
    assert result == {"consent": False, "preferences": [2, 1], "scores": []}
    assert versions == {"consent": A, "preferences": C, "scores": ROOT}
    bad = Change(D, APP, NOW, (A,), {"scores": (ROOT, []), "consent": (ROOT, True)})
    with pytest.raises(ValueError, match="stale_field"):
        materialize(APP, [bad, WITHDRAW, INITIAL], decisions={})


def test_conflicting_changes():
    history = [WITHDRAW, INITIAL, CLEAR]
    with pytest.raises(ValueError, match="dispute"):
        materialize(APP, history, decisions={})
    merged = Change(
        C,
        APP,
        NOW,
        (A, B),
        {"consent": ((A, B), False), "preferences": (ROOT, []), "scores": (ROOT, [])},
    )
    with pytest.raises(ValueError, match="merge_denied"):
        materialize(APP, [merged, *history], decisions={})
    result, _ = materialize(APP, [merged, *history], decisions={C: D})
    assert result["consent"] is False
    result, _ = materialize(APP, [CLEAR, INITIAL], decisions={})
    assert result["consent"] is None
