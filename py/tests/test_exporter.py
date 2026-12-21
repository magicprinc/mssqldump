"""Tests for exporter safety checks and command-line validation."""

from __future__ import annotations

from typing import TYPE_CHECKING

import pytest

from mssqldump import cli
from mssqldump.errors import MssqlDumpError
from mssqldump.exporter import ExportSettings, export_database

if TYPE_CHECKING:
    from pathlib import Path


def test_refuses_populated_destination_before_connecting(tmp_path: Path) -> None:
    destination = tmp_path / "occupied"
    destination.mkdir()
    sentinel = destination / "keep.txt"
    sentinel.write_text("untouched", encoding="utf-8")
    settings = ExportSettings(server="invalid;server")
    with pytest.raises(MssqlDumpError, match="not empty"):
        export_database(settings, "Fixture", destination)
    with pytest.raises(MssqlDumpError, match="not empty"):
        export_database(settings, "Orders Archive", destination)
    assert sentinel.read_text(encoding="utf-8") == "untouched"


def test_refuses_unsafe_default_database_folder_name() -> None:
    settings = ExportSettings(server="invalid;server")
    with pytest.raises(MssqlDumpError, match="Unsafe database folder name"):
        export_database(settings, "Bad/Name", None)


def test_cli_conflicting_database_modes_return_one(
    capsys: pytest.CaptureFixture[str],
) -> None:
    assert cli.main(["-Profile", "Test", "-Database", "Orders Archive", "-AllDatabases"]) == 1
    captured = capsys.readouterr()
    assert "Specify either -Database or -AllDatabases." in captured.err


def test_cli_prints_help_without_arguments(capsys: pytest.CaptureFixture[str]) -> None:
    assert cli.main([]) == 0
    captured = capsys.readouterr()
    assert "export" in captured.out
    assert "install-from-database" in captured.out


def test_cli_requires_connection_source(capsys: pytest.CaptureFixture[str]) -> None:
    assert cli.main(["export", "-Database", "Fixture"]) == 1
    captured = capsys.readouterr()
    assert "Specify -Server or -LocalWindowsAuth." in captured.err


def test_cli_requires_output_for_install_from_database(
    capsys: pytest.CaptureFixture[str],
) -> None:
    assert (
        cli.main(["install-from-database", "-Server", "invalid;server", "-Database", "Fixture"])
        == 1
    )
    captured = capsys.readouterr()
    assert "Specify -OutputDirectory" in captured.err
