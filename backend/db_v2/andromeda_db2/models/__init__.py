"""SQLAlchemy model registry for DB 2.0."""
from .base import Base
from . import foundation  # noqa: F401

__all__ = ["Base", "foundation"]
