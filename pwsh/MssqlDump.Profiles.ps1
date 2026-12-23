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

function Get-MssqlPasswordKeystream([byte[]]$Nonce, [int]$Length) {
    $key = [Text.Encoding]::UTF8.GetBytes('mssqldump-local-profile-v1')
    $output = [byte[]]::new($Length)
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $offset = 0
        $counter = 0
        while ($offset -lt $Length) {
            $material = [byte[]]::new($key.Length + 16 + 4)
            [Array]::Copy($key, 0, $material, 0, $key.Length)
            [Array]::Copy($Nonce, 0, $material, $key.Length, 16)
            $material[$key.Length + 16] = [byte](($counter -shr 24) -band 255)
            $material[$key.Length + 17] = [byte](($counter -shr 16) -band 255)
            $material[$key.Length + 18] = [byte](($counter -shr 8) -band 255)
            $material[$key.Length + 19] = [byte]($counter -band 255)
            $block = $sha.ComputeHash($material)
            $take = [Math]::Min($block.Length, $Length - $offset)
            [Array]::Copy($block, 0, $output, $offset, $take)
            $offset += $take
            $counter++
        }
    } finally {
        $sha.Dispose()
    }
    return , $output
}

function ConvertTo-MssqlEncryptedPasswordWithNonce([string]$PlainText, [byte[]]$Nonce) {
    $plain = [Text.Encoding]::UTF8.GetBytes($PlainText)
    $stream = Get-MssqlPasswordKeystream -Nonce $Nonce -Length $plain.Length
    $cipher = [byte[]]::new($plain.Length)
    for ($i = 0; $i -lt $plain.Length; $i++) {
        $cipher[$i] = [byte]($plain[$i] -bxor $stream[$i])
    }
    $combined = [byte[]]::new($Nonce.Length + $cipher.Length)
    [Array]::Copy($Nonce, 0, $combined, 0, $Nonce.Length)
    [Array]::Copy($cipher, 0, $combined, $Nonce.Length, $cipher.Length)
    return [Convert]::ToHexString($combined).ToLowerInvariant()
}

function ConvertTo-MssqlEncryptedPassword([string]$PlainText) {
    if ([string]::IsNullOrEmpty($PlainText)) {
        throw 'Password must not be empty.'
    }
    $nonce = [byte[]]::new(16)
    [Security.Cryptography.RandomNumberGenerator]::Fill($nonce)
    return ConvertTo-MssqlEncryptedPasswordWithNonce -PlainText $PlainText -Nonce $nonce
}

function ConvertFrom-MssqlEncryptedPassword([string]$Value) {
    $invalid = 'Invalid encrypted password. Run encrypt-password again.'
    if ([string]::IsNullOrWhiteSpace($Value)) { throw $invalid }
    $text = $Value.Trim()
    if ($text.Length % 2 -ne 0 -or $text -notmatch '^[0-9a-fA-F]+$' -or $text.Length -lt 32) {
        throw $invalid
    }
    try {
        $raw = [Convert]::FromHexString($text)
    } catch {
        throw $invalid
    }
    $nonce = $raw[0..15]
    $cipher = if ($raw.Length -gt 16) { $raw[16..($raw.Length - 1)] } else { [byte[]]::new(0) }
    $stream = Get-MssqlPasswordKeystream -Nonce ([byte[]]$nonce) -Length $cipher.Length
    $plain = [byte[]]::new($cipher.Length)
    for ($i = 0; $i -lt $cipher.Length; $i++) {
        $plain[$i] = [byte]($cipher[$i] -bxor $stream[$i])
    }
    try {
        $password = [Text.UTF8Encoding]::new($false, $true).GetString($plain)
    } catch {
        throw $invalid
    }
    if ([string]::IsNullOrEmpty($password)) { throw $invalid }
    return $password
}

function Resolve-MssqlLegacyProfile([System.Text.Json.Nodes.JsonObject]$Entry, [string]$Database) {
    Assert-MssqlProfileDatabase $Database
    $hostName = Get-MssqlProfileText ($Entry['host'])
    $userName = Get-MssqlProfileText ($Entry['user'])
    $domainPresent = $Entry.ContainsKey('domain')
    $domainName = ''
    if ($domainPresent) {
        $domainName = Get-MssqlProfileText ($Entry['domain'])
        if ([string]::IsNullOrWhiteSpace($domainName)) {
            throw 'Invalid legacy MSSQL profile. Check type, host, port, user and password.'
        }
    }
    if ($Entry.ContainsKey('password') -and $Entry.ContainsKey('password_encrypted')) {
        throw 'Invalid legacy MSSQL profile. Specify either password or password_encrypted.'
    }
    if ($Entry.ContainsKey('password_encrypted')) {
        $encrypted = Get-MssqlProfileText ($Entry['password_encrypted'])
        if ([string]::IsNullOrWhiteSpace($encrypted)) {
            throw 'Invalid legacy MSSQL profile. Check password_encrypted.'
        }
        $password = ConvertFrom-MssqlEncryptedPassword $encrypted
    } else {
        $password = Get-MssqlProfileText ($Entry['password'])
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
    $result | Add-Member -NotePropertyName LegacyProfile -NotePropertyValue $true -Force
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
        $auth -cnotin 'windows', 'sql', 'windows-domain' -or !$domainValid -or
        $entry.ContainsKey('password') -or $entry.ContainsKey('vault') -or $entry.ContainsKey('secret')) {
        throw 'Invalid MSSQL profile. Check server and authentication settings.'
    }

    $credential = $null
    if ($auth -in 'sql', 'windows-domain') {
        $userName = Get-MssqlProfileText ($entry['user'])
        $encrypted = Get-MssqlProfileText ($entry['password_encrypted'])
        if ([string]::IsNullOrWhiteSpace($userName) -or [string]::IsNullOrWhiteSpace($encrypted)) {
            throw 'Invalid MSSQL profile. Specify user and password_encrypted.'
        }
        $password = ConvertFrom-MssqlEncryptedPassword $encrypted
        $securePassword = [securestring]::new()
        foreach ($character in $password.ToCharArray()) {
            $securePassword.AppendChar($character)
        }
        $securePassword.MakeReadOnly()
        $credential = [pscredential]::new($userName, $securePassword)
    } elseif ($entry.ContainsKey('user') -or $entry.ContainsKey('password_encrypted')) {
        throw 'Invalid MSSQL profile. Check server and authentication settings.'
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
