"""Reviewer decisions for typed test fixtures on a freshly migrated database."""

from uuid import UUID, uuid4

from andromeda_db2.extensions import Contract
from andromeda_db2.extensions.registry import Registry


def approve_types(db, org, *contracts: Contract | str, previous: int = 0):
    """Review installed entity types for exactly one owner before writing rows."""
    with db.connect("reviewer") as conn:
        registry = Registry(
            conn, org["roles"]["reviewer"]["token"], UUID(str(org["org_id"]))
        )
        for contract in contracts:
            # Tests of the raw SQL writer also install version one directly.
            kind, version = (
                (contract, 1)
                if isinstance(contract, str)
                else (contract.kind, contract.version)
            )
            decision = registry.review(
                kind,
                version,
                previous,
                "entity_type",
                f"Fixture entity {kind} v{version}",
                "approved",
                {},
                "Reviewed the installed schema for this fixture owner",
                uuid4(),
            )
            assert decision["status"] == "approved"
            assert decision["event"] == previous + 1
            assert decision["definition_id"] and decision["decision_id"]
