"""One checked half-open business interval for SDK and direct writes."""

from __future__ import annotations

from dataclasses import dataclass
from datetime import date

from .codec import ContractError


@dataclass(frozen=True, slots=True)
class BusinessPeriod:
    start: date | None = None
    end: date | None = None
    start_open: bool = False
    end_open: bool = False

    def __post_init__(self):
        for bound, opened in ((self.start, self.start_open), (self.end, self.end_open)):
            if type(opened) is not bool or (
                bound is not None and (opened or type(bound) is not date)
            ):
                raise ContractError(
                    "a dated boundary cannot also be open and must be a date"
                )
        if self.start and self.end and self.start >= self.end:
            raise ContractError("expected a nonempty half-open period")

    @classmethod
    def forever(cls):
        """Explicitly open on both ends. The default constructor has unknown bounds."""
        return cls(start_open=True, end_open=True)

    @classmethod
    def from_item(cls, item):
        return cls(
            item.valid_from, item.valid_to, item.valid_from_open, item.valid_to_open
        )

    def parameters(self):
        return (self.start, self.end, self.start_open, self.end_open)
