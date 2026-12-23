"""Lightweight validation for generated SQL Server schema packages."""

from __future__ import annotations

import json
import posixpath
import re
from collections import Counter
from dataclasses import dataclass, field
from pathlib import Path

from mssqldump import dotnet
from mssqldump.install import read_install_sql, scriptdom

_INCLUDE_PATTERN = re.compile(r'^:r\s+"([^"]+)"$')


@dataclass
class PackageValidationResult:
    """Validation result for one exported package."""

    path: str
    files: int = 0
    includes: int = 0
    errors: list[str] = field(default_factory=list)

    @property
    def ok(self) -> bool:
        return not self.errors


def _validate_settings(text: str) -> list[str]:
    errors: list[str] = []
    try:
        data = json.loads(text)
    except (ValueError, json.JSONDecodeError) as exc:
        return [f"database.settings: invalid JSON ({exc})."]
    if not isinstance(data, dict):
        return ["database.settings: expected a JSON object."]
    for key in ("collation", "compatibility_level", "filegroups"):
        if key not in data:
            errors.append(f"database.settings: missing {key}.")
    if "collation" in data and not isinstance(data["collation"], str):
        errors.append("database.settings: collation must be a string.")
    if "compatibility_level" in data:
        level = data["compatibility_level"]
        if level is not None and (
            isinstance(level, bool) or not isinstance(level, int) or level < 80
        ):
            errors.append(
                "database.settings: compatibility_level must be an integer >= 80 or null."
            )
    if "filegroups" in data:
        groups = data["filegroups"]
        if not isinstance(groups, list):
            errors.append("database.settings: filegroups must be an array.")
        else:
            names: set[str] = set()
            for index, group in enumerate(groups):
                if not isinstance(group, dict):
                    errors.append(f"database.settings: filegroups[{index}] must be an object.")
                    continue
                name = group.get("name")
                group_type = group.get("type")
                if not isinstance(name, str) or not name:
                    errors.append(f"database.settings: filegroups[{index}].name must be non-empty.")
                elif name in names:
                    errors.append(f"database.settings: duplicate filegroup {name!r}.")
                else:
                    names.add(name)
                if not isinstance(group_type, str) or not group_type:
                    errors.append(
                        f"database.settings: filegroups[{index}].type must be non-empty.",
                    )
    return errors


def _safe_relative(value: str) -> str | None:
    normalized = value.replace("\\", "/")
    if normalized.startswith("/") or re.match(r"^[A-Za-z]:", normalized):
        return None
    normalized = posixpath.normpath(normalized)
    if normalized in ("", ".", "..") or normalized.startswith("../"):
        return None
    return normalized


def validate_package(
    package_path: str | Path,
    *,
    module_path: str | None = None,
) -> PackageValidationResult:
    """Check include integrity, database.settings shape, and ScriptDom syntax."""
    root = Path(package_path)
    result = PackageValidationResult(path=str(root))
    if not root.is_dir():
        result.errors.append(f"Package directory not found: {root}")
        return result
    root = root.resolve()
    result.path = str(root)

    install = root / "Install.sql"
    if not install.is_file():
        result.errors.append("Missing Install.sql.")
        return result
    settings = root / "database.settings"
    if not settings.is_file():
        result.errors.append("Missing database.settings.")
    else:
        try:
            result.errors.extend(_validate_settings(settings.read_text(encoding="utf-8")))
        except (OSError, UnicodeDecodeError) as exc:
            result.errors.append(f"Cannot read database.settings: {exc}")

    sql_files = {
        path.relative_to(root).as_posix(): path
        for path in root.rglob("*")
        if path.is_file()
        and path.name.lower().endswith((".sql", ".sql.defer"))
        and path.name != "Install.sql"
    }
    result.files = len(sql_files)
    try:
        install_text = install.read_text(encoding="utf-8")
    except (OSError, UnicodeDecodeError) as exc:
        result.errors.append(f"Cannot read Install.sql: {exc}")
        return result

    expanded: list[str] = []
    include_counts: Counter[str] = Counter()
    for line_number, line in enumerate(install_text.splitlines(), start=1):
        stripped = line.strip()
        if not stripped:
            continue
        include_match = _INCLUDE_PATTERN.fullmatch(stripped)
        if include_match is not None:
            relative = _safe_relative(include_match.group(1))
            if relative is None:
                result.errors.append(
                    f"Install.sql:{line_number}: unsafe include path {include_match.group(1)!r}.",
                )
                continue
            include_counts[relative] += 1
            target = root / relative
            if not target.is_file():
                result.errors.append(f"Install.sql:{line_number}: missing include {relative}.")
                continue
            try:
                expanded.append(target.read_text(encoding="utf-8"))
            except (OSError, UnicodeDecodeError) as exc:
                result.errors.append(f"Cannot read include {relative}: {exc}")
            continue
        if stripped == ":ON ERROR EXIT":
            continue
        if stripped.startswith(":"):
            result.errors.append(
                f"Install.sql:{line_number}: unsupported SQLCMD directive {stripped.split()[0]}.",
            )
            continue
        expanded.append(line)
    result.includes = sum(include_counts.values())
    for relative, count in sorted(include_counts.items()):
        if count != 1:
            result.errors.append(f"Install.sql includes {relative} {count} times.")
    for relative in sorted(sql_files):
        if include_counts[relative] == 0:
            result.errors.append(f"Package file not included by Install.sql: {relative}")

    if not result.errors:
        try:
            dotnet.ensure_loaded(module_path)
            parser = scriptdom().TSql160Parser(True)
            _ast, parse_errors = read_install_sql("\n".join(expanded) + "\n", parser)
            for error in parse_errors:
                result.errors.append(
                    f"ScriptDom error {error.Number} at line {error.Line}: {error.Message}",
                )
        except Exception as exc:
            result.errors.append(f"Cannot parse package SQL: {exc}")
    return result
