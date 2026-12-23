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


def test_cli_windows_domain_auth_rejects_conflicting_or_incomplete_arguments(
    capsys: pytest.CaptureFixture[str],
) -> None:
    assert (
        cli.main(
            [
                "export",
                "-Server",
                "sql.example.com",
                "-Database",
                "Fixture",
                "-LocalWindowsAuth",
                "-WindowsDomainAuth",
            ]
        )
        == 1
    )
    assert "Specify either -LocalWindowsAuth or -WindowsDomainAuth." in capsys.readouterr().err
    assert (
        cli.main(
            [
                "export",
                "-Server",
                "sql.example.com",
                "-Database",
                "Fixture",
                "-WindowsDomainAuth",
                "--password",
                "secret",
            ]
        )
        == 1
    )
    assert "Specify --username with --password." in capsys.readouterr().err
    assert (
        cli.main(
            [
                "export",
                "-Server",
                "sql.example.com",
                "-Database",
                "Fixture",
                "-WindowsDomainAuth",
            ]
        )
        == 1
    )
    assert "Specify --username with -WindowsDomainAuth." in capsys.readouterr().err
    assert (
        cli.main(
            [
                "export",
                "-Server",
                "sql.example.com",
                "-Database",
                "Fixture",
                "-Domain",
                "EXAMPLE",
            ]
        )
        == 1
    )
    assert "Specify -Domain only with -WindowsDomainAuth." in capsys.readouterr().err


def test_cli_overrides_legacy_profile_with_windows_domain(
    monkeypatch: pytest.MonkeyPatch,
    tmp_path: Path,
) -> None:
    from mssqldump.profiles import ResolvedConnection

    monkeypatch.setattr(cli, "profile_path", lambda: tmp_path / "credentials.json")
    monkeypatch.setattr(
        cli,
        "resolve_profile",
        lambda *_args: ResolvedConnection(
            server="tcp:sql.example.com,1433",
            database="Fixture",
            username="fixture-user",
            password="fixture-password",
            legacy_profile=True,
        ),
    )
    args = cli._build_parser().parse_args(
        [
            "export",
            "-Profile",
            "Prod",
            "-Database",
            "Fixture",
            "-WindowsDomainAuth",
            "-Domain",
            "EXAMPLE",
        ]
    )
    settings, database = cli._resolve_settings(args, "Fixture")
    assert database == "Fixture"
    assert settings.server == "tcp:sql.example.com,1433"
    assert settings.windows_domain_auth is True
    assert settings.windows_domain == "EXAMPLE"
    assert settings.username == "fixture-user"
    assert settings.password == "fixture-password"


def test_cli_encrypt_password_prints_hex_and_rejects_empty(
    capsys: pytest.CaptureFixture[str],
) -> None:
    from mssqldump.profiles import decrypt_password

    assert cli.main(["encrypt-password", "fixture-password"]) == 0
    encrypted = capsys.readouterr().out.strip()
    assert len(encrypted) >= 48
    assert decrypt_password(encrypted) == "fixture-password"
    assert cli.main(["encrypt-password", ""]) == 1
    assert "Password must not be empty." in capsys.readouterr().err


def test_cli_rejects_replacing_explicit_profile_domain_settings(
    monkeypatch: pytest.MonkeyPatch,
    tmp_path: Path,
) -> None:
    from mssqldump.profiles import ResolvedConnection

    monkeypatch.setattr(cli, "profile_path", lambda: tmp_path / "credentials.json")
    monkeypatch.setattr(
        cli,
        "resolve_profile",
        lambda *_args: ResolvedConnection(
            server="tcp:sql.example.com,1433",
            database="Fixture",
            username="fixture-user",
            password="fixture-password",
            windows_domain_auth=True,
            windows_domain="EXAMPLE",
            legacy_profile=False,
        ),
    )
    args = cli._build_parser().parse_args(
        [
            "export",
            "-Profile",
            "Prod",
            "-Database",
            "Fixture",
            "-WindowsDomainAuth",
            "-Domain",
            "OTHER",
        ]
    )
    with pytest.raises(MssqlDumpError, match="cannot be replaced"):
        cli._resolve_settings(args, "Fixture")


def test_cli_encrypt_password_accepts_dash_password_without_echo(
    capsys: pytest.CaptureFixture[str],
) -> None:
    from mssqldump.profiles import decrypt_password

    assert cli.main(["encrypt-password", "-marker-password"]) == 0
    captured = capsys.readouterr()
    assert decrypt_password(captured.out.strip()) == "-marker-password"
    assert "-marker-password" not in captured.err
    assert cli.main(["encrypt-password", "-first", "-second"]) == 1
    captured = capsys.readouterr()
    assert "Specify one password argument" in captured.err
    assert "-first" not in captured.err and "-second" not in captured.err


def test_cli_encrypt_password_prompts_when_omitted(
    monkeypatch: pytest.MonkeyPatch,
    capsys: pytest.CaptureFixture[str],
) -> None:
    from mssqldump.profiles import decrypt_password

    monkeypatch.setattr("getpass.getpass", lambda _prompt="": "prompted-password")
    assert cli.main(["encrypt-password"]) == 0
    assert decrypt_password(capsys.readouterr().out.strip()) == "prompted-password"
