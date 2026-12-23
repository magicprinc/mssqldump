"""Named SQL Server connection profiles."""

from __future__ import annotations

import ctypes
import json
import os
import re
import subprocess
import sys
import time
import uuid
import warnings
from dataclasses import dataclass
from pathlib import Path
from typing import Any

from mssqldump.errors import MssqlDumpError

PROFILE_NAME_PATTERN = re.compile(r"mssqldump-profile-[0-9a-f]{32}\Z")
LEGACY_HOST_PATTERN = re.compile(r"^[A-Za-z0-9][A-Za-z0-9.-]*$")
PROFILE_NAME_HINT = "Profile name (letters, digits, dot, underscore or hyphen)"


@dataclass(frozen=True)
class ResolvedConnection:
    """Connection settings resolved from command line arguments or a profile."""

    server: str | None
    database: str
    username: str | None = None
    password: str | None = None
    local_windows_auth: bool = False
    windows_domain_auth: bool = False
    windows_domain: str = ""


class _DuplicateKeyError(ValueError):
    pass


def profile_path() -> Path:
    """Return the shared mssqldump credentials.json path."""
    return Path.home() / ".config/fink/mssqldump/credentials.json"


def _strip_json_comments(text: str) -> str:
    out: list[str] = []
    i = 0
    n = len(text)
    in_string = False
    escaped = False
    while i < n:
        ch = text[i]
        if in_string:
            out.append(ch)
            if escaped:
                escaped = False
            elif ch == "\\":
                escaped = True
            elif ch == '"':
                in_string = False
            i += 1
            continue
        if ch == '"':
            in_string = True
            out.append(ch)
            i += 1
        elif ch == "/" and i + 1 < n and text[i + 1] == "/":
            i += 2
            while i < n and text[i] not in "\r\n":
                i += 1
        elif ch == "/" and i + 1 < n and text[i + 1] == "*":
            i += 2
            while i + 1 < n and not (text[i] == "*" and text[i + 1] == "/"):
                i += 1
            i += 2
        else:
            out.append(ch)
            i += 1
    no_comments = "".join(out)
    # Remove trailing commas before a closing brace or bracket, outside strings.
    result: list[str] = []
    i = 0
    n = len(no_comments)
    in_string = False
    escaped = False
    while i < n:
        ch = no_comments[i]
        if in_string:
            result.append(ch)
            if escaped:
                escaped = False
            elif ch == "\\":
                escaped = True
            elif ch == '"':
                in_string = False
            i += 1
            continue
        if ch == '"':
            in_string = True
            result.append(ch)
            i += 1
            continue
        if ch == ",":
            j = i + 1
            while j < n and no_comments[j] in " \t\r\n":
                j += 1
            if j < n and no_comments[j] in "}]":
                i += 1
                continue
        result.append(ch)
        i += 1
    return "".join(result)


def _strict_object(pairs: list[tuple[str, Any]]) -> dict[str, Any]:
    obj: dict[str, Any] = {}
    for key, value in pairs:
        if key in obj:
            raise _DuplicateKeyError(key)
        obj[key] = value
    return obj


def read_profile_map(path: Path, *, allow_missing: bool = False) -> dict[str, Any]:
    """Read credentials.json preserving JSON types and rejecting duplicate keys."""
    if allow_missing and not path.exists():
        return {}
    try:
        raw = path.read_text(encoding="utf-8-sig")
        data = json.loads(_strip_json_comments(raw), object_pairs_hook=_strict_object)
        if not isinstance(data, dict):
            raise ValueError("credentials.json must contain an object")
        return data
    except _DuplicateKeyError as exc:
        raise MssqlDumpError("MSSQL profile not found or invalid in credentials.json.") from exc
    except (OSError, ValueError, json.JSONDecodeError) as exc:
        raise MssqlDumpError(
            "Cannot read credentials.json. Check that it exists and contains a JSON object "
            "with unique profile names.",
        ) from exc


def get_profile_text(node: Any) -> str:
    """Return a string value from a profile JSON node, or an empty string."""
    return node if isinstance(node, str) else ""


def assert_profile_database(database: str | None) -> None:
    """Validate a database name from a profile or command line."""
    if database is None or not database.strip() or len(database.encode("utf-16-le")) // 2 > 128:
        raise MssqlDumpError("Specify a valid database name with -Database or in the profile.")


def _run_pwsh(script: str, env_extra: dict[str, str]) -> subprocess.CompletedProcess[str]:
    env = {**os.environ, **env_extra}
    return subprocess.run(
        ["pwsh", "-NoProfile", "-NonInteractive", "-Command", script],
        capture_output=True,
        check=False,
        env=env,
        encoding="utf-8",
        text=True,
    )


_VAULT_CHECK_SCRIPT = r"""
$ErrorActionPreference = 'Stop'
$name = $env:MSSQLDUMP_VAULT_NAME
try {
    Import-Module Microsoft.PowerShell.SecretManagement -RequiredVersion 1.1.2 -ErrorAction Stop
    $matchesByName = @(Get-SecretVault -ErrorAction Stop | Where-Object { $_.Name -ceq $name })
    if ($matchesByName.Count -eq 1 -and $matchesByName[0].ModuleName -ceq 'Microsoft.PowerShell.SecretStore') {
        $module = Get-Module -ListAvailable -Name $matchesByName[0].ModulePath |
            Sort-Object Version -Descending | Select-Object -First 1
        if ($module.Name -ceq 'Microsoft.PowerShell.SecretStore' -and $module.Version -eq [version]'1.0.6') {
            exit 0
        }
    }
} catch {
    exit 3
}
exit 2
"""

_GET_SECRET_SCRIPT = r"""
$ErrorActionPreference = 'Stop'
try {
    Import-Module Microsoft.PowerShell.SecretManagement -RequiredVersion 1.1.2 -ErrorAction Stop
    $credential = Get-Secret -Name $env:MSSQLDUMP_SECRET_NAME -Vault $env:MSSQLDUMP_VAULT_NAME -ErrorAction Stop
} catch {
    exit 2
}
if ($credential -isnot [pscredential]) { exit 3 }
@{ userName = $credential.UserName; password = $credential.GetNetworkCredential().Password } | ConvertTo-Json -Compress
"""

_SET_SECRET_SCRIPT = r"""
$ErrorActionPreference = 'Stop'
try {
    Import-Module Microsoft.PowerShell.SecretManagement -RequiredVersion 1.1.2 -ErrorAction Stop
    $payload = [Console]::In.ReadToEnd() | ConvertFrom-Json
    $secure = ConvertTo-SecureString $payload.password -AsPlainText -Force
    $credential = [pscredential]::new($payload.userName, $secure)
    Set-Secret -Name $env:MSSQLDUMP_SECRET_NAME -Vault $env:MSSQLDUMP_VAULT_NAME -Secret $credential -NoClobber -Confirm:$false -ErrorAction Stop
} catch {
    exit 2
}
"""

_REMOVE_SECRET_SCRIPT = r"""
$ErrorActionPreference = 'Stop'
try {
    Import-Module Microsoft.PowerShell.SecretManagement -RequiredVersion 1.1.2 -ErrorAction Stop
    Remove-Secret -Name $env:MSSQLDUMP_SECRET_NAME -Vault $env:MSSQLDUMP_VAULT_NAME -Confirm:$false -ErrorAction Stop
} catch {
    exit 2
}
"""


def assert_profile_vault(name: str) -> None:
    """Verify that the named vault is a local Microsoft.PowerShell.SecretStore 1.0.6 vault."""
    if not name or not name.strip():
        raise MssqlDumpError("Specify the name of a registered local SecretStore vault.")
    try:
        result = _run_pwsh(_VAULT_CHECK_SCRIPT, {"MSSQLDUMP_VAULT_NAME": name})
    except OSError as exc:
        raise MssqlDumpError(
            "Cannot open the local SecretStore registration. Check the vault name and the module "
            "versions in README.md.",
        ) from exc
    if result.returncode == 0:
        return
    if result.returncode == 2:
        raise MssqlDumpError(
            "Select an exact vault name registered with Microsoft.PowerShell.SecretStore.",
        )
    raise MssqlDumpError(
        "Cannot open the local SecretStore registration. Check the vault name and the module "
        "versions in README.md.",
    )


def get_secret_credential(secret_name: str, vault_name: str) -> tuple[str, str]:
    """Read a SQL credential from the registered PowerShell SecretStore vault."""
    try:
        result = _run_pwsh(
            _GET_SECRET_SCRIPT,
            {"MSSQLDUMP_SECRET_NAME": secret_name, "MSSQLDUMP_VAULT_NAME": vault_name},
        )
    except OSError as exc:
        raise MssqlDumpError(
            "Cannot read the mssqldump credential. Check that the selected SecretStore is "
            "available and unlocked.",
        ) from exc
    if result.returncode == 3:
        raise MssqlDumpError("The mssqldump credential is missing or has the wrong type.")
    if result.returncode != 0:
        raise MssqlDumpError(
            "Cannot read the mssqldump credential. Check that the selected SecretStore is "
            "available and unlocked.",
        )
    try:
        payload = json.loads(result.stdout)
        user = payload["userName"]
        password = payload["password"]
    except (ValueError, KeyError, TypeError) as exc:
        raise MssqlDumpError("The mssqldump credential is missing or has the wrong type.") from exc
    if not isinstance(user, str) or not isinstance(password, str):
        raise MssqlDumpError("The mssqldump credential is missing or has the wrong type.")
    return user, password


def _set_secret_credential(secret_name: str, vault_name: str, user: str, password: str) -> None:
    try:
        result = subprocess.run(
            ["pwsh", "-NoProfile", "-NonInteractive", "-Command", _SET_SECRET_SCRIPT],
            capture_output=True,
            check=False,
            env={
                **os.environ,
                "MSSQLDUMP_SECRET_NAME": secret_name,
                "MSSQLDUMP_VAULT_NAME": vault_name,
            },
            input=json.dumps({"userName": user, "password": password}),
            encoding="utf-8",
            text=True,
        )
    except OSError as exc:
        raise MssqlDumpError(
            "Cannot save the credential. Check that the selected SecretStore is unlocked and "
            "writable.",
        ) from exc
    if result.returncode != 0:
        raise MssqlDumpError(
            "Cannot save the credential. Check that the selected SecretStore is unlocked and "
            "writable.",
        )


def _remove_secret_credential(secret_name: str, vault_name: str) -> None:
    try:
        result = subprocess.run(
            ["pwsh", "-NoProfile", "-NonInteractive", "-Command", _REMOVE_SECRET_SCRIPT],
            capture_output=True,
            check=False,
            env={
                **os.environ,
                "MSSQLDUMP_SECRET_NAME": secret_name,
                "MSSQLDUMP_VAULT_NAME": vault_name,
            },
            encoding="utf-8",
            text=True,
        )
        if result.returncode != 0:
            raise OSError("Remove-Secret failed")
    except OSError:
        warnings.warn(
            "The profile could not be saved and its unused SecretStore entry could not be removed.",
            UserWarning,
            stacklevel=2,
        )


def _resolve_legacy_profile(entry: dict[str, Any], database: str | None) -> ResolvedConnection:
    assert_profile_database(database)
    assert database is not None
    host = get_profile_text(entry.get("host"))
    user = get_profile_text(entry.get("user"))
    password = get_profile_text(entry.get("password"))
    domain_present = "domain" in entry
    domain_name = ""
    if domain_present:
        raw_domain = entry.get("domain")
        if not isinstance(raw_domain, str) or not raw_domain.strip():
            raise MssqlDumpError(
                "Invalid legacy MSSQL profile. Check type, host, port, user and password.",
            )
        domain_name = raw_domain.strip()
    raw_port = entry.get("port")
    port: int | None = None
    if isinstance(raw_port, bool) or raw_port is None:
        port = None
    elif isinstance(raw_port, int):
        port = raw_port
    elif isinstance(raw_port, str):
        text = raw_port.strip()
        if re.fullmatch(r"[+-]?\d+", text):
            port = int(text)
    elif isinstance(raw_port, float) and raw_port.is_integer():
        port = None  # [string]1.0 is "1.0", which fails int.TryParse.
    valid = (
        get_profile_text(entry.get("type")).lower() == "mssql"
        and LEGACY_HOST_PATTERN.fullmatch(host) is not None
        and port is not None
        and 1 <= port <= 65535
        and bool(user.strip())
        and bool(password.strip())
    )
    if not valid:
        raise MssqlDumpError(
            "Invalid legacy MSSQL profile. Check type, host, port, user and password.",
        )
    if domain_name:
        return ResolvedConnection(
            server=f"tcp:{host},{port}",
            database=database,
            username=user,
            password=password,
            windows_domain_auth=True,
            windows_domain=domain_name,
        )
    return ResolvedConnection(
        server=f"tcp:{host},{port}",
        database=database,
        username=user,
        password=password,
        local_windows_auth=False,
    )


def resolve_profile(
    path: Path,
    name: str,
    database: str | None = None,
) -> ResolvedConnection:
    """Resolve a named profile from credentials.json."""
    profiles = read_profile_map(path)
    entry_raw = profiles.get(name)
    if not isinstance(entry_raw, dict):
        raise MssqlDumpError("MSSQL profile not found or invalid in credentials.json.")
    entry: dict[str, Any] = entry_raw

    if "type" in entry:
        if any(key in entry for key in ("auth", "server", "vault", "secret")):
            raise MssqlDumpError("MSSQL profile mixes legacy and current connection settings.")
        return _resolve_legacy_profile(entry, database)

    selected_database = database if database else get_profile_text(entry.get("database"))
    assert_profile_database(selected_database)
    assert selected_database is not None
    server_name = get_profile_text(entry.get("server"))
    auth = get_profile_text(entry.get("auth"))
    domain_present = "domain" in entry
    domain_name = ""
    domain_valid = True
    if domain_present:
        raw_domain = entry.get("domain")
        if auth == "windows-domain" and isinstance(raw_domain, str) and raw_domain.strip():
            domain_name = raw_domain.strip()
        else:
            domain_valid = False
    if (
        not server_name.strip()
        or ";" in server_name
        or auth not in ("windows", "sql", "windows-domain")
        or "password" in entry
        or not domain_valid
    ):
        raise MssqlDumpError("Invalid MSSQL profile. Check server and authentication settings.")

    username: str | None = None
    password: str | None = None
    windows_domain_auth = auth == "windows-domain"
    if auth in ("sql", "windows-domain"):
        vault_name = get_profile_text(entry.get("vault"))
        secret_name = get_profile_text(entry.get("secret"))
        if PROFILE_NAME_PATTERN.fullmatch(secret_name) is None:
            raise MssqlDumpError("Invalid mssqldump credential reference.")
        assert_profile_vault(vault_name)
        username, password = get_secret_credential(secret_name, vault_name)
    return ResolvedConnection(
        server=server_name,
        database=selected_database,
        username=username,
        password=password,
        local_windows_auth=auth == "windows" and server_name.lower() == "lpc:.",
        windows_domain_auth=windows_domain_auth,
        windows_domain=domain_name,
    )


def assert_profile_name_available(profiles: dict[str, Any], name: str) -> None:
    """Refuse case-insensitive duplicate profile names."""
    for key in profiles:
        if key.lower() == name.lower():
            raise MssqlDumpError("A profile with this name already exists.")


class ProfileLock:
    """Cross-process lock held while credentials.json is updated."""

    def __init__(self, lock_path: Path) -> None:
        self.lock_path = lock_path
        self._fd: int | None = None
        self._handle: int | None = None

    def __enter__(self) -> ProfileLock:
        deadline = time.monotonic() + 3.0
        while True:
            try:
                if sys.platform == "win32":
                    self._acquire_windows()
                else:
                    self._acquire_posix()
                return self
            except BlockingIOError:
                if time.monotonic() >= deadline:
                    raise MssqlDumpError(
                        "Cannot lock credentials.json. Close other profile writers and retry.",
                    ) from None
                time.sleep(0.05)

    def _acquire_posix(self) -> None:
        import fcntl

        try:
            fd = os.open(self.lock_path, os.O_RDWR | os.O_CREAT, 0o600)
        except PermissionError as exc:
            raise MssqlDumpError("Cannot open the profile lock for writing.") from exc
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)  # type: ignore[attr-defined]
        except BlockingIOError:
            os.close(fd)
            raise
        except OSError as exc:
            os.close(fd)
            raise BlockingIOError("profile lock is busy") from exc
        self._fd = fd

    def _acquire_windows(self) -> None:
        import msvcrt

        try:
            fd = os.open(self.lock_path, os.O_RDWR | os.O_CREAT | os.O_BINARY, 0o600)
        except PermissionError as exc:
            raise MssqlDumpError("Cannot open the profile lock for writing.") from exc
        try:
            os.lseek(fd, 0, os.SEEK_SET)
            if os.fstat(fd).st_size == 0:
                os.write(fd, b"\0")
                os.lseek(fd, 0, os.SEEK_SET)
            msvcrt.locking(fd, msvcrt.LK_NBLCK, 1)
        except OSError as exc:
            os.close(fd)
            raise BlockingIOError("profile lock is busy") from exc
        self._fd = fd

    def __exit__(self, exc_type: object, exc: object, tb: object) -> None:
        if self._fd is None:
            return
        try:
            if sys.platform == "win32":
                import msvcrt

                os.lseek(self._fd, 0, os.SEEK_SET)
                msvcrt.locking(self._fd, msvcrt.LK_UNLCK, 1)
            else:
                import fcntl

                fcntl.flock(self._fd, fcntl.LOCK_UN)  # type: ignore[attr-defined]
        finally:
            os.close(self._fd)
            self._fd = None


def _copy_windows_dacl(source: Path, destination: Path) -> None:
    """Copy the DACL of an existing credentials file to a temporary replacement."""
    if sys.platform != "win32":
        return
    try:
        advapi32 = ctypes.WinDLL("advapi32", use_last_error=True)
        kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
        SDDL_REVISION_1 = 1
        DACL_SECURITY_INFORMATION = 0x00000004
        UNPROTECTED_DACL_SECURITY_INFORMATION = 0x20000000

        kernel32.LocalFree.argtypes = [ctypes.c_void_p]
        kernel32.LocalFree.restype = ctypes.c_void_p
        advapi32.ConvertSecurityDescriptorToStringSecurityDescriptorW.argtypes = [
            ctypes.c_void_p,
            ctypes.c_uint32,
            ctypes.c_uint32,
            ctypes.POINTER(ctypes.c_wchar_p),
            ctypes.POINTER(ctypes.c_uint32),
        ]
        advapi32.ConvertSecurityDescriptorToStringSecurityDescriptorW.restype = ctypes.c_bool
        advapi32.GetNamedSecurityInfoW.argtypes = [
            ctypes.c_wchar_p,
            ctypes.c_uint32,
            ctypes.c_uint32,
            ctypes.c_void_p,
            ctypes.c_void_p,
            ctypes.c_void_p,
            ctypes.c_void_p,
            ctypes.POINTER(ctypes.c_void_p),
        ]
        advapi32.GetNamedSecurityInfoW.restype = ctypes.c_uint32
        advapi32.ConvertStringSecurityDescriptorToSecurityDescriptorW.argtypes = [
            ctypes.c_wchar_p,
            ctypes.c_uint32,
            ctypes.POINTER(ctypes.c_void_p),
            ctypes.POINTER(ctypes.c_uint32),
        ]
        advapi32.ConvertStringSecurityDescriptorToSecurityDescriptorW.restype = ctypes.c_bool
        advapi32.SetFileSecurityW.argtypes = [
            ctypes.c_wchar_p,
            ctypes.c_uint32,
            ctypes.c_void_p,
        ]
        advapi32.SetFileSecurityW.restype = ctypes.c_bool

        SE_FILE_OBJECT = 1
        sd = ctypes.c_void_p()
        rc = advapi32.GetNamedSecurityInfoW(
            str(source),
            SE_FILE_OBJECT,
            DACL_SECURITY_INFORMATION,
            None,
            None,
            None,
            None,
            ctypes.byref(sd),
        )
        if rc != 0:
            return
        try:
            sddl = ctypes.c_wchar_p()
            if not advapi32.ConvertSecurityDescriptorToStringSecurityDescriptorW(
                sd,
                SDDL_REVISION_1,
                DACL_SECURITY_INFORMATION,
                ctypes.byref(sddl),
                None,
            ):
                return
            try:
                new_sd = ctypes.c_void_p()
                if not advapi32.ConvertStringSecurityDescriptorToSecurityDescriptorW(
                    sddl.value,
                    SDDL_REVISION_1,
                    ctypes.byref(new_sd),
                    None,
                ):
                    return
                try:
                    advapi32.SetFileSecurityW(
                        str(destination),
                        DACL_SECURITY_INFORMATION | UNPROTECTED_DACL_SECURITY_INFORMATION,
                        new_sd,
                    )
                finally:
                    kernel32.LocalFree(new_sd)
            finally:
                kernel32.LocalFree(ctypes.cast(sddl, ctypes.c_void_p))
        finally:
            kernel32.LocalFree(sd)
    except (OSError, AttributeError):
        return


def add_profile(path: Path, name: str, entry: dict[str, Any]) -> None:
    """Add a profile to credentials.json atomically under an exclusive lock."""
    directory = path.parent
    if sys.platform == "win32":
        directory.mkdir(parents=True, exist_ok=True)
    else:
        directory.mkdir(mode=0o700, parents=True, exist_ok=True)

    lock = ProfileLock(directory / "credentials.lock")
    temp_path = directory / f".credentials-{uuid.uuid4().hex}.tmp"
    owns_temp = False
    with lock:
        try:
            exists = path.exists()
            profiles = read_profile_map(path, allow_missing=True)
            assert_profile_name_available(profiles, name)
            profiles[name] = entry
            flags = os.O_CREAT | os.O_EXCL | os.O_WRONLY | getattr(os, "O_BINARY", 0)
            fd = os.open(temp_path, flags, 0o600)
            owns_temp = True
            os.close(fd)
            if sys.platform == "win32" and exists:
                _copy_windows_dacl(path, temp_path)
            body = json.dumps(profiles, indent=2, ensure_ascii=True) + os.linesep
            with temp_path.open("w", encoding="utf-8", newline="") as stream:
                stream.write(body)
            if exists:
                os.replace(temp_path, path)
            else:
                os.rename(temp_path, path)
            owns_temp = False
        finally:
            if owns_temp:
                try:
                    temp_path.unlink(missing_ok=True)
                except OSError:
                    warnings.warn(
                        "The temporary credentials file could not be removed.",
                        UserWarning,
                        stacklevel=2,
                    )


def new_profile_wizard(
    *,
    module_path: str | None = None,
    trust_server_certificate: bool = False,
    what_if: bool = False,
) -> bool:
    """Interactively verify and save a named connection profile."""
    from mssqldump.common import open_schema_connection

    path = profile_path()
    name = input("Profile name (letters, digits, dot, underscore or hyphen): ").strip()
    if re.fullmatch(r"[A-Za-z0-9_][A-Za-z0-9_.-]*", name) is None:
        raise MssqlDumpError("Enter a valid profile name.")
    assert_profile_name_available(read_profile_map(path, allow_missing=True), name)

    server_name = input("Server or instance (lpc:. for local Windows shared memory): ").strip()
    if not server_name.strip() or ";" in server_name:
        raise MssqlDumpError("Enter a server or instance.")
    database_name = input("Database: ").strip()
    assert_profile_database(database_name)
    auth = input("Authentication (windows, windows-domain or sql): ").strip().lower()
    if auth not in ("windows", "windows-domain", "sql"):
        raise MssqlDumpError("Enter windows, windows-domain or sql.")
    if auth in ("windows", "windows-domain") and sys.platform != "win32":
        raise MssqlDumpError("Windows authentication requires Windows.")

    entry: dict[str, Any] = {
        "server": server_name,
        "database": database_name,
        "auth": auth,
    }
    username: str | None = None
    password: str | None = None
    windows_domain: str | None = None
    if auth in ("sql", "windows-domain"):
        import getpass

        vault_name = input("Local SecretStore registration name: ").strip()
        assert_profile_vault(vault_name)
        if auth == "windows-domain":
            windows_domain = input(
                "Windows domain (optional if user is DOMAIN\\user or user@domain): ",
            ).strip()
            if windows_domain:
                entry["domain"] = windows_domain
            username = input("Windows user (DOMAIN\\user or user@domain): ")
            if not username.strip():
                raise MssqlDumpError("Enter a Windows user.")
            password = getpass.getpass("Windows password: ")
            if not password:
                raise MssqlDumpError("Enter a Windows password.")
        else:
            username = input("SQL login: ")
            if not username.strip():
                raise MssqlDumpError("Enter a SQL login.")
            password = getpass.getpass("SQL password: ")
            if not password:
                raise MssqlDumpError("Enter a SQL password.")
        entry["vault"] = vault_name
        entry["secret"] = "mssqldump-profile-" + uuid.uuid4().hex

    secret_created = False
    try:
        session = open_schema_connection(
            database=database_name,
            application_name="mssqldump profile verification",
            server=server_name,
            username=username,
            password=password,
            local_windows_auth=auth == "windows" and server_name.lower() == "lpc:.",
            windows_domain_auth=auth == "windows-domain",
            windows_domain=windows_domain,
            module_path=module_path,
            trust_server_certificate=trust_server_certificate,
            profile_connection=True,
        )
        session.close()
        if what_if:
            print(
                f'What if: Performing the operation "Save verified connection profile" on '
                f"target \"profile '{name}'\".",
            )
            return False
        if auth in ("sql", "windows-domain"):
            assert username is not None
            assert password is not None
            assert_profile_vault(entry["vault"])
            _set_secret_credential(entry["secret"], entry["vault"], username, password)
            secret_created = True
        add_profile(path, name, entry)
    except Exception:
        if secret_created:
            _remove_secret_credential(entry["secret"], entry["vault"])
        raise
    print(f"Verified and saved profile '{name}'.")
    return True
