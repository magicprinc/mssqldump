# Copyright © 2026 Andrej Fink (magicprinc)

<#
.SYNOPSIS
Tests database.settings output and the lightweight package validator.
.DESCRIPTION
Run through build.ps1. The tests do not connect to SQL Server.
#>

BeforeAll {
    $sourceRoot = Split-Path -Parent $PSScriptRoot
    . (Join-Path $sourceRoot 'Write-MssqlInstall.ps1')
    $module = @(
        Get-Module -Name SqlServer
        Get-Module -ListAvailable -Name SqlServer
    ) | Where-Object Version -EQ ([version]'22.4.5.1') | Select-Object -First 1
    if (!$module) {
        throw 'Official SqlServer module 22.4.5.1 is required for these tests.'
    }
    $scriptDomPath = Join-Path $module.ModuleBase 'coreclr/Microsoft.SqlServer.TransactSql.ScriptDom.dll'
    $script:validator = Join-Path $sourceRoot 'Test-MssqlDumpPackage.ps1'

    function Add-TestPackage([string]$Root, $Context) {
        $null = [IO.Directory]::CreateDirectory($Root)
        $objects = @(
            [pscustomobject]@{
                Path = 'table/dbo.Items.Table.sql'; Folder = 'table'; Schema = 'dbo'; Rank = 0
                Urn = [pscustomobject]@{ Type = 'Table' }
                Sql = "CREATE TABLE dbo.Items (Id int NOT NULL);`nGO`n"
            }
        )
        $null = Write-MssqlInstall -DumpPath $Root -SourceDatabase 'Fixture' -ScriptDomPath $scriptDomPath `
            -SourceObjects $objects -DiagnosticContext $Context
        $Root
    }
}

Describe 'Package validator and database.settings' {
    It 'writes database.settings and validates a package without applying settings' {
        $package = Join-Path $TestDrive 'settings-package'
        $context = [pscustomobject]@{
            Collation          = 'Cyrillic_General_CI_AS'
            CompatibilityLevel = 150
            FileGroups         = @(
                [pscustomobject]@{ Name = 'PRIMARY'; Type = 'ROWS_FILEGROUP' }
                [pscustomobject]@{ Name = 'ItemsXtp'; Type = 'MEMORY_OPTIMIZED_DATA_FILEGROUP' }
            )
        }
        $null = Add-TestPackage -Root $package -Context $context
        $expected = @(
            '{'
            '  "collation": "Cyrillic_General_CI_AS",'
            '  "compatibility_level": 150,'
            '  "filegroups": ['
            '    {'
            '      "name": "PRIMARY",'
            '      "type": "ROWS_FILEGROUP"'
            '    },'
            '    {'
            '      "name": "ItemsXtp",'
            '      "type": "MEMORY_OPTIMIZED_DATA_FILEGROUP"'
            '    }'
            '  ]'
            '}'
        ) -join "`n"
        [IO.File]::ReadAllText((Join-Path $package 'database.settings')) | Should -BeExactly ($expected + "`n")
        $install = [IO.File]::ReadAllText((Join-Path $package 'Install.sql'))
        $install | Should -Not -Match 'database\.settings|compatibility_level|CREATE DATABASE'
        $output = & $script:validator -Path $package -ModulePath (Join-Path $module.ModuleBase 'SqlServer.psd1')
        ($output -join ' ') | Should -Match 'Valid package:'
    }

    It 'reports settings, include and syntax problems' {
        $context = [pscustomobject]@{ Collation = ''; CompatibilityLevel = $null; FileGroups = @() }
        $package = Join-Path $TestDrive 'invalid-settings'
        $null = Add-TestPackage -Root $package -Context $context
        [IO.File]::WriteAllText((Join-Path $package 'database.settings'), '{"collation":1,"compatibility_level":true,"filegroups":[{"name":"A","type":""},{"name":"A","type":"X"}]}')
        { & $script:validator -Path $package -ModulePath (Join-Path $module.ModuleBase 'SqlServer.psd1') } | Should -Throw '*collation must be a string*'

        $package = Join-Path $TestDrive 'invalid-include'
        $null = Add-TestPackage -Root $package -Context $context
        $installPath = Join-Path $package 'Install.sql'
        $text = [IO.File]::ReadAllText($installPath).Replace(':r "table/dbo.Items.Table.sql"', ':r "../outside.sql"')
        [IO.File]::WriteAllText($installPath, $text)
        { & $script:validator -Path $package -ModulePath (Join-Path $module.ModuleBase 'SqlServer.psd1') } | Should -Throw '*unsafe include path*'

        $package = Join-Path $TestDrive 'syntax-error'
        $null = Add-TestPackage -Root $package -Context $context
        [IO.File]::WriteAllText((Join-Path $package 'table/dbo.Items.Table.sql'), "CREATE TABLE dbo.Items (Id int NOT NULL;`nGO`n")
        { & $script:validator -Path $package -ModulePath (Join-Path $module.ModuleBase 'SqlServer.psd1') } | Should -Throw '*ScriptDom error*'
    }
}
