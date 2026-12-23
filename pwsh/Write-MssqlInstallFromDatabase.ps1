# Copyright © 2026 Andrej Fink (magicprinc)

<#
.SYNOPSIS
Builds Install.sql with SQLCMD includes from a database schema.
.DESCRIPTION
Calls Export-MssqlDump.ps1 for one live database and writes
Install.dependencies.txt alongside the package. Run this command before
applying the generated Install.sql to a prepared, empty target database.
.EXAMPLE
./Write-MssqlInstallFromDatabase.ps1 -Profile Orders -OutputDirectory './Orders-install'
#>

#requires -Version 7.3
[CmdletBinding(DefaultParameterSetName = 'Server')]
param(
    [Parameter(Mandatory, ParameterSetName = 'Server')][ValidateNotNullOrEmpty()][string]$Server,
    [Parameter(ParameterSetName = 'Server')][PSCredential]$Credential,
    [Parameter(ParameterSetName = 'Server')][Parameter(ParameterSetName = 'Profile')][switch]$WindowsDomainAuth,
    [Parameter(ParameterSetName = 'Server')][Parameter(ParameterSetName = 'Profile')][string]$Domain,
    [Parameter(Mandatory, ParameterSetName = 'Local')][switch]$LocalWindowsAuth,
    [Parameter(Mandatory, ParameterSetName = 'Server')]
    [Parameter(Mandatory, ParameterSetName = 'Local')]
    [Parameter(ParameterSetName = 'Profile')][ValidateNotNullOrEmpty()][string]$Database,
    [Parameter(Mandatory)][string]$OutputDirectory,
    [string]$ModulePath,
    [switch]$TrustServerCertificate,
    [ValidateSet('Roles', 'Full', 'None')][string]$Security = 'Roles',
    [Parameter(Mandatory, ParameterSetName = 'Profile')][Alias('Profile')][ValidateNotNullOrEmpty()][string]$ConnectionProfile
)

& (Join-Path $PSScriptRoot 'Export-MssqlDump.ps1') @PSBoundParameters -DirectCompatibility
