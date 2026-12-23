# Copyright © 2026 Andrej Fink (magicprinc)

<#
.SYNOPSIS
Loads and resolves named SQL Server connection profiles.
.DESCRIPTION
The wizard loads this file before saving profiles. The exporter loads it when
-Profile is supplied, then uses the resolved settings to connect.
#>

#requires -Version 7.3

function Get-MssqlProfilePath {
    Join-Path $HOME '.config/fink/mssqldump/credentials.json'
}

function Read-MssqlProfileMap([string]$Path, [switch]$AllowMissing) {
    if ($AllowMissing -and !(Test-Path -LiteralPath $Path)) {
        return , ([System.Text.Json.Nodes.JsonObject]::new())
    }

    try {
        $options = [System.Text.Json.JsonDocumentOptions]::new()
        $options.CommentHandling = [System.Text.Json.JsonCommentHandling]::Skip
        $options.AllowTrailingCommas = $true
        # Keep untouched JSON values intact, including date-shaped legacy passwords.
        $profiles = [System.Text.Json.Nodes.JsonNode]::Parse([IO.File]::ReadAllText($Path), $null, $options).AsObject()
        $null = $profiles.ContainsKey('')
        return , $profiles
    } catch {
        throw 'Cannot read credentials.json. Check that it exists and contains a JSON object with unique profile names.'
    }
}

function Get-MssqlProfileText([System.Text.Json.Nodes.JsonNode]$Node) {
    $value = ''
    if ($Node -is [System.Text.Json.Nodes.JsonValue] -and $Node.TryGetValue[string]([ref]$value)) {
        return $value
    }
    return ''
}

function Assert-MssqlProfileDatabase([string]$Database) {
    if ([string]::IsNullOrWhiteSpace($Database) -or $Database.Length -gt 128) {
        throw 'Specify a valid database name with -Database or in the profile.'
    }
}

function Assert-MssqlProfileVault([string]$Name) {
    if ([string]::IsNullOrWhiteSpace($Name)) {
        throw 'Specify the name of a registered local SecretStore vault.'
    }

    try {
        Import-Module Microsoft.PowerShell.SecretManagement -RequiredVersion 1.1.2 -ErrorAction Stop
        $matchesByName = @(Get-SecretVault -ErrorAction Stop | Where-Object Name -CEQ $Name)
        if ($matchesByName.Count -eq 1 -and $matchesByName[0].ModuleName -ceq 'Microsoft.PowerShell.SecretStore') {
            # SecretManagement resolves the vault from its registered module directory.
            $module = Get-Module -ListAvailable -Name $matchesByName[0].ModulePath | Sort-Object Version -Descending | Select-Object -First 1
            if ($module.Name -ceq 'Microsoft.PowerShell.SecretStore' -and $module.Version -eq [version]'1.0.6') {
                return
            }
        }
    } catch {
        throw 'Cannot open the local SecretStore registration. Check the vault name and the module versions in README.md.'
    }
    throw 'Select an exact vault name registered with Microsoft.PowerShell.SecretStore.'
}

function Resolve-MssqlLegacyProfile([System.Text.Json.Nodes.JsonObject]$Entry, [string]$Database) {
    Assert-MssqlProfileDatabase $Database
    $hostName = Get-MssqlProfileText ($Entry['host'])
    $userName = Get-MssqlProfileText ($Entry['user'])
    $password = Get-MssqlProfileText ($Entry['password'])
    $domainPresent = $Entry.ContainsKey('domain')
    $domainName = ''
    if ($domainPresent) {
        $domainName = Get-MssqlProfileText ($Entry['domain'])
        if ([string]::IsNullOrWhiteSpace($domainName)) {
            throw 'Invalid legacy MSSQL profile. Check type, host, port, user and password.'
        }
    }
    $port = 0

    if ((Get-MssqlProfileText ($Entry['type'])) -ne 'mssql' -or
        $hostName -notmatch '^[A-Za-z0-9][A-Za-z0-9.-]*$' -or
        ![int]::TryParse([string]$Entry['port'], [ref]$port) -or $port -lt 1 -or $port -gt 65535 -or
        [string]::IsNullOrWhiteSpace($userName) -or [string]::IsNullOrWhiteSpace($password)) {
        throw 'Invalid legacy MSSQL profile. Check type, host, port, user and password.'
    }

    $securePassword = [securestring]::new()
    foreach ($character in $password.ToCharArray()) {
        $securePassword.AppendChar($character)
    }
    $securePassword.MakeReadOnly()

    $result = @{
        Server           = "tcp:${hostName},$port"
        Database         = $Database
        Credential       = [pscredential]::new($userName, $securePassword)
        LocalWindowsAuth = $false
    }
    if ($domainPresent) {
        $result.WindowsDomainAuth = $true
        $result.WindowsDomain = $domainName
    }
    return $result
}

function Resolve-MssqlProfile([string]$Path, [string]$Name, [string]$Database) {
    $profiles = Read-MssqlProfileMap -Path $Path
    try {
        $entry = $profiles[$Name].AsObject()
        $isLegacy = $entry.ContainsKey('type')
    } catch {
        throw 'MSSQL profile not found or invalid in credentials.json.'
    }

    if ($isLegacy) {
        if ($entry.ContainsKey('auth') -or $entry.ContainsKey('server') -or
            $entry.ContainsKey('vault') -or $entry.ContainsKey('secret')) {
            throw 'MSSQL profile mixes legacy and current connection settings.'
        }
        return Resolve-MssqlLegacyProfile -Entry $entry -Database $Database
    }

    if (!$Database) {
        $Database = Get-MssqlProfileText ($entry['database'])
    }
    Assert-MssqlProfileDatabase $Database
    $serverName = Get-MssqlProfileText ($entry['server'])
    $auth = Get-MssqlProfileText ($entry['auth'])
    $domainPresent = $entry.ContainsKey('domain')
    $domainName = ''
    $domainValid = $true
    if ($domainPresent) {
        $domainName = Get-MssqlProfileText ($entry['domain'])
        if ($auth -ne 'windows-domain' -or [string]::IsNullOrWhiteSpace($domainName)) {
            $domainValid = $false
        }
    }
    if ([string]::IsNullOrWhiteSpace($serverName) -or $serverName.Contains(';') -or
        $auth -notin 'windows', 'sql', 'windows-domain' -or $entry.ContainsKey('password') -or !$domainValid) {
        throw 'Invalid MSSQL profile. Check server and authentication settings.'
    }

    $credential = $null
    if ($auth -in 'sql', 'windows-domain') {
        $vaultName = Get-MssqlProfileText ($entry['vault'])
        $secretName = Get-MssqlProfileText ($entry['secret'])
        if ($secretName -cnotmatch '\Amssqldump-profile-[0-9a-f]{32}\z') {
            throw 'Invalid mssqldump credential reference.'
        }

        Assert-MssqlProfileVault $vaultName
        try {
            $credential = Get-Secret -Name $secretName -Vault $vaultName -ErrorAction Stop
        } catch {
            throw 'Cannot read the mssqldump credential. Check that the selected SecretStore is available and unlocked.'
        }
        if ($credential -isnot [pscredential]) {
            throw 'The mssqldump credential is missing or has the wrong type.'
        }
    }

    $result = @{
        Server           = $serverName
        Database         = $Database
        Credential       = $credential
        LocalWindowsAuth = ($auth -eq 'windows' -and $serverName -ieq 'lpc:.')
    }
    if ($auth -eq 'windows-domain') {
        $result.WindowsDomainAuth = $true
        $result.WindowsDomain = $domainName
    }
    return $result
}

function Assert-MssqlProfileNameAvailable([System.Text.Json.Nodes.JsonObject]$Profiles, [string]$Name) {
    foreach ($entry in $Profiles) {
        if ($entry.Key -ieq $Name) {
            throw 'A profile with this name already exists.'
        }
    }
}

function Open-MssqlProfileLock([string]$Path) {
    $timer = [Diagnostics.Stopwatch]::StartNew()
    while ($true) {
        try {
            return [IO.File]::Open($Path, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::Write, [IO.FileShare]::None)
        } catch [IO.IOException] {
            if ($timer.ElapsedMilliseconds -ge 3000) {
                throw 'Cannot lock credentials.json. Close other profile writers and retry.'
            }
            Start-Sleep -Milliseconds 50
        } catch [UnauthorizedAccessException] {
            throw 'Cannot open the profile lock for writing.'
        }
    }
}

function Add-MssqlProfile([string]$Path, [string]$Name, [System.Text.Json.Nodes.JsonNode]$Entry) {
    $directory = [IO.Path]::GetDirectoryName($Path)
    if ($IsWindows) {
        $null = [IO.Directory]::CreateDirectory($directory)
    } else {
        $null = [IO.Directory]::CreateDirectory($directory, 'UserRead, UserWrite, UserExecute')
    }

    $lock = Open-MssqlProfileLock (Join-Path $directory 'credentials.lock')
    $tempPath = Join-Path $directory ('.credentials-' + [guid]::NewGuid().ToString('N') + '.tmp')
    $ownsTemp = $false
    try {
        $exists = Test-Path -LiteralPath $Path
        $profiles = Read-MssqlProfileMap -Path $Path -AllowMissing
        Assert-MssqlProfileNameAvailable -Profiles $profiles -Name $Name
        $profiles.Add($Name, $Entry)

        $fileOptions = [IO.FileStreamOptions]::new()
        $fileOptions.Mode = [IO.FileMode]::CreateNew
        $fileOptions.Access = [IO.FileAccess]::Write
        if (!$IsWindows) {
            $fileOptions.UnixCreateMode = 'UserRead, UserWrite'
        }
        $file = [IO.File]::Open($tempPath, $fileOptions)
        $ownsTemp = $true
        $file.Dispose()
        if ($IsWindows -and $exists) {
            # Apply the existing ACL before writing legacy values to the temporary file.
            Get-Acl -LiteralPath $Path -ErrorAction Stop | Set-Acl -LiteralPath $tempPath -ErrorAction Stop
        }
        $file = [IO.File]::Open($tempPath, [IO.FileMode]::Open, [IO.FileAccess]::Write, [IO.FileShare]::None)
        try {
            $jsonOptions = [System.Text.Json.JsonSerializerOptions]::new()
            $jsonOptions.WriteIndented = $true
            $bytes = [Text.Encoding]::UTF8.GetBytes($profiles.ToJsonString($jsonOptions) + [Environment]::NewLine)
            $file.Write($bytes, 0, $bytes.Length)
        } finally {
            $file.Dispose()
        }
        [IO.File]::Move($tempPath, $Path, $exists)
        $ownsTemp = $false
    } finally {
        if ($ownsTemp) {
            try {
                [IO.File]::Delete($tempPath)
            } catch {
                Write-Warning 'The temporary credentials file could not be removed.' -WarningAction Continue
            }
        }
        $lock.Dispose()
    }
}
