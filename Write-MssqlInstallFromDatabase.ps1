# Copyright © 2026 Andrej Fink (magicprince)

<#
.SYNOPSIS
Builds Install.sql with SQLCMD includes from a database schema.
.DESCRIPTION
Use the same schema exporter and retain the Install.dependencies.txt report name.
LocalWindowsAuth uses Windows shared memory only; Linux requires -Server and
-Credential.
#>

#requires -Version 7.3
[CmdletBinding(DefaultParameterSetName = 'Server')]
param(
    [Parameter(Mandatory, ParameterSetName = 'Server')][ValidateNotNullOrEmpty()][string]$Server,
    [Parameter(ParameterSetName = 'Server')][PSCredential]$Credential,
    [Parameter(Mandatory, ParameterSetName = 'Local')][switch]$LocalWindowsAuth,
    [Parameter(Mandatory, ParameterSetName = 'Server')]
    [Parameter(Mandatory, ParameterSetName = 'Local')]
    [Parameter(ParameterSetName = 'Profile')][ValidatePattern('^[A-Za-z0-9_][A-Za-z0-9_.-]*$')][string]$Database,
    [Parameter(Mandatory)][string]$OutputDirectory,
    [string]$ModulePath,
    [switch]$TrustServerCertificate,
    [ValidateSet('Roles', 'Full', 'None')][string]$Security = 'Roles',
    [Parameter(Mandatory, ParameterSetName = 'Profile')][Alias('Profile')][ValidateNotNullOrEmpty()][string]$ConnectionProfile
)

& (Join-Path $PSScriptRoot 'Export-MssqlDump.ps1') @PSBoundParameters -DirectCompatibility
