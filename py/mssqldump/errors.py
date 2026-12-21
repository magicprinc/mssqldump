"""Shared exception type for user-facing mssqldump errors."""

from __future__ import annotations


class MssqlDumpError(RuntimeError):
    """A schema export or profile operation could not be completed."""
