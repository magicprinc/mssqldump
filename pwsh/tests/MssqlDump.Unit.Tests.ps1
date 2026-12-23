# Copyright © 2026 Andrej Fink (magicprinc)

<#
.SYNOPSIS
Tests SQL package layout, statement handling, and diagnostics.
.DESCRIPTION
Run through build.ps1. These tests pass prepared SQL to the package writer without
a database connection.
#>

BeforeAll {
    $sourceRoot = Split-Path -Parent $PSScriptRoot
    . (Join-Path $sourceRoot 'MssqlDump.Common.ps1')
    . (Join-Path $sourceRoot 'Write-MssqlInstall.ps1')

    $module = @(
        Get-Module -Name SqlServer
        Get-Module -ListAvailable -Name SqlServer
    ) | Where-Object Version -EQ ([version]'22.4.5.1') | Select-Object -First 1
    if (!$module) {
        throw 'Official SqlServer module 22.4.5.1 is required for these tests.'
    }
    $scriptDomPath = Join-Path $module.ModuleBase 'coreclr/Microsoft.SqlServer.TransactSql.ScriptDom.dll'
    if (!(Test-Path -LiteralPath $scriptDomPath -PathType Leaf)) {
        throw 'ScriptDom DLL is missing from SqlServer 22.4.5.1.'
    }

    function Add-TestSourceObject($Objects, [string]$Root, [string]$RelativePath, [string]$Sql) {
        $folder, $leaf = $RelativePath -split '/', 2
        $key = $leaf -replace '\.[^.]+\.sql$', '' -replace '\.sql$', ''
        $schema = if ($key.Contains('.')) { ($key -split '\.', 2)[0] }
        $Objects.Add([pscustomobject]@{
                Path = $RelativePath; Folder = $folder; Schema = $schema; Key = $key
                Sql = $Sql; Urn = $null; Rank = $Objects.Count
            })
        Join-Path $Root $RelativePath
    }

    function Write-TestInstall($Objects, [string]$Root, [string]$SourceDatabase, $DiagnosticContext) {
        $null = [IO.Directory]::CreateDirectory($Root)
        Write-MssqlInstall -DumpPath $Root -SourceDatabase $SourceDatabase -ScriptDomPath $scriptDomPath `
            -DiagnosticContext $DiagnosticContext -SourceObjects $Objects.ToArray()
    }
}

Describe 'Role permission scripting' {
    BeforeAll {
        Initialize-MssqlInstallParser $scriptDomPath
        $roleNames = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        $null = $roleNames.Add('FixtureReader')
        $permissionSource = [pscustomobject]@{}
        Add-Member -InputObject $permissionSource -MemberType ScriptMethod -Name EnumDatabasePermissions -Value {
            [pscustomobject]@{ Grantee = 'FixtureReader'; Grantor = 'FixtureDelegator'; PermissionState = 'GrantWithGrant'; PermissionType = 'EXECUTE' }
            [pscustomobject]@{ Grantee = 'FixtureReader'; Grantor = 'FixtureDelegator'; PermissionState = 'Deny'; PermissionType = 'CREATE TABLE' }
        }
    }

    It 'issues retained database grants and denies as dbo in Roles' {
        $roleParser = [Microsoft.SqlServer.TransactSql.ScriptDom.TSql160Parser]::new($true)
        $sql = @(Get-MssqlDatabasePermissionScript -Database $permissionSource -Parser $roleParser -Principals $roleNames -RoleProjection $true)
        ($sql -join "`n") | Should -BeExactly "DENY CREATE TABLE TO FixtureReader AS dbo;`nGRANT EXECUTE TO FixtureReader WITH GRANT OPTION AS dbo;"
    }

    It 'does not silently replace the original grantor in Full' {
        $roleParser = [Microsoft.SqlServer.TransactSql.ScriptDom.TSql160Parser]::new($true)
        { Get-MssqlDatabasePermissionScript -Database $permissionSource -Parser $roleParser -Principals $roleNames } |
            Should -Throw '*Delegated database permissions*'
    }

    It 'changes only the grantor of a column exception in Roles' {
        $roleParser = [Microsoft.SqlServer.TransactSql.ScriptDom.TSql160Parser]::new($true)
        $sql = 'REVOKE SELECT ON [dbo].[PermissionsProbe] ([Label]) FROM [FixtureReader] AS [FixtureDelegator];'
        ConvertTo-MssqlScopedPermission -Sql $sql -Parser $roleParser -Principals $roleNames |
            Should -BeExactly 'REVOKE SELECT ON [dbo].[PermissionsProbe] ([Label]) FROM [FixtureReader] AS dbo;'
    }
}

if ($IsWindows) {
    Describe 'Windows launcher' {
        It 'returns the exporter exit status when the environment defines ERRORLEVEL' {
            $launcher = Join-Path $sourceRoot 'bin/mssqldump.cmd'
            $savedErrorLevel = $env:ERRORLEVEL
            try {
                $env:ERRORLEVEL = '0'
                $failure = & $launcher -Profile Test -Database 'Orders Archive' -AllDatabases 2>&1
                $failureCode = $LASTEXITCODE
                $env:ERRORLEVEL = '1'
                $help = & $launcher '-?' 2>&1
                $helpCode = $LASTEXITCODE
            } finally {
                $env:ERRORLEVEL = $savedErrorLevel
            }

            ($failure -join ' ') | Should -Match 'Specify either -Database or -AllDatabases'
            $failureCode | Should -Be 1
            ($help -join ' ') | Should -Match 'Exports a SQL Server schema'
            $helpCode | Should -Be 0
        }
    }
}

Describe 'Live install package' {
    BeforeEach {
        $script:fixtureObjects = [Collections.Generic.List[object]]::new()
    }

    It 'refuses a populated destination and preserves its existing file' {
        $destination = Join-Path $TestDrive 'occupied'
        $null = [IO.Directory]::CreateDirectory($destination)
        $sentinel = Join-Path $destination 'keep.txt'
        [IO.File]::WriteAllText($sentinel, 'untouched')

        {
            & (Join-Path $sourceRoot 'Export-MssqlDump.ps1') -Server 'invalid;server' -Database 'Fixture' -OutputDirectory $destination
        } | Should -Throw '*not empty*'
        {
            & (Join-Path $sourceRoot 'Write-MssqlInstallFromDatabase.ps1') -Server 'invalid;server' -Database 'Orders Archive' -OutputDirectory $destination
        } | Should -Throw '*not empty*'
        [IO.File]::ReadAllText($sentinel) | Should -Be 'untouched'
    }

    It 'replaces only static source database references and preserves literals, dynamic SQL, and external references' {
        $dump = Join-Path $TestDrive 'references'
        $view = Add-TestSourceObject -Objects $script:fixtureObjects -Root $dump -RelativePath 'view/dbo.Lookup.sql' -Sql @'
CREATE VIEW [dbo].[Lookup] AS
SELECT a.[Id], 'SourceSample.dbo.Items' AS [LiteralName]
FROM [SourceSample].[dbo].[Items] AS a
JOIN [OtherDb].[dbo].[Items] AS b ON b.[Id] = a.[Id];
'@
        $procedure = Add-TestSourceObject -Objects $script:fixtureObjects -Root $dump -RelativePath 'sp/dbo.DynamicLookup.sql' -Sql @'
CREATE PROCEDURE [dbo].[DynamicLookup] AS
BEGIN
    EXEC (N'SELECT * FROM SourceSample.dbo.Items');
END;
'@
        $null = Add-TestSourceObject -Objects $script:fixtureObjects -Root $dump -RelativePath 'table/dbo.Items.sql' -Sql 'CREATE TABLE [dbo].[Items] ([Id] int NOT NULL);'

        $result = Write-TestInstall -Objects $script:fixtureObjects -Root $dump -SourceDatabase 'SourceSample'
        $rewritten = [IO.File]::ReadAllText($view)
        $rewritten | Should -Match 'FROM\s+\[dbo\]\.\[Items\]'
        $rewritten | Should -Match '\[OtherDb\]\.\[dbo\]\.\[Items\]'
        $rewritten | Should -Match "'SourceSample\.dbo\.Items'"
        [IO.File]::ReadAllText($procedure) | Should -Match "EXEC\s*\(N'SELECT \* FROM SourceSample\.dbo\.Items'\)"
        $result.PortableSelfReferences | Should -BeTrue
    }

    It 'uses LF for generated SQL lines and preserves a multiline value in a rewritten view' {
        $dump = Join-Path $TestDrive 'sql-line-endings'
        $sql = "CREATE VIEW [dbo].[Lookup] AS`r`nSELECT N'A`r`nB' AS [Value] FROM [Fixture].[dbo].[Items];"
        $view = Add-TestSourceObject -Objects $script:fixtureObjects -Root $dump -RelativePath 'view/dbo.Lookup.sql' -Sql $sql
        $null = Add-TestSourceObject -Objects $script:fixtureObjects -Root $dump -RelativePath 'table/dbo.Items.sql' -Sql 'CREATE TABLE [dbo].[Items] (Id int NOT NULL);'

        $result = Write-TestInstall -Objects $script:fixtureObjects -Root $dump -SourceDatabase 'Fixture'

        [IO.File]::ReadAllText($view) | Should -BeExactly ($sql.Replace('[Fixture].', '') + "`nGO`n")
        [IO.File]::ReadAllText($result.InstallPath).Contains("`r") | Should -BeFalse
    }

    It 'reports a named partition filegroup once and leaves the scheme intact' {
        $dump = Join-Path $TestDrive 'partition-filegroups'
        $null = Add-TestSourceObject -Objects $script:fixtureObjects -Root $dump -RelativePath 'partition/FixtureRange.PartitionFunction.sql' -Sql 'CREATE PARTITION FUNCTION FixtureRange(int) AS RANGE RIGHT FOR VALUES (10, 20);'
        $sql = 'CREATE PARTITION SCHEME FixtureLayout AS PARTITION FixtureRange TO ([PRIMARY], [FixtureArchive], [FixtureArchive]);'
        $scheme = Add-TestSourceObject -Objects $script:fixtureObjects -Root $dump -RelativePath 'partition/FixtureLayout.PartitionScheme.sql' -Sql $sql

        $result = Write-TestInstall -Objects $script:fixtureObjects -Root $dump -SourceDatabase 'Fixture'

        @(Select-String -LiteralPath $result.WarningsReport -SimpleMatch 'Required filegroup: FixtureArchive.').Count | Should -Be 1
        (Select-String -LiteralPath $result.WarningsReport -SimpleMatch 'Required filegroup: PRIMARY.' -Quiet) | Should -BeFalse
        [IO.File]::ReadAllText($scheme) | Should -BeExactly $sql
    }

    It 'preserves a reference to a different case-sensitive database and reports it as external' {
        $dump = Join-Path $TestDrive 'case-sensitive-database-reference'
        $procedure = Add-TestSourceObject -Objects $script:fixtureObjects -Root $dump -RelativePath 'sp/dbo.ReadItems.sql' -Sql @"
CREATE PROCEDURE dbo.ReadItems AS
SELECT Id FROM [Orders].dbo.Items
UNION ALL SELECT Id FROM [orders].dbo.Items;
"@
        $context = [pscustomobject]@{
            Collation = ''; ColumnTypes = $null; Notice = ''; DatabaseNameComparer = [StringComparer]::Ordinal
        }

        $result = Write-TestInstall -Objects $script:fixtureObjects -Root $dump -SourceDatabase 'Orders' -DiagnosticContext $context

        $definition = [IO.File]::ReadAllText($procedure)
        $definition | Should -MatchExactly 'FROM dbo\.Items'
        $definition | Should -MatchExactly 'FROM \[orders\]\.dbo\.Items'
        $definition | Should -Not -MatchExactly 'FROM \[Orders\]\.dbo\.Items'
        [IO.File]::ReadAllText($result.WarningsReport) | Should -MatchExactly 'External prerequisite: orders\.dbo\.Items'
    }

    It 'reports named filegroups in table and index placement once and ignores partition schemes and defaults' {
        $dump = Join-Path $TestDrive 'ordinary-filegroups'
        $sql = @"
CREATE TABLE dbo.Archived (Id int NOT NULL) ON [Archive];
CREATE NONCLUSTERED INDEX IX_Archived ON dbo.Archived(Id) ON [IndexArchive];
CREATE NONCLUSTERED INDEX IX_ArchivedCopy ON dbo.Archived(Id) ON [IndexArchive];
CREATE TABLE dbo.Constrained (Id int NOT NULL,
    CONSTRAINT PK_Constrained PRIMARY KEY NONCLUSTERED (Id) ON [ConstraintArchive]) ON [PRIMARY];
CREATE TABLE dbo.WithLob (Id int NOT NULL, Payload nvarchar(max)) ON [PRIMARY] TEXTIMAGE_ON [LobArchive];
CREATE TABLE dbo.Partitioned (Id int NOT NULL) ON [FixtureLayout](Id);
CREATE TABLE dbo.DefaultPlacement (Id int NOT NULL) ON [default];
"@
        $file = Add-TestSourceObject -Objects $script:fixtureObjects -Root $dump -RelativePath 'table/dbo.Archived.Table.sql' -Sql $sql

        $result = Write-TestInstall -Objects $script:fixtureObjects -Root $dump -SourceDatabase 'Fixture'

        foreach ($group in 'Archive', 'IndexArchive', 'ConstraintArchive', 'LobArchive') {
            @(Select-String -LiteralPath $result.WarningsReport -SimpleMatch "Required filegroup: $group.").Count |
                Should -Be 1 -Because "the filegroup $group is required for restoration"
        }
        (Select-String -LiteralPath $result.WarningsReport -Pattern 'Required filegroup: (FixtureLayout|default|PRIMARY)\.' -Quiet) | Should -BeFalse
        [IO.File]::ReadAllText($file) | Should -BeExactly $sql
    }

    It 'reports actual legacy COLLATE clauses and ignores modern collations and SQL text' {
        $dump = Join-Path $TestDrive 'legacy-collations'
        $null = Add-TestSourceObject -Objects $script:fixtureObjects -Root $dump -RelativePath 'table/dbo.Collations.Table.sql' -Sql @"
CREATE TABLE dbo.Collations (
    OldCase varchar(20) COLLATE Cyrillic_General_CS_AS,
    OldSql varchar(20) COLLATE SQL_Latin1_General_CP1_CI_AS,
    Modern varchar(20) COLLATE Cyrillic_General_100_CI_AS_SC,
    Inherited varchar(20) COLLATE DATABASE_DEFAULT
);
-- COLLATE SQL_Latin1_General_CP437_CI_AS
GO
"@
        $null = Add-TestSourceObject -Objects $script:fixtureObjects -Root $dump -RelativePath 'view/dbo.CollationExpression.View.sql' -Sql @"
CREATE VIEW dbo.CollationExpression AS
SELECT OldCase COLLATE Cyrillic_General_CI_AS AS DisplayName,
       N'COLLATE SQL_Latin1_General_CP437_CI_AS' AS SqlText
FROM dbo.Collations;
GO
"@

        $plan = Write-TestInstall -Objects $script:fixtureObjects -Root $dump -SourceDatabase 'Fixture'

        $legacy = @($plan.Warnings.Issues | Where-Object { $_ -like 'Legacy collation:*' })
        $legacy.Count | Should -Be 3
        ($legacy -join ' ') | Should -Match 'Cyrillic_General_100_CS_AS_SC'
        ($legacy -join ' ') | Should -Match 'Cyrillic_General_100_CI_AS_SC'
        ($legacy -join ' ') | Should -Match 'Latin1_General_100_CI_AS_SC'
        ($legacy -join ' ') | Should -Not -Match 'CP437|DATABASE_DEFAULT'
        Test-Path -LiteralPath $plan.InstallPath | Should -BeTrue
    }

    It 'plans foreign keys after both tables and keeps Full-Text out of an explicit transaction' {
        $dump = Join-Path $TestDrive 'ordering'
        $null = Add-TestSourceObject -Objects $script:fixtureObjects -Root $dump -RelativePath 'table/dbo.Child.sql' -Sql @'
CREATE TABLE [dbo].[Child] ([Id] int NOT NULL, [LinkId] int NULL, CONSTRAINT [PK_Child] PRIMARY KEY ([Id]));
GO
ALTER TABLE [dbo].[Child] ADD CONSTRAINT [FK_Child_Link] FOREIGN KEY ([LinkId]) REFERENCES [dbo].[Link] ([Id]);
'@
        $null = Add-TestSourceObject -Objects $script:fixtureObjects -Root $dump -RelativePath 'table/dbo.Parent.sql' -Sql 'CREATE TABLE [dbo].[Parent] ([Id] int NOT NULL, CONSTRAINT [PK_Parent] PRIMARY KEY ([Id]));'
        $null = Add-TestSourceObject -Objects $script:fixtureObjects -Root $dump -RelativePath 'table/dbo.Link.sql' -Sql @'
CREATE TABLE [dbo].[Link] ([Id] int NOT NULL, [ChildId] int NULL);
GO
ALTER TABLE [dbo].[Link] ADD CONSTRAINT [FK_Link_Child] FOREIGN KEY ([ChildId]) REFERENCES [dbo].[Child] ([Id]);
'@
        $null = Add-TestSourceObject -Objects $script:fixtureObjects -Root $dump -RelativePath 'fulltext/Catalog.sql' -Sql 'CREATE FULLTEXT CATALOG [Catalog];'
        $null = Add-TestSourceObject -Objects $script:fixtureObjects -Root $dump -RelativePath 'fulltext/ChildIndex.sql' -Sql 'CREATE FULLTEXT INDEX ON [dbo].[Child] ([Id] LANGUAGE 1033) KEY INDEX [PK_Child] ON [Catalog];'

        $result = Write-TestInstall -Objects $script:fixtureObjects -Root $dump -SourceDatabase 'SourceSample'
        $order = @($result.Ordered)
        $child = @($order | Where-Object { $_ -match 'dbo\.Child\.sql#main$' })[0]
        $link = @($order | Where-Object { $_ -match 'dbo\.Link\.sql#main$' })[0]
        $childKey = @($order | Where-Object { $_ -match 'dbo\.Child\.sql#defer$' })[0]
        $linkKey = @($order | Where-Object { $_ -match 'dbo\.Link\.sql#defer$' })[0]
        $child | Should -Not -BeNullOrEmpty
        $link | Should -Not -BeNullOrEmpty
        $childKey | Should -Not -BeNullOrEmpty
        $linkKey | Should -Not -BeNullOrEmpty
        [array]::IndexOf($order, $linkKey) | Should -BeGreaterThan ([array]::IndexOf($order, $child))
        [array]::IndexOf($order, $childKey) | Should -BeGreaterThan ([array]::IndexOf($order, $link))
        $install = [IO.File]::ReadAllText($result.InstallPath)
        $install | Should -Match ':r "table/dbo\.Child\.sql\.defer"'
        $install | Should -Not -Match '\.keys\.sql'
        $install | Should -Not -Match '(?:BEGIN|COMMIT) TRANSACTION;'
        $install.IndexOf('fulltext/ChildIndex.fulltext.sql') | Should -BeGreaterThan $install.IndexOf('fulltext/Catalog.sql')
    }

    It 'reports parser errors for non-table SQL and includes the original SQL unchanged' {
        $dump = Join-Path $TestDrive 'invalid-definition'
        $invalid = 'CREATE VIEW [dbo].[Broken] AS SELECT FROM;'
        $file = Add-TestSourceObject -Objects $script:fixtureObjects -Root $dump -RelativePath 'view/dbo.Broken.View.sql' -Sql $invalid

        $plan = Write-TestInstall -Objects $script:fixtureObjects -Root $dump -SourceDatabase 'SourceSample'
        $plan.WarningCount | Should -BeGreaterThan 0
        (@($plan.Warnings | ForEach-Object { $_.Issues }) -join ' ') | Should -Match 'ScriptDom error'
        [IO.File]::ReadAllText($file) | Should -BeExactly $invalid
        [IO.File]::ReadAllText($plan.InstallPath) | Should -Match 'view/dbo\.Broken\.View\.sql'
    }

    It 'rejects unparseable table SQL before publishing' {
        $dump = Join-Path $TestDrive 'invalid-table'
        $null = Add-TestSourceObject -Objects $script:fixtureObjects -Root $dump -RelativePath 'table/dbo.Broken.Table.sql' -Sql 'CREATE TABLE [dbo].[Broken] ([Id] int;'
        { Write-TestInstall -Objects $script:fixtureObjects -Root $dump -SourceDatabase 'SourceSample' } | Should -Throw '*table SQL must be parseable*'
        Test-Path -LiteralPath (Join-Path $dump 'Install.sql') | Should -BeFalse
    }

    It 'keeps companion SQL beside its object and includes it in dependency order' {
        $dump = Join-Path $TestDrive 'adjacent-companions'
        $null = Add-TestSourceObject -Objects $script:fixtureObjects -Root $dump -RelativePath 'table/dbo.Parent.Table.sql' -Sql 'CREATE TABLE dbo.Parent (Id int PRIMARY KEY);'
        $null = Add-TestSourceObject -Objects $script:fixtureObjects -Root $dump -RelativePath 'table/dbo.Child.Table.sql' -Sql @'
CREATE TABLE dbo.Child (ParentId int);
GO
ALTER TABLE dbo.Child ADD CONSTRAINT FK_Child FOREIGN KEY (ParentId) REFERENCES dbo.Parent (Id);
GO
'@
        $null = Add-TestSourceObject -Objects $script:fixtureObjects -Root $dump -RelativePath 'view/dbo.Lookup.View.sql' -Sql @'
CREATE VIEW dbo.Lookup AS SELECT ParentId FROM dbo.Child;
GO
EXEC sys.sp_addextendedproperty @name=N'Description', @value=N'Lookup view';
GO
'@
        $null = Add-TestSourceObject -Objects $script:fixtureObjects -Root $dump -RelativePath 'sp/dbo.ReadLookup.StoredProcedure.sql' -Sql @'
CREATE PROCEDURE dbo.ReadLookup AS SELECT ParentId FROM dbo.Lookup;
GO
GRANT EXECUTE ON dbo.ReadLookup TO public;
GO
'@
        $result = Write-TestInstall -Objects $script:fixtureObjects -Root $dump -SourceDatabase 'Fixture'
        $includes = @(Get-Content -LiteralPath $result.InstallPath | Where-Object { $_ -like ':r *' })
        $expected = @(
            ':r "table/dbo.Parent.Table.sql"'
            ':r "table/dbo.Child.Table.sql"'
            ':r "view/dbo.Lookup.View.sql"'
            ':r "sp/dbo.ReadLookup.StoredProcedure.sql"'
            ':r "table/dbo.Child.Table.sql.defer"'
            ':r "view/dbo.Lookup.View.properties.sql"'
            ':r "sp/dbo.ReadLookup.StoredProcedure.security.sql"'
        )
        ($includes -join "`n") | Should -BeExactly ($expected -join "`n")
        [IO.File]::ReadAllText((Join-Path $dump 'table/dbo.Child.Table.sql.defer')) | Should -Match 'FOREIGN KEY'
        [IO.File]::ReadAllText((Join-Path $dump 'view/dbo.Lookup.View.properties.sql')) | Should -Match 'sp_addextendedproperty'
        [IO.File]::ReadAllText((Join-Path $dump 'sp/dbo.ReadLookup.StoredProcedure.security.sql')) | Should -Match 'GRANT EXECUTE'
    }

    It 'keeps table comments and checks in main and foreign keys/triggers in sql.defer' {
        $dump = Join-Path $TestDrive 'table-defer-layout'
        $null = Add-TestSourceObject -Objects $script:fixtureObjects -Root $dump -RelativePath 'table/dbo.Parent.Table.sql' -Sql 'CREATE TABLE dbo.Parent (Id int NOT NULL);'
        $child = Add-TestSourceObject -Objects $script:fixtureObjects -Root $dump -RelativePath 'table/dbo.Child.Table.sql' -Sql @'
CREATE TABLE dbo.Child (Id int NOT NULL, ParentId int NULL);
GO
ALTER TABLE dbo.Child WITH CHECK ADD CONSTRAINT CK_Child CHECK (Id > 0);
GO
ALTER TABLE dbo.Child CHECK CONSTRAINT CK_Child;
GO
ALTER TABLE dbo.Child WITH CHECK ADD CONSTRAINT FK_Child_Parent FOREIGN KEY (ParentId) REFERENCES dbo.Parent (Id);
GO
ALTER TABLE dbo.Child CHECK CONSTRAINT FK_Child_Parent;
GO
CREATE TRIGGER dbo.TrChild ON dbo.Child AFTER INSERT AS SELECT 1;
GO
ENABLE TRIGGER dbo.TrChild ON dbo.Child;
GO
EXEC sys.sp_addextendedproperty @name=N'MS_Description', @value=N'Child', @level0type=N'SCHEMA', @level0name=N'dbo', @level1type=N'TABLE', @level1name=N'Child';
GO
GRANT SELECT ON dbo.Child TO public;
GO
'@
        $result = Write-TestInstall -Objects $script:fixtureObjects -Root $dump -SourceDatabase 'Fixture'
        $main = [IO.File]::ReadAllText($child)
        $deferPath = "$child.defer"
        [IO.File]::Exists($deferPath) | Should -BeTrue
        $defer = [IO.File]::ReadAllText($deferPath)
        $main | Should -Match 'CK_Child'
        $main | Should -Match 'sp_addextendedproperty'
        $main | Should -Not -Match 'FOREIGN KEY|CREATE TRIGGER|ENABLE TRIGGER'
        $defer | Should -Match 'FOREIGN KEY'
        $defer | Should -Match 'CREATE TRIGGER'
        $defer | Should -Match 'ENABLE TRIGGER'
        $manifest = [IO.File]::ReadAllText($result.InstallPath)
        $manifest | Should -Match ':r "table/dbo\.Child\.Table\.sql"'
        $manifest | Should -Match ':r "table/dbo\.Child\.Table\.sql\.defer"'
        $manifest | Should -Match ':r "table/dbo\.Child\.Table\.security\.sql"'
        $manifest | Should -Not -Match '\.keys\.sql|\.triggers\.sql|\.properties\.sql'
        [array]::IndexOf(@($result.Ordered), 'table/dbo.Child.Table.sql#defer') | Should -BeGreaterThan ([array]::IndexOf(@($result.Ordered), 'table/dbo.Child.Table.sql#main'))
        Test-Path -LiteralPath (Join-Path $dump 'table/dbo.Child.Table.keys.sql') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $dump 'table/dbo.Child.Table.triggers.sql') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $dump 'table/dbo.Child.Table.properties.sql') | Should -BeFalse
    }

    It 'keeps ADD COLUMN nullability and spatial CHECK in main' {
        $dump = Join-Path $TestDrive 'column-nullability-spatial-check'
        $file = Add-TestSourceObject -Objects $script:fixtureObjects -Root $dump -RelativePath 'table/dbo.Items.Table.sql' -Sql @'
CREATE TABLE dbo.Items (Id int NOT NULL, Location geometry NOT NULL);
GO
ALTER TABLE dbo.Items ADD Name nvarchar(50) NULL;
GO
ALTER TABLE dbo.Items ADD Code nvarchar(20) NOT NULL;
GO
ALTER TABLE dbo.Items WITH CHECK ADD CONSTRAINT CK_Items_Location CHECK (Location.STIsValid() = 1);
GO
ALTER TABLE dbo.Items CHECK CONSTRAINT CK_Items_Location;
GO
'@
        $null = Write-TestInstall -Objects $script:fixtureObjects -Root $dump -SourceDatabase 'Fixture'
        $main = [IO.File]::ReadAllText($file)
        $main | Should -Match 'ADD Name nvarchar\(50\) NULL'
        $main | Should -Match 'ADD Code nvarchar\(20\) NOT NULL'
        $main.IndexOf('CK_Items_Location CHECK') | Should -BeLessThan $main.IndexOf('CHECK CONSTRAINT CK_Items_Location')
        Test-Path -LiteralPath "$file.defer" | Should -BeFalse
    }

    It 'defers standalone sequence defaults and rejects a later inline sequence' {
        $sequence = 'CREATE SEQUENCE dbo.Seq AS int START WITH 1 INCREMENT BY 1;'
        $table = @'
CREATE TABLE dbo.Items (Id int NOT NULL DEFAULT (NEXT VALUE FOR dbo.Seq));
GO
ALTER TABLE dbo.Items ADD CONSTRAINT DF_Items DEFAULT (NEXT VALUE FOR dbo.Seq) FOR Id;
GO
'@
        $dump = Join-Path $TestDrive 'sequence-earlier'
        $null = Add-TestSourceObject -Objects $script:fixtureObjects -Root $dump -RelativePath 'seq/dbo.Seq.Sequence.sql' -Sql $sequence
        $file = Add-TestSourceObject -Objects $script:fixtureObjects -Root $dump -RelativePath 'table/dbo.Items.Table.sql' -Sql $table
        $null = Write-TestInstall -Objects $script:fixtureObjects -Root $dump -SourceDatabase 'Fixture'
        $main = [IO.File]::ReadAllText($file)
        $defer = [IO.File]::ReadAllText("$file.defer")
        $main | Should -Match 'DEFAULT \(NEXT VALUE FOR dbo\.Seq\)'
        $main | Should -Not -Match 'DF_Items'
        $defer | Should -Match 'DF_Items'

        $dump = Join-Path $TestDrive 'sequence-later'
        $script:fixtureObjects = [Collections.Generic.List[object]]::new()
        $null = Add-TestSourceObject -Objects $script:fixtureObjects -Root $dump -RelativePath 'table/dbo.Items.Table.sql' -Sql $table
        $null = Add-TestSourceObject -Objects $script:fixtureObjects -Root $dump -RelativePath 'seq/dbo.Seq.Sequence.sql' -Sql $sequence
        { Write-TestInstall -Objects $script:fixtureObjects -Root $dump -SourceDatabase 'Fixture' } | Should -Throw '*depends on dbo.Seq*'
        Test-Path -LiteralPath (Join-Path $dump 'Install.sql') | Should -BeFalse
    }

    It 'validates deferred XML index property owner and kind' {
        $valid = @'
CREATE TABLE dbo.Items (Id int NOT NULL PRIMARY KEY, Payload xml NOT NULL);
GO
CREATE PRIMARY XML INDEX IX_Xml ON dbo.Items (Payload);
GO
EXEC sys.sp_addextendedproperty @name=N'MS_Description', @value=N'XML index',
 @level0type=N'SCHEMA', @level0name=N'dbo', @level1type=N'TABLE', @level1name=N'Items',
 @level2type=N'INDEX', @level2name=N'IX_Xml';
GO
'@
        $dump = Join-Path $TestDrive 'xml-index-property'
        $file = Add-TestSourceObject -Objects $script:fixtureObjects -Root $dump -RelativePath 'table/dbo.Items.Table.sql' -Sql $valid
        $null = Write-TestInstall -Objects $script:fixtureObjects -Root $dump -SourceDatabase 'Fixture'
        [IO.File]::ReadAllText("$file.defer") | Should -Match 'IX_Xml'

        $dump = Join-Path $TestDrive 'xml-index-wrong-owner'
        $null = Add-TestSourceObject -Objects $script:fixtureObjects -Root $dump -RelativePath 'table/dbo.Items.Table.sql' -Sql ($valid.Replace("@level1name=N'Items'", "@level1name=N'Other'"))
        { Write-TestInstall -Objects $script:fixtureObjects -Root $dump -SourceDatabase 'Fixture' } | Should -Throw '*deferred extended property targets another table*'
        Test-Path -LiteralPath (Join-Path $dump 'Install.sql') | Should -BeFalse
    }

    It 'requires Full-Text key and target to belong to the owning table' {
        $dump = Join-Path $TestDrive 'fulltext-owner'
        $null = Add-TestSourceObject -Objects $script:fixtureObjects -Root $dump -RelativePath 'table/dbo.Documents.Table.sql' -Sql @'
CREATE TABLE dbo.Documents (Id int NOT NULL, Body nvarchar(200) NOT NULL);
GO
CREATE INDEX IX_Docs ON other.Documents (Id);
GO
CREATE FULLTEXT INDEX ON dbo.Documents (Body LANGUAGE 1033) KEY INDEX IX_Docs ON TestCatalog;
GO
'@
        { Write-TestInstall -Objects $script:fixtureObjects -Root $dump -SourceDatabase 'Fixture' } | Should -Throw '*targets another table*'
        Test-Path -LiteralPath (Join-Path $dump 'Install.sql') | Should -BeFalse
    }

    It 'rejects a mixed table batch before publishing files' {
        $dump = Join-Path $TestDrive 'mixed-table-batch'
        $null = Add-TestSourceObject -Objects $script:fixtureObjects -Root $dump -RelativePath 'table/dbo.Parent.Table.sql' -Sql 'CREATE TABLE dbo.Parent (Id int NOT NULL);'
        $null = Add-TestSourceObject -Objects $script:fixtureObjects -Root $dump -RelativePath 'table/dbo.Child.Table.sql' -Sql @'
CREATE TABLE dbo.Child (Id int NOT NULL, ParentId int NULL);
GO
ALTER TABLE dbo.Child ADD ParentId int NULL;
ALTER TABLE dbo.Child WITH CHECK ADD CONSTRAINT FK_Child_Parent FOREIGN KEY (ParentId) REFERENCES dbo.Parent (Id);
GO
'@
        { Write-TestInstall -Objects $script:fixtureObjects -Root $dump -SourceDatabase 'Fixture' } | Should -Throw '*Mixed table batch*'
        Test-Path -LiteralPath (Join-Path $dump 'Install.sql') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $dump 'table/dbo.Child.Table.sql') | Should -BeFalse
    }

    It 'never overwrites an existing output file or publishes a manifest after a write failure' {
        $dump = Join-Path $TestDrive 'publish-conflict'
        $target = Add-TestSourceObject -Objects $script:fixtureObjects -Root $dump -RelativePath 'table/dbo.Items.Table.sql' -Sql 'CREATE TABLE dbo.Items (Id int);'
        $null = [IO.Directory]::CreateDirectory((Split-Path -Parent $target))
        [IO.File]::WriteAllText($target, 'existing content')

        { Write-TestInstall -Objects $script:fixtureObjects -Root $dump -SourceDatabase 'Fixture' } | Should -Throw
        [IO.File]::ReadAllText($target) | Should -BeExactly 'existing content'
        Test-Path -LiteralPath (Join-Path $dump 'Install.sql') | Should -BeFalse
    }

    It 'warns about case-distinct table types in the installer report' {
        $dump = Join-Path $TestDrive 'case-distinct-types'
        $null = Add-TestSourceObject -Objects $script:fixtureObjects -Root $dump -RelativePath 'type/dbo.ItemList.UserDefinedTableType.sql' -Sql 'CREATE TYPE dbo.ItemList AS TABLE (Id int);'
        $null = Add-TestSourceObject -Objects $script:fixtureObjects -Root $dump -RelativePath 'type/dbo.ITEMLIST.UserDefinedTableType~2.sql' -Sql 'CREATE TYPE dbo.ITEMLIST AS TABLE (Id bigint);'

        $result = Write-TestInstall -Objects $script:fixtureObjects -Root $dump -SourceDatabase 'Fixture'

        $lines = @(Select-String -LiteralPath $result.WarningsReport -SimpleMatch 'may collide under a case-insensitive target collation')
        $lines.Count | Should -Be 1
        $lines[0].Line | Should -MatchExactly '\[dbo\]\.\[ItemList\]'
        $lines[0].Line | Should -MatchExactly '\[dbo\]\.\[ITEMLIST\]'
    }

    It 'uses the parent schema for unqualified DML trigger names' {
        $dump = Join-Path $TestDrive 'case-distinct-triggers'
        $null = Add-TestSourceObject -Objects $script:fixtureObjects -Root $dump -RelativePath 'schema/lab.Schema.sql' -Sql 'CREATE SCHEMA lab;'
        $null = Add-TestSourceObject -Objects $script:fixtureObjects -Root $dump -RelativePath 'table/lab.Item.Table.sql' -Sql 'CREATE TABLE lab.Item (Id int);'
        $null = Add-TestSourceObject -Objects $script:fixtureObjects -Root $dump -RelativePath 'trigger/lab.TriggerCase.Trigger.sql' -Sql 'CREATE TRIGGER TriggerCase ON lab.Item AFTER INSERT AS RETURN;'
        $null = Add-TestSourceObject -Objects $script:fixtureObjects -Root $dump -RelativePath 'trigger/lab.triggercase.Trigger~2.sql' -Sql 'CREATE TRIGGER lab.triggercase ON lab.Item AFTER UPDATE AS RETURN;'

        $plan = Write-TestInstall -Objects $script:fixtureObjects -Root $dump -SourceDatabase 'Fixture'

        $warning = @($plan.Warnings.Issues | Where-Object { $_ -like '*may collide under a case-insensitive target collation*' })
        $warning.Count | Should -Be 1
        $warning[0] | Should -MatchExactly '\[lab\]\.\[TriggerCase\]'
        $warning[0] | Should -MatchExactly '\[lab\]\.\[triggercase\]'
    }

    It 'preserves INSERT EXEC WITH RECOMPILE when shortening a source database reference' {
        $dump = Join-Path $TestDrive 'insert-exec-recompile'
        $consumer = Add-TestSourceObject -Objects $script:fixtureObjects -Root $dump -RelativePath 'sp/dbo.AConsumer.StoredProcedure.sql' -Sql @'
CREATE PROCEDURE [dbo].[AConsumer] AS
BEGIN
    DECLARE @captured TABLE (Id int);
    INSERT INTO @captured EXEC [SourceSample].[dbo].[ZProducer] WITH /*hint*/ RECOMPILE;
END;
GO
'@
        $null = Add-TestSourceObject -Objects $script:fixtureObjects -Root $dump -RelativePath 'sp/dbo.ZProducer.StoredProcedure.sql' -Sql @'
CREATE PROCEDURE [dbo].[ZProducer] AS SELECT 1 AS Id;
GO
'@
        $expected = @'
CREATE PROCEDURE [dbo].[AConsumer] AS
BEGIN
    DECLARE @captured TABLE (Id int);
    INSERT INTO @captured EXEC [dbo].[ZProducer] WITH /*hint*/ RECOMPILE;
END;
GO
'@
        $result = Write-TestInstall -Objects $script:fixtureObjects -Root $dump -SourceDatabase 'SourceSample'
        [IO.File]::ReadAllText($consumer).TrimEnd() | Should -BeExactly $expected.TrimEnd()
        $result.WarningCount | Should -Be 0
    }

    It 'accepts LOCK_ESCALATION and the system OLE error procedure without warnings' {
        $dump = Join-Path $TestDrive 'common-schema-operations'
        $null = Add-TestSourceObject -Objects $script:fixtureObjects -Root $dump -RelativePath 'table/dbo.Items.Table.sql' -Sql @'
CREATE TABLE dbo.Items (Id int NOT NULL);
GO
ALTER TABLE dbo.Items SET (LOCK_ESCALATION = TABLE);
GO
'@
        $null = Add-TestSourceObject -Objects $script:fixtureObjects -Root $dump -RelativePath 'sp/dbo.UseOle.StoredProcedure.sql' -Sql @'
CREATE PROCEDURE dbo.UseOle AS
BEGIN
    EXEC dbo.sp_OAGetErrorInfo 1;
END;
GO
'@
        $plan = Write-TestInstall -Objects $script:fixtureObjects -Root $dump -SourceDatabase 'Fixture'
        $plan.WarningCount | Should -Be 0
    }

    It 'creates a table trigger before enabling it in a later batch' {
        $dump = Join-Path $TestDrive 'enable-trigger-order'
        $tablePath = 'table/dbo.Items.Table.sql'
        $triggerPath = 'table/dbo.Items.Table.sql.defer'
        $null = Add-TestSourceObject -Objects $script:fixtureObjects -Root $dump -RelativePath $tablePath -Sql @'
CREATE TABLE dbo.Items (Id int NOT NULL);
GO
CREATE TRIGGER dbo.TrItems ON dbo.Items AFTER INSERT AS SELECT 1;
GO
ENABLE TRIGGER dbo.TrItems ON dbo.Items;
GO
'@
        $result = Write-TestInstall -Objects $script:fixtureObjects -Root $dump -SourceDatabase 'Fixture'
        $main = [IO.File]::ReadAllText((Join-Path $dump $tablePath))
        $latePath = Join-Path $dump $triggerPath
        $late = [IO.File]::ReadAllText($latePath)
        $main | Should -Not -Match 'ENABLE TRIGGER'
        $late.IndexOf('CREATE TRIGGER') | Should -BeGreaterThan -1
        $late.IndexOf('ENABLE TRIGGER') | Should -BeGreaterThan $late.IndexOf('CREATE TRIGGER')
        $result.WarningCount | Should -Be 0
        $null = Write-TestInstall -Objects $script:fixtureObjects -Root "$dump-again" -SourceDatabase 'Fixture'
        [IO.File]::ReadAllText((Join-Path "$dump-again" $triggerPath)) | Should -BeExactly $late
    }


    It 'keeps trigger creation and toggles in order when one toggle shares a batch' {
        $dump = Join-Path $TestDrive 'mixed-trigger-order'
        $null = Add-TestSourceObject -Objects $script:fixtureObjects -Root $dump -RelativePath 'table/dbo.Items.Table.sql' -Sql @'
CREATE TABLE dbo.Items (Id int NOT NULL);
GO
CREATE TRIGGER dbo.TrItems ON dbo.Items AFTER INSERT AS SELECT 1;
GO
DISABLE TRIGGER dbo.TrItems ON dbo.Items;
GO
DISABLE TRIGGER dbo.TrItems ON dbo.Items;
ENABLE TRIGGER dbo.TrItems ON dbo.Items;
ALTER TABLE dbo.Items SET (LOCK_ESCALATION = TABLE);
GO
CREATE TRIGGER dbo.TrReport ON dbo.Items AFTER INSERT AS SELECT Id FROM dbo.ItemReport;
GO
'@
        $null = Add-TestSourceObject -Objects $script:fixtureObjects -Root $dump -RelativePath 'view/dbo.ItemReport.View.sql' -Sql 'CREATE VIEW dbo.ItemReport AS SELECT Id FROM dbo.Items;'
        { Write-TestInstall -Objects $script:fixtureObjects -Root $dump -SourceDatabase 'Fixture' } | Should -Throw '*Mixed table batch*'
        Test-Path -LiteralPath (Join-Path $dump 'Install.sql') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $dump 'table/dbo.Items.Table.sql') | Should -BeFalse
    }


    It 'handles <CaseName> in JOIN type diagnostics' -ForEach @(
        @{ CaseName = 'aliased tables in the source database'; FromClause = 'SourceSample.dbo.JoinLeft AS a JOIN SourceSample.dbo.JoinRight AS b ON a.Id = b.Id'; Expected = 1 }
        @{ CaseName = 'four-part columns in the source database'; FromClause = 'SourceSample.dbo.JoinLeft JOIN SourceSample.dbo.JoinRight ON SourceSample.dbo.JoinLeft.Id = SourceSample.dbo.JoinRight.Id'; Expected = 1 }
        @{ CaseName = 'a similarly named table in another database'; FromClause = 'OtherDb.dbo.JoinLeft AS a JOIN SourceSample.dbo.JoinRight AS b ON a.Id = b.Id'; Expected = 0 }
    ) {
        $dump = Join-Path $TestDrive "qualified-joins-$CaseName"
        $null = Add-TestSourceObject -Objects $script:fixtureObjects -Root $dump -RelativePath 'table/dbo.JoinLeft.Table.sql' -Sql 'CREATE TABLE dbo.JoinLeft (Id int NOT NULL);'
        $null = Add-TestSourceObject -Objects $script:fixtureObjects -Root $dump -RelativePath 'table/dbo.JoinRight.Table.sql' -Sql 'CREATE TABLE dbo.JoinRight (Id bigint NOT NULL);'
        $null = Add-TestSourceObject -Objects $script:fixtureObjects -Root $dump -RelativePath 'sp/dbo.JoinProbe.StoredProcedure.sql' -Sql "CREATE PROCEDURE dbo.JoinProbe AS SELECT 1 FROM $FromClause;"
        Initialize-MssqlInstallParser $scriptDomPath
        $types = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::Ordinal)
        $types.Add('[dbo].[JoinLeft].[Id]', 'int')
        $types.Add('[dbo].[JoinRight].[Id]', 'bigint')
        $context = [pscustomobject]@{ Collation = ''; ColumnTypes = $types; Notice = '' }

        $plan = Write-TestInstall -Objects $script:fixtureObjects -Root $dump -SourceDatabase 'SourceSample' -DiagnosticContext $context
        $warnings = @($plan.Warnings.Issues | Where-Object { $_ -like 'JOIN type mismatch:*' })

        $warnings.Count | Should -Be $Expected
        if ($Expected) {
            $warnings[0] | Should -Match '\(int\) = .+ \(bigint\)'
        }
    }

    It 'compares types for schema-qualified JOIN tables with the same base name' {
        $dump = Join-Path $TestDrive 'same-name-join'
        $null = Add-TestSourceObject -Objects $script:fixtureObjects -Root $dump -RelativePath 'table/a.Item.Table.sql' -Sql 'CREATE TABLE a.Item (Id int NOT NULL);'
        $null = Add-TestSourceObject -Objects $script:fixtureObjects -Root $dump -RelativePath 'table/b.Item.Table.sql' -Sql 'CREATE TABLE b.Item (Id bigint NOT NULL);'
        $null = Add-TestSourceObject -Objects $script:fixtureObjects -Root $dump -RelativePath 'view/dbo.ItemJoin.View.sql' -Sql 'CREATE VIEW dbo.ItemJoin AS SELECT a.Item.Id FROM a.Item JOIN b.Item ON a.Item.Id=b.Item.Id;'
        $types = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::Ordinal)
        $types.Add('[a].[Item].[Id]', 'int')
        $types.Add('[b].[Item].[Id]', 'bigint')
        $context = [pscustomobject]@{ Collation = ''; ColumnTypes = $types; Notice = '' }
        $plan = Write-TestInstall -Objects $script:fixtureObjects -Root $dump -SourceDatabase 'Fixture' -DiagnosticContext $context
        $warnings = @($plan.Warnings.Issues | Where-Object { $_ -like 'JOIN type mismatch:*' })

        $warnings.Count | Should -Be 1
        $warnings[0] | Should -Match 'a\.Item\.Id \(int\) = b\.Item\.Id \(bigint\)'
    }

    It 'keeps SMO trigger order after trigger creation exactly once' {
        $dump = Join-Path $TestDrive 'smo-trigger-order'
        $rel = 'table/dbo.Items.Table.sql'
        $null = Add-TestSourceObject -Objects $script:fixtureObjects -Root $dump -RelativePath $rel -Sql @'
CREATE TABLE dbo.Items (Id int NOT NULL);
GO
CREATE TRIGGER dbo.TrFirst ON dbo.Items AFTER INSERT AS SELECT 1;
GO
EXEC sp_settriggerorder @triggername=N'[dbo].[TrFirst]', @order=N'First', @stmttype=N'INSERT';
GO
CREATE TRIGGER dbo.TrLast ON dbo.Items AFTER INSERT AS SELECT 1;
GO
EXEC sys.sp_settriggerorder @triggername=N'[dbo].[TrLast]', @order=N'Last', @stmttype=N'INSERT';
GO
'@
        $result = Write-TestInstall -Objects $script:fixtureObjects -Root $dump -SourceDatabase 'Fixture'
        $triggerPath = 'table/dbo.Items.Table.sql.defer'
        $phasePath = Join-Path $dump $triggerPath
        $triggerSql = [IO.File]::ReadAllText($phasePath)
        $triggerSql | Should -Match '(?is)CREATE TRIGGER dbo\.TrFirst\b.*sp_settriggerorder @triggername=N''\[dbo\]\.\[TrFirst\]'''
        $triggerSql | Should -Match '(?is)CREATE TRIGGER dbo\.TrLast\b.*sp_settriggerorder @triggername=N''\[dbo\]\.\[TrLast\]'''
        [regex]::Matches($triggerSql, '\bsp_settriggerorder\b').Count | Should -Be 2
        $result.WarningCount | Should -Be 0

        $null = Write-TestInstall -Objects $script:fixtureObjects -Root "$dump-again" -SourceDatabase 'Fixture'
        [IO.File]::ReadAllText((Join-Path "$dump-again" $triggerPath)) | Should -BeExactly $triggerSql
    }

    It 'runs legacy SMO bindings after the table, standalone rule and default' {
        $dump = Join-Path $TestDrive 'smo-legacy-bindings'
        $table = 'table/dbo.Items.Table.sql'
        $rule = 'rule/dbo.Positive.Rule.sql'
        $default = 'default/dbo.One.Default.sql'
        $null = Add-TestSourceObject -Objects $script:fixtureObjects -Root $dump -RelativePath $rule -Sql 'CREATE RULE dbo.Positive AS @value > 0;'
        $null = Add-TestSourceObject -Objects $script:fixtureObjects -Root $dump -RelativePath $default -Sql 'CREATE DEFAULT dbo.One AS 1;'
        $null = Add-TestSourceObject -Objects $script:fixtureObjects -Root $dump -RelativePath $table -Sql @'
CREATE TABLE dbo.Items (Id int, Quantity int);
GO
EXEC sys.sp_bindefault @defname=N'[dbo].[One]', @objname=N'[dbo].[Items].[Quantity]', @futureonly='futureonly';
GO
EXEC sys.sp_bindrule @rulename=N'[dbo].[Positive]', @objname=N'[dbo].[Items].[Quantity]', @futureonly='futureonly';
GO
'@
        $result = Write-TestInstall -Objects $script:fixtureObjects -Root $dump -SourceDatabase 'Fixture'
        $manifest = @(Get-Content -LiteralPath $result.InstallPath)
        $bindings = 'table/dbo.Items.Table.sql.defer'
        $bindingPosition = [array]::IndexOf($manifest, ":r ""$bindings""")
        $bindingPosition | Should -BeGreaterThan -1
        foreach ($declaration in $table, $rule, $default) {
            $position = [array]::IndexOf($manifest, ":r ""$declaration""")
            $position | Should -BeGreaterThan -1
            $position | Should -BeLessThan $bindingPosition
        }
        $sql = [IO.File]::ReadAllText((Join-Path $dump $bindings))
        [regex]::Matches($sql, '\bsp_bindefault\b').Count | Should -Be 1
        [regex]::Matches($sql, '\bsp_bindrule\b').Count | Should -Be 1
        $result.WarningCount | Should -Be 0
    }

    It 'inlines one graph identity index and preserves additional indexes and SQL' {
        $dump = Join-Path $TestDrive 'graph-index-order'
        $node = Add-TestSourceObject -Objects $script:fixtureObjects -Root $dump -RelativePath 'table/dbo.Nodes.Table.sql' -Sql @'
CREATE TABLE [dbo].[Nodes] ([Id] int NOT NULL) AS NODE ON [PRIMARY];
GO
CREATE UNIQUE NONCLUSTERED INDEX [GraphIdentity] ON [dbo].[Nodes] ($node_id)
WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, SORT_IN_TEMPDB = OFF, IGNORE_DUP_KEY = OFF, DROP_EXISTING = OFF, ONLINE = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON, OPTIMIZE_FOR_SEQUENTIAL_KEY = OFF) ON [PRIMARY];
CREATE UNIQUE NONCLUSTERED INDEX [ExtraIdentity] ON [dbo].[Nodes] ($node_id);
GO
CREATE INDEX [ById] ON [dbo].[Nodes] ([Id]);
GO
'@
        $edge = Add-TestSourceObject -Objects $script:fixtureObjects -Root $dump -RelativePath 'table/dbo.Edges.Table.sql' -Sql @'
CREATE TABLE [dbo].[Edges] ([Id] int, INDEX [GraphIdentity] UNIQUE NONCLUSTERED ($edge_id)) AS EDGE;
GO
CREATE UNIQUE NONCLUSTERED INDEX [ExtraIdentity] ON [dbo].[Edges] ($edge_id);
GO
'@
        $null = Write-TestInstall -Objects $script:fixtureObjects -Root $dump -SourceDatabase 'Fixture'
        $nodeSql = [IO.File]::ReadAllText($node)
        $edgeSql = [IO.File]::ReadAllText($edge)
        $nodeSql | Should -Match '(?is)INDEX \[GraphIdentity\] UNIQUE NONCLUSTERED\s*\([$]node_id\).*AS NODE'
        [regex]::Matches($nodeSql, '\[GraphIdentity\]').Count | Should -Be 1
        [regex]::Matches($nodeSql, 'CREATE UNIQUE NONCLUSTERED INDEX \[ExtraIdentity\]').Count | Should -Be 1
        $nodeSql | Should -Match 'CREATE INDEX \[ById\]'
        $edgeSql | Should -Match 'INDEX \[GraphIdentity\] UNIQUE NONCLUSTERED'
        [regex]::Matches($edgeSql, '\[GraphIdentity\]').Count | Should -Be 1
        $edgeSql | Should -Match 'CREATE UNIQUE NONCLUSTERED INDEX \[ExtraIdentity\]'

        $null = Write-TestInstall -Objects $script:fixtureObjects -Root "$dump-again" -SourceDatabase 'Fixture'
        [IO.File]::ReadAllText((Join-Path "$dump-again" 'table/dbo.Nodes.Table.sql')) | Should -BeExactly $nodeSql
        [IO.File]::ReadAllText((Join-Path "$dump-again" 'table/dbo.Edges.Table.sql')) | Should -BeExactly $edgeSql
    }

    It 'retains graph index clustering and included columns without a second index' {
        $dump = Join-Path $TestDrive 'graph-index-options'
        $node = Add-TestSourceObject -Objects $script:fixtureObjects -Root $dump -RelativePath 'table/dbo.WithIncludes.Table.sql' -Sql @'
CREATE TABLE dbo.WithIncludes (Id int NOT NULL, Label int) AS NODE;
GO
CREATE UNIQUE NONCLUSTERED INDEX [IX_Graph] ON dbo.WithIncludes ($node_id) INCLUDE ([Label]);
GO
'@
        $edge = Add-TestSourceObject -Objects $script:fixtureObjects -Root $dump -RelativePath 'table/dbo.WithClustered.Table.sql' -Sql @'
CREATE TABLE dbo.WithClustered (Id int NOT NULL) AS EDGE;
GO
CREATE UNIQUE CLUSTERED INDEX [IX_Graph] ON dbo.WithClustered ($edge_id);
GO
'@
        $null = Write-TestInstall -Objects $script:fixtureObjects -Root $dump -SourceDatabase 'Fixture'
        $nodeSql = [IO.File]::ReadAllText($node)
        $edgeSql = [IO.File]::ReadAllText($edge)
        $nodeSql | Should -Match '(?is)INDEX \[IX_Graph\] UNIQUE NONCLUSTERED\s*\([$]node_id\)\s*INCLUDE \(\[Label\]\).*AS NODE'
        $edgeSql | Should -Match '(?is)INDEX \[IX_Graph\] UNIQUE CLUSTERED\s*\([$]edge_id\).*AS EDGE'
        [regex]::Matches($nodeSql, '\[IX_Graph\]').Count | Should -Be 1
        [regex]::Matches($edgeSql, '\[IX_Graph\]').Count | Should -Be 1
    }

    It 'does not move <CaseName> to the trigger phase' -ForEach @(
        @{ CaseName = 'an unrelated top-level procedure'; Sql = 'EXEC dbo.Unexpected;' }
        @{ CaseName = 'a cross-database metadata call'; Sql = "EXEC OtherDb.sys.sp_bindrule @rulename=N'dbo.Positive', @objname=N'dbo.Items.Quantity';" }
        @{ CaseName = 'a server-scope trigger call'; Sql = "EXEC sys.sp_settriggerorder @triggername=N'T', @order=N'First', @stmttype=N'LOGON', @namespace=N'SERVER';" }
        @{ CaseName = 'a nested trigger-order call'; Sql = "IF 1=1 EXEC sys.sp_settriggerorder @triggername=N'dbo.T', @order=N'First', @stmttype=N'INSERT';" }
        @{ CaseName = 'a variable binding target'; Sql = "EXEC sys.sp_bindrule @rulename=N'dbo.Positive', @objname=@target;" }
        @{ CaseName = 'an unsupported trigger parameter'; Sql = "EXEC sys.sp_settriggerorder @triggername=N'dbo.T', @order=N'First', @stmttype=N'INSERT', @bogus=N'Y';" }
        @{ CaseName = 'a return variable'; Sql = "EXEC @status = sys.sp_settriggerorder @triggername=N'dbo.T', @order=N'First', @stmttype=N'INSERT';" }
        @{ CaseName = 'an outer EXEC option'; Sql = "EXEC sys.sp_settriggerorder @triggername=N'dbo.T', @order=N'First', @stmttype=N'INSERT' WITH RECOMPILE;" }
        @{ CaseName = 'a four-part metadata call'; Sql = "EXEC TestLink.OtherDb.sys.sp_bindrule @rulename=N'dbo.Positive', @objname=N'dbo.Items.Quantity';" }
        @{ CaseName = 'a linked-server command'; Sql = "EXEC (N'SELECT 1;') AT TestLink;" }
    ) {
        Initialize-MssqlInstallParser $scriptDomPath
        $parser = [Microsoft.SqlServer.TransactSql.ScriptDom.TSql160Parser]::new($true)
        $errors = $null
        $ast = Read-MssqlInstallSql -Sql $Sql -Parser $parser -Errors ([ref]$errors)
        $errors.Count | Should -Be 0
        (Test-MssqlTriggerOrderCall -Statement $ast.Batches[0].Statements[0] -Parser $parser) | Should -BeNullOrEmpty
    }
}

Describe 'Windows domain authentication arguments' {
    BeforeAll {
        $script:exportScript = Join-Path (Split-Path -Parent $PSScriptRoot) 'Export-MssqlDump.ps1'
    }

    It 'requires credentials for domain authentication and permits -Domain only with it' {
        { & $script:exportScript -Server 'sql.example.com' -Database 'Fixture' -WindowsDomainAuth } |
            Should -Throw '*Specify -Credential with -WindowsDomainAuth*'
        { & $script:exportScript -Server 'sql.example.com' -Database 'Fixture' -Domain 'EXAMPLE' } |
            Should -Throw '*Specify -Domain only with -WindowsDomainAuth*'
    }
}
