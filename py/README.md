# mssqldump (Python)

Python port of the PowerShell schema exporter. It uses the same Microsoft .NET
assemblies (SMO, Microsoft.Data.SqlClient, ScriptDom from the SqlServer module
22.4.5.1) through `pythonnet`/CoreCLR, so no additional SQL parser or driver is
needed.

## Requirements

- Python 3.11+ with `pythonnet>=3.0` (tested with Python 3.14 and pythonnet 3.2.1).
- A .NET runtime supported by `pythonnet`/CoreCLR (the installed .NET runtime is used).
- Microsoft SqlServer module **22.4.5.1** assemblies on disk. The module is found
  through `PSModulePath`/standard PowerShell module directories, or pass
  `--module-path` / `-ModulePath`:

```powershell
python py/mssqldump --help
python py/mssqldump export -Server 'sql.example.com' -Database 'Orders' `
    -OutputDirectory './Orders-schema' `
    -ModulePath 'C:\UTIL\mssql\SqlServer\22.4.5.1\SqlServer.psd1'
```

No Microsoft binaries are stored in this repository. The module version check
matches the PowerShell exporter: `SqlServer 22.4.5.1`.

## Commands

```powershell
# Export one database, a list of databases, or all visible user databases
python py/mssqldump export -Server 'sql.example.com' -Database 'Orders' `
    -OutputDirectory './Orders-schema'
python py/mssqldump export -Profile Test -Database Orders,Billing `
    -OutputDirectory './test-schemas'
python py/mssqldump export -Profile Test -AllDatabases `
    -OutputDirectory './all-test-schemas'

# Build Install.sql directly from a live database (Install.dependencies.txt)
python py/mssqldump install-from-database -Profile Orders `
    -OutputDirectory './Orders-install'

# Save a verified named profile (interactive)
python py/mssqldump new-profile

# Encrypt a password for credentials.json (prompt or argument)
python py/mssqldump encrypt-password
python py/mssqldump encrypt-password 'secret'

# Validate package includes, database.settings and SQL syntax without a server
python py/mssqldump validate-package './Orders-schema'
python py/mssqldump validate-package './Orders-schema' `
    -ModulePath 'C:\UTIL\mssql\SqlServer\22.4.5.1\SqlServer.psd1'

# PowerShell validator from the repository checkout
./pwsh/Test-MssqlDumpPackage.ps1 -Path './Orders-schema'
./pwsh/Test-MssqlDumpPackage.ps1 -Path './Orders-schema' `
    -ModulePath 'C:\UTIL\mssql\SqlServer\22.4.5.1\SqlServer.psd1'
```

Every package includes `database.settings` with source `collation`, `compatibility_level`, and `filegroups` (`name`/`type`). It is metadata only and is not applied by `Install.sql`.

The Python-style long options (`--server`, `--database`, `--output-directory`,
`--profile`, `--security`, `--trust-server-certificate`, `--all-databases`,
`--local-windows-auth`, `--module-path`, `--what-if`) are also accepted. The
launchers mirror the PowerShell ones and default to `export`:

```bat
py\bin\mssqldump.cmd -Profile Orders -OutputDirectory "Orders schema"
```

`--security Roles|Full|None`, Windows authentication (`-LocalWindowsAuth`, a
`windows` profile for the current identity, or `-WindowsDomainAuth` with
`--username`/`--password` and optional `--domain` for a named domain account),
SQL authentication, and the `credentials.json` profile format are supported.
Use `DOMAIN\user` or `user@domain` as the user name, or supply `--domain` for an
unqualified name. Domain logon uses Win32 `LogonUserW` with
`LOGON32_LOGON_NEW_CREDENTIALS` and reverts the impersonation after opening the
connection.

Domain authentication prefers the current Windows identity (`windows` profile or
no credentials), then a profile that explicitly says `auth: windows-domain`, and
last explicit command-line parameters (`-WindowsDomainAuth`, `--username`,
`--password`, optional `--domain`).

Legacy `type: mssql` JSON entries support an optional `"domain"` field for
Windows domain authentication; without it they use SQL authentication. Current
profiles accept `auth: windows`, `auth: windows-domain` and `auth: sql` in
`$HOME/.config/fink/mssqldump/credentials.json`. Credentials for `windows-domain`
and SQL profiles use `user` and `password_encrypted` in that JSON file:

```powershell
python py/mssqldump encrypt-password          # prompts for the password
python py/mssqldump encrypt-password 'secret' # prints encrypted hex
```

Prefer the prompt form: a password argument can remain in shell history or be visible in process listings.

Passwords are encrypted with a key embedded in the exporter to keep the JSON
unreadable at a glance; this is not strong protection against someone with the
source and the file. Python has no PowerShell credential dependency. Legacy
entries can use `password_encrypted` instead of plaintext `password`. An
existing legacy profile can also be overridden from the command line with
`-Profile Prod -WindowsDomainAuth -Domain CONTOSO` without editing the profile.

## Compatibility

Output layout, filenames, `Install.sql`, object SQL, and the warnings/dependency
report match `pwsh/Export-MssqlDump.ps1` and
`pwsh/Write-MssqlInstallFromDatabase.ps1` for the same database and SqlServer
module version. On Windows, SMO object scripts use CRLF; on Linux they use LF,
just like the PowerShell version on the same platform. Generated `Install.sql`
and batch separators always use LF. The reference export in
`pwsh/tests/ExpectedExport` was produced on Linux; on Windows the SQL content
matches after normalizing SMO's platform line endings, while a Python-vs-PowerShell
run on the same Windows SQL Server matches byte-for-byte for all files.

Service Broker queues/services are not exported, matching the PowerShell
version. Memory-optimized schemas require a prepared `MEMORY_OPTIMIZED_DATA`
filegroup in the target database; external prerequisites and warnings are listed
in the report.

## Check

```powershell
cd py
$env:MSSQLDUMP_MODULE_PATH = 'C:\UTIL\mssql\SqlServer\22.4.5.1\SqlServer.psd1'
python -m pytest -q
python -m ruff check .
python -m ruff format --check .
python -m mypy mssqldump
```

The unit tests need the SqlServer module assemblies for ScriptDom; no live SQL
Server is required. Integration/parity checks use a disposable SQL Server.
