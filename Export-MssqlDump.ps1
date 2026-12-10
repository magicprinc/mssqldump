# Copyright © 2026 Andrej Fink (magicprince)

<#
.SYNOPSIS
Exports a SQL Server schema into separate SQL files without SSMS or data rows.
.DESCRIPTION
Connects to the named database, verifies schema visibility, and scripts objects with
Microsoft SqlServer (SMO). Writes only to a new or empty directory. Preserves source
definitions where possible, then creates Install.sql and Install.warnings.txt. The
source database is not changed. The default output is ./mssqldump/<Database>
relative to the caller's current directory.
.EXAMPLE
./Export-MssqlDump.ps1 -Server 'sql-test.example.org' -Credential $credential -Database 'Example'
.EXAMPLE
./Export-MssqlDump.ps1 -LocalWindowsAuth -Database 'Example' -OutputDirectory './Example-new'
.NOTES
See README.md for dependency and installation details. LocalWindowsAuth uses Windows
shared memory only. Linux requires -Server and -Credential. A failed export can leave
partial files; the script does not delete or overwrite them.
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
    [string]$OutputDirectory,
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

# SMO sometimes omits the schema in CREATE. Add it only to parsed module names.
function Add-ModuleSchema {
    param([string]$Sql, [string]$Schema, [string]$ObjectName, [object]$Parser)
    if ([string]::IsNullOrWhiteSpace($Schema)) { return $Sql }
    $errors = $null
    $tree = Read-MssqlInstallSql -Sql $Sql -Parser $Parser -Errors ([ref]$errors)
    if ($errors.Count) {
        Write-Warning "Static SQL parser could not analyze $Schema.$ObjectName (line $($errors[0].Line)). The original definition is kept; see Install.warnings.txt."
        return $Sql
    }
    # Insert from the end so earlier offsets remain valid.
    $prefix = '[' + $Schema.Replace(']', ']]') + '].'
    foreach ($name in (Get-MssqlUnqualifiedModuleName $tree | Sort-Object StartOffset -Descending)) {
        $Sql = $Sql.Insert($name.StartOffset, $prefix)
    }
    return $Sql
}

try {
    # Resolve the output path before connecting; it is relative to the caller.
    if (!$OutputDirectory) {
        if ($Database.EndsWith('.') -or $Database -match '^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(\.|$)') {
            throw 'Unsafe database folder name. Specify -OutputDirectory.'
        }
        $OutputDirectory = Join-Path (Join-Path '.' 'mssqldump') $Database
    }

    $dest = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputDirectory)
    $dest = [IO.Path]::TrimEndingDirectorySeparator($dest)
    . (Join-Path $PSScriptRoot 'MssqlDump.Common.ps1')
    Assert-MssqlEmptyOutputDirectory $dest
    $session = Open-MssqlSchemaConnection @connection -ApplicationName 'DDL schema export' `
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

    # Recheck the output directory after connecting, before creating files.
    $null = [IO.Directory]::CreateDirectory($dest)
    Assert-MssqlEmptyOutputDirectory $dest
    $stage = $dest
    # Load system object metadata alongside other objects to exclude them.
    foreach ($objectType in [Microsoft.SqlServer.Management.Smo.Table], [Microsoft.SqlServer.Management.Smo.StoredProcedure], [Microsoft.SqlServer.Management.Smo.View]) {
        $fields = @($db.Parent.GetDefaultInitFields($objectType))
        if ($fields -notcontains 'IsSystemObject') { $db.Parent.SetDefaultInitFields($objectType, [string[]]($fields + 'IsSystemObject')) }
    }
    # Folder names group related object types for the installer.
    $groups = [ordered]@{
        table=@('Tables'); sp=@('StoredProcedures'); view=@('Views');
        type     =@('UserDefinedDataTypes', 'UserDefinedTableTypes', 'UserDefinedTypes');
        seq=@('Sequences'); udf=@('UserDefinedFunctions'); synonym=@('Synonyms');
        schema=@('Schemas'); trigger=@('Triggers'); xmlschema=@('XmlSchemaCollections');
        rule=@('Rules'); default=@('Defaults'); partition=@('PartitionFunctions', 'PartitionSchemes');
        fulltext =@('FullTextCatalogs', 'FullTextStopLists', 'SearchPropertyLists');
    }
    if (Test-MssqlSecurityPolicySupport $db) {
        $groups['securitypolicy'] = @('SecurityPolicies')
    }
    # Load metadata in batches for collections whose objects otherwise query SMO individually.
    $prefetchTypes = @{
        Tables               = [Microsoft.SqlServer.Management.Smo.Table]
        StoredProcedures     = [Microsoft.SqlServer.Management.Smo.StoredProcedure]
        Views                = [Microsoft.SqlServer.Management.Smo.View]
        UserDefinedFunctions = [Microsoft.SqlServer.Management.Smo.UserDefinedFunction]
    }
    $counts = [ordered]@{}
    $reservedPaths = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    # Sort objects for stable output across exports.
    foreach ($folder in $groups.Keys) {
        $counts[$folder] = 0
        foreach ($collection in $groups[$folder]) {
            if (!$db.PSObject.Properties[$collection]) { throw "Missing SMO collection $collection" }
            # Script definitions only; exclude data, DROP statements and permissions.
            $o = [Microsoft.SqlServer.Management.Smo.ScriptingOptions]::new()
            $o.ScriptSchema = $true; $o.ScriptData = $false; $o.IncludeHeaders = $false
            $o.IncludeDatabaseContext = $false; $o.ScriptDrops = $false; $o.WithDependencies = $false
            $o.SchemaQualify = $true; $o.SchemaQualifyForeignKeysReferences = $true
            $o.Permissions = $false; $o.ExtendedProperties = $true; $o.IncludeIfNotExists = $false; $o.Bindings = $true
            # Keep indexes, constraints and triggers with their parent table or view.
            if ($folder -eq 'table' -or $folder -eq 'view') {
                $o.DriAll = $true; $o.Indexes = $true; $o.Triggers = $true
                $o.FullTextIndexes = $true; $o.XmlIndexes = $true; $o.SpatialIndexes = $true
                $o.ScriptDataCompression = $true
            }
            $prefetchType = $prefetchTypes[$collection]
            if ($prefetchType) {
                $db.PrefetchObjects($prefetchType, $o)
            }
            foreach ($obj in @($db.$collection | Sort-Object -CaseSensitive Schema, Name)) {
                if ($null -eq $obj -or ($obj.PSObject.Properties['IsSystemObject'] -and $obj.IsSystemObject)) { continue }
                if ($folder -eq 'schema' -and ($obj.Name -in @('dbo', 'guest', 'sys', 'INFORMATION_SCHEMA', 'db_owner', 'db_accessadmin', 'db_securityadmin', 'db_ddladmin', 'db_backupoperator', 'db_datareader', 'db_datawriter', 'db_denydatareader', 'db_denydatawriter'))) { continue }
                # The filename records schema, object name and SMO type.
                $label = if ($obj.PSObject.Properties['Schema'] -and $obj.Schema) { "$($obj.Schema).$($obj.Name)" }else { [string]$obj.Name }
                $label = ConvertTo-MssqlFileLabel $label
                if ($label.IndexOfAny([IO.Path]::GetInvalidFileNameChars()) -ge 0 -or $label.EndsWith('.')) {
                    throw "Object name cannot be represented safely as a Windows filename ($folder)."
                }
                $sql = @($obj.Script($o) | Where-Object { ![string]::IsNullOrWhiteSpace($_) })
                if ($sql.Count -eq 0) { throw "An object in $folder has no readable definition." }
                # Preserve GO batch boundaries and qualify module names where needed.
                $dir = Join-Path $dest $folder
                $null = [IO.Directory]::CreateDirectory($dir)
                $stem = $label + '.' + $obj.GetType().Name
                $filename = Join-Path $dir "$stem.sql"
                # Windows paths can collide even when SQL Server treats both names as distinct.
                for ($suffix = 2; !$reservedPaths.Add($filename); $suffix++) {
                    $filename = Join-Path $dir "$stem~$suffix.sql"
                }
                $parts = foreach ($part in $sql) { $part.TrimEnd(); if ($part -notmatch '(?im)^\s*GO\s*\z') { 'GO' } }
                $ddl = ($parts -join [Environment]::NewLine) + [Environment]::NewLine
                if ($folder -in @('sp', 'view', 'udf', 'table') -and $obj.PSObject.Properties['Schema']) {
                    $ddl = Add-ModuleSchema -Sql $ddl -Schema $obj.Schema -ObjectName $obj.Name -Parser $parser
                }
                # UTF-8 without BOM; CreateNew refuses to replace an existing file.
                $bytes = [Text.UTF8Encoding]::new($false).GetBytes($ddl)
                $file = [IO.File]::Open($filename, [IO.FileMode]::CreateNew)
                try { $file.Write($bytes, 0, $bytes.Length) }finally { $file.Dispose() }
                $counts[$folder]++
            }
        }
    }
    # Build the installer after all object definitions have been written.
    if ($counts['table'] + $counts['sp'] + $counts['view'] -eq 0) { throw 'Empty export; existing dump not replaced.' }
    if (!$counts['fulltext']) { $counts.Remove('fulltext') }
    if (!$counts['securitypolicy']) { $counts.Remove('securitypolicy') }
    $diagnosticContext = Get-MssqlDiagnosticContext $c
    $install = Write-MssqlInstall -DumpPath $dest -SourceDatabase $Database -ScriptDomPath $dom -PrepareFiles -DiagnosticContext $diagnosticContext

    [pscustomobject]@{Path = $stage; Counts = $counts; Install = $install.InstallPath; WarningsReport = $install.WarningsReport; PlannedSteps = $install.Planned; WarnedSteps = $install.WarningCount }
    # Keep partial output after failure so it can be inspected; it is not a complete export.
} catch {
    if ($stage -and (Test-Path -LiteralPath $stage)) {
        Write-Warning "Export did not finish. Partial files are in the output folder (not a completed export): $stage"
    }
    throw
} finally {
    try { $c.Dispose() } finally { if ($null -ne $session.Secret) { $session.Secret.Dispose() } }
}
