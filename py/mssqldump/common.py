"""SQL Server connections, profiles, catalog queries, and SMO helpers."""

from __future__ import annotations

import contextlib
import ctypes
import os
import platform
import re
import warnings
from dataclasses import dataclass
from pathlib import Path
from typing import TYPE_CHECKING, Any

from mssqldump import dotnet
from mssqldump.errors import MssqlDumpError
from mssqldump.models import DatabaseEntry, DiagnosticContext

if TYPE_CHECKING:
    from collections.abc import Mapping, Sequence

    from mssqldump.models import SourceObject


def _is_windows() -> bool:
    return platform.system() == "Windows"


def _split_windows_identity(username: str, domain: str | None) -> tuple[str, str]:
    user = username.strip()
    selected_domain = (domain or "").strip()
    if not user:
        raise MssqlDumpError("Windows domain authentication requires a user name.")
    if "\\" in user:
        embedded_domain, embedded_user = user.split("\\", 1)
        if not embedded_domain.strip() or not embedded_user.strip():
            raise MssqlDumpError("Windows user name must be DOMAIN\\user.")
        if selected_domain and selected_domain.casefold() != embedded_domain.casefold():
            raise MssqlDumpError("Windows user name domain does not match the supplied domain.")
        return embedded_user.strip(), embedded_domain.strip()
    if "@" in user:
        return user, ""
    return user, selected_domain


class _WindowsLogon:
    """Impersonate a domain user for the duration of one SQL connection login."""

    def __init__(self, username: str, domain: str | None, password: str) -> None:
        if not _is_windows():
            raise MssqlDumpError("Windows domain authentication requires Windows.")
        if not password:
            raise MssqlDumpError("Windows domain authentication requires a password.")
        from ctypes import wintypes

        user, selected_domain = _split_windows_identity(username, domain)
        self._advapi32 = ctypes.WinDLL("advapi32", use_last_error=True)
        self._kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
        self._advapi32.LogonUserW.argtypes = [
            wintypes.LPCWSTR,
            wintypes.LPCWSTR,
            wintypes.LPCWSTR,
            wintypes.DWORD,
            wintypes.DWORD,
            ctypes.POINTER(wintypes.HANDLE),
        ]
        self._advapi32.LogonUserW.restype = wintypes.BOOL
        self._advapi32.ImpersonateLoggedOnUser.argtypes = [wintypes.HANDLE]
        self._advapi32.ImpersonateLoggedOnUser.restype = wintypes.BOOL
        self._advapi32.RevertToSelf.restype = wintypes.BOOL
        self._kernel32.CloseHandle.argtypes = [wintypes.HANDLE]
        self._kernel32.CloseHandle.restype = wintypes.BOOL
        self._token: Any = None
        token = wintypes.HANDLE()
        domain_arg = selected_domain if selected_domain else None
        if not self._advapi32.LogonUserW(
            user,
            domain_arg,
            password,
            9,
            0,
            ctypes.byref(token),
        ):
            code = ctypes.get_last_error()
            raise MssqlDumpError(
                f"Windows domain logon failed for {username!r} (Win32 error {code}).",
            )
        self._token = token
        self._active = False
        if not self._advapi32.ImpersonateLoggedOnUser(token):
            code = ctypes.get_last_error()
            self._kernel32.CloseHandle(token)
            self._token = None
            raise MssqlDumpError(
                f"Windows domain impersonation failed for {username!r} (Win32 error {code}).",
            )
        self._active = True

    def close(self) -> None:
        revert_error: int | None = None
        try:
            if self._active:
                if not self._advapi32.RevertToSelf():
                    revert_error = int(ctypes.get_last_error())
                self._active = False
        finally:
            if self._token:
                self._kernel32.CloseHandle(self._token)
                self._token = None
        if revert_error is not None:
            raise MssqlDumpError(
                f"Windows domain impersonation could not be reverted (Win32 error {revert_error}).",
            )

    def __enter__(self) -> _WindowsLogon:
        return self

    def __exit__(self, *_args: object) -> None:
        self.close()


def _open_windows_connection(builder: Any, username: str, password: str, domain: str | None) -> Any:
    from Microsoft.Data.SqlClient import SqlConnection, SqlConnectionStringBuilder

    integrated = SqlConnectionStringBuilder(builder.ConnectionString)
    integrated["Integrated Security"] = True
    connection = SqlConnection(integrated.ConnectionString)
    try:
        with _WindowsLogon(username, domain, password):
            connection.Open()
    except Exception:
        with contextlib.suppress(Exception):
            connection.Dispose()
        raise
    return connection


@dataclass
class Session:
    """An open SqlConnection and optional SMO database."""

    connection: Any
    database: Any
    manifest: Path
    secure_password: Any = None

    def close(self) -> None:
        """Close the connection and dispose temporary credential memory."""
        try:
            if self.connection is not None:
                self.connection.Dispose()
        finally:
            if self.secure_password is not None:
                self.secure_password.Dispose()
                self.secure_password = None


def _sql_secure_string(password: str) -> Any:
    from System import Char
    from System.Security import SecureString

    secure = SecureString()
    for character in password:
        secure.AppendChar(Char(character))
    secure.MakeReadOnly()
    return secure


def _validate_server(server: str | None, local_windows_auth: bool, username: str | None) -> str:
    if local_windows_auth:
        if not _is_windows():
            raise MssqlDumpError(
                "-LocalWindowsAuth requires Windows shared memory. On Linux, supply -Server "
                "and -Credential.",
            )
        return "lpc:."
    if server is None or not server.strip() or ";" in server:
        raise MssqlDumpError("Specify a server or instance, not a connection string.")
    if not _is_windows() and not username:
        raise MssqlDumpError("On Linux, supply -Credential for SQL authentication.")
    return server


def open_schema_connection(
    *,
    database: str,
    application_name: str,
    server: str | None = None,
    username: str | None = None,
    password: str | None = None,
    local_windows_auth: bool = False,
    module_path: str | os.PathLike[str] | None = None,
    trust_server_certificate: bool = False,
    profile_connection: bool = False,
    catalog_only: bool = False,
    windows_domain_auth: bool = False,
    windows_domain: str | None = None,
) -> Session:
    """Open a read-only schema connection and optionally attach SMO."""
    runtime = dotnet.ensure_loaded(module_path)
    from Microsoft.Data.SqlClient import SqlConnection, SqlConnectionStringBuilder, SqlCredential

    skip_certificate_check = bool(trust_server_certificate)
    if local_windows_auth:
        server = "lpc:."
        skip_certificate_check = True
    server = _validate_server(server, local_windows_auth, username)

    builder = SqlConnectionStringBuilder()
    builder["Data Source"] = server
    builder["Initial Catalog"] = database
    builder["Encrypt"] = "True"
    builder["TrustServerCertificate"] = skip_certificate_check
    builder["Connect Timeout"] = 15
    builder["Application Name"] = application_name
    builder["Application Intent"] = "ReadOnly"
    builder["Pooling"] = False
    if skip_certificate_check and not local_windows_auth:
        warnings.warn(
            "TLS remains enabled, but the server certificate will not be verified for this "
            "connection.",
            UserWarning,
            stacklevel=2,
        )

    connection = None
    secure_password = None
    try:
        if windows_domain_auth:
            if not _is_windows():
                raise MssqlDumpError("Windows domain authentication requires Windows.")
            if username is None or password is None:
                raise MssqlDumpError(
                    "Windows domain authentication requires a user name and password.",
                )
            connection = _open_windows_connection(builder, username, password, windows_domain)
        elif username is not None and password is not None:
            secure_password = _sql_secure_string(password)
            credential = SqlCredential(username, secure_password)
            connection = SqlConnection(builder.ConnectionString, credential)
            connection.Open()
        else:
            builder["Integrated Security"] = True
            connection = SqlConnection(builder.ConnectionString)
            connection.Open()
        if catalog_only:
            return Session(connection, None, runtime.manifest, secure_password)
        _assert_schema_access(connection, database)
        from Microsoft.SqlServer.Management.Common import ServerConnection
        from Microsoft.SqlServer.Management.Smo import Server

        server_connection = ServerConnection(connection)
        server_connection.StatementTimeout = 45
        server_obj = Server(server_connection)
        database_obj = server_obj.Databases[database]
        if database_obj is None:
            raise MssqlDumpError("Database unavailable in SMO.")
        return Session(connection, database_obj, runtime.manifest, secure_password)
    except Exception as exc:
        if connection is not None:
            with contextlib.suppress(Exception):
                connection.Dispose()
        if secure_password is not None:
            with contextlib.suppress(Exception):
                secure_password.Dispose()
        if profile_connection:
            raise MssqlDumpError(
                "Cannot verify the SQL connection and schema access. Check the server, database, "
                "login, certificate and VIEW DEFINITION permission.",
            ) from exc
        raise


def _assert_schema_access(connection: Any, database: str) -> None:
    from System.Data import SqlDbType

    command = connection.CreateCommand()
    try:
        command.CommandText = (
            "SELECT CASE WHEN DB_ID(@db)=DB_ID() AND "
            "HAS_PERMS_BY_NAME(DB_NAME(),'DATABASE','VIEW DEFINITION')=1 THEN 1 ELSE 0 END"
        )
        command.Parameters.Add("@db", SqlDbType.NVarChar, 128).Value = database
        if int(command.ExecuteScalar()) != 1:
            raise MssqlDumpError(
                "Wrong database or no VIEW DEFINITION; refusing an incomplete dump."
            )
    finally:
        command.Dispose()


def get_export_databases(
    connection: Any,
    names: Sequence[str] | None,
    all_databases: bool,
) -> list[DatabaseEntry]:
    """Resolve requested databases and their availability from sys.databases."""
    from System.Data import SqlDbType

    command = connection.CreateCommand()
    try:
        command.CommandText = (
            "SELECT database_id, name, state_desc, COALESCE(HAS_DBACCESS(name), 0)\n"
            "FROM sys.databases\n"
            "WHERE (@all = 1 AND database_id > 4) OR (@all = 0 AND database_id = DB_ID(@name));\n"
        )
        command.Parameters.Add("@all", SqlDbType.Bit).Value = bool(all_databases)
        name_parameter = command.Parameters.Add("@name", SqlDbType.NVarChar, 128)
        lookups: Sequence[str] = () if all_databases else (names or ())
        entries: list[DatabaseEntry] = []
        if all_databases:
            lookups = ("",)
        seen: set[int] = set()
        for name in lookups:
            if not all_databases and (name is None or len(name.encode("utf-16-le")) // 2 > 128):
                entries.append(
                    DatabaseEntry(0, name or "", "Database name exceeds 128 characters."),
                )
                continue
            name_parameter.Value = name
            reader = command.ExecuteReader()
            try:
                found = False
                while reader.Read():
                    found = True
                    db_id = reader.GetInt32(0)
                    if db_id in seen:
                        continue
                    seen.add(db_id)
                    state = reader.GetString(2)
                    problem = None
                    if state != "ONLINE":
                        problem = state
                    elif not reader.GetInt32(3):
                        problem = "Database is inaccessible."
                    entries.append(DatabaseEntry(db_id, reader.GetString(1), problem))
                if not found and not all_databases:
                    entries.append(
                        DatabaseEntry(0, name, "Database does not exist or is not visible."),
                    )
            finally:
                reader.Dispose()
        return entries
    finally:
        command.Dispose()


_FOLDER_INVALID = re.compile(
    r'[<>:"/\\|?*\x00-\x1f]|[. ]$|^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(\.|$)',
    re.IGNORECASE,
)


def test_database_folder_name(name: str | None) -> bool:
    """Return whether a database name is safe as a destination folder."""
    return name is not None and bool(name) and _FOLDER_INVALID.search(name) is None


def column_key(schema: str, table: str, column: str) -> str:
    def quote(value: str) -> str:
        return "[" + value.replace("]", "]]") + "]"

    return f"{quote(schema)}.{quote(table)}.{quote(column)}"


def get_diagnostic_context(
    connection: Any,
    database_name_comparer: Any,
) -> DiagnosticContext:
    """Read collation, default schema, and column types for diagnostics."""
    context = DiagnosticContext(database_name_comparer=database_name_comparer)
    command = connection.CreateCommand()
    try:
        command.CommandTimeout = 15
        command.CommandText = (
            "SELECT CONVERT(nvarchar(128), DATABASEPROPERTYEX(DB_NAME(), 'Collation')), "
            "SCHEMA_NAME(), CAST((SELECT compatibility_level FROM sys.databases "
            "WHERE database_id = DB_ID()) AS int);\n"
            "SELECT s.name, t.name, c.name, TYPE_NAME(c.system_type_id), c.precision, c.scale\n"
            "FROM sys.tables AS t\n"
            "JOIN sys.schemas AS s ON s.schema_id = t.schema_id\n"
            "JOIN sys.columns AS c ON c.object_id = t.object_id\n"
            "WHERE t.is_ms_shipped = 0 AND t.is_external = 0;\n"
            "SELECT name, type_desc FROM sys.filegroups "
            "ORDER BY name COLLATE Latin1_General_100_BIN2;\n"
        )
        reader = command.ExecuteReader()
        try:
            if reader.Read():
                if not reader.IsDBNull(0):
                    context.collation = reader.GetString(0)
                    from System import StringComparer

                    case_sensitive = any(
                        token in context.collation.upper() for token in ("_CS", "_BIN")
                    )
                    context.identifier_comparer = (
                        StringComparer.Ordinal
                        if case_sensitive
                        else StringComparer.OrdinalIgnoreCase
                    )
                context.missing_default_schema = reader.IsDBNull(1)
                if not reader.IsDBNull(2):
                    context.compatibility_level = reader.GetInt32(2)
            reader.NextResult()
            while reader.Read():
                if reader.IsDBNull(3):
                    continue
                sql_type = reader.GetString(3)
                if sql_type in ("decimal", "numeric"):
                    sql_type = f"decimal({reader.GetByte(4)},{reader.GetByte(5)})"
                key = column_key(reader.GetString(0), reader.GetString(1), reader.GetString(2))
                context.column_types[key] = sql_type
            if reader.NextResult():
                while reader.Read():
                    if not reader.IsDBNull(0) and not reader.IsDBNull(1):
                        context.filegroups.append((reader.GetString(0), reader.GetString(1)))
        finally:
            reader.Dispose()
    except Exception:
        context.column_types.clear()
        context.notice = "JOIN type diagnostics unavailable: could not read source column metadata."
    finally:
        command.Dispose()
    return context


def security_policy_supported(database: Any) -> bool:
    """Check whether SMO supports security policies for this database."""
    runtime = dotnet.ensure_loaded()
    from Microsoft.SqlServer.Management.Smo import SecurityPolicy, SmoUtility

    policy_type = runtime.clr.GetClrType(SecurityPolicy)
    return bool(
        SmoUtility.IsSupportedObject(
            policy_type,
            database.ServerVersion,
            database.DatabaseEngineType,
            database.DatabaseEngineEdition,
        ),
    )


def _compare_database_names(comparer: Any, left: str, right: str) -> int:
    if comparer is not None:
        return int(comparer.Compare(left, right))
    from System import StringComparer

    return int(StringComparer.OrdinalIgnoreCase.Compare(left, right))


def get_source_order(
    database: Any,
    objects: Sequence[SourceObject],
    groups: Mapping[str, Sequence[str]],
    missing_default_schema: bool,
) -> list[SourceObject]:
    """Get SMO's dependency order for the selected schema objects."""
    urn_values: list[str] = []
    if missing_default_schema:
        from Microsoft.SqlServer.Management.Sdk.Sfc import Urn
        from Microsoft.SqlServer.Management.Smo import ProgressReportEventHandler, Scripter
        from System import Array

        scripter = Scripter(database.Parent)
        scripter.Options.ScriptSchema = True
        scripter.Options.ScriptData = False
        scripter.Options.WithDependencies = False

        def on_progress(_sender: Any, event_args: Any) -> None:
            urn_values.append(event_args.Current.Value)

        handler = ProgressReportEventHandler(on_progress)
        scripter.add_ScriptingProgress(handler)
        try:
            urns = Array[Urn]([obj.urn for obj in objects])
            list(scripter.EnumScriptWithList(urns))
        finally:
            scripter.remove_ScriptingProgress(handler)
    else:
        from Microsoft.SqlServer.Management.Smo import Transfer

        transfer = Transfer(database)
        transfer.CopyAllObjects = False
        transfer.CopySchema = True
        transfer.CopyData = False
        transfer.Options.WithDependencies = False
        for group in groups.values():
            for collection in group:
                prop = (
                    "CopyAllDatabaseTriggers"
                    if collection == "Triggers"
                    else f"CopyAll{collection}"
                )
                setattr(transfer, prop, True)
        urn_values.extend(str(urn.Value) for urn in transfer.EnumObjects(True))

    by_urn: dict[str, SourceObject] = {obj.urn.Value: obj for obj in objects}
    ordered: list[SourceObject] = []
    for urn in urn_values:
        if urn in by_urn:
            ordered.append(by_urn.pop(urn))
    if by_urn:
        raise MssqlDumpError(
            "SMO did not return a dependency order for all selected schema objects.",
        )
    return ordered


def get_database_trigger_order(connection: Any) -> dict[str, list[tuple[str, str]]]:
    """Read First/Last DDL trigger event order from the source database."""
    command = connection.CreateCommand()
    try:
        command.CommandText = (
            "SELECT t.name, e.type_desc, e.is_first\n"
            "FROM sys.triggers AS t\n"
            "JOIN sys.trigger_events AS e ON e.object_id = t.object_id\n"
            "WHERE t.parent_class = 0 AND (e.is_first = 1 OR e.is_last = 1)\n"
            "ORDER BY t.name COLLATE Latin1_General_100_BIN2, "
            "e.type_desc COLLATE Latin1_General_100_BIN2;\n"
        )
        reader = command.ExecuteReader()
        result: dict[str, list[tuple[str, str]]] = {}
        try:
            while reader.Read():
                name = reader.GetString(0)
                event = reader.GetString(1)
                order = "First" if reader.GetBoolean(2) else "Last"
                result.setdefault(name, []).append((event, order))
        finally:
            reader.Dispose()
        return result
    finally:
        command.Dispose()


def get_qualified_references(connection: Any) -> list[str]:
    """List database-qualified references recorded by SQL Server."""
    command = connection.CreateCommand()
    try:
        command.CommandText = (
            "SELECT QUOTENAME(OBJECT_SCHEMA_NAME(referencing_id)) + '.' + "
            "QUOTENAME(OBJECT_NAME(referencing_id)) AS source_name,\n"
            "       CONCAT(QUOTENAME(referenced_server_name) + '.', "
            "QUOTENAME(referenced_database_name) + '.',\n"
            "              QUOTENAME(referenced_schema_name) + '.', "
            "QUOTENAME(referenced_entity_name)) AS target_name\n"
            "FROM sys.sql_expression_dependencies\n"
            "WHERE referenced_server_name IS NOT NULL OR referenced_database_name IS NOT NULL\n"
            "UNION\n"
            "SELECT QUOTENAME(SCHEMA_NAME(schema_id)) + '.' + QUOTENAME(name), base_object_name\n"
            "FROM sys.synonyms\n"
            "WHERE PARSENAME(base_object_name, 4) IS NOT NULL\n"
            "   OR (PARSENAME(base_object_name, 3) IS NOT NULL AND "
            "COALESCE(DB_ID(PARSENAME(base_object_name, 3)), -1) <> DB_ID())\n"
            "ORDER BY source_name, target_name;\n"
        )
        reader = command.ExecuteReader()
        try:
            result: list[str] = []
            while reader.Read():
                result.append(f"{reader.GetValue(0)} -> {reader.GetValue(1)}")
            return result
        finally:
            reader.Dispose()
    finally:
        command.Dispose()


def assert_role_permission_projection(connection: Any) -> None:
    """Reject role permissions that cannot be projected as dbo."""
    command = connection.CreateCommand()
    try:
        command.CommandText = (
            "SELECT TOP (1) 1\n"
            "FROM sys.database_permissions AS p\n"
            "JOIN sys.database_principals AS r ON r.principal_id = p.grantee_principal_id "
            "AND r.type = 'R'\n"
            "JOIN sys.database_permissions AS q ON q.class = p.class AND "
            "q.major_id = p.major_id\n"
            "    AND q.grantee_principal_id = p.grantee_principal_id AND q.type = p.type\n"
            "    AND q.grantor_principal_id <> p.grantor_principal_id\n"
            "    AND (q.minor_id = p.minor_id OR q.minor_id = 0 OR p.minor_id = 0);\n"
        )
        if command.ExecuteScalar():
            raise MssqlDumpError(
                "Conflicting role permissions from different grantors cannot be issued together "
                "as dbo. Use -Security None for a package without permissions.",
            )
    finally:
        command.Dispose()


def get_builtin_user_with_permission(connection: Any) -> list[str]:
    """List built-in database users that have permissions."""
    command = connection.CreateCommand()
    try:
        command.CommandText = (
            "SELECT DISTINCT u.name\n"
            "FROM sys.database_permissions AS p\n"
            "JOIN sys.database_principals AS u ON u.principal_id = p.major_id\n"
            "WHERE p.class = 4 AND u.principal_id BETWEEN 1 AND 4\n"
            "ORDER BY u.name;\n"
        )
        reader = command.ExecuteReader()
        try:
            names: list[str] = []
            while reader.Read():
                names.append(reader.GetString(0))
            return names
        finally:
            reader.Dispose()
    finally:
        command.Dispose()


def get_database_permission_script(
    database: Any,
    parser: Any,
    principals: set[str] | None,
    role_projection: bool,
) -> list[str]:
    """Script database-level permissions, projecting role grants as dbo when requested."""
    from mssqldump.install import convert_to_mssql_identifier

    statements: list[str] = []
    for permission in database.EnumDatabasePermissions():
        if principals is not None and permission.Grantee not in principals:
            continue
        if not role_projection and permission.Grantor and permission.Grantor != "dbo":
            raise MssqlDumpError(
                "Delegated database permissions require explicit grant ordering. Use "
                "-Security None for a package without permissions.",
            )
        identity = convert_to_mssql_identifier(permission.Grantee, parser)
        actions = permission.PermissionType.ToString()
        state = permission.PermissionState.ToString()
        if state == "Grant":
            line = f"GRANT {actions} TO {identity}"
        elif state == "GrantWithGrant":
            line = f"GRANT {actions} TO {identity} WITH GRANT OPTION"
        elif state == "Deny":
            line = f"DENY {actions} TO {identity}"
        elif state == "Revoke":
            line = f"REVOKE {actions} FROM {identity}"
        else:  # pragma: no cover
            line = ""
        if role_projection:
            line += " AS dbo"
        elif permission.Grantor:
            grantor = convert_to_mssql_identifier(permission.Grantor, parser)
            line += f" AS {grantor}"
        statements.append(f"{line};")
    statements.sort()
    return statements


def assert_empty_output_directory(path: str | os.PathLike[str]) -> None:
    """Refuse unsafe, symlinked, root, or non-empty output directories."""
    full_path = os.path.abspath(os.fspath(path))
    if os.path.dirname(full_path) == full_path:
        raise MssqlDumpError("Choose an output directory, not the root of a drive.")
    entry = Path(full_path)
    chain: list[Path] = [entry]
    parent = entry.parent
    while parent != entry:
        chain.append(parent)
        if parent.parent == parent:
            break
        entry = parent
        parent = entry.parent
    for item in chain:
        if not os.path.lexists(item):
            continue
        try:
            stat_result = os.lstat(item)
        except OSError as exc:
            raise MssqlDumpError("Unsafe output directory.") from exc
        is_reparse = item.is_symlink() or bool(
            getattr(stat_result, "st_file_attributes", 0) & 0x400,
        )
        if not item.is_dir() or is_reparse:
            raise MssqlDumpError("Unsafe output directory.")
    if os.path.exists(full_path) and os.listdir(full_path):
        raise MssqlDumpError(
            f"Output folder is not empty: {path}. Choose an empty folder.",
        )
