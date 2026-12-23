"""Export SQL Server schemas into SQL files and an Install.sql package."""

from __future__ import annotations

import functools
import os
import re
import warnings
from dataclasses import dataclass
from typing import Any

from mssqldump import dotnet
from mssqldump.common import (
    assert_empty_output_directory,
    assert_role_permission_projection,
    get_builtin_user_with_permission,
    get_database_permission_script,
    get_database_trigger_order,
    get_diagnostic_context,
    get_export_databases,
    get_qualified_references,
    get_source_order,
    open_schema_connection,
    security_policy_supported,
    test_database_folder_name,
)
from mssqldump.errors import MssqlDumpError
from mssqldump.install import (
    convert_to_mssql_file_label,
    convert_to_mssql_identifier,
    convert_to_mssql_scoped_permission,
    get_unqualified_module_names,
    read_install_sql,
    scriptdom,
    write_mssql_install,
)
from mssqldump.models import DirectResult, ExportResult, InstallResult, SourceObject


@dataclass(frozen=True)
class ExportSettings:
    """Connection and export options shared by one and batch exports."""

    server: str | None = None
    username: str | None = None
    password: str | None = None
    local_windows_auth: bool = False
    windows_domain_auth: bool = False
    windows_domain: str | None = None
    module_path: str | os.PathLike[str] | None = None
    trust_server_certificate: bool = False
    security: str = "Roles"
    direct_compatibility: bool = False


def _ordinal_compare(left: str | None, right: str | None) -> int:
    if left is None:
        return 0 if right is None else -1
    if right is None:
        return 1
    return 0 if left == right else (-1 if left < right else 1)


def _compare_objects(left: Any, right: Any) -> int:
    if hasattr(left, "Schema"):
        left_schema = str(left.Schema) if getattr(left, "Schema", None) is not None else None
        right_schema = str(right.Schema) if getattr(right, "Schema", None) is not None else None
        schema_order = _ordinal_compare(left_schema, right_schema)
        if schema_order:
            return schema_order
    return _ordinal_compare(str(left.Name), str(right.Name))


def _compare_database_names_ignore_case(left: Any, right: Any) -> int:
    from System import StringComparer

    return int(StringComparer.OrdinalIgnoreCase.Compare(left.name, right.name))


def _add_module_schema(sql: str, schema: str, object_name: str, parser: Any) -> str:
    if not schema or not schema.strip():
        return sql
    tree, errors = read_install_sql(sql, parser)
    if errors:
        warnings.warn(
            f"Static SQL parser could not analyze {schema}.{object_name} "
            f"(line {errors[0].Line}). The original definition is kept; see "
            "Install.warnings.txt.",
            UserWarning,
            stacklevel=3,
        )
        return sql
    prefix = convert_to_mssql_identifier(schema, parser) + "."
    names = sorted(
        get_unqualified_module_names(tree),
        key=lambda token: token.StartOffset,
        reverse=True,
    )
    for name in names:
        offset = name.StartOffset
        sql = sql[:offset] + prefix + sql[offset:]
    return sql


def _smo_permission_statements(
    obj: Any,
    options: Any,
    parser: Any,
    principals: set[str] | None,
) -> list[str]:
    statements: list[str] = []
    for statement in obj.Script(options):
        text = str(statement)
        if re.match(r"^\s*(?:GRANT|DENY|REVOKE)\b", text, re.IGNORECASE):
            converted = convert_to_mssql_scoped_permission(text, parser, principals)
            if converted is not None:
                statements.append(converted)
    return statements


def _enum_name(value: Any) -> str:
    return value.ToString() if value is not None else ""


def _export_database(
    settings: ExportSettings,
    database: str,
    output_directory: str | os.PathLike[str] | None,
) -> ExportResult | DirectResult:
    if not output_directory:
        if not test_database_folder_name(database):
            raise MssqlDumpError("Unsafe database folder name. Specify -OutputDirectory.")
        output_directory = os.path.join(".", "mssqldump", database)

    destination = os.path.abspath(os.fspath(output_directory))
    assert_empty_output_directory(destination)
    session = open_schema_connection(
        database=database,
        application_name="DDL schema export",
        server=settings.server,
        username=settings.username,
        password=settings.password,
        local_windows_auth=settings.local_windows_auth,
        windows_domain_auth=settings.windows_domain_auth,
        windows_domain=settings.windows_domain,
        module_path=settings.module_path,
        trust_server_certificate=settings.trust_server_certificate,
    )
    connection = session.connection
    database_obj = session.database
    stage: str | None = None
    try:
        sd = scriptdom()
        runtime = dotnet.ensure_loaded()
        parser = sd.TSql160Parser(True)
        from Microsoft.SqlServer.Management.Smo import (
            ScriptingOptions,
            StoredProcedure,
            Table,
            UserDefinedFunction,
            View,
        )
        from System import Array, String

        server_obj = database_obj.Parent
        for object_type in (Table, StoredProcedure, View):
            fields = list(server_obj.GetDefaultInitFields(object_type))
            if "IsSystemObject" not in fields:
                fields.append("IsSystemObject")
                server_obj.SetDefaultInitFields(object_type, Array[String](fields))

        groups: dict[str, list[str]] = {
            "table": ["Tables"],
            "sp": ["StoredProcedures"],
            "view": ["Views"],
            "type": ["UserDefinedDataTypes", "UserDefinedTableTypes", "UserDefinedTypes"],
            "seq": ["Sequences"],
            "udf": ["UserDefinedFunctions"],
            "synonym": ["Synonyms"],
            "schema": ["Schemas"],
            "trigger": ["Triggers"],
            "xmlschema": ["XmlSchemaCollections"],
            "rule": ["Rules"],
            "default": ["Defaults"],
            "partition": ["PartitionFunctions", "PartitionSchemes"],
            "fulltext": ["FullTextCatalogs", "FullTextStopLists", "SearchPropertyLists"],
        }
        if security_policy_supported(database_obj):
            groups["securitypolicy"] = ["SecurityPolicies"]

        security = settings.security
        role_projection = security == "Roles"
        principals: set[str] = set()
        if role_projection:
            assert_role_permission_projection(connection)
        if security != "None":
            groups["role"] = ["Roles"]
            for role in database_obj.Roles:
                principals.add(str(role.Name))
        if security == "Full":
            groups["user"] = ["Users"]
            for user in database_obj.Users:
                principals.add(str(user.Name))

        prefetch_types = {
            "Tables": Table,
            "StoredProcedures": StoredProcedure,
            "Views": View,
            "UserDefinedFunctions": UserDefinedFunction,
        }
        counts: dict[str, int] = {}
        objects: list[SourceObject] = []
        enabled_ddl_triggers: list[str] = []
        built_in_schemas = [
            "dbo",
            "guest",
            "sys",
            "INFORMATION_SCHEMA",
            "db_owner",
            "db_accessadmin",
            "db_securityadmin",
            "db_ddladmin",
            "db_backupoperator",
            "db_datareader",
            "db_datawriter",
            "db_denydatareader",
            "db_denydatawriter",
        ]
        built_in_schema_permissions: list[str] = []
        permission_scope: set[str] | None = principals if role_projection else None
        reserved_paths: set[str] = set()
        compare_objects_key = functools.cmp_to_key(_compare_objects)

        for folder, collections in groups.items():
            counts[folder] = 0
            for collection in collections:
                if not hasattr(database_obj, collection):
                    raise MssqlDumpError(f"Missing SMO collection {collection}")
                ddl_order: dict[str, list[tuple[str, str]]] | None = None
                if collection == "Triggers" and database_obj.Triggers.Count:
                    ddl_order = get_database_trigger_order(connection)
                options = ScriptingOptions()
                options.ScriptSchema = True
                options.ScriptData = False
                options.IncludeHeaders = False
                options.IncludeDatabaseContext = False
                options.ScriptDrops = False
                options.WithDependencies = False
                options.SchemaQualify = True
                options.SchemaQualifyForeignKeysReferences = True
                options.Permissions = security != "None"
                options.ExtendedProperties = True
                options.IncludeIfNotExists = False
                options.Bindings = True
                options.IncludeDatabaseRoleMemberships = security != "None"
                if folder in {"table", "view"}:
                    options.DriAll = True
                    options.Indexes = True
                    options.Triggers = True
                    options.FullTextIndexes = True
                    options.XmlIndexes = True
                    options.SpatialIndexes = True
                    options.ScriptDataCompression = True
                prefetch_type = prefetch_types.get(collection)
                if prefetch_type is not None:
                    database_obj.PrefetchObjects(runtime.clr.GetClrType(prefetch_type), options)
                collection_objects = [
                    obj for obj in getattr(database_obj, collection) if obj is not None
                ]
                collection_objects.sort(key=compare_objects_key)
                for obj in collection_objects:
                    if folder == "schema" and str(obj.Name) in built_in_schemas:
                        if options.Permissions:
                            built_in_schema_permissions.extend(
                                _smo_permission_statements(obj, options, parser, permission_scope),
                            )
                        continue
                    if hasattr(obj, "IsSystemObject") and bool(obj.IsSystemObject):
                        continue
                    if folder == "role" and (bool(obj.IsFixedRole) or str(obj.Name) == "public"):
                        continue
                    if folder == "user" and str(obj.Name) in {
                        "dbo",
                        "guest",
                        "sys",
                        "INFORMATION_SCHEMA",
                    }:
                        continue
                    if folder == "user" and _enum_name(obj.AuthenticationType) == "Database":
                        raise MssqlDumpError(
                            "Contained SQL users require separate credential provisioning. Use "
                            "-Security Roles or None for a package without contained credentials.",
                        )
                    label = str(obj.Name)
                    if hasattr(obj, "Schema") and obj.Schema:
                        label = f"{obj.Schema}.{obj.Name}"
                    label = convert_to_mssql_file_label(label)
                    invalid_chars = '<>:"/\\|?*'
                    if (
                        any(character in label for character in invalid_chars)
                        or any(ord(character) < 32 for character in label)
                        or label.endswith(".")
                    ):
                        raise MssqlDumpError(
                            "Object name cannot be represented safely as a Windows filename "
                            f"({folder}).",
                        )
                    statements = [
                        str(part)
                        for part in obj.Script(options)
                        if part is not None and str(part).strip()
                    ]
                    if security != "None":
                        scoped: list[str] = []
                        for statement in statements:
                            converted = convert_to_mssql_scoped_permission(
                                statement,
                                parser,
                                permission_scope,
                            )
                            if converted is not None:
                                scoped.append(converted)
                        statements = scoped
                    if not statements:
                        raise MssqlDumpError(f"An object in {folder} has no readable definition.")
                    if collection == "Triggers":
                        identifier = convert_to_mssql_identifier(str(obj.Name), parser)
                        if obj.IsEnabled:
                            statements = [
                                statement
                                for statement in statements
                                if re.match(r"^\s*ENABLE\s+TRIGGER\b", statement, re.IGNORECASE)
                                is None
                            ]
                            statements.append(f"DISABLE TRIGGER {identifier} ON DATABASE;")
                            enabled_ddl_triggers.append(identifier)
                        if ddl_order is not None and str(obj.Name) in ddl_order:
                            escaped_name = identifier.replace("'", "''")
                            for event, order in ddl_order[str(obj.Name)]:
                                statements.append(
                                    f"EXEC sys.sp_settriggerorder @triggername=N'{escaped_name}', "
                                    f"@order=N'{order}', @stmttype=N'{event}', @namespace=N'DATABASE';",
                                )
                    stem = f"{label}.{obj.GetType().Name}"
                    filename = f"{folder}/{stem}.sql"
                    suffix = 2
                    while filename.casefold() in reserved_paths:
                        filename = f"{folder}/{stem}~{suffix}.sql"
                        suffix += 1
                    reserved_paths.add(filename.casefold())
                    parts: list[str] = []
                    for part in statements:
                        trimmed = str(part).rstrip()
                        parts.append(trimmed)
                        if re.search(r"(?im)^\s*GO\s*\Z", trimmed) is None:
                            parts.append("GO")
                    ddl = "\n".join(parts) + "\n"
                    if folder in {"sp", "view", "udf", "table"} and hasattr(obj, "Schema"):
                        ddl = _add_module_schema(ddl, str(obj.Schema or ""), str(obj.Name), parser)
                    schema_value = (
                        str(obj.Schema) if hasattr(obj, "Schema") and obj.Schema is not None else ""
                    )
                    objects.append(
                        SourceObject(
                            path=filename,
                            folder=folder,
                            schema=schema_value,
                            sql=ddl,
                            urn=obj.Urn,
                            rank=0,
                        ),
                    )
                    counts[folder] += 1

        if not objects or (
            not settings.direct_compatibility
            and counts.get("table", 0) + counts.get("sp", 0) + counts.get("view", 0) == 0
        ):
            raise MssqlDumpError("Empty export; existing dump not replaced.")
        if not counts.get("fulltext"):
            counts.pop("fulltext", None)
        if not counts.get("securitypolicy"):
            counts.pop("securitypolicy", None)

        diagnostic_context = get_diagnostic_context(connection, server_obj.GetStringComparer())
        ordered_objects = get_source_order(
            database_obj,
            objects,
            groups,
            diagnostic_context.missing_default_schema,
        )
        for index, obj in enumerate(ordered_objects):
            obj.rank = index

        report_name = (
            "Install.dependencies.txt" if settings.direct_compatibility else "Install.warnings.txt"
        )
        qualified_references = (
            get_qualified_references(connection) if settings.direct_compatibility else []
        )
        database_permissions: list[str] = []
        if security != "None":
            user_options = ScriptingOptions()
            user_options.Permissions = True
            database_permissions.extend(
                get_database_permission_script(database_obj, parser, principals, role_projection),
            )
            database_permissions.extend(built_in_schema_permissions)
            for name in get_builtin_user_with_permission(connection):
                database_permissions.extend(
                    _smo_permission_statements(
                        database_obj.Users[name],
                        user_options,
                        parser,
                        permission_scope,
                    ),
                )
        enabled_ddl_triggers.sort()
        os.makedirs(destination, exist_ok=True)
        assert_empty_output_directory(destination)
        stage = destination
        install_result: InstallResult = write_mssql_install(
            dump_path=destination,
            source_database=str(database_obj.Name),
            source_objects=ordered_objects,
            report_name=report_name,
            qualified_references=qualified_references,
            enabled_ddl_triggers=enabled_ddl_triggers,
            database_permissions=database_permissions,
            diagnostic_context=diagnostic_context,
        )
        if settings.direct_compatibility:
            return DirectResult(
                install=install_result.install_path,
                dependencies=install_result.warnings_report,
                batches=install_result.batch_count,
                cross_database_references=len(qualified_references),
            )
        return ExportResult(
            path=stage,
            counts=counts,
            install=install_result.install_path,
            warnings_report=install_result.warnings_report,
            planned_steps=install_result.planned,
            warned_steps=install_result.warning_count,
        )
    except Exception:
        if stage and os.path.exists(stage):
            warnings.warn(
                "Export did not finish. Partial files are in the output folder (not a completed "
                f"export): {stage}",
                UserWarning,
                stacklevel=2,
            )
        raise
    finally:
        session.close()


def export_database(
    settings: ExportSettings,
    database: str,
    output_directory: str | os.PathLike[str] | None = None,
) -> ExportResult | DirectResult:
    """Export one SQL Server database."""
    return _export_database(settings, database, output_directory)


def export_batch(
    settings: ExportSettings,
    names: list[str] | None,
    all_databases: bool,
    output_directory: str | os.PathLike[str] | None,
) -> list[ExportResult | DirectResult]:
    """Export several databases into one folder per canonical database name."""
    catalog = open_schema_connection(
        database="master",
        application_name="DDL export catalog",
        server=settings.server,
        username=settings.username,
        password=settings.password,
        local_windows_auth=settings.local_windows_auth,
        windows_domain_auth=settings.windows_domain_auth,
        windows_domain=settings.windows_domain,
        module_path=settings.module_path,
        trust_server_certificate=settings.trust_server_certificate,
        catalog_only=True,
    )
    try:
        entries = get_export_databases(catalog.connection, names, all_databases)
    finally:
        catalog.close()
    if not entries:
        raise MssqlDumpError("No visible user databases to export.")

    parent = os.fspath(output_directory) if output_directory else os.path.join(".", "mssqldump")
    seen_paths: set[str] = set()
    collisions: set[str] = set()
    for entry in entries:
        if entry.id and entry.name.casefold() in seen_paths:
            collisions.add(entry.name.casefold())
        elif entry.id:
            seen_paths.add(entry.name.casefold())
    entries.sort(key=functools.cmp_to_key(_compare_database_names_ignore_case))

    failed = 0
    results: list[ExportResult | DirectResult] = []
    for entry in entries:
        try:
            if entry.problem:
                raise MssqlDumpError(entry.problem)
            if not test_database_folder_name(entry.name) or entry.name.casefold() in collisions:
                raise MssqlDumpError("No unique, safe destination using the database name.")
            result = _export_database(
                settings,
                entry.name,
                os.path.join(parent, entry.name),
            )
            results.append(result)
        except Exception as exc:
            failed += 1
            warnings.warn(f"Database {entry.name}: {exc}", UserWarning, stacklevel=2)
    if failed:
        raise MssqlDumpError(f"Export failed for {failed} of {len(entries)} databases.")
    return results
