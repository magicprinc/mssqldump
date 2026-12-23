"""Tests for database.settings and the lightweight package validator."""

from __future__ import annotations

import shutil
from pathlib import Path

from mssqldump.cli import main
from mssqldump.install import write_mssql_install
from mssqldump.models import DiagnosticContext, SourceObject
from mssqldump.validator import validate_package


def _make_package(root: Path) -> Path:
    root.mkdir(parents=True, exist_ok=True)
    objects = [
        SourceObject(
            "table/dbo.Items.Table.sql",
            "table",
            "dbo",
            "CREATE TABLE dbo.Items (Id int NOT NULL);\nGO\n",
            None,
            0,
        ),
    ]
    context = DiagnosticContext(
        collation="Cyrillic_General_CI_AS",
        compatibility_level=150,
        filegroups=[
            ("PRIMARY", "ROWS_FILEGROUP"),
            ("ItemsXtp", "MEMORY_OPTIMIZED_DATA_FILEGROUP"),
        ],
    )
    write_mssql_install(
        dump_path=root,
        source_database="Fixture",
        source_objects=objects,
        diagnostic_context=context,
    )
    return root


def test_writes_database_settings_without_apply_in_install(tmp_path: Path) -> None:
    package = _make_package(tmp_path / "package")
    settings = (package / "database.settings").read_text(encoding="utf-8")
    assert settings == (
        "{\n"
        '  "collation": "Cyrillic_General_CI_AS",\n'
        '  "compatibility_level": 150,\n'
        '  "filegroups": [\n'
        "    {\n"
        '      "name": "PRIMARY",\n'
        '      "type": "ROWS_FILEGROUP"\n'
        "    },\n"
        "    {\n"
        '      "name": "ItemsXtp",\n'
        '      "type": "MEMORY_OPTIMIZED_DATA_FILEGROUP"\n'
        "    }\n"
        "  ]\n"
        "}\n"
    )
    install = (package / "Install.sql").read_text(encoding="utf-8")
    assert "database.settings" not in install
    assert "compatibility_level" not in install.casefold()
    assert "create database" not in install.casefold()
    result = validate_package(package)
    assert result.ok, result.errors
    assert result.files == 1
    assert result.includes == 1


def test_validator_cli_accepts_valid_package(
    tmp_path: Path,
    capsys: object,
) -> None:
    package = _make_package(tmp_path / "package")
    assert main(["validate-package", str(package)]) == 0
    output = capsys.readouterr().out  # type: ignore[attr-defined]
    assert "Valid package:" in output


def test_validator_reports_settings_include_and_syntax_problems(tmp_path: Path) -> None:
    base = _make_package(tmp_path / "base")

    def clone(name: str) -> Path:
        target = tmp_path / name
        shutil.copytree(base, target)
        return target

    package = clone("bad-settings")
    (package / "database.settings").write_text(
        '{"collation":1,"compatibility_level":true,"filegroups":[{"name":"A","type":""},{"name":"A","type":"X"}]}',
        encoding="utf-8",
    )
    errors = validate_package(package).errors
    assert any("collation must be a string" in error for error in errors)
    assert any("compatibility_level" in error for error in errors)
    assert any("filegroups[0].type" in error for error in errors)
    assert any("duplicate filegroup" in error for error in errors)

    package = clone("missing-settings")
    (package / "database.settings").unlink()
    assert any("Missing database.settings" in e for e in validate_package(package).errors)

    package = clone("bad-include")
    install = package / "Install.sql"
    text = install.read_text(encoding="utf-8")
    install.write_text(
        text.replace(':r "table/dbo.Items.Table.sql"', ':r "../outside.sql"'), encoding="utf-8"
    )
    errors = validate_package(package).errors
    assert any("unsafe include path" in error for error in errors)
    assert any("not included by Install.sql" in error for error in errors)

    package = clone("duplicate-include")
    install = package / "Install.sql"
    text = install.read_text(encoding="utf-8")
    install.write_text(
        text.replace(
            ':r "table/dbo.Items.Table.sql"',
            ':r "table/dbo.Items.Table.sql"\nGO\n:r "table/dbo.Items.Table.sql"',
        ),
        encoding="utf-8",
    )
    assert any(
        "includes table/dbo.Items.Table.sql 2 times" in e for e in validate_package(package).errors
    )

    package = clone("missing-file")
    install = package / "Install.sql"
    install.write_text(
        install.read_text(encoding="utf-8").replace(
            "table/dbo.Items.Table.sql", "table/dbo.Missing.Table.sql"
        ),
        encoding="utf-8",
    )
    assert any("missing include" in error for error in validate_package(package).errors)

    package = clone("syntax-error")
    (package / "table/dbo.Items.Table.sql").write_text(
        "CREATE TABLE dbo.Items (Id int NOT NULL;\nGO\n", encoding="utf-8"
    )
    errors = validate_package(package).errors
    assert any("ScriptDom error" in error for error in errors)

    package = clone("unknown-directive")
    install = package / "Install.sql"
    install.write_text(
        install.read_text(encoding="utf-8").replace(":ON ERROR EXIT", ":setvar x 1", 1),
        encoding="utf-8",
    )
    assert any("unsupported SQLCMD directive" in e for e in validate_package(package).errors)
