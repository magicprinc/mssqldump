# Copyright © 2026 Andrej Fink (magicprinc)

<#
.SYNOPSIS
Exports a SQL Server schema into separate SQL files without SSMS or data rows.
.DESCRIPTION
Run after installing the SqlServer module. To use a saved profile, run
New-MssqlDumpProfile.ps1 first. The exporter reads schema metadata and writes
object SQL, Install.sql, and Install.warnings.txt. For a database list or
-AllDatabases, the output directory contains one folder per database.
.EXAMPLE
./Export-MssqlDump.ps1 -Profile Test -AllDatabases -OutputDirectory './test-schemas'
.EXAMPLE
./Export-MssqlDump.ps1 -Profile Test -Database Orders,Billing -OutputDirectory './test-schemas'
.EXAMPLE
./Export-MssqlDump.ps1 -Server 'sql-test.example.org' -Credential $credential -Database 'Example'
.EXAMPLE
./Export-MssqlDump.ps1 -LocalWindowsAuth -Database 'Example' -OutputDirectory './Example-new'
.NOTES
The default package path is ./mssqldump/<Database>. Review Install.warnings.txt
before applying Install.sql to a prepared, empty target database.
#>

#requires -Version 7.3
[CmdletBinding(DefaultParameterSetName = 'Server')]
param(
    [Parameter(Mandatory, ParameterSetName = 'Server')][ValidateNotNullOrEmpty()][string]$Server,
    [Parameter(ParameterSetName = 'Server')][PSCredential]$Credential,
    [Parameter(ParameterSetName = 'Server')][Parameter(ParameterSetName = 'Profile')][switch]$WindowsDomainAuth,
    [Parameter(ParameterSetName = 'Server')][Parameter(ParameterSetName = 'Profile')][string]$Domain,
    [Parameter(Mandatory, ParameterSetName = 'Local')][switch]$LocalWindowsAuth,
    [ValidateNotNullOrEmpty()][string[]]$Database,
    [switch]$AllDatabases,
    [string]$OutputDirectory,
    [string]$ModulePath,
    [switch]$TrustServerCertificate,
    [ValidateSet('Roles', 'Full', 'None')][string]$Security = 'Roles',
    [Parameter(DontShow)][switch]$DirectCompatibility,
    [Parameter(Mandatory, ParameterSetName = 'Profile')][Alias('Profile')][ValidateNotNullOrEmpty()][string]$ConnectionProfile
)
# Resolve named profiles before computing the output path or connecting.
$ErrorActionPreference = 'Stop'
if ($WindowsDomainAuth -and $PSCmdlet.ParameterSetName -eq 'Server' -and !$Credential) { throw 'Specify -Credential with -WindowsDomainAuth.' }
if ($Domain -and !$WindowsDomainAuth) { throw 'Specify -Domain only with -WindowsDomainAuth.' }
if ($AllDatabases -and $Database) { throw 'Specify either -Database or -AllDatabases.' }
$batchMode = $AllDatabases -or @($Database).Count -gt 1
$selectedDatabase = if ($batchMode) { 'master' }elseif ($Database) { $Database[0] }
if (!$selectedDatabase -and $PSCmdlet.ParameterSetName -ne 'Profile') {
    throw 'Specify -Database or -AllDatabases.'
}
$connection = @{
    Database          = $selectedDatabase
    Server            = $Server
    Credential        = $Credential
    LocalWindowsAuth  = [bool]$LocalWindowsAuth
    WindowsDomainAuth = [bool]$WindowsDomainAuth
    WindowsDomain     = $Domain
}
$exportOptions = @{
    ModulePath             = $ModulePath
    TrustServerCertificate = [bool]$TrustServerCertificate
    Security               = $Security
    DirectCompatibility    = [bool]$DirectCompatibility
}
if ($PSCmdlet.ParameterSetName -eq 'Profile') {
    . (Join-Path $PSScriptRoot 'MssqlDump.Profiles.ps1')
    $connection = Resolve-MssqlProfile -Path (Get-MssqlProfilePath) -Name $ConnectionProfile -Database $selectedDatabase
    if ($WindowsDomainAuth) {
        if ($connection.LocalWindowsAuth -or !$connection.LegacyProfile -or $connection.ContainsKey('WindowsDomainAuth')) {
            throw 'Profile settings cannot be replaced by -WindowsDomainAuth. Edit the profile or use a legacy SQL profile.'
        }
        if (!$connection.Credential) {
            throw 'The selected profile does not contain credentials for -WindowsDomainAuth.'
        }
        $connection.WindowsDomainAuth = $true
        $connection.WindowsDomain = $Domain
    }
    $connection.ProfileConnection = $true
}
. (Join-Path $PSScriptRoot 'MssqlDump.Common.ps1')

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
    $prefix = (ConvertTo-MssqlIdentifier -Name $Schema -Parser $Parser) + '.'
    foreach ($name in (Get-MssqlUnqualifiedModuleName $tree | Sort-Object StartOffset -Descending)) {
        $Sql = $Sql.Insert($name.StartOffset, $prefix)
    }
    return $Sql
}

function Get-MssqlSmoPermissionStatement($Object, $Options, $Parser, $Principals) {
    foreach ($statement in $Object.Script($Options)) {
        if ($statement -match '\A\s*(?:GRANT|DENY|REVOKE)\b') {
            ConvertTo-MssqlScopedPermission -Sql $statement -Parser $Parser -Principals $Principals
        }
    }
}

function Invoke-MssqlDatabaseExport {
    param(
        [string]$Database, [string]$OutputDirectory, [string]$ModulePath,
        [bool]$TrustServerCertificate, [string]$Security, [bool]$DirectCompatibility
    )
    $stage = $null
    # Resolve the output path before connecting; it is relative to the caller.
    if (!$OutputDirectory) {
        if (!(Test-MssqlDatabaseFolderName $Database)) {
            throw 'Unsafe database folder name. Specify -OutputDirectory.'
        }
        $OutputDirectory = Join-Path (Join-Path '.' 'mssqldump') $Database
    }

    $dest = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputDirectory)
    $dest = [IO.Path]::TrimEndingDirectorySeparator($dest)
    Assert-MssqlEmptyOutputDirectory $dest
    $connection.Database = $Database
    $session = Open-MssqlSchemaConnection @connection -ApplicationName 'DDL schema export' `
        -ModulePath $ModulePath -TrustServerCertificate ([bool]$TrustServerCertificate)
    $c = $session.Connection
    $db = $session.Database
    try {
        . (Join-Path $PSScriptRoot 'Write-MssqlInstall.ps1')
        $dom = Join-Path $session.ModuleFile.DirectoryName 'coreclr\Microsoft.SqlServer.TransactSql.ScriptDom.dll'
        Initialize-MssqlInstallParser $dom
        $parser = [Microsoft.SqlServer.TransactSql.ScriptDom.TSql160Parser]::new($true)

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
        $principals = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        $roleProjection = $Security -eq 'Roles'
        if ($roleProjection) { Assert-MssqlRolePermissionProjection $c }
        if ($Security -ne 'None') {
            $groups['role'] = @('Roles')
            foreach ($role in $db.Roles) { $null = $principals.Add($role.Name) }
        }
        if ($Security -eq 'Full') {
            $groups['user'] = @('Users')
            foreach ($user in $db.Users) { $null = $principals.Add($user.Name) }
        }
        # Load metadata in batches for collections whose objects otherwise query SMO individually.
        $prefetchTypes = @{
            Tables               = [Microsoft.SqlServer.Management.Smo.Table]
            StoredProcedures     = [Microsoft.SqlServer.Management.Smo.StoredProcedure]
            Views                = [Microsoft.SqlServer.Management.Smo.View]
            UserDefinedFunctions = [Microsoft.SqlServer.Management.Smo.UserDefinedFunction]
        }
        $counts = [ordered]@{}
        $objects = [Collections.Generic.List[object]]::new()
        $enabledDdlTriggers = [Collections.Generic.List[string]]::new()
        $builtInSchemas = @('dbo', 'guest', 'sys', 'INFORMATION_SCHEMA', 'db_owner', 'db_accessadmin', 'db_securityadmin', 'db_ddladmin', 'db_backupoperator', 'db_datareader', 'db_datawriter', 'db_denydatareader', 'db_denydatawriter')
        $builtInSchemaPermissions = [Collections.Generic.List[string]]::new()
        $permissionScope = if ($roleProjection) { , $principals }
        $reservedPaths = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        $compareObjectName = [Comparison[object]] {
            param($left, $right)

            if ($left.PSObject.Properties['Schema']) {
                $schemaOrder = [StringComparer]::Ordinal.Compare($left.Schema, $right.Schema)
                if ($schemaOrder) { return $schemaOrder }
            }
            [StringComparer]::Ordinal.Compare($left.Name, $right.Name)
        }
        # Sort objects for stable output across exports.
        foreach ($folder in $groups.Keys) {
            $counts[$folder] = 0
            foreach ($collection in $groups[$folder]) {
                if (!$db.PSObject.Properties[$collection]) { throw "Missing SMO collection $collection" }
                $ddlOrder = if ($collection -eq 'Triggers' -and $db.Triggers.Count) {
                    Get-MssqlDatabaseTriggerOrder $c | Group-Object -Property Name -AsHashTable -CaseSensitive
                }
                # Script definitions only. Permissions follow the selected security scope.
                $o = [Microsoft.SqlServer.Management.Smo.ScriptingOptions]::new()
                $o.ScriptSchema = $true; $o.ScriptData = $false; $o.IncludeHeaders = $false
                $o.IncludeDatabaseContext = $false; $o.ScriptDrops = $false; $o.WithDependencies = $false
                $o.SchemaQualify = $true; $o.SchemaQualifyForeignKeysReferences = $true
                $o.Permissions = $Security -ne 'None'; $o.ExtendedProperties = $true; $o.IncludeIfNotExists = $false; $o.Bindings = $true
                $o.IncludeDatabaseRoleMemberships = $Security -ne 'None'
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
                $collectionObjects = @($db.$collection | Where-Object { $null -ne $_ })
                [Array]::Sort($collectionObjects, $compareObjectName)
                foreach ($obj in $collectionObjects) {
                    if ($folder -eq 'schema' -and [Array]::IndexOf($builtInSchemas, $obj.Name) -ge 0) {
                        if ($o.Permissions) {
                            # The target already has these schemas. Apply their permissions after creating principals.
                            foreach ($permission in (Get-MssqlSmoPermissionStatement -Object $obj -Options $o -Parser $parser -Principals $permissionScope)) {
                                $builtInSchemaPermissions.Add($permission)
                            }
                        }
                        continue
                    }
                    if ($obj.PSObject.Properties['IsSystemObject'] -and $obj.IsSystemObject) { continue }
                    if ($folder -eq 'role' -and ($obj.IsFixedRole -or $obj.Name -eq 'public')) { continue }
                    if ($folder -eq 'user' -and $obj.Name -in 'dbo', 'guest', 'sys', 'INFORMATION_SCHEMA') { continue }
                    if ($folder -eq 'user' -and $obj.AuthenticationType -eq 'Database') {
                        throw 'Contained SQL users require separate credential provisioning. Use -Security Roles or None for a package without contained credentials.'
                    }
                    # The filename records schema, object name and SMO type.
                    $label = if ($obj.PSObject.Properties['Schema'] -and $obj.Schema) { "$($obj.Schema).$($obj.Name)" }else { [string]$obj.Name }
                    $label = ConvertTo-MssqlFileLabel $label
                    if ($label.IndexOfAny([IO.Path]::GetInvalidFileNameChars()) -ge 0 -or $label.EndsWith('.')) {
                        throw "Object name cannot be represented safely as a Windows filename ($folder)."
                    }
                    $sql = @($obj.Script($o) | Where-Object { ![string]::IsNullOrWhiteSpace($_) })
                    if ($Security -ne 'None') {
                        $sql = @($sql | ForEach-Object { ConvertTo-MssqlScopedPermission -Sql $_ -Parser $parser -Principals $permissionScope })
                    }
                    if ($sql.Count -eq 0) { throw "An object in $folder has no readable definition." }
                    if ($collection -eq 'Triggers') {
                        $identifier = ConvertTo-MssqlIdentifier -Name $obj.Name -Parser $parser
                        if ($obj.IsEnabled) {
                            # Prevent a DDL trigger from firing while later triggers are created.
                            $sql = @($sql | Where-Object { $_ -notmatch '\A\s*ENABLE\s+TRIGGER\b' })
                            $sql += "DISABLE TRIGGER $identifier ON DATABASE;"
                            $enabledDdlTriggers.Add($identifier)
                        }
                        if ($ddlOrder -and $ddlOrder.ContainsKey($obj.Name)) {
                            $name = $identifier.Replace("'", "''")
                            foreach ($eventOrder in $ddlOrder[$obj.Name]) {
                                $sql += "EXEC sys.sp_settriggerorder @triggername=N'$name', @order=N'$($eventOrder.Order)', @stmttype=N'$($eventOrder.Event)', @namespace=N'DATABASE';"
                            }
                        }
                    }
                    # Preserve GO batch boundaries and qualify module names where needed.
                    $stem = $label + '.' + $obj.GetType().Name
                    $filename = "$folder/$stem.sql"
                    # Windows paths can collide even when SQL Server treats both names as distinct.
                    for ($suffix = 2; !$reservedPaths.Add($filename); $suffix++) {
                        $filename = "$folder/$stem~$suffix.sql"
                    }
                    $parts = foreach ($part in $sql) { $part.TrimEnd(); if ($part -notmatch '(?im)^\s*GO\s*\z') { 'GO' } }
                    $ddl = ($parts -join "`n") + "`n"
                    if ($folder -in @('sp', 'view', 'udf', 'table') -and $obj.PSObject.Properties['Schema']) {
                        $ddl = Add-ModuleSchema -Sql $ddl -Schema $obj.Schema -ObjectName $obj.Name -Parser $parser
                    }
                    $schema = if ($obj.PSObject.Properties['Schema']) { [string]$obj.Schema } else { '' }
                    $objects.Add([pscustomobject]@{
                            Path = $filename; Folder = $folder; Schema = $schema
                            Sql = $ddl; Urn = $obj.Urn; Rank = 0
                        })
                    $counts[$folder]++
                }
            }
        }
        if (!$objects.Count -or (!$DirectCompatibility -and ($counts['table'] + $counts['sp'] + $counts['view'] -eq 0))) {
            throw 'Empty export; existing dump not replaced.'
        }
        if (!$counts['fulltext']) { $counts.Remove('fulltext') }
        if (!$counts['securitypolicy']) { $counts.Remove('securitypolicy') }
        $diagnosticContext = Get-MssqlDiagnosticContext -Connection $c -DatabaseNameComparer ($db.Parent.GetStringComparer())
        $objects = @(Get-MssqlSourceOrder -Database $db -Objects $objects -Groups $groups -MissingDefaultSchema $diagnosticContext.MissingDefaultSchema)
        for ($i = 0; $i -lt $objects.Count; $i++) {
            $objects[$i].Rank = $i
        }
        $reportName = if ($DirectCompatibility) { 'Install.dependencies.txt' }else { 'Install.warnings.txt' }
        $qualifiedReferences = @(if ($DirectCompatibility) { Get-MssqlQualifiedReference $c })
        $databasePermissions = @()
        if ($Security -ne 'None') {
            $userOptions = [Microsoft.SqlServer.Management.Smo.ScriptingOptions]::new()
            $userOptions.Permissions = $true
            $databasePermissions = @(
                Get-MssqlDatabasePermissionScript -Database $db -Parser $parser -Principals $principals -RoleProjection $roleProjection
                $builtInSchemaPermissions
                # Built-in users exist in the target even when named users are excluded.
                foreach ($name in (Get-MssqlBuiltInUserWithPermission -Connection $c)) {
                    Get-MssqlSmoPermissionStatement -Object $db.Users[$name] -Options $userOptions -Parser $parser -Principals $permissionScope
                }
            )
        }
        $enabledDdlTriggers.Sort([StringComparer]::Ordinal)
        $null = [IO.Directory]::CreateDirectory($dest)
        Assert-MssqlEmptyOutputDirectory $dest
        $stage = $dest
        $install = Write-MssqlInstall -DumpPath $dest -SourceDatabase $db.Name -ScriptDomPath $dom `
            -SourceObjects $objects -DiagnosticContext $diagnosticContext -ReportName $reportName `
            -QualifiedReferences $qualifiedReferences -EnabledDdlTriggers $enabledDdlTriggers.ToArray() `
            -DatabasePermissions $databasePermissions

        if ($DirectCompatibility) {
            return [pscustomobject]@{
                Install = $install.InstallPath; Dependencies = $install.WarningsReport
                Batches = $install.BatchCount; CrossDatabaseReferences = $qualifiedReferences.Count
            }
        }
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
}

function Invoke-MssqlBatchExport {
    $catalog = Open-MssqlSchemaConnection @connection -ApplicationName 'DDL export catalog' -CatalogOnly `
        -ModulePath $exportOptions.ModulePath -TrustServerCertificate $exportOptions.TrustServerCertificate
    try {
        $entries = @(Get-MssqlExportDatabase -Connection $catalog.Connection -Names $Database -AllDatabases:$AllDatabases)
    } finally {
        try { $catalog.Connection.Dispose() } finally { if ($catalog.Secret) { $catalog.Secret.Dispose() } }
    }
    if (!$entries.Count) { throw 'No visible user databases to export.' }

    $parent = if ($OutputDirectory) { $OutputDirectory }else { './mssqldump' }
    $seenPaths = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $collisions = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($entry in $entries) {
        if ($entry.Id -and !$seenPaths.Add($entry.Name)) { $null = $collisions.Add($entry.Name) }
    }
    [Array]::Sort($entries, [Comparison[object]] {
            param($left, $right)
            [StringComparer]::OrdinalIgnoreCase.Compare($left.Name, $right.Name)
        })
    $failed = 0
    foreach ($entry in $entries) {
        try {
            if ($entry.Problem) { throw $entry.Problem }
            if (!(Test-MssqlDatabaseFolderName $entry.Name) -or $collisions.Contains($entry.Name)) {
                throw 'No unique, safe destination using the database name.'
            }
            Invoke-MssqlDatabaseExport @exportOptions -Database $entry.Name -OutputDirectory (Join-Path $parent $entry.Name)
        } catch {
            $failed++
            Write-Warning ('Database {0}: {1}' -f $entry.Name, $_.Exception.Message)
        }
    }
    if ($failed) { throw "Export failed for $failed of $($entries.Count) databases." }
}

try {
    if ($batchMode) { Invoke-MssqlBatchExport }
    else { Invoke-MssqlDatabaseExport @exportOptions -Database $connection.Database -OutputDirectory $OutputDirectory }
} finally {
    if ($PSCmdlet.ParameterSetName -eq 'Profile' -and $connection.Credential) {
        $connection.Credential.Password.Dispose()
    }
}
