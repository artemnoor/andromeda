"""SQLAlchemy model registry for DB 2.0."""
from . import (
    academic,
    admission,
    core,
    curriculum,
    extension,
    foundation,
    identity,
    intake,
    portal,
    publication,
    review,
)
from .base import Base
from .constraints import register

register(Base.metadata)

__all__ = ["Base", "academic", "admission", "core", "curriculum", "extension", "foundation", "identity", "intake", "portal", "publication", "review"]
