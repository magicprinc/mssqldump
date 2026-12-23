"""Small value types shared by the exporter and installer."""

from __future__ import annotations

from dataclasses import dataclass, field
from typing import Any


@dataclass
class DatabaseEntry:
    """One database selected from sys.databases."""

    id: int
    name: str
    problem: str | None = None


@dataclass
class DiagnosticContext:
    """Source database metadata used for static diagnostics."""

    collation: str = ""
    compatibility_level: int | None = None
    filegroups: list[tuple[str, str]] = field(default_factory=list)
    column_types: dict[str, str] = field(default_factory=dict)
    database_name_comparer: Any = None
    identifier_comparer: Any = None
    missing_default_schema: bool = False
    notice: str = ""


@dataclass
class SourceObject:
    """A schema object definition and its catalog identity."""

    path: str
    folder: str
    schema: str
    sql: str
    urn: Any
    rank: int


@dataclass
class InstallResult:
    """Result of writing Install.sql and its report."""

    install_path: str
    warnings_report: str
    planned: int
    warning_count: int
    ordered: list[str]
    warnings: list[tuple[str, list[str]]]
    portable_self_references: bool
    batch_count: int


@dataclass
class ExportResult:
    """Result of exporting one database."""

    path: str
    counts: dict[str, int]
    install: str
    warnings_report: str
    planned_steps: int
    warned_steps: int


@dataclass
class DirectResult:
    """Result of the direct-from-database installer export."""

    install: str
    dependencies: str
    batches: int
    cross_database_references: int
