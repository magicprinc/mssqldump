# Copyright © 2026 Andrej Fink (magicprinc)

<#
.SYNOPSIS
Encrypts a password for credentials.json and prints the hex value.
.DESCRIPTION
Uses the local password key embedded in the exporter so a password is not
stored as readable text in credentials.json. This is obfuscation, not strong
encryption. Omit -Password to read the password from the console.
.EXAMPLE
./Encrypt-MssqlDumpPassword.ps1
.EXAMPLE
./Encrypt-MssqlDumpPassword.ps1 -Password 'secret'
#>

#requires -Version 7.3
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingPlainTextForPassword', 'Password', Justification = 'The command accepts an optional password argument or prompts securely.')]
[CmdletBinding()]
param(
    [string]$Password
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'MssqlDump.Profiles.ps1')

if (!$PSBoundParameters.ContainsKey('Password')) {
    $secure = Read-Host 'Password' -AsSecureString
    $Password = [Net.NetworkCredential]::new('', $secure).Password
}
ConvertTo-MssqlEncryptedPassword $Password
