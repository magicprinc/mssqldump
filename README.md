# mssqldump

[![CI](https://github.com/magicprinc/mssqldump/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/magicprinc/mssqldump/actions/workflows/ci.yml)
[![PowerShell](https://img.shields.io/badge/PowerShell-7.3%2B-5391FE?logo=powershell)](https://github.com/PowerShell/PowerShell)
[![MIT license](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

**Turn a SQL Server schema into SQL you can review in Git.** Export one UTF-8 file per object, see what changed, and recreate the schema in an empty database with the generated `Install.sql`. Run it from PowerShell without SSMS. Dumps contain schema definitions only.

## Export a schema

Open PowerShell 7.3 or later in the checkout and install Microsoft's SqlServer module.

```powershell
Install-Module SqlServer -RequiredVersion 22.4.5.1 -Scope CurrentUser
```

Give your SQL login `VIEW DEFINITION` on the source database. Point the exporter at a new or empty folder.

```powershell
$login = Get-Credential
./Export-MssqlDump.ps1 -Server 'sql.example.com' -Database 'Orders' `
    -Credential $login -OutputDirectory './Orders-schema'
```

On Windows, omit `-Credential` to connect with your Windows account. Use `-LocalWindowsAuth` for the default local SQL Server instance. The default output is `./mssqldump/<Database>`. Run `Get-Command ./Export-MssqlDump.ps1 -Syntax` to see valid parameter sets.

Keep the whole output folder. `Install.sql` includes the object files by relative path, and `Install.warnings.txt` lists unresolved or external references and parsing warnings.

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

The installer keeps external database references. Recognized static references to the original database are shortened so they resolve in the target database. Dynamic SQL still uses the original text. Prepare a memory-optimized filegroup and container before installing a schema that uses them.

## In CI and with coding agents

Pass the server, database, and a dedicated output folder explicitly. Supply a `PSCredential` from your environment's secret store, or use Windows authentication. Review the SQL diff and `Install.warnings.txt` before applying the package. Run installation as a separate step against a fresh database.

- Use `Export-MssqlDump.ps1` for a Git-friendly export with an installer.
- Use `Write-MssqlInstall` to rebuild an installer from saved files. Dot-source `Write-MssqlInstall.ps1` and use `-PlanOnly` to preview the order and warnings.
- Use `Write-MssqlInstallFromDatabase.ps1` to assemble an installer directly from a source database. It writes `Install.dependencies.txt` alongside the package.

## Check the project

Put [Gitleaks](https://github.com/gitleaks/gitleaks/releases/tag/v8.30.1) on `PATH`. Use the build script to install the test modules and run the checks.

```powershell
./build.ps1 -InstallDependencies
```

This runs static checks and Pester unit tests. GitHub Actions also pulls Microsoft SQL Server Developer for a round trip with a synthetic fixture. To run the same round trip against a disposable test instance, use `./build.ps1 -Integration -Server <server>` and give it the credentials of that instance if needed.
