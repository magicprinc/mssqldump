# Copyright © 2026 Andrej Fink (magicprinc)

<#
.SYNOPSIS
Validates a generated SQL Server schema package without installing it.
.DESCRIPTION
Checks Install.sql include integrity, database.settings shape, and ScriptDom
parsing. It does not connect to SQL Server and does not apply database settings.
.EXAMPLE
./Test-MssqlDumpPackage.ps1 -Path './mssqldump/Orders'
#>

#requires -Version 7.3
[CmdletBinding()]
param(
    [Parameter(Mandatory, Position = 0)][string]$Path,
    [string]$ModulePath
)

$ErrorActionPreference = 'Stop'
$rootItem = Get-Item -LiteralPath $Path -ErrorAction Stop
if (!$rootItem.PSIsContainer) {
    throw "Package directory not found: $Path"
}
$root = $rootItem.FullName.TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)
$errors = [Collections.Generic.List[string]]::new()
$install = Join-Path $root 'Install.sql'
$settingsPath = Join-Path $root 'database.settings'
if (!(Test-Path -LiteralPath $install -PathType Leaf)) {
    $errors.Add('Missing Install.sql.')
}
if (!(Test-Path -LiteralPath $settingsPath -PathType Leaf)) {
    $errors.Add('Missing database.settings.')
}

function Assert-MssqlPackageSetting([string]$Text, [Collections.Generic.List[string]]$Errors) {
    $settings = $null
    try {
        $settings = [System.Text.Json.Nodes.JsonNode]::Parse($Text)
    } catch {
        $Errors.Add('database.settings: invalid JSON.')
        return
    }
    if ($settings -isnot [System.Text.Json.Nodes.JsonObject]) {
        $Errors.Add('database.settings: expected a JSON object.')
        return
    }
    foreach ($key in 'collation', 'compatibility_level', 'filegroups') {
        if (!$settings.ContainsKey($key)) { $Errors.Add("database.settings: missing $key.") }
    }
    if ($settings.ContainsKey('collation')) {
        $value = ''
        $node = $settings['collation']
        if ($node -isnot [System.Text.Json.Nodes.JsonValue] -or !$node.TryGetValue[string]([ref]$value)) {
            $Errors.Add('database.settings: collation must be a string.')
        }
    }
    if ($settings.ContainsKey('compatibility_level')) {
        $node = $settings['compatibility_level']
        if ($null -ne $node) {
            $level = 0
            if ($node -isnot [System.Text.Json.Nodes.JsonValue] -or !$node.TryGetValue[int]([ref]$level) -or $level -lt 80) {
                $Errors.Add('database.settings: compatibility_level must be an integer >= 80 or null.')
            }
        }
    }
    if ($settings.ContainsKey('filegroups')) {
        $node = $settings['filegroups']
        if ($node -isnot [System.Text.Json.Nodes.JsonArray]) {
            $Errors.Add('database.settings: filegroups must be an array.')
        } else {
            $names = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
            for ($index = 0; $index -lt $node.Count; $index++) {
                $group = $node[$index]
                if ($group -isnot [System.Text.Json.Nodes.JsonObject]) {
                    $Errors.Add("database.settings: filegroups[$index] must be an object.")
                    continue
                }
                foreach ($field in 'name', 'type') {
                    $value = ''
                    $child = if ($group.ContainsKey($field)) { $group[$field] } else { $null }
                    if ($child -isnot [System.Text.Json.Nodes.JsonValue] -or !$child.TryGetValue[string]([ref]$value) -or [string]::IsNullOrEmpty($value)) {
                        $Errors.Add("database.settings: filegroups[$index].$field must be non-empty.")
                    } elseif ($field -eq 'name' -and !$names.Add($value)) {
                        $Errors.Add("database.settings: duplicate filegroup '$value'.")
                    }
                }
            }
        }
    }
}

if (Test-Path -LiteralPath $settingsPath -PathType Leaf) {
    try {
        $settingsText = [IO.File]::ReadAllText($settingsPath, [Text.UTF8Encoding]::new($false, $true))
        Assert-MssqlPackageSetting -Text $settingsText -Errors $errors
    } catch {
        $errors.Add("Cannot read database.settings: $($_.Exception.Message)")
    }
}

$includes = [Collections.Generic.Dictionary[string, int]]::new([StringComparer]::Ordinal)
$expanded = [Collections.Generic.List[string]]::new()
if (Test-Path -LiteralPath $install -PathType Leaf) {
    try {
        $installText = [IO.File]::ReadAllText($install, [Text.UTF8Encoding]::new($false, $true))
    } catch {
        $errors.Add("Cannot read Install.sql: $($_.Exception.Message)")
        $installText = ''
    }
    $lineNumber = 0
    foreach ($line in ($installText -split "\r?\n")) {
        $lineNumber++
        $stripped = $line.Trim()
        if (!$stripped) { continue }
        if ($stripped -eq ':ON ERROR EXIT') { continue }
        if ($stripped -match '^:r\s+"([^"]+)"$') {
            $requested = $Matches[1]
            $normalized = $requested.Replace('\', '/')
            if ($normalized.StartsWith('/') -or $normalized -match '^[A-Za-z]:' -or $normalized -match '(^|/)\.\.(/|$)') {
                $errors.Add("Install.sql:${lineNumber}: unsafe include path '$requested'.")
                continue
            }
            $full = [IO.Path]::GetFullPath((Join-Path $root $normalized))
            $rootPrefix = $root + [IO.Path]::DirectorySeparatorChar
            $comparison = if ($IsWindows) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
            if (!$full.StartsWith($rootPrefix, $comparison)) {
                $errors.Add("Install.sql:${lineNumber}: unsafe include path '$requested'.")
                continue
            }
            $relative = [IO.Path]::GetRelativePath($root, $full).Replace('\', '/')
            $count = 0
            $null = $includes.TryGetValue($relative, [ref]$count)
            $includes[$relative] = $count + 1
            if (!(Test-Path -LiteralPath $full -PathType Leaf)) {
                $errors.Add("Install.sql:${lineNumber}: missing include $relative.")
                continue
            }
            try {
                $expanded.Add([IO.File]::ReadAllText($full, [Text.UTF8Encoding]::new($false, $true)))
            } catch {
                $errors.Add("Cannot read include ${relative}: $($_.Exception.Message)")
            }
            continue
        }
        if ($stripped.StartsWith(':')) {
            $directive = ($stripped -split '\s+', 2)[0]
            $errors.Add("Install.sql:${lineNumber}: unsupported SQLCMD directive $directive.")
            continue
        }
        $expanded.Add($line)
    }
}

$sqlFiles = @(Get-ChildItem -LiteralPath $root -Recurse -File | Where-Object {
        $_.Name -ne 'Install.sql' -and ($_.Name -like '*.sql' -or $_.Name -like '*.sql.defer')
    })
foreach ($file in $sqlFiles) {
    $relative = [IO.Path]::GetRelativePath($root, $file.FullName).Replace('\', '/')
    if (!$includes.ContainsKey($relative) -or $includes[$relative] -eq 0) {
        $errors.Add("Package file not included by Install.sql: $relative")
    }
}
foreach ($entry in $includes.GetEnumerator()) {
    if ($entry.Value -ne 1) {
        $errors.Add("Install.sql includes $($entry.Key) $($entry.Value) times.")
    }
}

if ($expanded.Count -and $errors.Count -eq 0) {
    try {
        if ($ModulePath) {
            $manifest = Get-Item -LiteralPath $ModulePath -ErrorAction Stop
            $loaded = Import-Module -Name $manifest.FullName -PassThru -ErrorAction Stop
        } else {
            $module = Get-Module -ListAvailable -Name SqlServer | Where-Object Version -EQ ([version]'22.4.5.1') | Select-Object -First 1
            if (!$module) { throw 'SqlServer 22.4.5.1 not found. See README.md, or pass -ModulePath.' }
            $loaded = Import-Module -Name $module.Path -PassThru -ErrorAction Stop
        }
        $dom = Join-Path $loaded.ModuleBase 'coreclr/Microsoft.SqlServer.TransactSql.ScriptDom.dll'
        if (!(Test-Path -LiteralPath $dom -PathType Leaf)) { throw 'ScriptDom DLL is missing.' }
        Add-Type -LiteralPath $dom
        $parser = [Microsoft.SqlServer.TransactSql.ScriptDom.TSql160Parser]::new($true)
        $parseErrors = $null
        $null = $parser.Parse([IO.StringReader]::new(($expanded -join "`n") + "`n"), [ref]$parseErrors)
        foreach ($parseError in $parseErrors) {
            $errors.Add("ScriptDom error $($parseError.Number) at line $($parseError.Line): $($parseError.Message)")
        }
    } catch {
        $errors.Add("Cannot parse package SQL: $($_.Exception.Message)")
    }
}

if ($errors.Count) {
    throw ($errors -join [Environment]::NewLine)
}
Write-Output "Valid package: $root (files=$($sqlFiles.Count), includes=$($includes.Count))"
