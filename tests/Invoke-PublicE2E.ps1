# Copyright © 2026 Andrej Fink (magicprince)

#requires -Version 7.3
<#
.SYNOPSIS
Tests a public schema-only round trip on one explicitly selected disposable SQL Server.
.DESCRIPTION
Creates three uniquely named databases with the mssqldump_e2e_ prefix and drops only those
names in finally. The server and credentials are supplied by the caller; no profile is read.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Server,
    [pscredential]$Credential,
    [string]$ModulePath,
    [switch]$TrustServerCertificate
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3.0
$root = Split-Path -Parent $PSScriptRoot
$exporter = Join-Path $root 'Export-MssqlDump.ps1'
$directGenerator = Join-Path $root 'Write-MssqlInstallFromDatabase.ps1'
$tempRoot = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath([IO.Path]::GetTempPath()))
$testRoot = Join-Path $tempRoot ('mssqldump-e2e-' + [guid]::NewGuid().ToString('N'))
$ownedTestRoot = $null
$suffix = [guid]::NewGuid().ToString('N').Substring(0, 16)
$source = 'mssqldump_e2e_' + $suffix + '_source'
$restored = 'mssqldump_e2e_' + $suffix + '_restored'
$direct = 'mssqldump_e2e_' + $suffix + '_direct'
$transactionSource = 'mssqldump_e2e_' + $suffix + '_transaction_source'
$caseSource = 'mssqldump_e2e_' + $suffix + '_case_source'
$caseTarget = 'mssqldump_e2e_' + $suffix + '_case_target'
$created = [Collections.Generic.List[string]]::new()
$fullTextEnabled = $false

if ($ModulePath) {
    Import-Module -Name $ModulePath -ErrorAction Stop
} else {
    Import-Module -Name SqlServer -RequiredVersion '22.4.5.1' -ErrorAction Stop
}
if (-not (Test-Path -LiteralPath $exporter -PathType Leaf) -or
    -not (Test-Path -LiteralPath $directGenerator -PathType Leaf)) {
    throw 'Public exporter and direct generator must be at the repository root.'
}

function Invoke-E2ESql {
    param([string]$Database, [string]$Query, [string]$InputFile, [string[]]$Variable)
    $sqlArgs = @{
        ServerInstance         = $Server
        Database               = $Database
        AbortOnError           = $true
        ErrorAction            = 'Stop'
        TrustServerCertificate = [bool]$TrustServerCertificate
    }
    if ($Credential) {
        $sqlArgs.Credential = $Credential
    }
    if ($Query) {
        $sqlArgs.Query = $Query
    }
    if ($InputFile) {
        $sqlArgs.InputFile = $InputFile
    }
    if ($Variable) {
        $sqlArgs.Variable = $Variable
    }
    if ($InputFile -and [IO.Path]::GetFileName($InputFile) -eq 'Install.sql') {
        $sqlArgs.DisableVariables = $true
    }
    if ($InputFile) {
        Push-Location -LiteralPath (Split-Path -Parent $InputFile)
    }
    try {
        Invoke-Sqlcmd @sqlArgs
    } finally {
        if ($InputFile) {
            Pop-Location
        }
    }
}

function Get-E2ECatalog {
    param([string]$Database)
    $query = @'
SELECT Kind COLLATE DATABASE_DEFAULT AS Kind,
       ObjectName COLLATE DATABASE_DEFAULT AS ObjectName,
       Detail COLLATE DATABASE_DEFAULT AS Detail
FROM (
 SELECT 'schema' AS Kind, s.name AS ObjectName, '' AS Detail
 FROM sys.schemas s WHERE s.name = 'lab'
 UNION ALL
 SELECT 'object', o.type + ':' + o.name, ISNULL(OBJECT_NAME(o.parent_object_id), '')
 FROM sys.objects o JOIN sys.schemas s ON s.schema_id = o.schema_id
 WHERE s.name = 'lab' AND o.is_ms_shipped = 0
 UNION ALL
 SELECT 'column', COALESCE(t.name, o.name) + '.' + c.name,
   TYPE_NAME(c.user_type_id) + ':' + CONVERT(varchar(10), c.max_length) + ':' +
   CONVERT(varchar(1), c.is_nullable) + ':' + CONVERT(varchar(1), c.is_identity) + ':' +
   CONVERT(varchar(1), c.is_computed) + ':' + ISNULL(d.definition, '') + ':' + ISNULL(cc.definition, '')
 FROM sys.columns c JOIN sys.objects o ON o.object_id = c.object_id
 JOIN sys.schemas s ON s.schema_id = o.schema_id
 LEFT JOIN sys.table_types t ON t.type_table_object_id = c.object_id
 LEFT JOIN sys.default_constraints d ON d.object_id = c.default_object_id
 LEFT JOIN sys.computed_columns cc ON cc.object_id = c.object_id AND cc.column_id = c.column_id
 WHERE s.name = 'lab' AND o.type IN ('U', 'TT') AND c.is_hidden = 0 AND c.graph_type IS NULL
 UNION ALL
 SELECT 'module', o.name, m.definition
 FROM sys.sql_modules m JOIN sys.objects o ON o.object_id = m.object_id
 JOIN sys.schemas s ON s.schema_id = o.schema_id
 WHERE s.name = 'lab'
 UNION ALL
 SELECT 'index', o.name + '.' + i.name,
   CONVERT(varchar(1), i.is_unique) + ':' + CONVERT(varchar(1), i.has_filter) + ':' +
   ISNULL(i.filter_definition, '')
 FROM sys.indexes i JOIN sys.objects o ON o.object_id = i.object_id
 JOIN sys.schemas s ON s.schema_id = o.schema_id
 WHERE s.name = 'lab' AND o.type = 'U' AND i.index_id > 0
   AND NOT EXISTS (SELECT 1 FROM sys.tables gt WHERE gt.object_id = o.object_id AND (gt.is_node = 1 OR gt.is_edge = 1))
 UNION ALL
 SELECT 'index-column', o.name + '.' + i.name + '.' + c.name,
   CONVERT(varchar(4), ic.key_ordinal) + ':' +
   CONVERT(varchar(1), ic.is_descending_key) + ':' + CONVERT(varchar(1), ic.is_included_column)
 FROM sys.index_columns ic JOIN sys.indexes i ON i.object_id = ic.object_id AND i.index_id = ic.index_id
 JOIN sys.objects o ON o.object_id = ic.object_id
 JOIN sys.schemas s ON s.schema_id = o.schema_id
 JOIN sys.columns c ON c.object_id = ic.object_id AND c.column_id = ic.column_id
 WHERE s.name = 'lab' AND o.type = 'U' AND i.index_id > 0
   AND NOT EXISTS (SELECT 1 FROM sys.tables gt WHERE gt.object_id = o.object_id AND (gt.is_node = 1 OR gt.is_edge = 1))
 UNION ALL
 SELECT 'foreign-key', fk.name,
   OBJECT_NAME(fk.parent_object_id) + '>' + OBJECT_NAME(fk.referenced_object_id) + ':' +
   fk.delete_referential_action_desc + ':' + fk.update_referential_action_desc
 FROM sys.foreign_keys fk JOIN sys.schemas s ON s.schema_id = fk.schema_id
 WHERE s.name = 'lab'
 UNION ALL
 SELECT 'table-type', t.name, CONVERT(varchar(1), t.is_memory_optimized)
 FROM sys.table_types t JOIN sys.schemas s ON s.schema_id = t.schema_id
 WHERE s.name = 'lab'
 UNION ALL
 SELECT 'synonym', sn.name, sn.base_object_name
 FROM sys.synonyms sn JOIN sys.schemas s ON s.schema_id = sn.schema_id
 WHERE s.name = 'lab'
 UNION ALL
 SELECT 'table-feature', t.name,
   CONCAT(t.temporal_type, ':', t.is_memory_optimized, ':', t.is_node, ':', t.is_edge)
 FROM sys.tables t JOIN sys.schemas s ON s.schema_id = t.schema_id WHERE s.name = 'lab'
 UNION ALL
 SELECT 'graph-index', t.name + '.' + i.name,
   CONCAT(i.type_desc, ':', i.is_unique, ':', i.is_primary_key, ':', keys.KeyColumns)
 FROM sys.tables t JOIN sys.schemas s ON s.schema_id = t.schema_id
 JOIN sys.indexes i ON i.object_id = t.object_id AND i.index_id > 0
 CROSS APPLY (
   SELECT STRING_AGG(CONVERT(nvarchar(max), COALESCE(c.graph_type_desc COLLATE DATABASE_DEFAULT, c.name COLLATE DATABASE_DEFAULT)), ',')
     WITHIN GROUP (ORDER BY ic.key_ordinal) AS KeyColumns
   FROM sys.index_columns ic JOIN sys.columns c ON c.object_id = ic.object_id AND c.column_id = ic.column_id
   WHERE ic.object_id = i.object_id AND ic.index_id = i.index_id AND ic.key_ordinal > 0
 ) keys
 WHERE s.name = 'lab' AND (t.is_node = 1 OR t.is_edge = 1)
 UNION ALL
 SELECT 'compression', t.name + '.' + COALESCE(i.name, '<heap>') + '.' + CONVERT(varchar(3), p.partition_number),
   p.data_compression_desc
 FROM sys.partitions p JOIN sys.indexes i ON i.object_id = p.object_id AND i.index_id = p.index_id
 JOIN sys.tables t ON t.object_id = p.object_id
 WHERE SCHEMA_NAME(t.schema_id) = 'lab' AND t.name IN ('FixturePartitioned', 'ParcelCompressed')
 UNION ALL
 SELECT 'column-collation', t.name + '.' + c.name, c.collation_name
 FROM sys.tables t JOIN sys.columns c ON c.object_id = t.object_id
 WHERE SCHEMA_NAME(t.schema_id) = 'lab' AND t.name = 'ParcelCompressed' AND c.name IN ('LegacyCode', 'Utf8Code')
 UNION ALL
 SELECT 'legacy-binding', t.name + '.' + c.name,
   COALESCE(OBJECT_NAME(c.rule_object_id), '<none>') + ':' + COALESCE(OBJECT_NAME(c.default_object_id), '<none>')
 FROM sys.tables t JOIN sys.columns c ON c.object_id = t.object_id
 WHERE SCHEMA_NAME(t.schema_id) = 'lab' AND t.name = 'ParcelLegacy' AND c.name = 'Score'
 UNION ALL
 SELECT 'trigger-order', 'ParcelSearch',
   CONCAT(CONVERT(int, OBJECTPROPERTYEX(OBJECT_ID(N'lab.ParcelFirst'), 'ExecIsFirstInsertTrigger')), ':',
          CONVERT(int, OBJECTPROPERTYEX(OBJECT_ID(N'lab.ParcelLast'), 'ExecIsLastInsertTrigger')))
 UNION ALL
 SELECT 'fulltext-stopword', sw.stopword, CONVERT(varchar(6), sw.language_id)
 FROM sys.fulltext_stopwords sw JOIN sys.fulltext_stoplists sl ON sl.stoplist_id = sw.stoplist_id
 WHERE sl.name = 'ParcelStoplist'
 UNION ALL
 SELECT 'fulltext-index', t.name, fc.name + ':' + sl.name
 FROM sys.fulltext_indexes fi JOIN sys.tables t ON t.object_id = fi.object_id
 JOIN sys.fulltext_catalogs fc ON fc.fulltext_catalog_id = fi.fulltext_catalog_id
 JOIN sys.fulltext_stoplists sl ON sl.stoplist_id = fi.stoplist_id
 WHERE SCHEMA_NAME(t.schema_id) = 'lab'
) catalog ORDER BY Kind, ObjectName, Detail;
'@
    @(Invoke-E2ESql -Database $Database -Query $query | ForEach-Object {
            $detail = [string]$_.Detail
            if ($_.Kind -eq 'module') {
                # SMO can bracket names; the fixture uses no brackets in string literals.
                $detail = $detail.Replace("[$Database].", '').Replace('[', '').Replace(']', '')
                $detail = ($detail -replace '\s+', ' ').Trim()
            }
            '{0}|{1}|{2}' -f $_.Kind, $_.ObjectName, $detail
        })
}

function Assert-E2EEqual {
    param([object]$Expected, [object]$Actual, [string]$Context)
    if ($Expected -cne $Actual) {
        throw "$Context differed."
    }
}

function Invoke-E2EInstall {
    param([string]$Database, [string]$Folder)
    $install = Join-Path $Folder 'Install.sql'
    if (-not (Test-Path -LiteralPath $install -PathType Leaf)) {
        throw "Missing Install.sql in $Folder"
    }
    Invoke-E2ESql -Database $Database -InputFile $install | Out-Null
}

function Assert-E2ETenantPolicy {
    param([string]$Database)
    $query = @'
SELECT COUNT(*) AS Total
FROM sys.security_policies AS policy
JOIN sys.security_predicates AS predicate ON predicate.object_id = policy.object_id
WHERE SCHEMA_NAME(policy.schema_id) = N'lab'
  AND policy.name = N'TenantPolicy' AND policy.is_enabled = 1
  AND predicate.predicate_type_desc = N'FILTER'
  AND predicate.target_object_id = OBJECT_ID(N'lab.TenantRows');
'@
    Assert-E2EEqual -Expected 1 -Actual ([int](Invoke-E2ESql -Database $Database -Query $query).Total) -Context "$Database enabled tenant policy"
}

function Assert-E2ETenantRowVisibility {
    param([string]$Database, [int]$TenantId, [int]$ExpectedCount, [string]$ExpectedName)
    $query = "EXEC sys.sp_set_session_context @key = N'TenantId', @value = $TenantId; SELECT COUNT(*) AS Total, MIN(RowName) AS RowName FROM lab.TenantRows;"
    $row = Invoke-E2ESql -Database $Database -Query $query
    Assert-E2EEqual -Expected $ExpectedCount -Actual ([int]$row.Total) -Context "$Database tenant $TenantId row count"
    if ($ExpectedCount -gt 0) {
        Assert-E2EEqual -Expected $ExpectedName -Actual ([string]$row.RowName) -Context "$Database tenant $TenantId row name"
    }
}

function Assert-E2EFixtureFeatureSet {
    param([string]$Database, [bool]$FullTextEnabled)
    $checks = @'
SELECT Feature, Actual FROM (
 SELECT 'node indexes' AS Feature, (SELECT COUNT(*) FROM sys.indexes WHERE object_id = OBJECT_ID(N'lab.ParcelNode') AND name IN (N'UX_ParcelNode_GraphId', N'UX_ParcelNode_GraphId_Extra')) AS Actual
 UNION ALL SELECT 'clustered edge index', (SELECT COUNT(*) FROM sys.indexes WHERE object_id = OBJECT_ID(N'lab.ParcelRoute') AND name = N'UX_ParcelRoute_GraphId' AND type = 1)
 UNION ALL SELECT 'included graph column', (SELECT COUNT(*) FROM sys.index_columns ic JOIN sys.indexes i ON i.object_id = ic.object_id AND i.index_id = ic.index_id WHERE i.object_id = OBJECT_ID(N'lab.ParcelNode') AND i.name = N'UX_ParcelNode_GraphId' AND ic.is_included_column = 1 AND COL_NAME(ic.object_id, ic.column_id) = N'Label')
 UNION ALL SELECT 'edge constraint', (SELECT COUNT(*) FROM sys.edge_constraints WHERE parent_object_id = OBJECT_ID(N'lab.ParcelRoute') AND name = N'EC_ParcelRoute')
 UNION ALL SELECT 'legacy bindings', (SELECT COUNT(*) FROM sys.columns WHERE object_id = OBJECT_ID(N'lab.ParcelLegacy') AND name = N'Score' AND rule_object_id = OBJECT_ID(N'lab.PositiveScore', N'R') AND default_object_id = OBJECT_ID(N'lab.StandardScore', N'D'))
 UNION ALL SELECT 'first trigger', CONVERT(int, OBJECTPROPERTYEX(OBJECT_ID(N'lab.ParcelFirst'), 'ExecIsFirstInsertTrigger'))
 UNION ALL SELECT 'last trigger', CONVERT(int, OBJECTPROPERTYEX(OBJECT_ID(N'lab.ParcelLast'), 'ExecIsLastInsertTrigger'))
 UNION ALL SELECT 'XTP table', (SELECT COUNT(*) FROM sys.tables WHERE object_id = OBJECT_ID(N'lab.ParcelMemory') AND is_memory_optimized = 1)
 UNION ALL SELECT 'ROW partition', (SELECT COUNT(*) FROM sys.partitions WHERE object_id = OBJECT_ID(N'lab.FixturePartitioned') AND index_id = 0 AND partition_number = 1 AND data_compression_desc = 'ROW')
 UNION ALL SELECT 'PAGE partition', (SELECT COUNT(*) FROM sys.partitions WHERE object_id = OBJECT_ID(N'lab.FixturePartitioned') AND index_id = 0 AND partition_number = 2 AND data_compression_desc = 'PAGE')
 UNION ALL SELECT 'NONE partition', (SELECT COUNT(*) FROM sys.partitions WHERE object_id = OBJECT_ID(N'lab.FixturePartitioned') AND index_id = 0 AND partition_number = 3 AND data_compression_desc = 'NONE')
 UNION ALL SELECT 'PAGE index', (SELECT COUNT(*) FROM sys.partitions p JOIN sys.indexes i ON i.object_id = p.object_id AND i.index_id = p.index_id WHERE i.object_id = OBJECT_ID(N'lab.ParcelCompressed') AND i.name = N'IX_ParcelCompressed_Payload' AND p.data_compression_desc = 'PAGE')
 UNION ALL SELECT 'ROW table', (SELECT COUNT(*) FROM sys.partitions WHERE object_id = OBJECT_ID(N'lab.ParcelCompressed') AND index_id = 1 AND data_compression_desc = 'ROW')
 UNION ALL SELECT 'legacy collation', (SELECT COUNT(*) FROM sys.columns WHERE object_id = OBJECT_ID(N'lab.ParcelCompressed') AND name = N'LegacyCode' AND collation_name = N'SQL_Latin1_General_CP1_CI_AS')
 UNION ALL SELECT 'UTF8 collation', (SELECT COUNT(*) FROM sys.columns WHERE object_id = OBJECT_ID(N'lab.ParcelCompressed') AND name = N'Utf8Code' AND collation_name = N'Latin1_General_100_CI_AS_SC_UTF8')
 UNION ALL SELECT 'temporal table', (SELECT COUNT(*) FROM sys.tables WHERE object_id = OBJECT_ID(N'lab.ParcelTemporal') AND temporal_type = 2 AND history_table_id = OBJECT_ID(N'lab.ParcelHistory'))
 UNION ALL SELECT 'implicit graph index', (SELECT COUNT(*) FROM sys.indexes WHERE object_id = OBJECT_ID(N'lab.ParcelPoint') AND index_id > 0 AND is_unique = 1)
 UNION ALL SELECT 'columnstore', (SELECT COUNT(*) FROM sys.indexes WHERE object_id = OBJECT_ID(N'lab.ParcelMetric') AND name = N'IX_ParcelMetric_Columnstore' AND type = 6)
 UNION ALL SELECT 'computed column', (SELECT COUNT(*) FROM sys.computed_columns WHERE object_id = OBJECT_ID(N'lab.ParcelExtras') AND name = N'NextId' AND is_persisted = 1)
 UNION ALL SELECT 'sparse column', (SELECT COUNT(*) FROM sys.columns WHERE object_id = OBJECT_ID(N'lab.ParcelExtras') AND name = N'Tag' AND is_sparse = 1)
 UNION ALL SELECT 'rowversion', (SELECT COUNT(*) FROM sys.columns WHERE object_id = OBJECT_ID(N'lab.ParcelExtras') AND name = N'Stamp' AND system_type_id = 189)
 UNION ALL SELECT 'masked column', (SELECT COUNT(*) FROM sys.masked_columns WHERE object_id = OBJECT_ID(N'lab.ParcelExtras') AND name = N'Recipient' AND is_masked = 1)
 UNION ALL SELECT 'DDL trigger', (SELECT COUNT(*) FROM sys.triggers WHERE parent_class = 0 AND name = N'ParcelDdlMarker' AND is_disabled = 0)
 UNION ALL SELECT 'PAGE aligned index partition', (SELECT COUNT(*) FROM sys.partitions p JOIN sys.indexes i ON i.object_id = p.object_id AND i.index_id = p.index_id WHERE i.object_id = OBJECT_ID(N'lab.FixturePartitioned') AND i.name = N'IX_FixturePartitioned_Id' AND p.partition_number = 2 AND p.data_compression_desc = 'PAGE')
 UNION ALL SELECT 'alias type', (
   SELECT COUNT(*) FROM sys.types
   WHERE user_type_id = TYPE_ID(N'lab.ParcelCode') AND is_user_defined = 1 AND is_table_type = 0
     AND system_type_id = TYPE_ID(N'varchar') AND max_length = 20 AND is_nullable = 0
 )
 UNION ALL SELECT 'table description', (
   SELECT COUNT(*) FROM sys.extended_properties
   WHERE class = 1 AND major_id = OBJECT_ID(N'lab.ParcelCompressed', N'U') AND minor_id = 0
     AND name = N'MS_Description' AND CONVERT(nvarchar(4000), value) = N'Fictional parcel tracking fixture'
 )
 UNION ALL SELECT 'fulltext search property list', (
   SELECT COUNT(*) FROM sys.registered_search_property_lists WHERE name = N'ParcelProperties'
 )
 UNION ALL SELECT 'fulltext stopword', (SELECT COUNT(*) FROM sys.fulltext_stopwords w JOIN sys.fulltext_stoplists s ON s.stoplist_id = w.stoplist_id WHERE s.name = N'ParcelStoplist' AND w.stopword = N'parcelword' AND w.language_id = 1033)
 UNION ALL SELECT 'fulltext index', (SELECT COUNT(*) FROM sys.fulltext_indexes WHERE object_id = OBJECT_ID(N'lab.ParcelSearch'))
) AS checks;
'@
    foreach ($row in Invoke-E2ESql -Database $Database -Query $checks) {
        $expected = if ($row.Feature -like 'fulltext*' -and -not $FullTextEnabled) { 0 } elseif ($row.Feature -eq 'node indexes') { 2 } else { 1 }
        Assert-E2EEqual -Expected $expected -Actual ([int]$row.Actual) -Context "$Database $($row.Feature)"
    }
}

$testFailed = $false
try {
    $tempItem = Get-Item -LiteralPath $tempRoot -Force -ErrorAction Stop
    if ($tempItem.Attributes -band [IO.FileAttributes]::ReparsePoint) {
        throw 'Refusing a reparse-point temp root.'
    }
    $directory = New-Item -ItemType Directory -Path $testRoot
    if ($directory.Attributes -band [IO.FileAttributes]::ReparsePoint) {
        throw 'Refusing a reparse-point test directory.'
    }
    $ownedTestRoot = $directory.FullName
    $features = Invoke-E2ESql -Database master -Query @'
SELECT CONVERT(varchar(30), SERVERPROPERTY('ProductVersion')) AS ProductVersion,
       CONVERT(int, SERVERPROPERTY('IsFullTextInstalled')) AS FullTextInstalled,
       CONVERT(int, SERVERPROPERTY('IsXTPSupported')) AS XtpSupported;
'@
    if ([int]$features.XtpSupported -ne 1) {
        throw 'Public E2E requires SQL Server with memory-optimized data support.'
    }
    $fullTextEnabled = [int]$features.FullTextInstalled -eq 1
    Write-Output "Fixture features: SQL Server $($features.ProductVersion); XTP=on; FullText=$(if ($fullTextEnabled) { 'on' } else { 'off' })."
    foreach ($name in @($source, $restored, $direct, $caseSource, $caseTarget, $transactionSource)) {
        $exists = Invoke-E2ESql -Database master -Query "SELECT DB_ID(N'$name') AS Id;"
        if ($exists.Id -ne [DBNull]::Value) {
            throw 'Refusing to reuse an existing fixture database.'
        }
        $created.Add($name)
        $collation = if ($name -in @($caseSource, $caseTarget)) { ' COLLATE Latin1_General_100_CS_AS' } else { '' }
        Invoke-E2ESql -Database master -Query "CREATE DATABASE [$name]$collation;" | Out-Null
        if ($name -in @($source, $restored, $direct)) {
            Invoke-E2ESql -Database master -Query "ALTER DATABASE [$name] ADD FILEGROUP [FixtureArchive];" | Out-Null
            Invoke-E2ESql -Database master -Query "ALTER DATABASE [$name] ADD FILEGROUP [FixtureXtp] CONTAINS MEMORY_OPTIMIZED_DATA;" | Out-Null
            $dataFile = Invoke-E2ESql -Database master -Query "SELECT physical_name + N'.archive.ndf' AS ArchivePath FROM sys.master_files WHERE database_id = DB_ID(N'$name') AND file_id = 1;"
            $archivePath = $dataFile.ArchivePath.Replace("'", "''")
            Invoke-E2ESql -Database master -Query "ALTER DATABASE [$name] ADD FILE (NAME = FixtureArchiveData, FILENAME = N'$archivePath') TO FILEGROUP [FixtureArchive];" | Out-Null
            $xtpPath = $dataFile.ArchivePath.Replace('.archive.ndf', '.xtp').Replace("'", "''")
            Invoke-E2ESql -Database master -Query "ALTER DATABASE [$name] ADD FILE (NAME = FixtureXtpData, FILENAME = N'$xtpPath') TO FILEGROUP [FixtureXtp];" | Out-Null
        }
    }
    $fixture = Join-Path $PSScriptRoot 'Fixture.sql'
    $fullTextValue = if ($fullTextEnabled) { '1' } else { '0' }
    Invoke-E2ESql -Database $source -InputFile $fixture -Variable @("SourceDatabase=$source", "FullTextEnabled=$fullTextValue") | Out-Null
    Invoke-E2ESql -Database $source -Query @"
CREATE TABLE lab.JoinLeft (
    RefId int NOT NULL,
    SafeId int NOT NULL,
    Amount decimal(12,2),
    LegacyLabel varchar(20) COLLATE SQL_Latin1_General_CP1_CI_AS
);
CREATE TABLE lab.JoinRight (
    RefId bigint NOT NULL,
    SafeId int NOT NULL,
    Amount decimal(12,3)
);
GO
CREATE VIEW lab.JoinTypeWarning AS
SELECT a.RefId FROM [$source].lab.JoinLeft AS a JOIN [$source].lab.JoinRight AS b
ON (a.RefId = b.RefId AND (NOT (a.Amount = b.Amount) OR a.SafeId = b.SafeId));
GO
CREATE VIEW lab.JoinQualifiedTypeWarning AS
SELECT [$source].lab.JoinLeft.RefId FROM [$source].lab.JoinLeft JOIN [$source].lab.JoinRight
ON [$source].lab.JoinLeft.RefId = [$source].lab.JoinRight.RefId;
GO
CREATE VIEW lab.JoinTypeControl AS
SELECT a.RefId FROM lab.JoinLeft AS a JOIN lab.JoinRight AS b
ON CAST(a.RefId AS bigint) = b.RefId AND a.SafeId = b.SafeId
WHERE a.RefId = b.RefId AND EXISTS (
    SELECT 1 FROM lab.JoinLeft AS a JOIN lab.JoinRight AS b ON a.SafeId = b.SafeId
    WHERE a.RefId = b.RefId
);
GO
CREATE VIEW lab.JoinAliasScopeControl AS
SELECT a.RefId FROM lab.JoinLeft AS a JOIN lab.JoinLeft AS b ON a.RefId = b.RefId
WHERE EXISTS (SELECT 1 FROM lab.JoinLeft AS a JOIN lab.JoinRight AS b ON a.SafeId = b.SafeId);
GO
"@ | Out-Null
    Assert-E2EEqual -Expected 2 -Actual ([int](Invoke-E2ESql -Database $source -Query 'SELECT COUNT(*) AS Total FROM lab.Parent;').Total) -Context 'Source seed count'
    Assert-E2EFixtureFeatureSet -Database $source -FullTextEnabled $fullTextEnabled
    $expected = @(Get-E2ECatalog -Database $source)
    Assert-E2ETenantPolicy -Database $source
    Assert-E2ETenantRowVisibility -Database $source -TenantId 1 -ExpectedCount 1 -ExpectedName 'tenant-one'
    Assert-E2ETenantRowVisibility -Database $source -TenantId 2 -ExpectedCount 1 -ExpectedName 'tenant-two'

    $exportArgs = @{Server = $Server; Database = $source; OutputDirectory = (Join-Path $testRoot 'export') }
    if ($Credential) {
        $exportArgs.Credential = $Credential
    }
    if ($ModulePath) {
        $exportArgs.ModulePath = $ModulePath
    }
    if ($TrustServerCertificate) {
        $exportArgs.TrustServerCertificate = $true
    }
    & $exporter @exportArgs | Out-Null
    Invoke-E2EInstall -Database $restored -Folder $exportArgs.OutputDirectory

    $directArgs = @{Server = $Server; Database = $source; OutputDirectory = (Join-Path $testRoot 'direct') }
    if ($Credential) {
        $directArgs.Credential = $Credential
    }
    if ($ModulePath) {
        $directArgs.ModulePath = $ModulePath
    }
    if ($TrustServerCertificate) {
        $directArgs.TrustServerCertificate = $true
    }
    & $directGenerator @directArgs | Out-Null
    $filegroupWarnings = foreach ($report in @(
            (Join-Path $exportArgs.OutputDirectory 'Install.warnings.txt')
            (Join-Path $directArgs.OutputDirectory 'Install.dependencies.txt')
        )) {
        @(Select-String -LiteralPath $report -SimpleMatch 'Required filegroup: FixtureArchive.').Count
    }
    Assert-E2EEqual -Expected '1,1' -Actual ($filegroupWarnings -join ',') -Context 'Filegroup warnings in both installer reports'
    foreach ($report in @(
            (Join-Path $exportArgs.OutputDirectory 'Install.warnings.txt')
            (Join-Path $directArgs.OutputDirectory 'Install.dependencies.txt')
        )) {
        $reportText = [IO.File]::ReadAllText($report)
        $joinWarnings = @($reportText -split '\r?\n' | Where-Object { $_ -like '*JOIN type mismatch:*' })
        Assert-E2EEqual -Expected 3 -Actual $joinWarnings.Count -Context "JOIN type warnings in $([IO.Path]::GetFileName($report))"
        if ($reportText -notmatch 'Legacy collation: SQL_Latin1_General_CP1_CI_AS' -or
            ($joinWarnings -join ' ') -notmatch 'a\.RefId \(int\) = b\.RefId \(bigint\)' -or
            ($joinWarnings -join ' ') -notmatch 'a\.Amount \(decimal\(12,2\)\) = b\.Amount \(decimal\(12,3\)\)' -or
            ($joinWarnings -join ' ') -notmatch 'lab\.JoinLeft\.RefId \(int\) = lab\.JoinRight\.RefId \(bigint\)' -or
            @($joinWarnings | Where-Object { $_ -notmatch 'Join(?:Qualified)?TypeWarning' }).Count) {
            throw "Expected collation and JOIN details in $report."
        }
    }
    # Memory-optimized DDL cannot run inside a user transaction. Exercise rollback on a disk-based package.
    Invoke-E2ESql -Database $transactionSource -Query 'CREATE TABLE dbo.TransactionSample (Id int NOT NULL);' | Out-Null
    $failed = Join-Path $testRoot 'failed'
    $failureArgs = $directArgs.Clone()
    $failureArgs.Database = $transactionSource
    $failureArgs.OutputDirectory = $failed
    & $directGenerator @failureArgs | Out-Null
    $objects = Join-Path $failed 'objects'
    [IO.File]::WriteAllText((Join-Path $objects '9997.rollback.sql'), "CREATE TABLE dbo.E2E_RollbackProbe (Id int NOT NULL);`nGO`n")
    [IO.File]::WriteAllText((Join-Path $objects '9998.fail.sql'), "CREATE TABLE dbo.E2E_Failure (Id int, Id int);`nGO`n")
    [IO.File]::WriteAllText((Join-Path $objects '9999.marker.sql'), "CREATE TABLE dbo.E2E_LaterMarker (Id int NOT NULL);`nGO`n")
    $failedInstall = Join-Path $failed 'Install.sql'
    $installText = [IO.File]::ReadAllText($failedInstall)
    $commit = 'COMMIT TRANSACTION;'
    if ($installText.IndexOf($commit, [StringComparison]::Ordinal) -lt 0) {
        throw 'Expected transactional installer for failure injection.'
    }
    $injected = ':r "objects/9997.rollback.sql"' + "`nGO`n" + ':r "objects/9998.fail.sql"' + "`nGO`n" + ':r "objects/9999.marker.sql"' + "`nGO`n"
    [IO.File]::WriteAllText($failedInstall, $installText.Replace($commit, $injected + $commit))
    $start = [Diagnostics.ProcessStartInfo]::new((Get-Process -Id $PID).Path)
    $start.ArgumentList.Add('-NoProfile')
    $start.ArgumentList.Add('-NonInteractive')
    $start.ArgumentList.Add('-File')
    $start.ArgumentList.Add((Join-Path $PSScriptRoot 'Invoke-FailingInstall.ps1'))
    foreach ($value in @('-Server', $Server, '-Database', $direct, '-InputFile', $failedInstall)) {
        $start.ArgumentList.Add($value)
    }
    if ($ModulePath) {
        $start.ArgumentList.Add('-ModulePath'); $start.ArgumentList.Add($ModulePath)
    }
    if ($TrustServerCertificate) {
        $start.ArgumentList.Add('-TrustServerCertificate')
    }
    if ($Credential) {
        $start.Environment['MSSQL_E2E_USER'] = $Credential.UserName
        $start.Environment['MSSQL_E2E_PASSWORD'] = $Credential.GetNetworkCredential().Password
    } else {
        $null = $start.Environment.Remove('MSSQL_E2E_USER')
        $null = $start.Environment.Remove('MSSQL_E2E_PASSWORD')
    }
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $process = [Diagnostics.Process]::Start($start)
    $null = $start.Environment.Remove('MSSQL_E2E_PASSWORD')
    try {
        $out = $process.StandardOutput.ReadToEndAsync()
        $err = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit(60000)) {
            $process.Kill($true); throw 'Failing installer child timed out.'
        }
        $null = $out.GetAwaiter().GetResult()
        $null = $err.GetAwaiter().GetResult()
        Assert-E2EEqual -Expected 17 -Actual $process.ExitCode -Context 'Failing DDL process exit'
    } finally {
        $process.Dispose()
    }
    foreach ($object in @('dbo.TransactionSample', 'dbo.E2E_RollbackProbe', 'dbo.E2E_Failure', 'dbo.E2E_LaterMarker')) {
        $id = (Invoke-E2ESql -Database $direct -Query "SELECT OBJECT_ID(N'$object') AS Id;").Id
        if ($id -ne [DBNull]::Value -and $null -ne $id) {
            throw "$object remained after failing install."
        }
    }
    Invoke-E2EInstall -Database $direct -Folder $directArgs.OutputDirectory

    $regressionErrors = [Collections.Generic.List[string]]::new()
    foreach ($target in @($restored, $direct)) {
        try {
            Assert-E2ETenantPolicy -Database $target
        } catch {
            $regressionErrors.Add("Tenant policy metadata failed in $target`: $($_.Exception.Message)")
        }
        try {
            Assert-E2ETenantRowVisibility -Database $target -TenantId 1 -ExpectedCount 0
            Assert-E2ETenantRowVisibility -Database $target -TenantId 2 -ExpectedCount 0
            Invoke-E2ESql -Database $target -Query "INSERT lab.TenantRows (TenantId, RowName) VALUES (1, N'tenant-one'), (2, N'tenant-two');" | Out-Null
            try {
                Assert-E2ETenantRowVisibility -Database $target -TenantId 1 -ExpectedCount 1 -ExpectedName 'tenant-one'
                Assert-E2ETenantRowVisibility -Database $target -TenantId 2 -ExpectedCount 1 -ExpectedName 'tenant-two'
            } finally {
                foreach ($tenantId in @(1, 2)) {
                    Invoke-E2ESql -Database $target -Query "EXEC sys.sp_set_session_context @key = N'TenantId', @value = $tenantId; DELETE FROM lab.TenantRows;" | Out-Null
                }
            }
        } catch {
            $regressionErrors.Add("Tenant visibility failed in $target`: $($_.Exception.Message)")
        }
    }

    try {
        foreach ($database in @($caseSource, $caseTarget)) {
            Assert-E2EEqual -Expected 'Latin1_General_100_CS_AS' -Actual ([string](Invoke-E2ESql -Database $database -Query 'SELECT CONVERT(sysname, DATABASEPROPERTYEX(DB_NAME(), N''Collation'')) AS Collation;').Collation) -Context "$database case-sensitive collation"
        }
        Invoke-E2ESql -Database $caseSource -Query 'CREATE SCHEMA lab;' | Out-Null
        Invoke-E2ESql -Database $caseSource -Query 'CREATE PROCEDURE lab.EchoCase AS SELECT 11 AS Marker;' | Out-Null
        Invoke-E2ESql -Database $caseSource -Query 'CREATE PROCEDURE lab.echocase AS SELECT 22 AS Marker;' | Out-Null
        Assert-E2EEqual -Expected 11 -Actual ([int](Invoke-E2ESql -Database $caseSource -Query 'EXEC lab.EchoCase;').Marker) -Context 'Case source upper procedure'
        Assert-E2EEqual -Expected 22 -Actual ([int](Invoke-E2ESql -Database $caseSource -Query 'EXEC lab.echocase;').Marker) -Context 'Case source lower procedure'
        $caseArgs = $exportArgs.Clone()
        $caseArgs.Database = $caseSource
        $caseArgs.OutputDirectory = Join-Path $testRoot 'case-export'
        & $exporter @caseArgs | Out-Null
        $caseDirect = $caseArgs.Clone()
        $caseDirect.OutputDirectory = Join-Path $testRoot 'case-direct'
        & $directGenerator @caseDirect | Out-Null
        $caseWarningCounts = foreach ($report in @(
                (Join-Path $caseArgs.OutputDirectory 'Install.warnings.txt')
                (Join-Path $caseDirect.OutputDirectory 'Install.dependencies.txt')
            )) {
            @(Select-String -LiteralPath $report -SimpleMatch 'may collide under a case-insensitive target collation').Count
        }
        Assert-E2EEqual -Expected '1,1' -Actual ($caseWarningCounts -join ',') -Context 'Case sensitivity warnings in both installer reports'
        $paths = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($file in Get-ChildItem -LiteralPath $caseArgs.OutputDirectory -Recurse -File -Filter '*.sql') {
            $relative = [IO.Path]::GetRelativePath($caseArgs.OutputDirectory, $file.FullName)
            if (-not $paths.Add($relative)) {
                throw "Case-equivalent SQL include path: $relative"
            }
        }
        Invoke-E2EInstall -Database $caseTarget -Folder $caseArgs.OutputDirectory
        Assert-E2EEqual -Expected 11 -Actual ([int](Invoke-E2ESql -Database $caseTarget -Query 'EXEC lab.EchoCase;').Marker) -Context 'Case target upper procedure'
        Assert-E2EEqual -Expected 22 -Actual ([int](Invoke-E2ESql -Database $caseTarget -Query 'EXEC lab.echocase;').Marker) -Context 'Case target lower procedure'
    } catch {
        $regressionErrors.Add("Case-sensitive procedure round trip failed: $($_.Exception.Message)")
    }
    if ($regressionErrors.Count) {
        throw ($regressionErrors -join "`n")
    }

    foreach ($target in @($restored, $direct)) {
        $collation = Invoke-E2ESql -Database $target -Query "SELECT collation_name FROM sys.columns WHERE object_id=OBJECT_ID(N'lab.JoinLeft') AND name=N'LegacyLabel';"
        Assert-E2EEqual -Expected 'SQL_Latin1_General_CP1_CI_AS' -Actual $collation.collation_name -Context "$target column collation"
    }
    $triggerProbe = @'
BEGIN TRY
    BEGIN TRANSACTION;
    INSERT lab.Parent(Name) VALUES (N'probe');
    INSERT lab.Child(ParentId, Label) VALUES (CONVERT(int, SCOPE_IDENTITY()), N'forbidden');
    ROLLBACK TRANSACTION;
    SELECT 0 AS ErrorNumber;
END TRY
BEGIN CATCH
    IF XACT_STATE() <> 0 ROLLBACK TRANSACTION;
    SELECT ERROR_NUMBER() AS ErrorNumber;
END CATCH;
'@
    foreach ($target in @($restored, $direct)) {
        $actual = @(Get-E2ECatalog -Database $target)
        $differences = @(Compare-Object $expected $actual -CaseSensitive)
        if ($differences) {
            $samples = $differences | Select-Object -First 4 -ExpandProperty InputObject
            throw "Catalog mismatch in $target. $($samples -join ' / ')"
        }
        Assert-E2EFixtureFeatureSet -Database $target -FullTextEnabled $fullTextEnabled
        Assert-E2EEqual -Expected 0 -Actual ([int](Invoke-E2ESql -Database $target -Query 'SELECT COUNT(*) AS Total FROM lab.Parent;').Total) -Context "$target seed rows"
        Assert-E2EEqual -Expected 0 -Actual ([int](Invoke-E2ESql -Database $target -Query 'SELECT COUNT(*) AS Total FROM lab.ParentNames;').Total) -Context "$target view binding"
        Assert-E2EEqual -Expected 0 -Actual ([int](Invoke-E2ESql -Database $target -Query 'SELECT lab.ParentCount() AS Total;').Total) -Context "$target function binding"
        Assert-E2EEqual -Expected 0 -Actual ([int](Invoke-E2ESql -Database $target -Query 'EXEC lab.ReadParentCount;').Total) -Context "$target procedure binding"
        Assert-E2EEqual -Expected 51020 -Actual ([int](Invoke-E2ESql -Database $target -Query $triggerProbe).ErrorNumber) -Context "$target trigger behavior"
        $legacyProbe = @'
SET XACT_ABORT OFF;
BEGIN TRY
    BEGIN TRANSACTION;
    INSERT lab.ParcelLegacy(ParcelId) VALUES (710001);
    DECLARE @boundDefault int = (SELECT Score FROM lab.ParcelLegacy WHERE ParcelId = 710001);
    DECLARE @ruleError int = 0;
    BEGIN TRY
        UPDATE lab.ParcelLegacy SET Score = -1 WHERE ParcelId = 710001;
    END TRY
    BEGIN CATCH
        SET @ruleError = ERROR_NUMBER();
    END CATCH;
    ROLLBACK TRANSACTION;
    SELECT @boundDefault AS BoundDefault, @ruleError AS RuleError;
END TRY
BEGIN CATCH
    IF XACT_STATE() <> 0 ROLLBACK TRANSACTION;
    THROW;
END CATCH;
'@
        $legacy = Invoke-E2ESql -Database $target -Query $legacyProbe
        Assert-E2EEqual -Expected '1/513' -Actual "$($legacy.BoundDefault)/$($legacy.RuleError)" -Context "$target legacy default and rule behavior"
        $parcelProbe = @'
BEGIN TRY
    BEGIN TRANSACTION;
    INSERT lab.ParcelSearch(ParcelId, Description) VALUES (900001, N'fictional parcel');
    SELECT STRING_AGG(StepName, ',') WITHIN GROUP (ORDER BY LogId) AS TriggerSteps
    FROM lab.ParcelTriggerLog WHERE ParcelId = 900001;
    ROLLBACK TRANSACTION;
END TRY
BEGIN CATCH
    IF XACT_STATE() <> 0 ROLLBACK TRANSACTION;
    THROW;
END CATCH;
'@
        Assert-E2EEqual -Expected 'first,last' -Actual ([string](Invoke-E2ESql -Database $target -Query $parcelProbe).TriggerSteps) -Context "$target trigger sequence"
        $graphProbe = @'
BEGIN TRY
    BEGIN TRANSACTION;
    INSERT lab.ParcelNode(ParcelId, Label) VALUES (1, N'first'), (2, N'second');
    INSERT lab.ParcelRoute($from_id, $to_id, RouteName)
    SELECT a.$node_id, b.$node_id, N'fictional route'
    FROM lab.ParcelNode AS a CROSS JOIN lab.ParcelNode AS b
    WHERE a.ParcelId = 1 AND b.ParcelId = 2;
    SELECT COUNT(*) AS EdgeCount FROM lab.ParcelRoute;
    ROLLBACK TRANSACTION;
END TRY
BEGIN CATCH
    IF XACT_STATE() <> 0 ROLLBACK TRANSACTION;
    THROW;
END CATCH;
'@
        Assert-E2EEqual -Expected 1 -Actual ([int](Invoke-E2ESql -Database $target -Query $graphProbe).EdgeCount) -Context "$target graph edge insert"
        $storageProbe = @'
BEGIN TRY
    BEGIN TRANSACTION;
    INSERT lab.ParcelCompressed(ParcelId, LegacyCode, Utf8Code) VALUES (1, 'alpha', NCHAR(233));
    SELECT DATALENGTH(Utf8Code) AS Utf8Bytes FROM lab.ParcelCompressed WHERE ParcelId = 1;
    ROLLBACK TRANSACTION;
END TRY
BEGIN CATCH
    IF XACT_STATE() <> 0 ROLLBACK TRANSACTION;
    THROW;
END CATCH;
'@
        Assert-E2EEqual -Expected 2 -Actual ([int](Invoke-E2ESql -Database $target -Query $storageProbe).Utf8Bytes) -Context "$target UTF8 varchar storage"
        Invoke-E2ESql -Database $target -Query "INSERT lab.ParcelMemory(ParcelId, Status) VALUES (1, N'created');" | Out-Null
        try {
            Assert-E2EEqual -Expected 1 -Actual ([int](Invoke-E2ESql -Database $target -Query 'SELECT COUNT(*) AS Total FROM lab.ParcelMemory WHERE ParcelId = 1;').Total) -Context "$target XTP write"
        } finally {
            Invoke-E2ESql -Database $target -Query 'DELETE lab.ParcelMemory WHERE ParcelId = 1;' | Out-Null
        }
        $partition = Invoke-E2ESql -Database $target -Query @'
INSERT lab.FixturePartitioned VALUES (11);
SELECT p.partition_number, fg.name AS filegroup_name
FROM sys.partitions AS p
JOIN sys.indexes AS i ON i.object_id = p.object_id AND i.index_id = p.index_id
JOIN sys.destination_data_spaces AS ds ON ds.partition_scheme_id = i.data_space_id AND ds.destination_id = p.partition_number
JOIN sys.filegroups AS fg ON fg.data_space_id = ds.data_space_id
WHERE p.object_id = OBJECT_ID(N'lab.FixturePartitioned') AND p.index_id = 0 AND p.rows = 1;
'@
        Assert-E2EEqual -Expected '2/FixtureArchive' -Actual "$($partition.partition_number)/$($partition.filegroup_name)" -Context "$target write to FixtureArchive"
    }
    $viewDefinition = [string](Invoke-E2ESql -Database $restored -Query "SELECT OBJECT_DEFINITION(OBJECT_ID(N'lab.ParentNames')) AS Definition;").Definition
    if ($viewDefinition.Contains($source, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'Restored view still references the source database.'
    }

    $exportRoot = $exportArgs.OutputDirectory
    $firstFiles = @(Get-ChildItem -LiteralPath $exportRoot -Recurse -File -Filter '*.sql' |
            ForEach-Object { [IO.Path]::GetRelativePath($exportRoot, $_.FullName).Replace('\', '/') } | Sort-Object -CaseSensitive)
    foreach ($target in @($restored, $direct)) {
        $exportAgain = Join-Path $testRoot "export-again-$target"
        $reexportArgs = $exportArgs.Clone()
        $reexportArgs.Database = $target
        $reexportArgs.OutputDirectory = $exportAgain
        & $exporter @reexportArgs | Out-Null
        $secondFiles = @(Get-ChildItem -LiteralPath $exportAgain -Recurse -File -Filter '*.sql' |
                ForEach-Object { [IO.Path]::GetRelativePath($exportAgain, $_.FullName).Replace('\', '/') } | Sort-Object -CaseSensitive)
        Assert-E2EEqual -Expected ($firstFiles -join [char]10) -Actual ($secondFiles -join [char]10) -Context "$target re-exported SQL file paths"
        foreach ($relative in $firstFiles) {
            $firstHash = (Get-FileHash -LiteralPath (Join-Path $exportRoot $relative) -Algorithm SHA256).Hash
            $secondHash = (Get-FileHash -LiteralPath (Join-Path $exportAgain $relative) -Algorithm SHA256).Hash
            Assert-E2EEqual -Expected $firstHash -Actual $secondHash -Context "$target re-exported $relative bytes"
        }
    }

    Write-Output 'Public SQL Server E2E passed: exporter, direct generator, catalog, binding, re-export, and included DDL failure.'
} catch {
    $testFailed = $true
    throw
} finally {
    $cleanupErrors = [Collections.Generic.List[string]]::new()
    foreach ($name in $created) {
        try {
            Invoke-E2ESql -Database master -Query "IF DB_ID(N'$name') IS NOT NULL BEGIN ALTER DATABASE [$name] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [$name]; END;" | Out-Null
        } catch {
            $cleanupErrors.Add($name)
        }
    }
    try {
        if ($ownedTestRoot -and (Test-Path -LiteralPath $ownedTestRoot)) {
            $item = Get-Item -LiteralPath $ownedTestRoot -Force -ErrorAction Stop
            $parent = [IO.Path]::GetFullPath((Split-Path -Parent $item.FullName))
            if ($item.FullName -cne $ownedTestRoot -or
                $ownedTestRoot -cne [IO.Path]::GetFullPath($testRoot) -or
                $parent -cne $tempRoot -or
                ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                throw 'Refusing unsafe E2E temp directory cleanup.'
            }
            Remove-Item -LiteralPath $ownedTestRoot -Recurse -Force
        }
    } catch {
        $cleanupErrors.Add('temporary files')
    }
    if ($cleanupErrors.Count) {
        $message = "E2E cleanup failed for $($cleanupErrors -join ', ')."
        if (!$testFailed) { throw $message }
        Write-Warning $message
    }
}
