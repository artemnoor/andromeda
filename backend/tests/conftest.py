"""Fixtures for console commands exercised inside the pytest process."""

import logging

import pytest


@pytest.fixture
def isolated_ingestion_logging(monkeypatch):
    """Keep the CLI's real level and redaction active only for its own test."""
    root = logging.getLogger()
    original_level = root.level
    with monkeypatch.context() as patch:
        patch.setattr(root, "handlers", list(root.handlers))
        for handler in root.handlers:
            patch.setattr(handler, "filters", list(handler.filters))
        try:
            yield
        finally:
            # setLevel also invalidates the effective-level cache of child loggers.
            root.setLevel(original_level)
