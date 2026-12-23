"""Command-line interface for the Python mssqldump implementation."""

from __future__ import annotations

import argparse
import sys
import warnings
from typing import TYPE_CHECKING, Any

from mssqldump import __version__
from mssqldump.errors import MssqlDumpError
from mssqldump.exporter import ExportSettings, export_batch, export_database
from mssqldump.models import DirectResult, ExportResult
from mssqldump.profiles import encrypt_password, new_profile_wizard, profile_path, resolve_profile
from mssqldump.validator import validate_package

if TYPE_CHECKING:
    from collections.abc import Sequence


def _security_value(value: str) -> str:
    for candidate in ("Roles", "Full", "None"):
        if value.lower() == candidate.lower():
            return candidate
    raise argparse.ArgumentTypeError("expected Roles, Full, or None")


def _add_connection_arguments(parser: argparse.ArgumentParser) -> None:
    parser.add_argument("-Server", "--server", dest="server")
    parser.add_argument(
        "-LocalWindowsAuth", "--local-windows-auth", action="store_true", dest="local_windows_auth"
    )
    parser.add_argument(
        "-WindowsDomainAuth",
        "--windows-domain-auth",
        action="store_true",
        dest="windows_domain_auth",
    )
    parser.add_argument("-Domain", "--domain", dest="windows_domain")
    parser.add_argument("-Profile", "-ConnectionProfile", "--profile", dest="profile")
    parser.add_argument("-ModulePath", "--module-path", dest="module_path")
    parser.add_argument(
        "-TrustServerCertificate",
        "--trust-server-certificate",
        action="store_true",
        dest="trust_server_certificate",
    )
    parser.add_argument(
        "-Security",
        "--security",
        type=_security_value,
        default="Roles",
        dest="security",
    )
    parser.add_argument("--username", dest="username")
    parser.add_argument("--password", dest="password")
    parser.add_argument(
        "-Database",
        "--database",
        action="append",
        default=[],
        dest="database",
        metavar="NAME[,NAME...]",
    )


def _build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="mssqldump",
        description="Exports a SQL Server schema and builds Install.sql packages.",
    )
    parser.add_argument("--version", action="version", version=__version__)
    subparsers = parser.add_subparsers(dest="command", metavar="command")

    export = subparsers.add_parser(
        "export",
        help="export schema files, Install.sql, and Install.warnings.txt",
        description="Export one or more SQL Server schemas without data rows.",
    )
    _add_connection_arguments(export)
    export.add_argument(
        "-AllDatabases",
        "--all-databases",
        action="store_true",
        dest="all_databases",
    )
    export.add_argument("-OutputDirectory", "--output-directory", dest="output_directory")
    export.add_argument(
        "-DirectCompatibility",
        "--direct-compatibility",
        action="store_true",
        dest="direct_compatibility",
        help=argparse.SUPPRESS,
    )

    direct = subparsers.add_parser(
        "install-from-database",
        help="build Install.sql from one live database (direct compatibility package)",
        description=(
            "Write an installer package from one database and record database-qualified "
            "references in Install.dependencies.txt."
        ),
    )
    _add_connection_arguments(direct)
    direct.add_argument("-OutputDirectory", "--output-directory", dest="output_directory")

    wizard = subparsers.add_parser(
        "new-profile",
        help="verify a connection and save a named profile",
        description="Interactively verify connection settings and save a named profile.",
    )
    wizard.add_argument("-ModulePath", "--module-path", dest="module_path")
    wizard.add_argument(
        "-TrustServerCertificate",
        "--trust-server-certificate",
        action="store_true",
        dest="trust_server_certificate",
    )
    wizard.add_argument("-WhatIf", "--what-if", action="store_true", dest="what_if")

    encrypt = subparsers.add_parser(
        "encrypt-password",
        help="encrypt a password for credentials.json and print hex",
        description="Encrypt a password using the local credentials.json obfuscation key.",
    )
    encrypt.add_argument("password", nargs="?", help="password; prompt when omitted")

    validate = subparsers.add_parser(
        "validate-package",
        help="validate a schema package without installing it",
        description=(
            "Check Install.sql includes, database.settings, and ScriptDom parsing. "
            "Does not connect to SQL Server or apply database settings."
        ),
    )
    validate.add_argument("path", help="package directory containing Install.sql")
    validate.add_argument("-ModulePath", "--module-path", dest="module_path")

    return parser


def _split_databases(raw: Sequence[str]) -> list[str]:
    names: list[str] = []
    for item in raw:
        names.extend(part for part in item.split(","))
    return names


def _resolve_settings(
    args: argparse.Namespace,
    selected_database: str | None,
) -> tuple[ExportSettings, str | None]:
    profile = getattr(args, "profile", None)
    server = getattr(args, "server", None)
    local_windows = bool(getattr(args, "local_windows_auth", False))
    windows_domain_auth = bool(getattr(args, "windows_domain_auth", False))
    windows_domain = getattr(args, "windows_domain", None)
    direct = bool(getattr(args, "direct_compatibility", False))
    if windows_domain is not None and not windows_domain_auth:
        raise MssqlDumpError("Specify -Domain only with -WindowsDomainAuth.")
    if profile:
        if server or local_windows:
            raise MssqlDumpError("Specify either -Profile or -Server/-LocalWindowsAuth.")
        if (
            getattr(args, "username", None) is not None
            or getattr(args, "password", None) is not None
        ):
            raise MssqlDumpError(
                "Specify credentials in the profile or on the command line, not both.",
            )
        resolved = resolve_profile(profile_path(), profile, selected_database)
        domain_auth = resolved.windows_domain_auth
        domain_name = resolved.windows_domain or None
        if windows_domain_auth:
            if resolved.local_windows_auth:
                raise MssqlDumpError(
                    "Profiles using local Windows shared memory cannot use -WindowsDomainAuth.",
                )
            if not resolved.legacy_profile or resolved.windows_domain_auth:
                raise MssqlDumpError(
                    "Profile settings cannot be replaced by -WindowsDomainAuth. "
                    "Edit the profile or use a legacy SQL profile.",
                )
            if resolved.username is None or resolved.password is None:
                raise MssqlDumpError(
                    "The selected profile does not contain credentials for -WindowsDomainAuth.",
                )
            domain_auth = True
            domain_name = windows_domain
        return (
            ExportSettings(
                server=resolved.server,
                username=resolved.username,
                password=resolved.password,
                local_windows_auth=resolved.local_windows_auth,
                windows_domain_auth=domain_auth,
                windows_domain=domain_name,
                module_path=args.module_path,
                trust_server_certificate=args.trust_server_certificate,
                security=args.security,
                direct_compatibility=direct,
            ),
            resolved.database,
        )
    if local_windows and windows_domain_auth:
        raise MssqlDumpError("Specify either -LocalWindowsAuth or -WindowsDomainAuth.")
    if local_windows:
        if server:
            raise MssqlDumpError("Specify either -Server or -LocalWindowsAuth.")
    elif not server:
        raise MssqlDumpError("Specify -Server or -LocalWindowsAuth.")
    username = getattr(args, "username", None)
    password = getattr(args, "password", None)
    if password is not None and username is None:
        raise MssqlDumpError("Specify --username with --password.")
    if windows_domain_auth and username is None:
        raise MssqlDumpError("Specify --username with -WindowsDomainAuth.")
    if username is not None and password is None:
        import getpass

        prompt = "Windows password: " if windows_domain_auth else "SQL password: "
        password = getpass.getpass(prompt)
    return (
        ExportSettings(
            server=server,
            username=username,
            password=password,
            local_windows_auth=local_windows,
            windows_domain_auth=windows_domain_auth,
            windows_domain=windows_domain,
            module_path=args.module_path,
            trust_server_certificate=args.trust_server_certificate,
            security=args.security,
            direct_compatibility=direct,
        ),
        selected_database,
    )


def _print_result(result: ExportResult | DirectResult) -> None:
    if isinstance(result, DirectResult):
        print(f"Install: {result.install}")
        print(f"Dependencies: {result.dependencies}")
        print(f"Batches: {result.batches}")
        print(f"CrossDatabaseReferences: {result.cross_database_references}")
        return
    counts = ", ".join(f"{key}={value}" for key, value in result.counts.items())
    print(f"Path: {result.path}")
    print(f"Counts: {counts}")
    print(f"Install: {result.install}")
    print(f"WarningsReport: {result.warnings_report}")
    print(f"PlannedSteps: {result.planned_steps}")
    print(f"WarnedSteps: {result.warned_steps}")


def _run_export(args: argparse.Namespace) -> int:
    databases = _split_databases(args.database or [])
    if args.all_databases and databases:
        raise MssqlDumpError("Specify either -Database or -AllDatabases.")
    batch_mode = bool(args.all_databases) or len(databases) > 1
    selected_database = "master" if batch_mode else (databases[0] if databases else None)
    if not selected_database and not args.profile:
        raise MssqlDumpError("Specify -Database or -AllDatabases.")
    settings, resolved_database = _resolve_settings(args, selected_database)
    if batch_mode:
        results = export_batch(
            settings,
            databases,
            bool(args.all_databases),
            args.output_directory,
        )
        for result in results:
            _print_result(result)
    else:
        if resolved_database is None:
            raise MssqlDumpError("Specify -Database or -AllDatabases.")
        result = export_database(settings, resolved_database, args.output_directory)
        _print_result(result)
    return 0


def _run_validate_package(args: argparse.Namespace) -> int:
    result = validate_package(args.path, module_path=args.module_path)
    if result.errors:
        for error in result.errors:
            print(error, file=sys.stderr)
        return 1
    print(f"Valid package: {result.path} (files={result.files}, includes={result.includes})")
    return 0


def _run_encrypt_password(args: argparse.Namespace) -> int:
    password = args.password
    if password is None:
        import getpass

        password = getpass.getpass("Password: ")
    print(encrypt_password(password))
    return 0


def _run_install_from_database(args: argparse.Namespace) -> int:
    if not args.output_directory:
        raise MssqlDumpError("Specify -OutputDirectory for the install package.")
    databases = _split_databases(args.database or [])
    if len(databases) > 1:
        raise MssqlDumpError("Specify one database.")
    selected_database = databases[0] if databases else None
    if not selected_database and not args.profile:
        raise MssqlDumpError("Specify -Database or a profile with a database.")
    args.direct_compatibility = True
    settings, resolved_database = _resolve_settings(args, selected_database)
    if resolved_database is None:
        raise MssqlDumpError("Specify one database.")
    result = export_database(settings, resolved_database, args.output_directory)
    _print_result(result)
    return 0


def _show_warning(
    message: Warning | str,
    category: type[Warning],
    filename: str,
    lineno: int,
    file: Any = None,
    line: str | None = None,
) -> None:
    del category, filename, lineno, file, line
    print(f"WARNING: {message}", file=sys.stderr)


def main(argv: Sequence[str] | None = None) -> int:
    """Run the mssqldump CLI and return an exit status."""
    warnings.showwarning = _show_warning
    args_list = list(sys.argv[1:] if argv is None else argv)
    parser = _build_parser()
    if not args_list or args_list == ["-?"]:
        parser.print_help()
        return 0
    parser.add_argument("-?", action="help", help=argparse.SUPPRESS)
    if args_list[0] == "encrypt-password":
        if len(args_list) == 2 and args_list[1] in ("-h", "--help"):
            parser.parse_args(args_list)
            return 0
        if len(args_list) == 1:
            password = None
        elif len(args_list) == 2:
            password = args_list[1]
        else:
            print("Specify one password argument or omit it to prompt.", file=sys.stderr)
            return 1
        try:
            return _run_encrypt_password(argparse.Namespace(password=password))
        except MssqlDumpError as exc:
            print(str(exc), file=sys.stderr)
            return 1
        except KeyboardInterrupt:
            return 130
    if args_list[0] not in {
        "export",
        "install-from-database",
        "new-profile",
        "encrypt-password",
        "validate-package",
        "-h",
        "--help",
        "--version",
    }:
        args_list = ["export", *args_list]
    parsed = parser.parse_args(args_list)
    if parsed.command is None:
        parser.print_help()
        return 0
    try:
        if parsed.command == "export":
            return _run_export(parsed)
        if parsed.command == "install-from-database":
            return _run_install_from_database(parsed)
        if parsed.command == "new-profile":
            new_profile_wizard(
                module_path=parsed.module_path,
                trust_server_certificate=parsed.trust_server_certificate,
                what_if=parsed.what_if,
            )
            return 0
        if parsed.command == "encrypt-password":
            return _run_encrypt_password(parsed)
        if parsed.command == "validate-package":
            return _run_validate_package(parsed)
    except MssqlDumpError as exc:
        print(str(exc), file=sys.stderr)
        return 1
    except KeyboardInterrupt:
        return 130
    except Exception as exc:
        print(str(exc), file=sys.stderr)
        return 1
    return 0
