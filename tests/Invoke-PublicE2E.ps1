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
$caseSource = 'mssqldump_e2e_' + $suffix + '_case_source'
$caseTarget = 'mssqldump_e2e_' + $suffix + '_case_target'
$created = [Collections.Generic.List[string]]::new()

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
 WHERE s.name = 'lab' AND o.type IN ('U', 'TT')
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
 UNION ALL
 SELECT 'index-column', o.name + '.' + i.name + '.' + c.name,
   CONVERT(varchar(4), ic.key_ordinal) + ':' +
   CONVERT(varchar(1), ic.is_descending_key) + ':' + CONVERT(varchar(1), ic.is_included_column)
 FROM sys.index_columns ic JOIN sys.indexes i ON i.object_id = ic.object_id AND i.index_id = ic.index_id
 JOIN sys.objects o ON o.object_id = ic.object_id
 JOIN sys.schemas s ON s.schema_id = o.schema_id
 JOIN sys.columns c ON c.object_id = ic.object_id AND c.column_id = ic.column_id
 WHERE s.name = 'lab' AND o.type = 'U' AND i.index_id > 0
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
    foreach ($name in @($source, $restored, $direct, $caseSource, $caseTarget)) {
        $exists = Invoke-E2ESql -Database master -Query "SELECT DB_ID(N'$name') AS Id;"
        if ($exists.Id -ne [DBNull]::Value) {
            throw 'Refusing to reuse an existing fixture database.'
        }
        $created.Add($name)
        $collation = if ($name -in @($caseSource, $caseTarget)) { ' COLLATE Latin1_General_100_CS_AS' } else { '' }
        Invoke-E2ESql -Database master -Query "CREATE DATABASE [$name]$collation;" | Out-Null
        if ($name -in @($source, $restored, $direct)) {
            Invoke-E2ESql -Database master -Query "ALTER DATABASE [$name] ADD FILEGROUP [FixtureArchive];" | Out-Null
            $dataFile = Invoke-E2ESql -Database master -Query "SELECT physical_name + N'.archive.ndf' AS ArchivePath FROM sys.master_files WHERE database_id = DB_ID(N'$name') AND file_id = 1;"
            $archivePath = $dataFile.ArchivePath.Replace("'", "''")
            Invoke-E2ESql -Database master -Query "ALTER DATABASE [$name] ADD FILE (NAME = FixtureArchiveData, FILENAME = N'$archivePath') TO FILEGROUP [FixtureArchive];" | Out-Null
        }
    }
    $fixture = Join-Path $PSScriptRoot 'Fixture.sql'
    Invoke-E2ESql -Database $source -InputFile $fixture -Variable @("SourceDatabase=$source") | Out-Null
    Invoke-E2ESql -Database $source -Query @'
CREATE PARTITION FUNCTION FixtureRange(int) AS RANGE RIGHT FOR VALUES (10, 20);
GO
CREATE PARTITION SCHEME FixtureLayout AS PARTITION FixtureRange TO ([PRIMARY], [FixtureArchive], [FixtureArchive]);
GO
CREATE TABLE lab.FixturePartitioned (Id int NOT NULL) ON FixtureLayout(Id);
GO
'@ | Out-Null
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
    $failed = Join-Path $testRoot 'failed'
    Copy-Item -LiteralPath $directArgs.OutputDirectory -Destination $failed -Recurse
    $objects = Join-Path $failed 'objects'
    [IO.File]::WriteAllText((Join-Path $objects '9997.rollback.sql'), "CREATE TABLE lab.E2E_RollbackProbe (Id int NOT NULL);`nGO`n")
    [IO.File]::WriteAllText((Join-Path $objects '9998.fail.sql'), "CREATE TABLE lab.E2E_Failure (Id int, Id int);`nGO`n")
    [IO.File]::WriteAllText((Join-Path $objects '9999.marker.sql'), "CREATE TABLE lab.E2E_LaterMarker (Id int NOT NULL);`nGO`n")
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
    foreach ($object in @('lab.E2E_RollbackProbe', 'lab.E2E_Failure', 'lab.E2E_LaterMarker')) {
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
    $expected = @(Get-E2ECatalog -Database $source)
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
        $differences = @(Compare-Object $expected $actual)
        if ($differences) {
            $samples = $differences | Select-Object -First 4 -ExpandProperty InputObject
            throw "Catalog mismatch in $target. $($samples -join ' / ')"
        }
        Assert-E2EEqual -Expected 0 -Actual ([int](Invoke-E2ESql -Database $target -Query 'SELECT COUNT(*) AS Total FROM lab.Parent;').Total) -Context "$target seed rows"
        Assert-E2EEqual -Expected 0 -Actual ([int](Invoke-E2ESql -Database $target -Query 'SELECT COUNT(*) AS Total FROM lab.ParentNames;').Total) -Context "$target view binding"
        Assert-E2EEqual -Expected 0 -Actual ([int](Invoke-E2ESql -Database $target -Query 'SELECT lab.ParentCount() AS Total;').Total) -Context "$target function binding"
        Assert-E2EEqual -Expected 0 -Actual ([int](Invoke-E2ESql -Database $target -Query 'EXEC lab.ReadParentCount;').Total) -Context "$target procedure binding"
        Assert-E2EEqual -Expected 51020 -Actual ([int](Invoke-E2ESql -Database $target -Query $triggerProbe).ErrorNumber) -Context "$target trigger behavior"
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

    $exportAgain = Join-Path $testRoot 'export-again'
    $exportArgs.Database = $restored
    $exportArgs.OutputDirectory = $exportAgain
    & $exporter @exportArgs | Out-Null
    $exportRoot = Join-Path $testRoot 'export'
    $firstFiles = @(Get-ChildItem -LiteralPath $exportRoot -Recurse -File -Filter '*.sql' |
            ForEach-Object { [IO.Path]::GetRelativePath($exportRoot, $_.FullName).Replace('\', '/') } | Sort-Object)
    $secondFiles = @(Get-ChildItem -LiteralPath $exportAgain -Recurse -File -Filter '*.sql' |
            ForEach-Object { [IO.Path]::GetRelativePath($exportAgain, $_.FullName).Replace('\', '/') } | Sort-Object)
    Assert-E2EEqual -Expected ($firstFiles -join "`n") -Actual ($secondFiles -join "`n") -Context 'Re-exported SQL file paths'
    foreach ($relative in $firstFiles) {
        $firstSql = [IO.File]::ReadAllText((Join-Path $exportRoot $relative)) -replace "`r`n", "`n"
        $secondSql = [IO.File]::ReadAllText((Join-Path $exportAgain $relative)) -replace "`r`n", "`n"
        $firstSql = $firstSql.Replace("[$source].", '').Replace("$source.", '')
        Assert-E2EEqual -Expected $firstSql -Actual $secondSql -Context "Re-exported $relative"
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
