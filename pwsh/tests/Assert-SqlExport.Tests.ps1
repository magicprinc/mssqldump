# Copyright © 2026 Andrej Fink (magicprinc)

<#
.SYNOPSIS
Tests which file differences the SQL export comparison detects.
.DESCRIPTION
Run through build.ps1. These tests use small temporary files.
#>

BeforeAll {
    . (Join-Path $PSScriptRoot 'Assert-SqlExport.ps1')
}

Describe 'Reference SQL export comparison' {
    BeforeEach {
        $caseRoot = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $reference = Join-Path $caseRoot 'reference'
        $actual = Join-Path $caseRoot 'actual'
        $null = [IO.Directory]::CreateDirectory((Join-Path $reference 'view'))
        $null = [IO.Directory]::CreateDirectory((Join-Path $actual 'view'))
        [IO.File]::WriteAllText((Join-Path $reference 'view/a.sql'), "SELECT 1;`n")
    }

    It 'accepts the same relative path and bytes' {
        [IO.File]::WriteAllText((Join-Path $actual 'view/a.sql'), "SELECT 1;`n")
        { Assert-SqlExport -Expected $reference -Actual $actual } | Should -Not -Throw
    }

    It 'rejects <CaseName> and reports the affected relative path' -ForEach @(
        @{CaseName = 'an absent file'; Files = @{}; Message = '*Missing: view/a.sql*' }
        @{CaseName = 'an extra file'; Files = @{'view/a.sql' = "SELECT 1;`n"; 'extra.sql' = '' }; Message = '*Added: extra.sql*' }
        @{CaseName = 'a case-only path change'; Files = @{'view/A.sql' = "SELECT 1;`n" }; Message = '*Missing: view/a.sql*Added: view/A.sql*' }
        @{CaseName = 'a single changed byte'; Files = @{'view/a.sql' = "SELECT 2;`n" }; Message = '*Changed: view/a.sql*' }
        @{CaseName = 'different line endings'; Files = @{'view/a.sql' = "SELECT 1;`r`n" }; Message = '*Changed: view/a.sql*' }
    ) {
        foreach ($path in $Files.Keys) { [IO.File]::WriteAllText((Join-Path $actual $path), $Files[$path]) }
        { Assert-SqlExport -Expected $reference -Actual $actual } | Should -Throw $Message
    }

    It 'accepts and compares a sql.defer companion' {
        [IO.File]::WriteAllText((Join-Path $actual 'view/a.sql'), "SELECT 1;`n")
        [IO.File]::WriteAllText((Join-Path $reference 'view/a.sql.defer'), "ALTER TABLE x;`n")
        [IO.File]::WriteAllText((Join-Path $actual 'view/a.sql.defer'), "ALTER TABLE x;`n")
        { Assert-SqlExport -Expected $reference -Actual $actual } | Should -Not -Throw
        [IO.File]::WriteAllText((Join-Path $actual 'view/a.sql.defer'), "ALTER TABLE y;`n")
        { Assert-SqlExport -Expected $reference -Actual $actual } | Should -Throw '*Changed: view/a.sql.defer*'
    }

    It 'rejects a hidden extra SQL file' {
        [IO.File]::WriteAllText((Join-Path $actual 'view/a.sql'), "SELECT 1;`n")
        $hidden = Join-Path $actual '.extra.sql'
        [IO.File]::WriteAllText($hidden, '')
        if ($IsWindows) { [IO.File]::SetAttributes($hidden, [IO.FileAttributes]::Hidden) }
        { Assert-SqlExport -Expected $reference -Actual $actual } | Should -Throw '*Added: .extra.sql*'
    }

    It 'refuses a missing or empty reference' {
        $empty = Join-Path $TestDrive 'empty'
        { Assert-SqlExport -Expected $empty -Actual $actual } | Should -Throw '*Missing reference SQL export*'
        $null = [IO.Directory]::CreateDirectory($empty)
        { Assert-SqlExport -Expected $empty -Actual $actual } | Should -Throw '*Reference SQL export is empty*'
    }
}
