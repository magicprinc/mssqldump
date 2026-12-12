# Copyright © 2026 Andrej Fink (magicprince)

<#
.SYNOPSIS
Runs the project checks and tests.
.DESCRIPTION
Run the default checks before running integration tests on a disposable SQL Server.
.EXAMPLE
./build.ps1
.EXAMPLE
./build.ps1 -Integration -Server 'tcp:127.0.0.1,1433' -Credential $credential -TrustServerCertificate
#>

#requires -Version 7.3
[CmdletBinding()]
param(
    [switch]$InstallDependencies,
    [switch]$Coverage,
    [string]$ModulePath,
    [switch]$Integration,
    [string]$Server,
    [PSCredential]$Credential,
    [switch]$TrustServerCertificate
)

$ErrorActionPreference = 'Stop'

function Import-BuildModule {
    param([string]$Name, [version]$Version, [switch]$InstallMissing)

    $module = Get-Module -ListAvailable -Name $Name |
        Where-Object Version -EQ $Version |
        Select-Object -First 1
    if (!$module -and $InstallMissing) {
        Install-Module -Name $Name -RequiredVersion $Version -Repository PSGallery -Scope CurrentUser -Force
        $module = Get-Module -ListAvailable -Name $Name |
            Where-Object Version -EQ $Version |
            Select-Object -First 1
    }

    if (!$module) {
        throw "Install $Name $Version from PSGallery or rerun with -InstallDependencies."
    }

    Import-Module -Name $module.Path
}

if ($ModulePath) {
    Import-Module -Name $ModulePath
} else {
    Import-BuildModule -Name SqlServer -Version 22.4.5.1 -InstallMissing:$InstallDependencies
}

if ($Integration) {
    if (!$Server) {
        throw 'Pass -Server for the disposable SQL Server used for integration testing.'
    }

    $connection = @{
        Server                 = $Server
        TrustServerCertificate = $TrustServerCertificate
    }
    if ($Credential) {
        $connection.Credential = $Credential
    }
    if ($ModulePath) {
        $connection.ModulePath = $ModulePath
    }

    & (Join-Path $PSScriptRoot 'tests/Invoke-PublicE2E.ps1') @connection
    return
}

Import-BuildModule -Name PSScriptAnalyzer -Version 1.25.0 -InstallMissing:$InstallDependencies
Import-BuildModule -Name Pester -Version 6.2.0 -InstallMissing:$InstallDependencies

$tests = Join-Path $PSScriptRoot 'tests'
$scripts = @(
    Get-ChildItem -LiteralPath $PSScriptRoot -File -Filter '*.ps1'
    Get-ChildItem -LiteralPath $tests -File -Recurse -Filter '*.ps1'
)
$utf8 = [System.Text.UTF8Encoding]::new($false, $true)
$failed = $false
foreach ($script in $scripts) {
    $text = $utf8.GetString([IO.File]::ReadAllBytes($script.FullName))
    if ($text.StartsWith([string][char]0xFEFF, [StringComparison]::Ordinal) -or $text.Contains("`r")) {
        Write-Warning "$($script.Name): use UTF-8 without a BOM and LF line endings."
        $failed = $true
    }

    $tokens = $null
    $parseErrors = $null
    $null = [System.Management.Automation.Language.Parser]::ParseFile($script.FullName, [ref]$tokens, [ref]$parseErrors)
    if ($parseErrors) {
        $parseErrors | ForEach-Object { Write-Warning "$($script.Name): $($_.Message)" }
        $failed = $true
        continue
    }

    # PowerShell 7 reads UTF-8 without a BOM. Encoding is checked above.
    $findings = @(Invoke-ScriptAnalyzer -Path $script.FullName -ExcludeRule PSUseBOMForUnicodeEncodedFile)
    if ($findings) {
        $findings | Format-Table RuleName, ScriptName, Line, Message -AutoSize
        $failed = $true
    }

    $formatted = Invoke-Formatter -ScriptDefinition $text -Settings CodeFormattingOTBS
    if (($formatted -replace "`r`n", "`n") -cne $text) {
        Write-Warning "$($script.Name): formatting differs from Invoke-Formatter with CodeFormattingOTBS."
        $failed = $true
    }
}

if ($failed) {
    throw 'PowerShell static checks failed.'
}

$gitleaks = Get-Command gitleaks -CommandType Application
& $gitleaks.Source dir $PSScriptRoot --redact=100 --no-banner
if ($LASTEXITCODE -ne 0) {
    throw 'Gitleaks did not pass.'
}

$pesterConfig = New-PesterConfiguration
$pesterConfig.Run.Path = $tests
$pesterConfig.Run.PassThru = $true
$pesterConfig.Output.Verbosity = 'Detailed'
if ($Coverage) {
    $pesterConfig.CodeCoverage.Enabled = $true
    $pesterConfig.CodeCoverage.Path = @(Get-ChildItem -LiteralPath $PSScriptRoot -File -Filter '*.ps1' | Where-Object Name -NE 'build.ps1' | Select-Object -ExpandProperty FullName)
    $pesterConfig.CodeCoverage.OutputFormat = 'JaCoCo'
    $pesterConfig.CodeCoverage.OutputPath = Join-Path $PSScriptRoot 'coverage.xml'
}
$result = Invoke-Pester -Configuration $pesterConfig
if ($result.Result -ne 'Passed' -or !$result.PassedCount -or
    $result.SkippedCount -or $result.NotRunCount -or $result.InconclusiveCount) {
    throw 'Unit tests must pass without skipped or inconclusive results.'
}
