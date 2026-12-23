# Copyright © 2026 Andrej Fink (magicprinc)

<#
.SYNOPSIS
Tests named profile parsing, validation, and updates.
.DESCRIPTION
Run through build.ps1. The tests supply temporary profiles and credentials.
#>

BeforeAll {
    $sourceRoot = Split-Path -Parent $PSScriptRoot
    . (Join-Path $sourceRoot 'MssqlDump.Profiles.ps1')
    function Get-SecretVault {
        [CmdletBinding()]
        param()
        throw 'Unexpected real registry access.'
    }
    function Get-Secret {
        [CmdletBinding()]
        param([string]$Name, [string]$Vault)
        $null = $Name
        $null = $Vault
        throw 'Unexpected real secret access.'
    }
}

Describe 'MSSQL connection profiles' {
    BeforeEach {
        $script:profileFile = Join-Path $TestDrive ('credentials-' + [guid]::NewGuid().ToString('N') + '.json')
    }

    It 'reads a legacy SQL profile with a numeric or string TCP port (<Port>)' -TestCases @(
        @{ Port = '14330' }
        @{ Port = '"14330"' }
    ) {
        param($Port)
        $fixture = '{"old":{"type":"mssql","host":"sql.example.com","port":' + $Port +
        ',"user":"fixture-login","password":"2000-01-02T03:04:05Z","encrypt":"no"}}'
        [IO.File]::WriteAllText($script:profileFile, $fixture)

        $parameters = Resolve-MssqlProfile -Path $script:profileFile -Name 'old' -Database 'Fixture'
        $parameters.Server | Should -Be 'tcp:sql.example.com,14330'
        $parameters.Database | Should -Be 'Fixture'
        ($parameters.Credential.GetNetworkCredential().Password -ceq '2000-01-02T03:04:05Z') | Should -BeTrue
        $parameters.Count | Should -Be 4

        { Resolve-MssqlProfile -Path $script:profileFile -Name 'old' } | Should -Throw '*-Database*'
        [IO.File]::ReadAllText($script:profileFile) | Should -Be $fixture
    }

    It 'uses the database stored in a Windows profile and allows overriding it' {
        [IO.File]::WriteAllText($script:profileFile, '{"local":{"server":"lpc:.","database":"Fixture","auth":"windows"}}')

        $parameters = Resolve-MssqlProfile -Path $script:profileFile -Name 'local'
        $parameters.Database | Should -Be 'Fixture'
        $parameters.LocalWindowsAuth | Should -BeTrue
        $parameters.Credential | Should -BeNullOrEmpty
        (Resolve-MssqlProfile -Path $script:profileFile -Name 'local' -Database 'Replacement').Database | Should -Be 'Replacement'
    }

    It 'keeps SQL Server database names containing spaces in profiles' {
        [IO.File]::WriteAllText($script:profileFile, '{"local":{"server":"lpc:.","database":"Orders Archive","auth":"windows"}}')

        (Resolve-MssqlProfile -Path $script:profileFile -Name 'local').Database | Should -BeExactly 'Orders Archive'
        (Resolve-MssqlProfile -Path $script:profileFile -Name 'local' -Database 'Orders History').Database | Should -BeExactly 'Orders History'
    }

    It 'rejects a foreign vault reference or a mixed legacy profile before resolving a vault' {
        Mock Assert-MssqlProfileVault { throw 'Unexpected vault access.' }
        $fixture = '{"foreign":{"server":"db.example.com","database":"Fixture","auth":"sql","vault":"Local","secret":"unrelated"},"mixed":{"type":"mssql","auth":"sql"}}'
        [IO.File]::WriteAllText($script:profileFile, $fixture)

        { Resolve-MssqlProfile -Path $script:profileFile -Name 'foreign' } | Should -Throw '*credential reference*'
        { Resolve-MssqlProfile -Path $script:profileFile -Name 'mixed' -Database 'Fixture' } | Should -Throw '*mixes legacy*'
        Should -Invoke Assert-MssqlProfileVault -Times 0 -Exactly
    }

    It 'keeps values and types from existing records when adding a profile and refuses case-insensitive duplicates' {
        $fixture = '{"other":{"type":"postgres","settings":{"more":{"nested":{"date":"2000-01-02T03:04:05Z","flag":true}}}}}'
        [IO.File]::WriteAllText($script:profileFile, $fixture)
        $entry = [System.Text.Json.Nodes.JsonNode]::Parse('{"server":"lpc:.","database":"Fixture","auth":"windows"}')

        Add-MssqlProfile -Path $script:profileFile -Name 'local' -Entry $entry
        $saved = [IO.File]::ReadAllText($script:profileFile)
        $parsed = [System.Text.Json.Nodes.JsonNode]::Parse($saved)
        $parsed['other'].ToJsonString() | Should -Be ([System.Text.Json.Nodes.JsonNode]::Parse($fixture)['other'].ToJsonString())
        $parsed['local']['server'].GetValue[string]() | Should -Be 'lpc:.'
        {
            Add-MssqlProfile -Path $script:profileFile -Name 'LOCAL' -Entry ([System.Text.Json.Nodes.JsonObject]::new())
        } | Should -Throw '*already exists*'
        [IO.File]::ReadAllText($script:profileFile) | Should -Be $saved
        @(Get-ChildItem -LiteralPath $TestDrive -Filter '.credentials-*.tmp' -Force).Count | Should -Be 0
    }

    It 'preserves malformed input and shows a fixed error when the config cannot be parsed' {
        $fixture = '[{"marker":"private-value"}]'
        [IO.File]::WriteAllText($script:profileFile, $fixture)

        { Resolve-MssqlProfile -Path $script:profileFile -Name 'missing' } | Should -Throw 'Cannot read credentials.json.*'
        [IO.File]::ReadAllText($script:profileFile) | Should -Be $fixture
    }

    It 'rejects duplicate JSON keys in the selected record without echoing them' {
        $fixture = '{"ambiguous":{"json-sentinel":1,"json-sentinel":2,"server":"lpc:.","database":"Fixture","auth":"windows"}}'
        [IO.File]::WriteAllText($script:profileFile, $fixture)

        { Resolve-MssqlProfile -Path $script:profileFile -Name 'ambiguous' } |
            Should -Throw 'MSSQL profile not found or invalid in credentials.json.'
    }

    It 'rejects a credential reference with a trailing line break before loading the vault' {
        Mock Assert-MssqlProfileVault { throw 'Unexpected vault access.' }
        $fixture = '{"bad":{"server":"sql.example.com","database":"Fixture","auth":"sql","vault":"Local","secret":"mssqldump-profile-0123456789abcdef0123456789abcdef\n"}}'
        [IO.File]::WriteAllText($script:profileFile, $fixture)

        { Resolve-MssqlProfile -Path $script:profileFile -Name 'bad' } | Should -Throw '*credential reference*'
        Should -Invoke Assert-MssqlProfileVault -Times 0 -Exactly
    }

    It 'rejects a matching vault name when only another registration uses SecretStore' {
        Mock Import-Module {} -ParameterFilter { $Name -eq 'Microsoft.PowerShell.SecretManagement' }
        Mock Get-SecretVault {
            [pscustomobject]@{ Name = 'Local*'; ModuleName = 'UnrelatedVault'; ModulePath = 'unrelated' }
            [pscustomobject]@{ Name = 'LocalOne'; ModuleName = 'Microsoft.PowerShell.SecretStore'; ModulePath = 'approved' }
        }
        Mock Get-Module { throw 'Unexpected vault module lookup.' } -ParameterFilter { $Name -contains 'approved' }

        { Assert-MssqlProfileVault -Name 'Local*' } | Should -Throw '*exact vault name*'
        Should -Invoke Get-Module -Times 0 -Exactly -ParameterFilter { $Name -contains 'approved' }
    }

    It 'coordinates concurrent profile additions for <Scenario>' -TestCases @(
        @{ Scenario = 'distinct names'; SecondName = 'second'; Count = 2 }
        @{ Scenario = 'the same name'; SecondName = 'FIRST'; Count = 1 }
    ) {
        param($Scenario, $SecondName, $Count)
        $null = $Scenario
        $readyGate = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $helper = Join-Path $sourceRoot 'MssqlDump.Profiles.ps1'
        $writeProfile = {
            param($HelperPath, $ProfileFile, $Name, $Gate, $Worker)
            $ErrorActionPreference = 'Stop'
            . $HelperPath
            $lockProfile = (Get-Command Open-MssqlProfileLock).ScriptBlock
            $script:readyMarker = "$Gate-$Worker.ready"
            $script:releaseMarker = "$Gate.go"
            function Open-MssqlProfileLock([string]$Path) {
                [IO.File]::WriteAllText($script:readyMarker, '')
                $late = [Diagnostics.Stopwatch]::StartNew()
                while (![IO.File]::Exists($script:releaseMarker)) {
                    if ($late.Elapsed.TotalSeconds -ge 15) { throw 'Test lock barrier timed out.' }
                    Start-Sleep -Milliseconds 20
                }
                & $lockProfile $Path
            }

            try {
                Add-MssqlProfile -Path $ProfileFile -Name $Name -Entry ([System.Text.Json.Nodes.JsonObject]::new())
                'saved'
            } catch {
                if ($_.Exception.Message -ne 'A profile with this name already exists.') { throw }
                'duplicate'
            }
        }

        $jobs = @()
        try {
            $jobs += Start-Job -ScriptBlock $writeProfile -ArgumentList $helper, $script:profileFile, 'first', $readyGate, 1
            $jobs += Start-Job -ScriptBlock $writeProfile -ArgumentList $helper, $script:profileFile, $SecondName, $readyGate, 2
            $timer = [Diagnostics.Stopwatch]::StartNew()
            while (@(Get-ChildItem -LiteralPath $TestDrive -Filter "$(Split-Path -Leaf $readyGate)-*.ready").Count -lt 2) {
                if ($timer.Elapsed.TotalSeconds -ge 15) { throw 'Both writers must reach the lock barrier.' }
                Start-Sleep -Milliseconds 20
            }
            [IO.File]::WriteAllText("$readyGate.go", '')
            $finished = @(Wait-Job -Job $jobs -Timeout 15)
            $finished.Count | Should -Be 2
            $results = @(Receive-Job -Job $jobs -ErrorAction Stop)
            $results.Where({ $_ -eq 'saved' }).Count | Should -Be $Count
            $results.Where({ $_ -eq 'duplicate' }).Count | Should -Be (2 - $Count)
            (Read-MssqlProfileMap -Path $script:profileFile).Count | Should -Be $Count
        } finally {
            $jobs | Stop-Job
            $jobs | Remove-Job
        }
    }
}

Describe 'MSSQL Windows domain profiles' {
    BeforeAll {
        $sourceRoot = Split-Path -Parent $PSScriptRoot
        . (Join-Path $sourceRoot 'MssqlDump.Profiles.ps1')
        . (Join-Path $sourceRoot 'MssqlDump.Common.ps1')
    }

    BeforeEach {
        $script:profileFile = Join-Path $TestDrive ('domain-' + [guid]::NewGuid().ToString('N') + '.json')
    }

    It 'reads a legacy domain profile and exposes Windows domain auth fields' {
        $fixture = '{"prod":{"type":"mssql","host":"sql.example.com","port":1433,"user":"fixture-user","password":"fixture-password","domain":"EXAMPLE"}}'
        [IO.File]::WriteAllText($script:profileFile, $fixture)

        $parameters = Resolve-MssqlProfile -Path $script:profileFile -Name 'prod' -Database 'Fixture'
        $parameters.Server | Should -Be 'tcp:sql.example.com,1433'
        $parameters.WindowsDomainAuth | Should -BeTrue
        $parameters.WindowsDomain | Should -Be 'EXAMPLE'
        $parameters.LocalWindowsAuth | Should -BeFalse
        ($parameters.Credential.GetNetworkCredential().Password -ceq 'fixture-password') | Should -BeTrue
    }

    It 'rejects an empty or non-string legacy domain' {
        foreach ($domain in @('""', 'null', '123', '"   "')) {
            $fixture = '{"prod":{"type":"mssql","host":"sql.example.com","port":1433,"user":"fixture-user","password":"fixture-password","domain":' + $domain + '}}'
            [IO.File]::WriteAllText($script:profileFile, $fixture)
            { Resolve-MssqlProfile -Path $script:profileFile -Name 'prod' -Database 'Fixture' } | Should -Throw '*Invalid legacy MSSQL profile*'
        }
    }

    It 'resolves a windows-domain profile credential from SecretStore' {
        Mock Assert-MssqlProfileVault {}
        Mock Get-Secret {
            $secure = [securestring]::new()
            foreach ($character in 'fixture-password'.ToCharArray()) { $secure.AppendChar($character) }
            $secure.MakeReadOnly()
            [pscredential]::new('EXAMPLE\fixture-user', $secure)
        }
        $fixture = '{"remote":{"server":"tcp:sql.example.com,1433","database":"Orders","auth":"windows-domain","domain":"EXAMPLE","vault":"LocalVault","secret":"mssqldump-profile-0123456789abcdef0123456789abcdef"}}'
        [IO.File]::WriteAllText($script:profileFile, $fixture)

        $parameters = Resolve-MssqlProfile -Path $script:profileFile -Name 'remote'
        $parameters.WindowsDomainAuth | Should -BeTrue
        $parameters.WindowsDomain | Should -Be 'EXAMPLE'
        $parameters.LocalWindowsAuth | Should -BeFalse
        $parameters.Credential.UserName | Should -Be 'EXAMPLE\fixture-user'
        Should -Invoke Assert-MssqlProfileVault -Times 1 -Exactly
    }

    It 'rejects a domain field on SQL or current Windows profiles' {
        $fixture = '{"sql":{"server":"sql.example.com","database":"Fixture","auth":"sql","domain":"EXAMPLE","vault":"Local","secret":"mssqldump-profile-0123456789abcdef0123456789abcdef"},"local":{"server":"lpc:.","database":"Fixture","auth":"windows","domain":"EXAMPLE"}}'
        [IO.File]::WriteAllText($script:profileFile, $fixture)

        { Resolve-MssqlProfile -Path $script:profileFile -Name 'sql' } | Should -Throw '*Invalid MSSQL profile*'
        { Resolve-MssqlProfile -Path $script:profileFile -Name 'local' } | Should -Throw '*Invalid MSSQL profile*'
    }

    It 'splits DOMAIN\user, UPN and explicit domain identities' {
        $qualified = Resolve-MssqlWindowsIdentity -UserName 'EXAMPLE\fixture-user' -Domain ''
        $qualified.User | Should -Be 'fixture-user'
        $qualified.Domain | Should -Be 'EXAMPLE'

        $upn = Resolve-MssqlWindowsIdentity -UserName 'fixture-user@example.com' -Domain 'IGNORED'
        $upn.User | Should -Be 'fixture-user@example.com'
        $upn.Domain | Should -Be ''

        $plain = Resolve-MssqlWindowsIdentity -UserName 'fixture-user' -Domain 'EXAMPLE'
        $plain.User | Should -Be 'fixture-user'
        $plain.Domain | Should -Be 'EXAMPLE'

        { Resolve-MssqlWindowsIdentity -UserName 'EXAMPLE\fixture-user' -Domain 'OTHER' } | Should -Throw '*does not match*'
        { Resolve-MssqlWindowsIdentity -UserName 'EXAMPLE\' -Domain '' } | Should -Throw '*DOMAIN\user*'
    }
}
