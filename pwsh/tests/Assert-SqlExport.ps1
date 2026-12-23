# Copyright © 2026 Andrej Fink (magicprinc)

<#
.SYNOPSIS
Compares two SQL exports by relative path and exact file bytes.
.DESCRIPTION
The round-trip tests load this check after generating a package and report any
added, missing, or changed SQL files.
#>


function Assert-SqlExport([string]$Expected, [string]$Actual) {
    if (!(Test-Path -LiteralPath $Expected -PathType Container)) {
        throw "Missing reference SQL export: $Expected"
    }
    $files = @(Get-ChildItem -LiteralPath $Expected -Force -Recurse -File | Where-Object { $_.Name -like '*.sql' -or $_.Name -like '*.sql.defer' })
    if (!$files.Count) { throw "Reference SQL export is empty: $Expected" }

    $separator = [IO.Path]::DirectorySeparatorChar
    $remaining = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::Ordinal)
    foreach ($file in (Get-ChildItem -LiteralPath $Actual -Force -Recurse -File | Where-Object { $_.Name -like '*.sql' -or $_.Name -like '*.sql.defer' })) {
        $path = [IO.Path]::GetRelativePath($Actual, $file.FullName).Replace($separator, [char]'/')
        $remaining.Add($path, $file.FullName)
    }

    $differences = [Collections.Generic.List[string]]::new()
    foreach ($file in $files) {
        $path = [IO.Path]::GetRelativePath($Expected, $file.FullName).Replace($separator, [char]'/')
        $actualFile = $null
        if (!$remaining.Remove($path, [ref]$actualFile)) {
            $differences.Add("Missing: $path")
        } elseif ((Get-FileHash -LiteralPath $file.FullName).Hash -cne (Get-FileHash -LiteralPath $actualFile).Hash) {
            $differences.Add("Changed: $path")
        }
    }
    foreach ($path in $remaining.Keys) { $differences.Add("Added: $path") }
    if ($differences.Count) {
        throw "SQL export '$Actual' differs from '$Expected'.`n$($differences -join "`n")"
    }
}
