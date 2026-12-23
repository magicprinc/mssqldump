# mssqldump

[![CI](https://github.com/magicprinc/mssqldump/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/magicprinc/mssqldump/actions/workflows/ci.yml)
[![PowerShell](https://img.shields.io/badge/PowerShell-7.3%2B-5391FE?logo=powershell)](https://github.com/PowerShell/PowerShell)
[![PowerShell lint](https://img.shields.io/badge/PowerShell%20lint-PSScriptAnalyzer-5391FE)](pwsh/build.ps1)
[![Secret scan](https://img.shields.io/badge/Secret%20scan-Gitleaks-5C466F)](.github/workflows/ci.yml)
[![actionlint](https://github.com/magicprinc/mssqldump/actions/workflows/actionlint.yml/badge.svg?branch=main)](https://github.com/magicprinc/mssqldump/actions/workflows/actionlint.yml)
[![zizmor](https://github.com/magicprinc/mssqldump/actions/workflows/zizmor.yml/badge.svg?branch=main)](https://github.com/magicprinc/mssqldump/actions/workflows/zizmor.yml)
[![OpenSSF Scorecard](https://api.scorecard.dev/projects/github.com/magicprinc/mssqldump/badge)](https://scorecard.dev/viewer/?uri=github.com/magicprinc/mssqldump)
[![MIT license](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

**Turn a SQL Server schema into SQL you can review in Git.** Export one UTF-8 file per object, see what changed, and recreate the schema in an empty database with the generated `Install.sql`. Run it from PowerShell without SSMS. Dumps contain schema definitions only.

A Python port with the same command-line and file-output contract lives in [`py/`](py/README.md).

## Export a schema

Download the source ZIP from the [latest release](https://github.com/magicprinc/mssqldump/releases/latest) and extract it, or clone this repository. Open PowerShell 7.3 or later in that folder and install Microsoft's SqlServer module.

```powershell
Install-Module SqlServer -RequiredVersion 22.4.5.1 -Scope CurrentUser
```

Use a read-only login. In each source database, map it to a user with `CONNECT`, `VIEW DEFINITION`, and `SELECT` on `sys.sql_expression_dependencies`. Grant these permissions directly or through a role. Source connections request `ApplicationIntent=ReadOnly`. Point the exporter at a new or empty folder.

```powershell
$login = Get-Credential
./pwsh/Export-MssqlDump.ps1 -Server 'sql.example.com' -Database 'Orders' `
    -Credential $login -OutputDirectory './Orders-schema'
```

On Windows, omit `-Credential` to connect with your Windows account. Use `-LocalWindowsAuth` for the default local SQL Server instance. The default output is `./mssqldump/<Database>`. Run `Get-Command ./pwsh/Export-MssqlDump.ps1 -Syntax` to see valid parameter sets.

The launcher examples below use a clone of this repository. Both require PowerShell 7.3 or later on PATH. Run either launcher without arguments to see help.

In Windows Command Prompt, run

```bat
pwsh\bin\mssqldump.cmd -Profile Orders -OutputDirectory "Orders schema"
```

In a POSIX shell, run

```sh
./pwsh/bin/mssqldump -Profile Orders -OutputDirectory "Orders schema"
```

For a database list or a PowerShell credential object, call `pwsh/Export-MssqlDump.ps1` from PowerShell. Both launchers accept `-AllDatabases`.

### Use another Windows account

Domain authentication uses the current Windows identity by default. The next choice is a profile that explicitly says `auth: windows-domain`; the last option is passing all connection parameters on the command line.

Use `-WindowsDomainAuth` with a Windows `PSCredential` to authenticate to SQL Server through a domain account on Windows. Use `DOMAIN\user` or `user@domain` as the credential name, or pass an explicit NetBIOS domain with `-Domain` when the user name is unqualified. The exporter impersonates that account only while opening the SQL connection and reverts it immediately.

```powershell
$login = Get-Credential 'CONTOSO\alice'
./pwsh/Export-MssqlDump.ps1 -Server 'sql.example.com' -Credential $login `
    -WindowsDomainAuth -Database Orders -OutputDirectory './Orders-schema'

# Unqualified user name: specify the domain explicitly.
$login = Get-Credential 'alice'
./pwsh/Export-MssqlDump.ps1 -Server 'sql.example.com' -Credential $login `
    -WindowsDomainAuth -Domain CONTOSO -Database Orders -OutputDirectory './Orders-schema'
```

You can also start PowerShell under that account (`runas.exe /netonly /user:CONTOSO\alice pwsh.exe`) and omit credentials, or use a profile set to `windows` to use the Windows credentials of the current session. Windows negotiates Kerberos or NTLM with the server.

### Export several databases

```powershell
./pwsh/Export-MssqlDump.ps1 -Profile Test -Database Orders,Billing -OutputDirectory './test-schemas'
./pwsh/Export-MssqlDump.ps1 -Profile Test -AllDatabases -OutputDirectory './all-test-schemas'
```

Batch exports run in alphabetical order and create one folder per database using its exact SQL Server name. `-AllDatabases` selects visible user databases and excludes `master`, `model`, `msdb`, and `tempdb`. Both batch modes connect to `master`. The login must be able to connect there and see the requested databases. If an export fails, the remaining databases are still attempted and the batch reports failure. Existing packages are never overwritten.

Table SQL stays with the table: comments, local check constraints, indexes and Full-Text indexes are emitted in `table/dbo.Order.Table.sql`. Order-sensitive table dependencies (foreign keys, triggers, legacy bindings, deferred child properties) go into one companion `table/dbo.Order.Table.sql.defer`; if there is nothing deferred, no `.defer` file is written. Table permissions keep their `.security.sql` file, and other object types keep their existing companion layout. Mixed or unsafe table batches fail the export before publishing. `Install.sql` runs all main objects, then table defer files, then remaining late steps and security in dependency order.

On success, the exporter returns `Path`, `Install`, and `WarningsReport`. If the command fails, treat any files it left behind as incomplete and retry in a new empty folder.

Each package also contains `database.settings`, a JSON metadata file with the source database `collation`, `compatibility_level`, and `filegroups` (`name` and `type`). It is informational: `Install.sql` does not include or apply these settings during restore.

Validate a package without connecting to SQL Server.

Python (from the repository checkout):

```powershell
python py/mssqldump validate-package './Orders-schema'
# Explicit SqlServer module path when it is not in the standard module directories:
python py/mssqldump validate-package './Orders-schema' `
    -ModulePath 'C:\UTIL\mssql\SqlServer\22.4.5.1\SqlServer.psd1'
```

After installing the Python package with a console entry point:

```powershell
mssqldump validate-package './Orders-schema'
mssqldump validate-package './Orders-schema' --module-path './SqlServer.psd1'
```

PowerShell (from the repository checkout):

```powershell
./pwsh/Test-MssqlDumpPackage.ps1 -Path './Orders-schema'
./pwsh/Test-MssqlDumpPackage.ps1 -Path './Orders-schema' `
    -ModulePath 'C:\UTIL\mssql\SqlServer\22.4.5.1\SqlServer.psd1'
```

The validator checks that every `:r` include stays inside the package and exists, every `.sql`/`.sql.defer` file is included exactly once, `database.settings` has the expected shape, and the expanded SQL parses with ScriptDom. It does not apply database settings or deploy anything.

`-Security Roles` includes database roles, nested memberships, and permissions for roles and `public`. Installation issues these permissions as `dbo`. The grantor and future cascading revocations can differ from the source. `-Security Full` also includes database users and preserves the original grantors. Contained SQL users need separate credential provisioning. Use `-Security None` for schema without these database principals and permissions, including when a diagnostic identifies an unsupported delegation or conflicting role permissions.

Keep the whole output folder. `Install.sql` includes the object files by relative path, and `Install.warnings.txt` lists unresolved or external references and parsing warnings.

`Install.sql` and the batch separators MSSQLDump adds use LF on every platform. SQL definitions keep their original line endings, including those inside string literals.

Service Broker queues and services are outside the current export.

## Save a connection profile

Run the wizard from the project folder. It checks the connection and schema access before saving. Add `-WhatIf` to run the check without saving.

```powershell
./pwsh/New-MssqlDumpProfile.ps1
./pwsh/Export-MssqlDump.ps1 -Profile Orders
./pwsh/Write-MssqlInstallFromDatabase.ps1 -Profile Orders -OutputDirectory './Orders-install'
```

Choose `windows` to use your current Windows identity, `windows-domain` for a named domain Windows account, or `sql` for a SQL login. Enter `lpc:.` for the default local SQL Server instance.

The wizard saves connection settings and encrypted passwords to `$HOME/.config/fink/mssqldump/credentials.json`. `windows-domain` and `sql` profiles store `user` and `password_encrypted`; `windows-domain` also accepts an optional `domain`. The password is encrypted with a key embedded in the exporter. This prevents someone who accidentally sees the JSON from reading the password; it is not strong protection against someone who has the source code and the file. Profiles no longer use PowerShell SecretStore vaults, and the Python implementation does not call PowerShell for credentials.

Encrypt a password separately and copy the printed hex into `password_encrypted`:

```powershell
python py/mssqldump encrypt-password
python py/mssqldump encrypt-password 'secret'
./pwsh/Encrypt-MssqlDumpPassword.ps1
./pwsh/Encrypt-MssqlDumpPassword.ps1 -Password 'secret'
```

Prefer the prompt form: a password passed on the command line can remain in shell history or be visible in process listings.

Example profile entries:

```json
{
  "ProdDomain": {
    "server": "tcp:sql.example.com,1433",
    "database": "Orders",
    "auth": "windows-domain",
    "domain": "CONTOSO",
    "user": "CONTOSO\\alice",
    "password_encrypted": "<hex>"
  },
  "Local": {
    "server": "lpc:.",
    "database": "Orders",
    "auth": "windows"
  }
}
```

Entries from older builds that use `vault`/`secret` are rejected. Replace them in place with `user` and `password_encrypted` (and `domain` for `windows-domain`), or remove the entry and run the wizard again under the same name. Existing named JSON entries with `type: mssql`, `host`, `port`, `user` and `password` also work from the same file. They can use `password_encrypted` instead of `password`. By default these legacy entries use SQL authentication. Add `"domain": "CONTOSO"` to use the credentials as a Windows domain account, or override an existing legacy entry on the command line with `-Profile Prod -WindowsDomainAuth -Domain CONTOSO`; the profile is not modified. Pass `-Database` for legacy entries. For a test server with an untrusted certificate, pass `-TrustServerCertificate` on each command that connects.

## Install in an empty database

Create a new empty database and connect as its owner. Prepare any external dependencies listed in `Install.warnings.txt`. Run the following from the dump folder so the includes resolve.

```powershell
Import-Module SqlServer -RequiredVersion 22.4.5.1
Push-Location './Orders-schema'
try {
    Invoke-Sqlcmd -ServerInstance 'sql.example.com' -Database 'Orders_Copy' -Credential $login `
        -InputFile './Install.sql' -AbortOnError -DisableVariables -ErrorAction Stop
}
finally {
    Pop-Location
}
```

The installer keeps external database references. Recognized static references to the original database are shortened so they resolve in the target database. Dynamic SQL still uses the original text. Prepare a memory-optimized filegroup and container before installing a schema that uses them. Before running `Install.sql`, create the named filegroups listed in the installer report and add a data file to each. If the report lists names that differ only by case, use the source catalog collation or another collation that keeps those names distinct. This includes a custom schema such as `[DBO]` that differs only by case from the built-in `dbo` schema.

Reports flag legacy collations and suggest a newer collation where a known candidate exists. Check string comparisons, sorting and unique keys before changing collation. Connected exports also report simple JOIN equalities between local columns with different resolved types.

## In CI and with coding agents

Pass the server, database, and a dedicated output folder explicitly. Supply a `PSCredential` from your environment's secret store, or use Windows authentication. Review the SQL diff and `Install.warnings.txt` before applying the package. Run installation as a separate step against a fresh database.

- Use `pwsh/Export-MssqlDump.ps1` for a Git-friendly export with an installer.
- Use `pwsh/Write-MssqlInstallFromDatabase.ps1` to assemble an installer directly from a source database. It writes `Install.dependencies.txt` alongside the package.

## Check the project

Put [Gitleaks](https://github.com/gitleaks/gitleaks/releases/tag/v8.30.1) on `PATH`. Use the build script to install the test modules and run the checks.

```powershell
./pwsh/build.ps1 -InstallDependencies
```

This runs static checks and Pester unit tests. GitHub Actions also runs a round trip with the [synthetic schema](pwsh/tests/Fixture.sql) on SQL Server Developer. It checks both installers against the source catalog and compares both re-exports with the original SQL files. The test instance needs In-Memory OLTP, and the fixture exercises Full-Text when it is installed. To run the same round trip against a disposable test instance, use `./pwsh/build.ps1 -Integration -Server <server>` and give it the credentials of that instance if needed.

CI also compares the first export byte for byte with the [reference SQL files](pwsh/tests/ExpectedExport). See [how to reproduce the reference](pwsh/tests/README.md).

## Friends of the project

[SQLExtended](https://github.com/jamtheradar/SQLExtended) by [jamtheradar](https://github.com/jamtheradar) exports SQL Server schemas from SSMS. We're comparing per-object exports in [issue #21](https://github.com/jamtheradar/SQLExtended/issues/21).
