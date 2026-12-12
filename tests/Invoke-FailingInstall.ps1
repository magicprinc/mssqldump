# Copyright © 2026 Andrej Fink (magicprince)

<#
.SYNOPSIS
Runs an installer expected to fail in a separate PowerShell process.
.DESCRIPTION
The public integration test calls this helper after preparing its fixture and
checks that the failed installation returns a nonzero exit code.
#>

#requires -Version 7.3
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Server,
    [Parameter(Mandatory)][string]$Database,
    [Parameter(Mandatory)][string]$InputFile,
    [string]$ModulePath,
    [switch]$TrustServerCertificate
)

$ErrorActionPreference = 'Stop'
try {
    if ($ModulePath) {
        Import-Module -Name $ModulePath -ErrorAction Stop
    } else {
        Import-Module -Name SqlServer -RequiredVersion '22.4.5.1' -ErrorAction Stop
    }
    $arguments = @{
        ServerInstance         = $Server
        Database               = $Database
        InputFile              = $InputFile
        DisableVariables       = $true
        AbortOnError           = $true
        ErrorAction            = 'Stop'
        TrustServerCertificate = [bool]$TrustServerCertificate
    }
    if ($env:MSSQL_E2E_USER) {
        $secure = [Security.SecureString]::new()
        foreach ($character in $env:MSSQL_E2E_PASSWORD.ToCharArray()) {
            $secure.AppendChar($character)
        }
        $secure.MakeReadOnly()
        $arguments.Credential = [pscredential]::new($env:MSSQL_E2E_USER, $secure)
    }
    Push-Location -LiteralPath (Split-Path -Parent $InputFile)
    try {
        Invoke-Sqlcmd @arguments | Out-Null
    } finally {
        Pop-Location
    }
    exit 0
} catch {
    if ($_.Exception.ToString().Contains('E2E_Failure', [StringComparison]::OrdinalIgnoreCase)) {
        [Console]::Error.WriteLine('Expected included DDL failure reached SQL Server.')
        exit 17
    }
    [Console]::Error.WriteLine('SQL client failed without the expected DDL error.')
    exit 18
}
