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

    It 'encrypts and decrypts passwords with the fixed test vector' {
        $encrypted = ConvertTo-MssqlEncryptedPassword 'P@ss слово 123'
        $encrypted.Length | Should -BeGreaterOrEqual 48
        (ConvertFrom-MssqlEncryptedPassword $encrypted) | Should -BeExactly 'P@ss слово 123'
        (ConvertFrom-MssqlEncryptedPassword '000102030405060708090a0b0c0d0e0fd3315e8ac477ff920dde38d4875bef78') |
            Should -BeExactly 'fixture-password'
        (ConvertFrom-MssqlEncryptedPassword '000102030405060708090a0b0c0d0e0f65c7662f31d5246fc66ec78a168116f486a99202a6fb1469058dd0a32f9d32d0d92d44') |
            Should -BeExactly 'П@роль-测试-1234567890abcdef'
        { ConvertTo-MssqlEncryptedPassword '' } | Should -Throw '*Password must not be empty*'
        foreach ($bad in '', 'abc', 'zz', '00', ('0' * 32)) {
            { ConvertFrom-MssqlEncryptedPassword $bad } | Should -Throw '*Invalid encrypted password*'
        }
    }

    It 'resolves SQL and windows-domain profiles with encrypted passwords' {
        $encrypted = ConvertTo-MssqlEncryptedPassword 'fixture-password'
        $fixture = '{"sql":{"server":"tcp:sql.example.com,1433","database":"Orders","auth":"sql","user":"fixture-login","password_encrypted":"' + $encrypted + '"},"domain":{"server":"tcp:sql.example.com,1433","database":"Orders","auth":"windows-domain","domain":"EXAMPLE","user":"EXAMPLE\\fixture-user","password_encrypted":"' + $encrypted + '"}}'
        [IO.File]::WriteAllText($script:profileFile, $fixture)

        $sql = Resolve-MssqlProfile -Path $script:profileFile -Name 'sql'
        $sql.Credential.UserName | Should -Be 'fixture-login'
        ($sql.Credential.GetNetworkCredential().Password -ceq 'fixture-password') | Should -BeTrue
        ($sql.LocalWindowsAuth) | Should -BeFalse
        ($sql.ContainsKey('WindowsDomainAuth')) | Should -BeFalse

        $domain = Resolve-MssqlProfile -Path $script:profileFile -Name 'domain'
        $domain.Credential.UserName | Should -Be 'EXAMPLE\fixture-user'
        ($domain.Credential.GetNetworkCredential().Password -ceq 'fixture-password') | Should -BeTrue
        $domain.WindowsDomainAuth | Should -BeTrue
        $domain.WindowsDomain | Should -Be 'EXAMPLE'
        $domain.LocalWindowsAuth | Should -BeFalse
    }

    It 'reads a legacy profile with encrypted password and rejects both password fields' {
        $encrypted = ConvertTo-MssqlEncryptedPassword 'fixture-password'
        $fixture = '{"old":{"type":"mssql","host":"sql.example.com","port":1433,"user":"fixture-user","password_encrypted":"' + $encrypted + '"}}'
        [IO.File]::WriteAllText($script:profileFile, $fixture)
        $parameters = Resolve-MssqlProfile -Path $script:profileFile -Name 'old' -Database 'Fixture'
        ($parameters.Credential.GetNetworkCredential().Password -ceq 'fixture-password') | Should -BeTrue

        $both = '{"old":{"type":"mssql","host":"sql.example.com","port":1433,"user":"fixture-user","password":"plain","password_encrypted":"' + $encrypted + '"}}'
        [IO.File]::WriteAllText($script:profileFile, $both)
        { Resolve-MssqlProfile -Path $script:profileFile -Name 'old' -Database 'Fixture' } |
            Should -Throw '*either password or password_encrypted*'
    }

    It 'rejects removed SecretStore fields, invalid encrypted passwords and mixed legacy profiles' {
        $fixture = '{"removed":{"server":"db.example.com","database":"Fixture","auth":"sql","vault":"Local","secret":"unrelated"},"mixed":{"type":"mssql","auth":"sql"},"bad":{"server":"db.example.com","database":"Fixture","auth":"sql","user":"fixture-login","password_encrypted":"not-hex"},"upper":{"server":"db.example.com","database":"Fixture","auth":"SQL","user":"fixture-login","password_encrypted":"not-hex"}}'
        [IO.File]::WriteAllText($script:profileFile, $fixture)

        { Resolve-MssqlProfile -Path $script:profileFile -Name 'removed' } | Should -Throw '*Invalid MSSQL profile*'
        { Resolve-MssqlProfile -Path $script:profileFile -Name 'mixed' -Database 'Fixture' } | Should -Throw '*mixes legacy*'
        { Resolve-MssqlProfile -Path $script:profileFile -Name 'bad' } | Should -Throw '*Invalid encrypted password*'
        { Resolve-MssqlProfile -Path $script:profileFile -Name 'upper' } | Should -Throw '*Invalid MSSQL profile*'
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

Describe 'MSSQL password encryption command' {
    BeforeAll {
        $sourceRoot = Split-Path -Parent $PSScriptRoot
        . (Join-Path $sourceRoot 'MssqlDump.Profiles.ps1')
        $script:encryptScript = Join-Path $sourceRoot 'Encrypt-MssqlDumpPassword.ps1'
    }

    It 'encrypts an explicit password and prompts when Password is omitted' {
        $explicit = & $script:encryptScript -Password 'fixture-password'
        (ConvertFrom-MssqlEncryptedPassword $explicit) | Should -BeExactly 'fixture-password'
        { & $script:encryptScript -Password '' } | Should -Throw '*Password must not be empty*'

        $secure = [securestring]::new()
        foreach ($character in 'П@роль-测试-1234567890abcdef'.ToCharArray()) { $secure.AppendChar($character) }
        $secure.MakeReadOnly()
        Mock Read-Host { $secure }
        $prompted = & $script:encryptScript
        (ConvertFrom-MssqlEncryptedPassword $prompted) | Should -BeExactly 'П@роль-测试-1234567890abcdef'
        Should -Invoke Read-Host -Times 1 -Exactly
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

    It 'rejects a domain field on SQL or current Windows profiles' {
        $encrypted = ConvertTo-MssqlEncryptedPassword 'fixture-password'
        $fixture = '{"sql":{"server":"sql.example.com","database":"Fixture","auth":"sql","domain":"EXAMPLE","user":"fixture-user","password_encrypted":"' + $encrypted + '"},"local":{"server":"lpc:.","database":"Fixture","auth":"windows","domain":"EXAMPLE"}}'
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
