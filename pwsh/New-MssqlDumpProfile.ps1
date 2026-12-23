# Copyright © 2026 Andrej Fink (magicprinc)

<#
.SYNOPSIS
Adds and verifies a named SQL Server connection profile.
.DESCRIPTION
Run before using -Profile on either export command. The wizard asks for the
connection details and verifies schema access before saving the profile.
SQL credentials go in a registered local Microsoft SecretStore vault.
.EXAMPLE
./New-MssqlDumpProfile.ps1
#>

#requires -Version 7.3
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$ModulePath,
    [switch]$TrustServerCertificate
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'MssqlDump.Common.ps1')
. (Join-Path $PSScriptRoot 'MssqlDump.Profiles.ps1')

$path = Get-MssqlProfilePath
$name = Read-Host 'Profile name (letters, digits, dot, underscore or hyphen)'
if ($name -notmatch '^[A-Za-z0-9_][A-Za-z0-9_.-]*$') {
    throw 'Enter a valid profile name.'
}
Assert-MssqlProfileNameAvailable -Profiles (Read-MssqlProfileMap -Path $path -AllowMissing) -Name $name

$serverName = Read-Host 'Server or instance (lpc:. for local Windows shared memory)'
if ([string]::IsNullOrWhiteSpace($serverName) -or $serverName.Contains(';')) {
    throw 'Enter a server or instance.'
}
$databaseName = Read-Host 'Database'
Assert-MssqlProfileDatabase $databaseName
$auth = Read-Host 'Authentication (windows, windows-domain or sql)'
if ($auth -notin 'windows', 'windows-domain', 'sql') {
    throw 'Enter windows, windows-domain or sql.'
}
if ($auth -in 'windows', 'windows-domain' -and !$IsWindows) {
    throw 'Windows authentication requires Windows.'
}

$entry = @{ server = $serverName; database = $databaseName; auth = $auth.ToLowerInvariant() }
$credential = $null
$windowsDomain = ''
if ($auth -in 'sql', 'windows-domain') {
    $vaultName = Read-Host 'Local SecretStore registration name'
    Assert-MssqlProfileVault $vaultName
    if ($auth -eq 'windows-domain') {
        $windowsDomain = Read-Host 'Windows domain (optional if user is DOMAIN\user or user@domain)'
        if (![string]::IsNullOrWhiteSpace($windowsDomain)) { $entry.domain = $windowsDomain }
        $userName = Read-Host 'Windows user (DOMAIN\user or user@domain)'
        if ([string]::IsNullOrWhiteSpace($userName)) {
            throw 'Enter a Windows user.'
        }
        $password = Read-Host 'Windows password' -AsSecureString
        if (!$password -or !$password.Length) {
            throw 'Enter a Windows password.'
        }
    } else {
        $userName = Read-Host 'SQL login'
        if ([string]::IsNullOrWhiteSpace($userName)) {
            throw 'Enter a SQL login.'
        }
        $password = Read-Host 'SQL password' -AsSecureString
        if (!$password -or !$password.Length) {
            throw 'Enter a SQL password.'
        }
    }
    $credential = [pscredential]::new($userName, $password)
    $entry.vault = $vaultName
    $entry.secret = 'mssqldump-profile-' + [guid]::NewGuid().ToString('N')
}

$secretCreated = $false
try {
    $session = Open-MssqlSchemaConnection -Database $databaseName -Server $serverName -Credential $credential `
        -LocalWindowsAuth ($auth -eq 'windows' -and $serverName -ieq 'lpc:.') `
        -WindowsDomainAuth ($auth -eq 'windows-domain') -WindowsDomain $windowsDomain -ModulePath $ModulePath `
        -TrustServerCertificate ([bool]$TrustServerCertificate) -ApplicationName 'mssqldump profile verification' -ProfileConnection
    try {
        $session.Connection.Dispose()
    } finally {
        if ($session.Secret) {
            $session.Secret.Dispose()
        }
    }

    if (!$PSCmdlet.ShouldProcess("profile '$name'", 'Save verified connection profile')) {
        return
    }

    if ($credential) {
        try {
            Set-Secret -Name $entry.secret -Vault $entry.vault -Secret $credential -NoClobber -WhatIf:$false -Confirm:$false -ErrorAction Stop
            $secretCreated = $true
        } catch {
            throw 'Cannot save the credential. Check that the selected SecretStore is unlocked and writable.'
        }
    }
    $jsonEntry = [System.Text.Json.Nodes.JsonNode]::Parse(($entry | ConvertTo-Json -Compress))
    Add-MssqlProfile -Path $path -Name $name -Entry $jsonEntry
} catch {
    if ($secretCreated) {
        try {
            Remove-Secret -Name $entry.secret -Vault $entry.vault -WhatIf:$false -Confirm:$false -ErrorAction Stop
        } catch {
            Write-Warning 'The profile could not be saved and its unused SecretStore entry could not be removed.' -WarningAction Continue
        }
    }
    throw
} finally {
    if ($credential) {
        $credential.Password.Dispose()
    }
}

Write-Output "Verified and saved profile '$name'."
