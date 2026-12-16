"""SQLAlchemy model registry for DB 2.0."""
from .base import Base
from . import foundation, core, academic, identity, publication  # noqa: F401

__all__ = ["Base", "foundation", "core", "academic", "identity", "publication"]
