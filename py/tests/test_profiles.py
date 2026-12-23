"""Tests for named SQL Server connection profiles."""

from __future__ import annotations

import json
import os
import subprocess
import sys
import time
from pathlib import Path

import pytest

from mssqldump import profiles
from mssqldump.errors import MssqlDumpError


@pytest.fixture
def profile_file(tmp_path: Path) -> Path:
    return tmp_path / f"credentials-{os.urandom(8).hex()}.json"


@pytest.mark.parametrize("port", ["14330", '"14330"'])
def test_reads_legacy_sql_profile(profile_file: Path, port: str) -> None:
    fixture = (
        '{"old":{"type":"mssql","host":"sql.example.com","port":'
        + port
        + ',"user":"fixture-login","password":"2000-01-02T03:04:05Z","encrypt":"no"}}'
    )
    profile_file.write_text(fixture, encoding="utf-8")
    resolved = profiles.resolve_profile(profile_file, "old", "Fixture")
    assert resolved.server == "tcp:sql.example.com,14330"
    assert resolved.database == "Fixture"
    assert resolved.username == "fixture-login"
    assert resolved.password == "2000-01-02T03:04:05Z"
    assert resolved.local_windows_auth is False
    with pytest.raises(MssqlDumpError, match="valid database name"):
        profiles.resolve_profile(profile_file, "old")
    assert profile_file.read_text(encoding="utf-8") == fixture


def test_uses_database_from_windows_profile_and_allows_override(profile_file: Path) -> None:
    profile_file.write_text(
        '{"local":{"server":"lpc:.","database":"Fixture","auth":"windows"}}',
        encoding="utf-8",
    )
    resolved = profiles.resolve_profile(profile_file, "local")
    assert resolved.database == "Fixture"
    assert resolved.local_windows_auth is True
    assert resolved.username is None
    assert profiles.resolve_profile(profile_file, "local", "Replacement").database == "Replacement"


def test_keeps_spaces_in_database_names(profile_file: Path) -> None:
    profile_file.write_text(
        '{"local":{"server":"lpc:.","database":"Orders Archive","auth":"windows"}}',
        encoding="utf-8",
    )
    assert profiles.resolve_profile(profile_file, "local").database == "Orders Archive"
    assert (
        profiles.resolve_profile(profile_file, "local", "Orders History").database
        == "Orders History"
    )


def test_rejects_removed_secret_store_fields_and_mixed_profile(profile_file: Path) -> None:
    fixture = (
        '{"foreign":{"server":"db.example.com","database":"Fixture","auth":"sql",'
        '"vault":"Local","secret":"unrelated"},'
        '"mixed":{"type":"mssql","auth":"sql"}}'
    )
    profile_file.write_text(fixture, encoding="utf-8")
    with pytest.raises(MssqlDumpError, match="Invalid MSSQL profile"):
        profiles.resolve_profile(profile_file, "foreign")
    with pytest.raises(MssqlDumpError, match="mixes legacy"):
        profiles.resolve_profile(profile_file, "mixed", "Fixture")


def test_add_profile_preserves_values_types_and_refuses_duplicates(
    profile_file: Path,
) -> None:
    fixture = (
        '{"other":{"type":"postgres","settings":{"more":{"nested":'
        '{"date":"2000-01-02T03:04:05Z","flag":true}}}}}'
    )
    profile_file.write_text(fixture, encoding="utf-8")
    entry = {"server": "lpc:.", "database": "Fixture", "auth": "windows"}
    profiles.add_profile(profile_file, "local", entry)
    saved = profile_file.read_text(encoding="utf-8")
    parsed = json.loads(saved)
    assert json.dumps(parsed["other"], separators=(",", ":")) == json.dumps(
        json.loads(fixture)["other"],
        separators=(",", ":"),
    )
    assert parsed["local"]["server"] == "lpc:."
    with pytest.raises(MssqlDumpError, match="already exists"):
        profiles.add_profile(profile_file, "LOCAL", {})
    assert profile_file.read_text(encoding="utf-8") == saved
    assert not list(profile_file.parent.glob(".credentials-*.tmp"))


def test_preserves_malformed_input_and_uses_fixed_error(profile_file: Path) -> None:
    fixture = '[{"marker":"private-value"}]'
    profile_file.write_text(fixture, encoding="utf-8")
    with pytest.raises(MssqlDumpError, match=r"Cannot read credentials\.json"):
        profiles.resolve_profile(profile_file, "missing")
    assert profile_file.read_text(encoding="utf-8") == fixture


def test_rejects_duplicate_json_keys_without_echoing_them(profile_file: Path) -> None:
    fixture = (
        '{"ambiguous":{"json-sentinel":1,"json-sentinel":2,"server":"lpc:.",'
        '"database":"Fixture","auth":"windows"}}'
    )
    profile_file.write_text(fixture, encoding="utf-8")
    with pytest.raises(MssqlDumpError, match="MSSQL profile not found or invalid") as error:
        profiles.resolve_profile(profile_file, "ambiguous")
    assert "json-sentinel" not in str(error.value)


def test_rejects_invalid_encrypted_password(profile_file: Path) -> None:
    for value in ("not-hex", "00", "zz", "0" * 32):
        fixture = (
            '{"bad":{"server":"sql.example.com","database":"Fixture","auth":"sql",'
            f'"user":"fixture-login","password_encrypted":"{value}"}}}}'
        )
        profile_file.write_text(fixture, encoding="utf-8")
        with pytest.raises(MssqlDumpError, match="Invalid encrypted password"):
            profiles.resolve_profile(profile_file, "bad")


def test_supports_sql_profile_with_encrypted_password(profile_file: Path) -> None:
    encrypted = profiles.encrypt_password("fixture-password")
    fixture = (
        '{"remote":{"server":"tcp:sql.example.com,1433","database":"Orders","auth":"sql",'
        f'"user":"fixture-login","password_encrypted":"{encrypted}"}}}}'
    )
    profile_file.write_text(fixture, encoding="utf-8")
    resolved = profiles.resolve_profile(profile_file, "remote")
    assert resolved.username == "fixture-login"
    assert resolved.password == "fixture-password"
    assert resolved.database == "Orders"
    assert resolved.windows_domain_auth is False


def test_encrypt_password_roundtrip_fixed_vector_and_errors() -> None:
    for password in ("a", "P@ss слово 123", "x" * 100):
        encrypted = profiles.encrypt_password(password)
        assert encrypted != password
        assert profiles.decrypt_password(encrypted) == password
    assert (
        profiles.decrypt_password(
            "000102030405060708090a0b0c0d0e0fd3315e8ac477ff920dde38d4875bef78",
        )
        == "fixture-password"
    )
    assert (
        profiles.decrypt_password(
            "000102030405060708090a0b0c0d0e0f65c7662f31d5246fc66ec78a168116f4"
            "86a99202a6fb1469058dd0a32f9d32d0d92d44",
        )
        == "П@роль-测试-1234567890abcdef"
    )
    with pytest.raises(MssqlDumpError, match="Password must not be empty"):
        profiles.encrypt_password("")
    for value in ("", "abc", "zz", "00", "0" * 32):
        with pytest.raises(MssqlDumpError, match="Invalid encrypted password"):
            profiles.decrypt_password(value)


def test_accepts_json_comments_and_trailing_commas(profile_file: Path) -> None:
    profile_file.write_text(
        """
        {
          // comment
          "local": {
            "server": "lpc:.",
            "database": "Fixture",
            "auth": "windows", /* trailing comma */
          },
        }
        """,
        encoding="utf-8",
    )
    assert profiles.resolve_profile(profile_file, "local").database == "Fixture"


WORKER = r"""
import sys, time
from pathlib import Path
from mssqldump.profiles import add_profile

profile_file, name, ready, gate = sys.argv[1:5]
Path(ready).write_text("", encoding="utf-8")
deadline = time.monotonic() + 15
while not Path(gate).exists():
    if time.monotonic() >= deadline:
        raise SystemExit("gate timeout")
    time.sleep(0.02)
try:
    add_profile(Path(profile_file), name, {})
    print("saved")
except Exception as error:
    if str(error) == "A profile with this name already exists.":
        print("duplicate")
    else:
        print("error:" + str(error))
"""


@pytest.mark.parametrize(
    ("second_name", "count"),
    [("second", 2), ("FIRST", 1)],
)
def test_coordinates_concurrent_profile_additions(
    profile_file: Path,
    tmp_path: Path,
    second_name: str,
    count: int,
) -> None:
    py_root = Path(__file__).resolve().parents[1]
    env = {**os.environ, "PYTHONPATH": str(py_root)}
    gate = tmp_path / "gate"
    process_args = []
    for index, name in enumerate(("first", second_name), start=1):
        ready = tmp_path / f"ready-{index}"
        process = subprocess.Popen(
            [sys.executable, "-c", WORKER, str(profile_file), name, str(ready), str(gate)],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=env,
            text=True,
        )
        process_args.append((process, ready))
    deadline = time.monotonic() + 15
    while not all(ready.exists() for _, ready in process_args):
        if time.monotonic() >= deadline:
            for process, _ in process_args:
                process.kill()
            raise AssertionError("Both writers must reach the gate.")
        time.sleep(0.02)
    gate.write_text("", encoding="utf-8")
    results = []
    for process, _ in process_args:
        stdout, stderr = process.communicate(timeout=15)
        assert process.returncode == 0, stderr
        results.append(stdout.strip())
    assert results.count("saved") == count
    assert results.count("duplicate") == 2 - count
    assert len(profiles.read_profile_map(profile_file)) == count


def test_reads_legacy_windows_domain_profile(profile_file: Path) -> None:
    fixture = (
        '{"prod":{"type":"mssql","host":"sql.example.com","port":1433,'
        '"user":"fixture-user","password":"fixture-password","domain":"EXAMPLE"}}'
    )
    profile_file.write_text(fixture, encoding="utf-8")
    resolved = profiles.resolve_profile(profile_file, "prod", "Fixture")
    assert resolved.server == "tcp:sql.example.com,1433"
    assert resolved.username == "fixture-user"
    assert resolved.password == "fixture-password"
    assert resolved.windows_domain_auth is True
    assert resolved.windows_domain == "EXAMPLE"
    assert resolved.local_windows_auth is False
    assert profile_file.read_text(encoding="utf-8") == fixture


def test_reads_legacy_profile_with_encrypted_password(profile_file: Path) -> None:
    encrypted = profiles.encrypt_password("fixture-password")
    fixture = (
        '{"old":{"type":"mssql","host":"sql.example.com","port":1433,'
        '"user":"fixture-user","password_encrypted":'
        f'"{encrypted}"}}}}'
    )
    profile_file.write_text(fixture, encoding="utf-8")
    resolved = profiles.resolve_profile(profile_file, "old", "Fixture")
    assert resolved.username == "fixture-user"
    assert resolved.password == "fixture-password"
    assert resolved.windows_domain_auth is False

    both = (
        '{"old":{"type":"mssql","host":"sql.example.com","port":1433,'
        '"user":"fixture-user","password":"plain","password_encrypted":'
        f'"{encrypted}"}}}}'
    )
    profile_file.write_text(both, encoding="utf-8")
    with pytest.raises(MssqlDumpError, match="either password or password_encrypted"):
        profiles.resolve_profile(profile_file, "old", "Fixture")


@pytest.mark.parametrize("domain", ['""', "null", "123", '"   "'])
def test_rejects_invalid_legacy_domain_field(profile_file: Path, domain: str) -> None:
    fixture = (
        '{"prod":{"type":"mssql","host":"sql.example.com","port":1433,'
        '"user":"fixture-user","password":"fixture-password","domain":' + domain + "}}"
    )
    profile_file.write_text(fixture, encoding="utf-8")
    with pytest.raises(MssqlDumpError, match="Invalid legacy MSSQL profile"):
        profiles.resolve_profile(profile_file, "prod", "Fixture")


def test_supports_windows_domain_profile_with_encrypted_password(
    profile_file: Path,
) -> None:
    encrypted = profiles.encrypt_password("fixture-password")
    fixture = (
        '{"remote":{"server":"tcp:sql.example.com,1433","database":"Orders",'
        '"auth":"windows-domain","domain":"EXAMPLE","user":"fixture-user",'
        f'"password_encrypted":"{encrypted}"}}}}'
    )
    profile_file.write_text(fixture, encoding="utf-8")
    resolved = profiles.resolve_profile(profile_file, "remote")
    assert resolved.username == "fixture-user"
    assert resolved.password == "fixture-password"
    assert resolved.windows_domain_auth is True
    assert resolved.windows_domain == "EXAMPLE"
    assert resolved.local_windows_auth is False


def test_windows_domain_profile_rejects_domain_on_other_auth_modes(profile_file: Path) -> None:
    encrypted = profiles.encrypt_password("fixture-password")
    fixture = (
        '{"sql":{"server":"sql.example.com","database":"Fixture","auth":"sql",'
        f'"domain":"EXAMPLE","user":"fixture-user","password_encrypted":"{encrypted}"}},'
        '"local":{"server":"lpc:.","database":"Fixture","auth":"windows","domain":"EXAMPLE"}}'
    )
    profile_file.write_text(fixture, encoding="utf-8")
    with pytest.raises(MssqlDumpError, match="Invalid MSSQL profile"):
        profiles.resolve_profile(profile_file, "sql")
    with pytest.raises(MssqlDumpError, match="Invalid MSSQL profile"):
        profiles.resolve_profile(profile_file, "local")


def test_splits_windows_domain_identity() -> None:
    from mssqldump import common

    assert common._split_windows_identity("EXAMPLE\\user", None) == ("user", "EXAMPLE")
    assert common._split_windows_identity("user@example.com", "IGNORED") == (
        "user@example.com",
        "",
    )
    assert common._split_windows_identity("user", "EXAMPLE") == ("user", "EXAMPLE")
    with pytest.raises(MssqlDumpError, match="domain does not match"):
        common._split_windows_identity("EXAMPLE\\user", "OTHER")
    with pytest.raises(MssqlDumpError, match="DOMAIN"):
        common._split_windows_identity("EXAMPLE\\", None)


def test_windows_logon_close_fails_closed_when_revert_fails() -> None:
    from mssqldump import common

    class FakeAdvapi32:
        def RevertToSelf(self) -> int:
            return 0

    class FakeKernel32:
        def __init__(self) -> None:
            self.closed = False

        def CloseHandle(self, _handle: object) -> int:
            self.closed = True
            return 1

    logon = common._WindowsLogon.__new__(common._WindowsLogon)
    logon._advapi32 = FakeAdvapi32()
    logon._kernel32 = FakeKernel32()
    logon._active = True
    logon._token = 123
    with pytest.raises(MssqlDumpError, match="could not be reverted"):
        logon.close()
    assert logon._token is None
    assert logon._kernel32.closed is True


def test_add_profile_aborts_when_acl_cannot_be_preserved(
    profile_file: Path,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    original = '{"keep":{"server":"lpc:.","database":"Fixture","auth":"windows"}}'
    profile_file.write_text(original, encoding="utf-8")

    class DummyLock:
        def __init__(self, *_args: object) -> None:
            pass

        def __enter__(self) -> DummyLock:
            return self

        def __exit__(self, *_args: object) -> None:
            return None

    def fail_acl(_source: Path, _destination: Path) -> None:
        raise MssqlDumpError("Cannot preserve credentials.json ACL; refusing to replace it.")

    monkeypatch.setattr(profiles, "ProfileLock", DummyLock)
    monkeypatch.setattr(profiles, "_copy_windows_dacl", fail_acl)
    monkeypatch.setattr(profiles.sys, "platform", "win32")
    with pytest.raises(MssqlDumpError, match=r"Cannot preserve credentials\.json ACL"):
        profiles.add_profile(
            profile_file,
            "new",
            {"server": "lpc:.", "database": "D", "auth": "windows"},
        )
    assert profile_file.read_text(encoding="utf-8") == original
    assert not list(profile_file.parent.glob(".credentials-*.tmp"))


def test_new_profile_wizard_what_if_failure_and_unicode_password(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    from types import SimpleNamespace

    from mssqldump import common

    path = tmp_path / "credentials.json"
    monkeypatch.setattr(profiles, "profile_path", lambda: path)
    server_calls = []

    def fake_open(**kwargs: object) -> SimpleNamespace:
        server_calls.append(kwargs)
        return SimpleNamespace(close=lambda: None)

    monkeypatch.setattr(common, "open_schema_connection", fake_open)
    password = "П@роль-测试-1234567890abcdef"
    answers = iter(
        [
            "Wizard",
            "tcp:sql.example.com,1433",
            "Orders",
            "windows-domain",
            "EXAMPLE",
            "EXAMPLE\fixture-user",
        ],
    )
    monkeypatch.setattr("builtins.input", lambda _prompt="": next(answers))
    monkeypatch.setattr("getpass.getpass", lambda _prompt="": password)

    assert profiles.new_profile_wizard(what_if=True, trust_server_certificate=True) is False
    assert not path.exists()
    assert server_calls and server_calls[0]["windows_domain_auth"] is True

    answers = iter(
        [
            "Wizard",
            "tcp:sql.example.com,1433",
            "Orders",
            "windows-domain",
            "EXAMPLE",
            "EXAMPLE\fixture-user",
        ],
    )
    assert profiles.new_profile_wizard(trust_server_certificate=True) is True
    entry = profiles.read_profile_map(path)["Wizard"]
    assert entry["auth"] == "windows-domain"
    assert entry["domain"] == "EXAMPLE"
    assert entry["user"] == "EXAMPLE\fixture-user"
    assert "vault" not in entry and "secret" not in entry
    assert entry["password_encrypted"] != password
    assert profiles.decrypt_password(entry["password_encrypted"]) == password
    resolved = profiles.resolve_profile(path, "Wizard")
    assert resolved.windows_domain_auth is True
    assert resolved.windows_domain == "EXAMPLE"
    assert resolved.username == "EXAMPLE\fixture-user"
    assert resolved.password == password

    def fail_open(**_kwargs: object) -> SimpleNamespace:
        raise MssqlDumpError("Cannot verify the SQL connection and schema access.")

    monkeypatch.setattr(common, "open_schema_connection", fail_open)
    monkeypatch.setattr(profiles, "profile_path", lambda: tmp_path / "failed.json")
    answers = iter(
        [
            "Failed",
            "tcp:sql.example.com,1433",
            "Orders",
            "windows-domain",
            "EXAMPLE",
            "EXAMPLE\fixture-user",
        ],
    )
    monkeypatch.setattr("builtins.input", lambda _prompt="": next(answers))
    with pytest.raises(MssqlDumpError, match="Cannot verify"):
        profiles.new_profile_wizard(trust_server_certificate=True)
    assert not (tmp_path / "failed.json").exists()
