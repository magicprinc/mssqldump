# Copyright © 2026 Andrej Fink (magicprince)

<#
.SYNOPSIS
Builds Install.sql with SQLCMD includes from a database schema.
.DESCRIPTION
Microsoft SMO orders and scripts DDL. Excludes table rows, logins and permissions.
For an export without server access, use Write-MssqlInstall.ps1 with existing files.
LocalWindowsAuth uses Windows shared memory only; Linux requires -Server and
-Credential.
#>

#requires -Version 7.3
[CmdletBinding(DefaultParameterSetName = 'Server')]
param(
    [Parameter(Mandatory, ParameterSetName = 'Server')][ValidateNotNullOrEmpty()][string]$Server,
    [Parameter(ParameterSetName = 'Server')][PSCredential]$Credential,
    [Parameter(Mandatory, ParameterSetName = 'Local')][switch]$LocalWindowsAuth,
    [Parameter(Mandatory, ParameterSetName = 'Server')]
    [Parameter(Mandatory, ParameterSetName = 'Local')]
    [Parameter(ParameterSetName = 'Profile')][ValidatePattern('^[A-Za-z0-9_][A-Za-z0-9_.-]*$')][string]$Database,
    [Parameter(Mandatory)][string]$OutputDirectory,
    [string]$ModulePath,
    [switch]$TrustServerCertificate,
    [Parameter(Mandatory, ParameterSetName = 'Profile')][Alias('Profile')][ValidateNotNullOrEmpty()][string]$ConnectionProfile
)
# Resolve named profiles before computing the output path or connecting.
$ErrorActionPreference = 'Stop'
$stage = $null
$connection = @{
    Database         = $Database
    Server           = $Server
    Credential       = $Credential
    LocalWindowsAuth = [bool]$LocalWindowsAuth
}
if ($PSCmdlet.ParameterSetName -eq 'Profile') {
    . (Join-Path $PSScriptRoot 'MssqlDump.Profiles.ps1')
    $connection = Resolve-MssqlProfile -Path (Get-MssqlProfilePath) -Name $ConnectionProfile -Database $Database
    $connection.ProfileConnection = $true
    $Database = $connection.Database
}

function Split-MssqlSmoBatch([string]$Sql, $Parser) {
    $phase = 0
    $start = 0
    if ($Sql -match '(?i)\b(?:FULLTEXT|SEARCH\s+PROPERTY\s+LIST)\b') {
        $errors = $null
        $tree = Read-MssqlInstallSql -Sql $Sql -Parser $Parser -Errors ([ref]$errors)
        if ($errors.Count) {
            return [pscustomobject]@{Sql = $Sql.TrimEnd(); Phase = $phase }
        }
        $first = $true
        foreach ($batch in $tree.Batches) {
            foreach ($statement in $batch.Statements) {
                $current = Get-MssqlFullTextPhase $statement.GetType().Name
                if ($first) { $phase = $current; $first = $false; continue }
                if ($current -eq $phase) { continue }
                $offset = $statement.StartOffset
                [pscustomobject]@{Sql = $Sql.Substring($start, $offset - $start).TrimEnd(); Phase = $phase }
                $start = $offset
                $phase = $current
            }
        }
    }
    [pscustomobject]@{Sql = $Sql.Substring($start).TrimEnd(); Phase = $phase }
}

function Get-MssqlSmoModuleSchema($Connection, [string]$Name, [string]$Sql, $Settings, $ScriptedModules) {
    $flags = @{}
    foreach ($setting in $Settings) {
        if ($setting -match '(?is)\A\s*SET\s+(ANSI_NULLS|QUOTED_IDENTIFIER)\s+(ON|OFF)\b') { $flags[$Matches[1]] = $Matches[2] -ieq 'ON' }
    }
    $query = $Connection.CreateCommand()
    try {
        $query.CommandText = @'
SELECT o.object_id, SCHEMA_NAME(o.schema_id), m.definition, m.uses_ansi_nulls, m.uses_quoted_identifier
FROM sys.sql_modules AS m JOIN sys.objects AS o ON o.object_id=m.object_id
WHERE o.name=@name AND m.definition IS NOT NULL
ORDER BY o.object_id
'@
        $query.Parameters.Add('@name', [System.Data.SqlDbType]::NVarChar, 128).Value = $Name
        $reader = $query.ExecuteReader()
        try {
            $definition = $Sql.Trim()
            while ($reader.Read()) {
                # Identical batches can belong to distinct schemas. Each source object is scripted once.
                if ($reader.GetString(2).Trim() -cne $definition) { continue }
                if ($flags.ContainsKey('ANSI_NULLS') -and $flags['ANSI_NULLS'] -ne $reader.GetBoolean(3)) { continue }
                if ($flags.ContainsKey('QUOTED_IDENTIFIER') -and $flags['QUOTED_IDENTIFIER'] -ne $reader.GetBoolean(4)) { continue }
                if ($ScriptedModules.Add($reader.GetInt32(0))) {
                    return $reader.GetString(1)
                }
            }
        } finally { $reader.Dispose() }
    } finally { $query.Dispose() }
    throw "Cannot determine the source schema for the unqualified SQL module $Name."
}

try {
    $dest = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputDirectory)
    $dest = [IO.Path]::TrimEndingDirectorySeparator($dest)
    . (Join-Path $PSScriptRoot 'MssqlDump.Common.ps1')
    Assert-MssqlEmptyOutputDirectory $dest
    $session = Open-MssqlSchemaConnection @connection -ApplicationName 'DDL install script' `
        -ModulePath $ModulePath -TrustServerCertificate ([bool]$TrustServerCertificate)
} finally {
    if ($PSCmdlet.ParameterSetName -eq 'Profile' -and $connection.Credential) {
        $connection.Credential.Password.Dispose()
    }
}
$c = $session.Connection
$db = $session.Database
try {
    . (Join-Path $PSScriptRoot 'Write-MssqlInstall.ps1')
    $dom = Join-Path $session.ModuleFile.DirectoryName 'coreclr\Microsoft.SqlServer.TransactSql.ScriptDom.dll'
    Initialize-MssqlInstallParser $dom
    $parser = [Microsoft.SqlServer.TransactSql.ScriptDom.TSql160Parser]::new($true)

    # SMO orders objects and adds cyclic dependencies where necessary.
    $transfer = [Microsoft.SqlServer.Management.Smo.Transfer]::new($db)
    $transfer.CopyAllObjects = $false
    $transfer.CopySchema = $true; $transfer.CopyData = $false; $transfer.CreateTargetDatabase = $false
    foreach ($group in 'Schemas', 'Tables', 'Views', 'StoredProcedures', 'UserDefinedFunctions',
        'UserDefinedDataTypes', 'UserDefinedTableTypes', 'UserDefinedTypes', 'Sequences', 'Synonyms',
        'DatabaseTriggers', 'XmlSchemaCollections', 'Rules', 'Defaults', 'PartitionFunctions', 'PartitionSchemes',
        'FullTextCatalogs', 'FullTextStopLists', 'SearchPropertyLists') {
        $property = 'CopyAll' + $group; $transfer.$property = $true
    }
    if (Test-MssqlSecurityPolicySupport $db) { $transfer.CopyAllSecurityPolicies = $true }

    # Export definitions without references to the destination database.
    $o = $transfer.Options
    $o.IncludeDatabaseContext = $false; $o.IncludeHeaders = $false; $o.ScriptDrops = $false
    $o.SchemaQualify = $true; $o.SchemaQualifyForeignKeysReferences = $true
    $o.Permissions = $false; $o.ExtendedProperties = $true; $o.Bindings = $true
    $o.DriAll = $true; $o.Indexes = $true; $o.Triggers = $true
    $o.FullTextIndexes = $true; $o.XmlIndexes = $true; $o.SpatialIndexes = $true
    $o.ScriptDataCompression = $true
    $batches = @(Convert-MssqlGraphIndex -Batches @($transfer.ScriptTransfer()) -Parser $parser |
            Where-Object { ![string]::IsNullOrWhiteSpace($_) })
    if (!$batches.Count) { throw 'SMO returned no schema batches.' }

    # Report known three- and four-part references to other databases and servers.
    $dep = $c.CreateCommand()
    $dep.CommandText = @'
SELECT
 QUOTENAME(OBJECT_SCHEMA_NAME(referencing_id)) + '.' + QUOTENAME(OBJECT_NAME(referencing_id)) AS source_name,
 CONCAT(QUOTENAME(referenced_server_name) + '.', QUOTENAME(referenced_database_name) + '.',
        QUOTENAME(referenced_schema_name) + '.', QUOTENAME(referenced_entity_name)) AS target_name
FROM sys.sql_expression_dependencies
WHERE referenced_server_name IS NOT NULL OR referenced_database_name IS NOT NULL
UNION
SELECT QUOTENAME(SCHEMA_NAME(schema_id)) + '.' + QUOTENAME(name), base_object_name
FROM sys.synonyms
WHERE PARSENAME(base_object_name, 4) IS NOT NULL OR PARSENAME(base_object_name, 3) <> DB_NAME()
ORDER BY source_name, target_name
'@
    $references = @(try {
            $reader = $dep.ExecuteReader()
            try { while ($reader.Read()) { '{0} -> {1}' -f $reader.GetValue(0), $reader.GetValue(1) } }
            finally { $reader.Dispose() }
        } finally { $dep.Dispose() })


    # SMO already ordered batches. Group adjacent batches for one object without moving them across objects.
    # Do not duplicate batches in Install.sql.
    $parts = [Collections.Generic.List[object]]::new()
    $settings = [Collections.Generic.List[string]]::new()
    $scriptedModules = [Collections.Generic.HashSet[int]]::new()
    $hasMemoryOptimizedDdl = $false
    $filegroupWarnings = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $declaredNames = [Collections.Generic.List[object]]::new()
    $diagnosticContext = Get-MssqlDiagnosticContext $c
    $diagnosticWarnings = [Collections.Generic.List[string]]::new()
    $identifier = '(?:\[(?:[^\]]|\]\])+\]|"[^"]+"|[\p{L}_][\p{L}\p{N}_@$#]*)'
    $head = "(?is)\A\s*(?:CREATE(?:\s+OR\s+ALTER)?|ALTER)\s+(?:TABLE|SCHEMA|VIEW|PROC(?:EDURE)?|TRIGGER|FUNCTION|SEQUENCE|TYPE|SYNONYM|RULE|DEFAULT|SECURITY\s+POLICY|XML\s+SCHEMA\s+COLLECTION|PARTITION\s+(?:FUNCTION|SCHEME))\s+($identifier(?:\s*\.\s*$identifier)?)"
    foreach ($batch in ($batches | ForEach-Object { Split-MssqlSmoBatch -Sql $_ -Parser $parser })) {
        $body = $batch.Sql
        $errors = $null
        $ast = Read-MssqlInstallSql -Sql $body -Parser $parser -Errors ([ref]$errors)
        if (!$hasMemoryOptimizedDdl) { $hasMemoryOptimizedDdl = Test-MssqlMemoryOptimizedDdl $ast }
        if (!$errors.Count) {
            foreach ($warning in (Get-MssqlPartitionFilegroupWarning $ast.Batches.Statements)) { $null = $filegroupWarnings.Add($warning) }
            $schema = 'dbo'
            $moduleName = Get-MssqlUnqualifiedModuleName $ast
            $original = $body
            if ($body.Contains($Database, [StringComparison]::OrdinalIgnoreCase)) {
                $body = Convert-MssqlSelfReferenceText -Sql $body -Ast $ast -Origin 0 -SourceDatabase $Database
            }
            if ($moduleName) {
                $schema = Get-MssqlSmoModuleSchema -Connection $c -Name $moduleName.Value -Sql $original -Settings $settings -ScriptedModules $scriptedModules
                $body = $body.Insert($moduleName.StartOffset, '[' + $schema.Replace(']', ']]') + '].')
            }
            Add-MssqlDeclaredName -Names $declaredNames -Statements $ast.Batches.Statements -DefaultSchema $schema
        } else {
            Write-Warning "Static SQL parser could not analyze a batch (line $($errors[0].Line)). The original definition is kept."
        }
        if ($body -match '(?is)\A\s*SET\s+(?:ANSI_NULLS|QUOTED_IDENTIFIER|ANSI_PADDING)\s+(?:ON|OFF)\s*;?\s*\z') {
            $settings.Add($body)
            continue
        }
        $label = if ($body -match $head) { $Matches[1] -replace '[\[\]"]', '' }else { 'statement' }
        if (!$errors.Count) {
            foreach ($warning in (Get-MssqlSqlCollationWarning $ast)) { $diagnosticWarnings.Add(('{0}: {1}' -f $label, $warning)) }
            if ($diagnosticContext.ColumnTypes.Count -and $body -match '\bJOIN\b') {
                $visitor = [MssqlInstallAstVisitor]::new()
                $ast.Accept($visitor)
                foreach ($warning in (Get-MssqlJoinTypeWarning -Joins $visitor.Joins -ColumnTypes $diagnosticContext.ColumnTypes -SourceDatabase $Database)) {
                    $diagnosticWarnings.Add(('{0}: {1}' -f $label, $warning))
                }
            }
        }
        if (!$parts.Count -or $parts[-1].Phase -ne $batch.Phase -or $parts[-1].Label -cne $label -or $label -eq 'statement') {
            $parts.Add([pscustomobject]@{Label = $label; Phase = $batch.Phase; Batches = [Collections.Generic.List[string]]::new() })
        }
        foreach ($setting in $settings) { $parts[-1].Batches.Add($setting) }
        $settings.Clear()
        $parts[-1].Batches.Add($body)
    }
    if ($settings.Count) { throw 'SMO returned trailing settings without a schema definition.' }
    $null = [IO.Directory]::CreateDirectory($dest)
    Assert-MssqlEmptyOutputDirectory $dest
    $stage = $dest
    $partsDir = Join-Path $dest 'objects'
    $null = [IO.Directory]::CreateDirectory($partsDir)
    $phases = @(0..2 | ForEach-Object { , ([Collections.Generic.List[string]]::new()) })
    $enc = [Text.UTF8Encoding]::new($false)
    $nl = [Environment]::NewLine
    for ($i = 0; $i -lt $parts.Count; $i++) {
        $label = $parts[$i].Label -replace '[^\p{L}\p{N}_\.-]', '_'
        if ($label.Length -gt 100) { $label = $label.Substring(0, 100) }
        $name = '{0:D4}.{1}.sql' -f ($i + 1), $label
        $body = (($parts[$i].Batches | ForEach-Object { $_; 'GO' }) -join $nl) + $nl
        [IO.File]::WriteAllText((Join-Path $partsDir $name), $body, $enc)
        $phases[$parts[$i].Phase].Add(':r "objects/' + $name + '"')
        $phases[$parts[$i].Phase].Add('GO')
    }
    # Install only into an empty non-system database owned by the caller.
    $lines = @(
        ':ON ERROR EXIT'
        '-- Schema only. Review Install.dependencies.txt before running.'
        Get-MssqlInstallPreamble $hasMemoryOptimizedDdl
        $phases[0].ToArray()
        if (!$hasMemoryOptimizedDdl) { 'COMMIT TRANSACTION;'; 'GO' }
        $phases[1].ToArray()
        $phases[2].ToArray()
    )

    # Write installer and report without replacing existing files.
    $install = Join-Path $dest 'Install.sql'
    $report = Join-Path $dest 'Install.dependencies.txt'
    $reportLines = @("Source database: $Database. SMO batches: $($batches.Count). External or explicitly database-qualified references: $($references.Count).",
        'These references come from source metadata. Parsed static self-references are shortened in the generated SQL. Review remaining references and dynamic SQL before installation.',
        'No objects from other databases were requested. The report does not imply a successful restore.') + $references + @($filegroupWarnings | Sort-Object -CaseSensitive)
    $reportLines += @(Get-MssqlCaseDistinctNameWarning $declaredNames | ForEach-Object Text)
    if ($diagnosticContext.Notice) { $reportLines += $diagnosticContext.Notice }
    $databaseWarning = Get-MssqlLegacyCollationWarning $diagnosticContext.Collation
    if ($databaseWarning) { $reportLines += "Source database: $databaseWarning" }
    $reportLines += $diagnosticWarnings.ToArray()
    foreach ($entry in @(@{Path = $report; Lines = $reportLines }, @{Path = $install; Lines = $lines })) {
        $file = [IO.File]::Open($entry.Path, [IO.FileMode]::CreateNew)
        try { $file.Write($enc.GetBytes(($entry.Lines -join $nl) + $nl)) } finally { $file.Dispose() }
    }
    [pscustomobject]@{Install = $install; Dependencies = $report; Batches = $batches.Count; CrossDatabaseReferences = $references.Count }

} catch {
    if ($stage -and (Test-Path -LiteralPath $stage)) {
        Write-Warning "Export did not finish. Partial files are in the output folder (not a completed export): $stage"
    }
    throw
} finally {
    try { $c.Dispose() } finally { if ($null -ne $session.Secret) { $session.Secret.Dispose() } }
}
