# Copyright © 2026 Andrej Fink (magicprince)

<#
.SYNOPSIS
Exercises the profile wizard, SecretStore, and both SQL entry points.
.DESCRIPTION
Run in an empty disposable Linux PowerShell container sharing the network of a
disposable SQL Server container. Supply its test-only MSSQL_SA_PASSWORD through
the environment. The test creates databases and a vault inside those containers
and expects the caller to remove both containers afterwards.
.EXAMPLE
pwsh -NoProfile -File ./tests/Invoke-ProfileE2E.ps1
#>

#requires -Version 7.3
$ErrorActionPreference = 'Stop'
if ($IsWindows -or $HOME -ne '/root' -or !(Test-Path -LiteralPath '/.dockerenv') -or !$env:MSSQL_SA_PASSWORD -or $env:XDG_DATA_HOME) {
    throw 'Use an isolated disposable Linux container with its default home directory.'
}
$profilePath = Join-Path $HOME '.config/fink/mssqldump/credentials.json'
$vaultHome = Join-Path $HOME '.local/share/powershell/secretmanagement'
$olderVaultHome = Join-Path $HOME '.secretmanagement'
if ((Test-Path -LiteralPath $profilePath) -or (Test-Path -LiteralPath $vaultHome) -or (Test-Path -LiteralPath $olderVaultHome)) {
    throw 'Use a fresh disposable container without any profiles or vaults.'
}

foreach ($required in @(
        @{Name = 'Microsoft.PowerShell.SecretManagement'; Version = '1.1.2' },
        @{Name = 'Microsoft.PowerShell.SecretStore'; Version = '1.0.6' },
        @{Name = 'SqlServer'; Version = '22.4.5.1' }
    )) {
    Install-Module -Name $required.Name -RequiredVersion $required.Version -Repository PSGallery -Scope CurrentUser -Force
    Import-Module -Name $required.Name -RequiredVersion $required.Version
}
Register-SecretVault -Name ProfileTestVault -ModuleName Microsoft.PowerShell.SecretStore

$projectRoot = Split-Path -Parent $PSScriptRoot
$server = 'tcp:127.0.0.1,1433'
$secure = [securestring]::new()
foreach ($character in $env:MSSQL_SA_PASSWORD.ToCharArray()) { $secure.AppendChar($character) }
Set-SecretStoreConfiguration -Scope CurrentUser -Authentication None -Interaction None -Password $secure -Confirm:$false
$admin = [pscredential]::new('sa', $secure)
$sql = @{ServerInstance = $server; Credential = $admin; TrustServerCertificate = $true; AbortOnError = $true; ConnectionTimeout = 2 }
$connected = $false
foreach ($attempt in 1..35) {
    try {
        $null = Invoke-Sqlcmd @sql -Database master -Query 'SELECT 1' -ErrorAction Stop
        $connected = $true
        break
    } catch { Start-Sleep -Seconds 1 }
}
if (!$connected) { throw 'Disposable SQL Server did not become ready.' }
foreach ($dbName in 'Fixture', 'RestoredExport', 'RestoredDirect') {
    $null = Invoke-Sqlcmd @sql -Database master -Query "CREATE DATABASE [$dbName];"
}
$null = Invoke-Sqlcmd @sql -Database Fixture -Query @'
CREATE SCHEMA lab;
GO
CREATE TABLE lab.Parent (ParentId int NOT NULL PRIMARY KEY);
GO
'@
$escaped = $env:MSSQL_SA_PASSWORD.Replace("'", "''")
$null = Invoke-Sqlcmd @sql -Database master -Query ("CREATE LOGIN FixtureLimited WITH PASSWORD=N'" + $escaped + "';")
$null = Invoke-Sqlcmd @sql -Database Fixture -Query 'CREATE USER FixtureLimited FOR LOGIN FixtureLimited; DENY VIEW DEFINITION TO FixtureLimited;'

$null = New-Item -ItemType Directory -Path (Split-Path -Parent $profilePath) -Force
$legacy = @{ legacy = @{ type = 'mssql'; host = '127.0.0.1'; port = '1433'; user = 'sa'; password = $env:MSSQL_SA_PASSWORD; encrypt = 'no' } }
[IO.File]::WriteAllText($profilePath, ($legacy | ConvertTo-Json -Depth 4 -Compress))
$original = [IO.File]::ReadAllText($profilePath)
function Invoke-FixtureWizard([string]$Name, [string]$Database, [string]$Login, [switch]$Preview) {
    $replies = [Collections.Generic.Queue[string]]::new([string[]]@($Name, $server, $Database, 'sql', 'ProfileTestVault', $Login))
    function Read-FixtureWizardInput([string]$Prompt, [switch]$AsSecureString) {
        if ($AsSecureString -and $Prompt -eq 'SQL password') { return $secure.Copy() }
        return $replies.Dequeue()
    }
    Set-Alias -Name Read-Host -Value Read-FixtureWizardInput -Scope Local
    & (Join-Path $projectRoot 'New-MssqlDumpProfile.ps1') -TrustServerCertificate -WhatIf:$Preview
}
function Assert-Unchanged {
    if ([IO.File]::ReadAllText($profilePath) -cne $original -or @(Get-SecretInfo -Vault ProfileTestVault).Count) {
        throw 'Verification failure changed JSON or the vault.'
    }
}
foreach ($failure in @(@{Name = 'no_database'; DB = 'DoesNotExist'; Login = 'sa' }, @{Name = 'no_schema_rights'; DB = 'Fixture'; Login = 'FixtureLimited' })) {
    $rejected = $false
    try { Invoke-FixtureWizard -Name $failure.Name -Database $failure.DB -Login $failure.Login } catch {
        if ($_.Exception.Message -notlike 'Cannot verify the SQL connection*') { throw }
        $rejected = $true
    }
    if (!$rejected) { throw 'Wizard accepted an invalid connection or inadequate schema permissions.' }
    Assert-Unchanged
}
function Invoke-CancelledWizard {
    function Read-CancelledWizardInput { throw 'Fixture cancelled input.' }
    Set-Alias -Name Read-Host -Value Read-CancelledWizardInput -Scope Local
    & (Join-Path $projectRoot 'New-MssqlDumpProfile.ps1')
}
$cancelled = $false
try {
    Invoke-CancelledWizard
} catch {
    if ($_.Exception.Message -ne 'Fixture cancelled input.') { throw }
    $cancelled = $true
}
if (!$cancelled) { throw 'Wizard accepted a cancelled input.' }
Assert-Unchanged

Invoke-FixtureWizard -Name 'preview' -Database 'Fixture' -Login 'sa' -Preview
Assert-Unchanged
Invoke-FixtureWizard -Name 'saved' -Database 'Fixture' -Login 'sa'
$updated = [IO.File]::ReadAllText($profilePath) | ConvertFrom-Json -AsHashtable
if ($updated.saved.Contains('password') -or $updated.legacy.password -cne $env:MSSQL_SA_PASSWORD) {
    throw 'Password storage or legacy preservation failed.'
}
if (@(Get-SecretInfo -Vault ProfileTestVault).Count -ne 1 -or
    (Get-Secret -Name $updated.saved.secret -Vault ProfileTestVault) -isnot [pscredential]) {
    throw 'Expected one SecretStore PSCredential.'
}
$rejected = $false
try { Invoke-FixtureWizard -Name 'SAVED' -Database 'DoesNotExist' -Login 'sa' } catch {
    if ($_.Exception.Message -notlike '*already exists*') { throw }
    $rejected = $true
}
if (!$rejected -or @(Get-SecretInfo -Vault ProfileTestVault).Count -ne 1) { throw 'Duplicate profile changed the vault.' }
foreach ($profileName in 'saved', 'legacy') {
    $profileArgs = @{Profile = $profileName; TrustServerCertificate = $true }
    if ($profileName -eq 'legacy') { $profileArgs.Database = 'Fixture' }
    foreach ($tool in 'Export-MssqlDump', 'Write-MssqlInstallFromDatabase') {
        $dump = "/tmp/$tool-$profileName"
        & (Join-Path $projectRoot "$tool.ps1") @profileArgs -OutputDirectory $dump | Out-Null
        if (!(Test-Path -LiteralPath "$dump/Install.sql" -PathType Leaf)) { throw "$tool failed for $profileName profile." }
        if ($profileName -eq 'saved') {
            $restored = if ($tool -eq 'Export-MssqlDump') { 'RestoredExport' } else { 'RestoredDirect' }
            Push-Location $dump
            try {
                $null = Invoke-Sqlcmd @sql -Database $restored -InputFile './Install.sql' -DisableVariables
                $table = Invoke-Sqlcmd @sql -Database $restored -Query "SELECT OBJECT_ID(N'lab.Parent','U') AS TestTable;"
                if (!$table.TestTable -or $table.TestTable -eq [DBNull]::Value) { throw 'Install did not create the fixture table.' }
            } finally { Pop-Location }
        }
        "$tool with -Profile $profileName PASS"
    }
}
$savedJson = [IO.File]::ReadAllText($profilePath)
$knownRefs = @(Get-SecretInfo -Vault ProfileTestVault | Select-Object -ExpandProperty Name)
$lockPath = Join-Path (Split-Path -Parent $profilePath) 'credentials.lock'
Remove-Item -LiteralPath $lockPath
$null = New-Item -ItemType Directory -Path $lockPath
$rejected = $false
try {
    Invoke-FixtureWizard -Name 'save_failure' -Database 'Fixture' -Login 'sa'
} catch {
    if ($_.Exception.Message -notlike '*profile lock*' -and $_.Exception.Message -notlike '*lock credentials*') { throw }
    $rejected = $true
}
$remainingRefs = @(Get-SecretInfo -Vault ProfileTestVault | Select-Object -ExpandProperty Name)
if (!$rejected -or [IO.File]::ReadAllText($profilePath) -cne $savedJson -or (Compare-Object $knownRefs $remainingRefs)) {
    throw 'Failed publication changed the original files or left a new vault entry.'
}
'Real isolated SecretStore and local SQL Server profile E2E PASS.'
