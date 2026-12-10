# Copyright © 2026 Andrej Fink (magicprince)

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

    function Write-TestSqlFile([string]$Root, [string]$RelativePath, [string]$Sql) {
        $path = Join-Path $Root $RelativePath
        $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($path))
        [IO.File]::WriteAllText($path, $Sql, [Text.UTF8Encoding]::new($false))
        return $path
    }
}

Describe 'MSSQL dump offline contracts' {
    It 'refuses a populated destination and preserves its existing file' {
        $destination = Join-Path $TestDrive 'occupied'
        $null = [IO.Directory]::CreateDirectory($destination)
        $sentinel = Join-Path $destination 'keep.txt'
        [IO.File]::WriteAllText($sentinel, 'untouched')

        {
            & (Join-Path $sourceRoot 'Export-MssqlDump.ps1') -Server 'invalid;server' -Database 'Fixture' -OutputDirectory $destination
        } | Should -Throw '*not empty*'
        [IO.File]::ReadAllText($sentinel) | Should -Be 'untouched'
    }

    It 'replaces only static source database references and preserves literals, dynamic SQL, and external references' {
        $dump = Join-Path $TestDrive 'references'
        $view = Write-TestSqlFile -Root $dump -RelativePath 'view/dbo.Lookup.sql' -Sql @'
CREATE VIEW [dbo].[Lookup] AS
SELECT a.[Id], 'SourceSample.dbo.Items' AS [LiteralName]
FROM [SourceSample].[dbo].[Items] AS a
JOIN [OtherDb].[dbo].[Items] AS b ON b.[Id] = a.[Id];
'@
        $procedure = Write-TestSqlFile -Root $dump -RelativePath 'sp/dbo.DynamicLookup.sql' -Sql @'
CREATE PROCEDURE [dbo].[DynamicLookup] AS
BEGIN
    EXEC (N'SELECT * FROM SourceSample.dbo.Items');
END;
'@
        $null = Write-TestSqlFile -Root $dump -RelativePath 'table/dbo.Items.sql' -Sql 'CREATE TABLE [dbo].[Items] ([Id] int NOT NULL);'

        $result = Write-MssqlInstall -DumpPath $dump -SourceDatabase 'SourceSample' -ScriptDomPath $scriptDomPath -PrepareFiles
        $rewritten = [IO.File]::ReadAllText($view)
        $rewritten | Should -Match 'FROM\s+\[dbo\]\.\[Items\]'
        $rewritten | Should -Match '\[OtherDb\]\.\[dbo\]\.\[Items\]'
        $rewritten | Should -Match "'SourceSample\.dbo\.Items'"
        [IO.File]::ReadAllText($procedure) | Should -Match "EXEC\s*\(N'SELECT \* FROM SourceSample\.dbo\.Items'\)"
        $result.PortableSelfReferences | Should -BeTrue
    }

    It 'reports a named partition filegroup once and leaves the scheme intact' {
        $dump = Join-Path $TestDrive 'partition-filegroups'
        $null = Write-TestSqlFile -Root $dump -RelativePath 'partition/FixtureRange.PartitionFunction.sql' -Sql 'CREATE PARTITION FUNCTION FixtureRange(int) AS RANGE RIGHT FOR VALUES (10, 20);'
        $sql = 'CREATE PARTITION SCHEME FixtureLayout AS PARTITION FixtureRange TO ([PRIMARY], [FixtureArchive], [FixtureArchive]);'
        $scheme = Write-TestSqlFile -Root $dump -RelativePath 'partition/FixtureLayout.PartitionScheme.sql' -Sql $sql

        $result = Write-MssqlInstall -DumpPath $dump -SourceDatabase 'Fixture' -ScriptDomPath $scriptDomPath -PrepareFiles

        @(Select-String -LiteralPath $result.WarningsReport -SimpleMatch 'Required filegroup: FixtureArchive.').Count | Should -Be 1
        (Select-String -LiteralPath $result.WarningsReport -SimpleMatch 'Required filegroup: PRIMARY.' -Quiet) | Should -BeFalse
        [IO.File]::ReadAllText($scheme) | Should -BeExactly $sql
    }

    It 'reports actual legacy COLLATE clauses and ignores modern collations and SQL text' {
        $dump = Join-Path $TestDrive 'legacy-collations'
        $null = Write-TestSqlFile -Root $dump -RelativePath 'table/dbo.Collations.Table.sql' -Sql @"
CREATE TABLE dbo.Collations (
    OldCase varchar(20) COLLATE Cyrillic_General_CS_AS,
    OldSql varchar(20) COLLATE SQL_Latin1_General_CP1_CI_AS,
    Modern varchar(20) COLLATE Cyrillic_General_100_CI_AS_SC,
    Inherited varchar(20) COLLATE DATABASE_DEFAULT
);
-- COLLATE SQL_Latin1_General_CP437_CI_AS
GO
"@
        $null = Write-TestSqlFile -Root $dump -RelativePath 'view/dbo.CollationExpression.View.sql' -Sql @"
CREATE VIEW dbo.CollationExpression AS
SELECT OldCase COLLATE Cyrillic_General_CI_AS AS DisplayName,
       N'COLLATE SQL_Latin1_General_CP437_CI_AS' AS SqlText
FROM dbo.Collations;
GO
"@

        $plan = Write-MssqlInstall -DumpPath $dump -SourceDatabase 'Fixture' -ScriptDomPath $scriptDomPath -PlanOnly

        $legacy = @($plan.Warnings.Issues | Where-Object { $_ -like 'Legacy collation:*' })
        $legacy.Count | Should -Be 3
        ($legacy -join ' ') | Should -Match 'Cyrillic_General_100_CS_AS_SC'
        ($legacy -join ' ') | Should -Match 'Cyrillic_General_100_CI_AS_SC'
        ($legacy -join ' ') | Should -Match 'Latin1_General_100_CI_AS_SC'
        ($legacy -join ' ') | Should -Not -Match 'CP437|DATABASE_DEFAULT'
        Test-Path -LiteralPath $plan.InstallPath | Should -BeFalse
    }

    It 'plans foreign keys after both tables and keeps full-text work after commit' {
        $dump = Join-Path $TestDrive 'ordering'
        $null = Write-TestSqlFile -Root $dump -RelativePath 'table/dbo.Child.sql' -Sql @'
CREATE TABLE [dbo].[Child] ([Id] int NOT NULL, [LinkId] int NULL, CONSTRAINT [PK_Child] PRIMARY KEY ([Id]));
GO
ALTER TABLE [dbo].[Child] ADD CONSTRAINT [FK_Child_Link] FOREIGN KEY ([LinkId]) REFERENCES [dbo].[Link] ([Id]);
'@
        $null = Write-TestSqlFile -Root $dump -RelativePath 'table/dbo.Parent.sql' -Sql 'CREATE TABLE [dbo].[Parent] ([Id] int NOT NULL, CONSTRAINT [PK_Parent] PRIMARY KEY ([Id]));'
        $null = Write-TestSqlFile -Root $dump -RelativePath 'table/dbo.Link.sql' -Sql @'
CREATE TABLE [dbo].[Link] ([Id] int NOT NULL, [ChildId] int NULL);
GO
ALTER TABLE [dbo].[Link] ADD CONSTRAINT [FK_Link_Child] FOREIGN KEY ([ChildId]) REFERENCES [dbo].[Child] ([Id]);
'@
        $null = Write-TestSqlFile -Root $dump -RelativePath 'fulltext/Catalog.sql' -Sql 'CREATE FULLTEXT CATALOG [Catalog];'
        $null = Write-TestSqlFile -Root $dump -RelativePath 'fulltext/ChildIndex.sql' -Sql 'CREATE FULLTEXT INDEX ON [dbo].[Child] ([Id] LANGUAGE 1033) KEY INDEX [PK_Child] ON [Catalog];'

        $result = Write-MssqlInstall -DumpPath $dump -SourceDatabase 'SourceSample' -ScriptDomPath $scriptDomPath -PrepareFiles
        $order = @($result.Ordered)
        $child = @($order | Where-Object { $_ -match 'dbo\.Child\.sql#main$' })[0]
        $link = @($order | Where-Object { $_ -match 'dbo\.Link\.sql#main$' })[0]
        $childKey = @($order | Where-Object { $_ -match 'dbo\.Child\.sql#keys$' })[0]
        $linkKey = @($order | Where-Object { $_ -match 'dbo\.Link\.sql#keys$' })[0]
        $child | Should -Not -BeNullOrEmpty
        $link | Should -Not -BeNullOrEmpty
        $childKey | Should -Not -BeNullOrEmpty
        $linkKey | Should -Not -BeNullOrEmpty
        [array]::IndexOf($order, $linkKey) | Should -BeGreaterThan ([array]::IndexOf($order, $child))
        [array]::IndexOf($order, $childKey) | Should -BeGreaterThan ([array]::IndexOf($order, $link))
        $install = [IO.File]::ReadAllText($result.InstallPath)
        $install.IndexOf('COMMIT TRANSACTION;') | Should -BeGreaterThan -1
        $install.IndexOf('fulltext/Catalog.sql') | Should -BeGreaterThan $install.IndexOf('COMMIT TRANSACTION;')
        $install.IndexOf('fulltext/ChildIndex.sql') | Should -BeGreaterThan $install.IndexOf('fulltext/Catalog.sql')
    }

    It 'reports parser errors in a plan without modifying any SQL or creating installer files' {
        $dump = Join-Path $TestDrive 'invalid-definition'
        $invalid = 'CREATE TABLE [dbo].[Broken] ([Id] int;'
        $file = Write-TestSqlFile -Root $dump -RelativePath 'table/dbo.Broken.sql' -Sql $invalid

        $plan = Write-MssqlInstall -DumpPath $dump -SourceDatabase 'SourceSample' -ScriptDomPath $scriptDomPath -PlanOnly
        $plan.WarningCount | Should -BeGreaterThan 0
        (@($plan.Warnings | ForEach-Object { $_.Issues }) -join ' ') | Should -Match 'ScriptDom error'
        [IO.File]::ReadAllText($file) | Should -BeExactly $invalid
        Test-Path -LiteralPath (Join-Path $dump 'Install.sql') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $dump 'Install.warnings.txt') | Should -BeFalse
    }

    It 'preserves an earlier runnable package when Install.sql cannot be published (<FailureMode>)' -TestCases @(
        @{ FailureMode = 'blocked-output-path' }
        if ($IsWindows) { @{ FailureMode = 'locked-manifest' } }
    ) {
        param($FailureMode)

        $dump = Join-Path $TestDrive "existing-$FailureMode"
        $child = Write-TestSqlFile -Root $dump -RelativePath 'table/dbo.Child.Table.sql' -Sql (
            "CREATE TABLE [dbo].[Child] ([ParentId] int NULL);`nGO`n" +
            "ALTER TABLE [dbo].[Child] ADD CONSTRAINT [FK_Child_Parent] FOREIGN KEY ([ParentId]) REFERENCES [dbo].[Parent] ([Id]);`nGO`n"
        )
        $parent = Write-TestSqlFile -Root $dump -RelativePath 'table/dbo.Parent.Table.sql' -Sql 'CREATE TABLE [dbo].[Parent] ([Id] int PRIMARY KEY);'
        $manifest = Write-TestSqlFile -Root $dump -RelativePath 'Install.sql' -Sql (
            ':r "table/dbo.Parent.Table.sql"' + "`nGO`n" + ':r "table/dbo.Child.Table.sql"' + "`nGO`n"
        )
        $report = Write-TestSqlFile -Root $dump -RelativePath 'Install.warnings.txt' -Sql 'Previous package report.'
        $deferred = Join-Path $dump 'ref_keys/table/dbo.Child.Table.sql'
        $oldPaths = @($child, $parent, $manifest, $report)
        $before = @(Get-FileHash -LiteralPath $oldPaths | ForEach-Object Hash)

        $output = @{}
        $lock = $null
        if ($FailureMode -eq 'locked-manifest') {
            $lock = [IO.File]::Open($manifest, 'Open', 'Read', 'Read')
        } else {
            $output.OutputPath = Join-Path $TestDrive 'blocked-installer'
            $null = [IO.Directory]::CreateDirectory((Join-Path $output.OutputPath 'Install.sql'))
        }
        $failure = $null
        try {
            $null = Write-MssqlInstall -DumpPath $dump -SourceDatabase 'Fixture' -ScriptDomPath $scriptDomPath -PrepareFiles @output
        } catch {
            $failure = $_.Exception.GetBaseException()
        } finally {
            if ($lock) { $lock.Dispose() }
        }

        ($failure -is [IO.IOException] -or $failure -is [UnauthorizedAccessException]) | Should -BeTrue
        $after = @(Get-FileHash -LiteralPath $oldPaths | ForEach-Object Hash)
        ($after -join ',') | Should -BeExactly ($before -join ',')
        Test-Path -LiteralPath $deferred | Should -BeFalse
        if ($output.OutputPath) {
            Test-Path -LiteralPath (Join-Path $output.OutputPath 'Install.warnings.txt') | Should -BeFalse
        }

        $result = Write-MssqlInstall -DumpPath $dump -SourceDatabase 'Fixture' -ScriptDomPath $scriptDomPath -PrepareFiles
        [IO.File]::ReadAllText($result.InstallPath) | Should -Match 'ref_keys/table/dbo\.Child\.Table\.sql'
        [IO.File]::ReadAllText($deferred) | Should -Match 'CONSTRAINT \[FK_Child_Parent\]'
        $first = (Get-FileHash -LiteralPath $result.InstallPath).Hash
        $result = Write-MssqlInstall -DumpPath $dump -SourceDatabase 'Fixture' -ScriptDomPath $scriptDomPath -PrepareFiles
        (Get-FileHash -LiteralPath $result.InstallPath).Hash | Should -BeExactly $first
    }

    It 'orders views after explicitly qualified inserted and deleted objects' {
        $dump = Join-Path $TestDrive 'qualified-pseudotable-names'
        $null = Write-TestSqlFile -Root $dump -RelativePath 'view/dbo.A.View.sql' -Sql 'CREATE VIEW dbo.A AS SELECT i.Id FROM dbo.inserted AS i JOIN dbo.deleted AS d ON i.Id = d.Id;'
        $null = Write-TestSqlFile -Root $dump -RelativePath 'view/dbo.inserted.View.sql' -Sql 'CREATE VIEW dbo.inserted AS SELECT 1 AS Id;'
        $null = Write-TestSqlFile -Root $dump -RelativePath 'view/dbo.deleted.View.sql' -Sql 'CREATE VIEW dbo.deleted AS SELECT 1 AS Id;'

        $plan = Write-MssqlInstall -DumpPath $dump -SourceDatabase 'Fixture' -ScriptDomPath $scriptDomPath -PlanOnly
        $order = @($plan.Ordered -replace '\\', '/')
        $viewIndex = [array]::IndexOf($order, 'view/dbo.A.View.sql#main')
        foreach ($name in 'deleted', 'inserted') {
            $index = [array]::IndexOf($order, "view/dbo.$name.View.sql#main")
            $index | Should -BeGreaterThan -1
            $viewIndex | Should -BeGreaterThan $index
        }
        $plan.WarningCount | Should -Be 0
    }

    It 'keeps unqualified trigger pseudo-tables out of the dependency graph' {
        $dump = Join-Path $TestDrive 'trigger-pseudotables'
        $null = Write-TestSqlFile -Root $dump -RelativePath 'table/dbo.Items.Table.sql' -Sql (
            "CREATE TABLE dbo.Items (Id int NOT NULL);`nGO`n" +
            "CREATE TRIGGER dbo.TrItems ON dbo.Items AFTER UPDATE AS SELECT i.Id FROM inserted AS i JOIN deleted AS d ON i.Id = d.Id;`nGO`n"
        )

        $plan = Write-MssqlInstall -DumpPath $dump -SourceDatabase 'Fixture' -ScriptDomPath $scriptDomPath -PlanOnly
        ($plan.Ordered -join '/') | Should -Match 'dbo\.Items\.Table\.sql#main/.+dbo\.Items\.Table\.sql#triggers$'
        $plan.WarningCount | Should -Be 0
    }

    It 'orders case-distinct objects by exact name without a false cycle' {
        $dump = Join-Path $TestDrive 'case-distinct'
        $null = Write-TestSqlFile -Root $dump -RelativePath 'view/dbo.Item.View.sql' -Sql 'CREATE VIEW dbo.Item AS SELECT 1 AS Id;'
        $null = Write-TestSqlFile -Root $dump -RelativePath 'view/dbo.A.View.sql' -Sql 'CREATE VIEW dbo.A AS SELECT Id FROM dbo.Item;'
        $null = Write-TestSqlFile -Root $dump -RelativePath 'view/dbo.item.View~2.sql' -Sql 'CREATE VIEW dbo.item AS SELECT Id FROM dbo.A;'

        $plan = Write-MssqlInstall -DumpPath $dump -SourceDatabase 'Fixture' -ScriptDomPath $scriptDomPath -PlanOnly
        ($plan.Ordered -join '/') | Should -MatchExactly 'dbo\.Item\.View\.sql#main/.+dbo\.A\.View\.sql#main/.+dbo\.item\.View~2\.sql#main$'
        $plan.WarningCount | Should -Be 1
        $caseWarning = @($plan.Warnings.Issues)[0]
        $caseWarning | Should -MatchExactly 'may collide under a case-insensitive target collation'
        $caseWarning | Should -MatchExactly '\[dbo\]\.\[Item\]'
        $caseWarning | Should -MatchExactly '\[dbo\]\.\[item\]'
    }

    It 'warns about case-distinct table types in the installer report' {
        $dump = Join-Path $TestDrive 'case-distinct-types'
        $null = Write-TestSqlFile -Root $dump -RelativePath 'type/dbo.ItemList.UserDefinedTableType.sql' -Sql 'CREATE TYPE dbo.ItemList AS TABLE (Id int);'
        $null = Write-TestSqlFile -Root $dump -RelativePath 'type/dbo.ITEMLIST.UserDefinedTableType~2.sql' -Sql 'CREATE TYPE dbo.ITEMLIST AS TABLE (Id bigint);'

        $result = Write-MssqlInstall -DumpPath $dump -SourceDatabase 'Fixture' -ScriptDomPath $scriptDomPath -PrepareFiles

        $lines = @(Select-String -LiteralPath $result.WarningsReport -SimpleMatch 'may collide under a case-insensitive target collation')
        $lines.Count | Should -Be 1
        $lines[0].Line | Should -MatchExactly '\[dbo\]\.\[ItemList\]'
        $lines[0].Line | Should -MatchExactly '\[dbo\]\.\[ITEMLIST\]'
    }

    It 'uses the parent schema for unqualified DML trigger names' {
        $dump = Join-Path $TestDrive 'case-distinct-triggers'
        $null = Write-TestSqlFile -Root $dump -RelativePath 'schema/lab.Schema.sql' -Sql 'CREATE SCHEMA lab;'
        $null = Write-TestSqlFile -Root $dump -RelativePath 'table/lab.Item.Table.sql' -Sql 'CREATE TABLE lab.Item (Id int);'
        $null = Write-TestSqlFile -Root $dump -RelativePath 'trigger/lab.TriggerCase.Trigger.sql' -Sql 'CREATE TRIGGER TriggerCase ON lab.Item AFTER INSERT AS RETURN;'
        $null = Write-TestSqlFile -Root $dump -RelativePath 'trigger/lab.triggercase.Trigger~2.sql' -Sql 'CREATE TRIGGER lab.triggercase ON lab.Item AFTER UPDATE AS RETURN;'

        $plan = Write-MssqlInstall -DumpPath $dump -SourceDatabase 'Fixture' -ScriptDomPath $scriptDomPath -PlanOnly

        $warning = @($plan.Warnings.Issues | Where-Object { $_ -like '*may collide under a case-insensitive target collation*' })
        $warning.Count | Should -Be 1
        $warning[0] | Should -MatchExactly '\[lab\]\.\[TriggerCase\]'
        $warning[0] | Should -MatchExactly '\[lab\]\.\[triggercase\]'
    }

    It 'still resolves a uniquely spelled view through a case-insensitive reference' {
        $dump = Join-Path $TestDrive 'single-spelling'
        $null = Write-TestSqlFile -Root $dump -RelativePath 'view/dbo.A.View.sql' -Sql 'CREATE VIEW dbo.A AS SELECT Id FROM dbo.bASE;'
        $null = Write-TestSqlFile -Root $dump -RelativePath 'view/dbo.Base.View.sql' -Sql 'CREATE VIEW dbo.Base AS SELECT 1 AS Id;'

        $plan = Write-MssqlInstall -DumpPath $dump -SourceDatabase 'Fixture' -ScriptDomPath $scriptDomPath -PlanOnly
        ($plan.Ordered -join '/') | Should -Match 'dbo\.Base\.View\.sql#main/.+dbo\.A\.View\.sql#main$'
        $plan.WarningCount | Should -Be 0
    }

    It 'keeps the previous installer when a SQL folder cannot be enumerated' {
        $dump = Join-Path $TestDrive 'unreadable-input'
        $null = Write-TestSqlFile -Root $dump -RelativePath 'table/dbo.Items.Table.sql' -Sql 'CREATE TABLE dbo.Items (Id int NOT NULL);'
        $null = Write-TestSqlFile -Root $dump -RelativePath 'view/dbo.Look.View.sql' -Sql 'CREATE VIEW dbo.Look AS SELECT Id FROM dbo.Items;'
        $original = Write-MssqlInstall -DumpPath $dump -SourceDatabase 'Fixture' -ScriptDomPath $scriptDomPath -PrepareFiles
        $before = [IO.File]::ReadAllText($original.InstallPath)
        $blocked = Join-Path $dump 'view'
        $directories = @(Get-ChildItem -LiteralPath $dump -Directory)
        $tables = @(Get-ChildItem -LiteralPath (Join-Path $dump 'table') -File)
        Mock Get-ChildItem {
            if ($LiteralPath -eq $blocked) { Write-Error 'Cannot enumerate the view folder.' }
            elseif ($Directory) { $directories }
            else { $tables }
        }

        $ErrorActionPreference = 'Continue'
        {
            Write-MssqlInstall -DumpPath $dump -SourceDatabase 'Fixture' -ScriptDomPath $scriptDomPath -PrepareFiles
        } | Should -Throw '*Cannot enumerate the view folder*'
        [IO.File]::ReadAllText($original.InstallPath) | Should -BeExactly $before
    }

    It 'preserves INSERT EXEC WITH RECOMPILE while ordering its referenced procedure' {
        $dump = Join-Path $TestDrive 'insert-exec-recompile'
        $consumer = Write-TestSqlFile -Root $dump -RelativePath 'sp/dbo.AConsumer.StoredProcedure.sql' -Sql @'
CREATE PROCEDURE [dbo].[AConsumer] AS
BEGIN
    DECLARE @captured TABLE (Id int);
    INSERT INTO @captured EXEC [SourceSample].[dbo].[ZProducer] WITH /*hint*/ RECOMPILE;
END;
GO
'@
        $null = Write-TestSqlFile -Root $dump -RelativePath 'sp/dbo.ZProducer.StoredProcedure.sql' -Sql @'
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
        $result = Write-MssqlInstall -DumpPath $dump -SourceDatabase 'SourceSample' -ScriptDomPath $scriptDomPath -PrepareFiles
        [IO.File]::ReadAllText($consumer).TrimEnd() | Should -BeExactly $expected.TrimEnd()
        $result.WarningCount | Should -Be 0
        $install = [IO.File]::ReadAllText($result.InstallPath).Replace('\', '/')
        $producer = $install.IndexOf('sp/dbo.ZProducer.StoredProcedure.sql')
        $consumerIndex = $install.IndexOf('sp/dbo.AConsumer.StoredProcedure.sql')
        $producer | Should -BeGreaterThan -1
        $consumerIndex | Should -BeGreaterThan $producer
    }

    It 'accepts LOCK_ESCALATION and the system OLE error procedure without warnings' {
        $dump = Join-Path $TestDrive 'common-schema-operations'
        $null = Write-TestSqlFile -Root $dump -RelativePath 'table/dbo.Items.Table.sql' -Sql @'
CREATE TABLE dbo.Items (Id int NOT NULL);
GO
ALTER TABLE dbo.Items SET (LOCK_ESCALATION = TABLE);
GO
'@
        $null = Write-TestSqlFile -Root $dump -RelativePath 'sp/dbo.UseOle.StoredProcedure.sql' -Sql @'
CREATE PROCEDURE dbo.UseOle AS
BEGIN
    EXEC dbo.sp_OAGetErrorInfo 1;
END;
GO
'@
        $plan = Write-MssqlInstall -DumpPath $dump -SourceDatabase 'Fixture' -ScriptDomPath $scriptDomPath -PlanOnly
        $plan.WarningCount | Should -Be 0
    }

    It 'orders a real view named like the OLE system procedure before its consumer' {
        $dump = Join-Path $TestDrive 'ole-named-view'
        $null = Write-TestSqlFile -Root $dump -RelativePath 'view/dbo.A.View.sql' -Sql 'CREATE VIEW dbo.A AS SELECT Id FROM dbo.sp_OAGetErrorInfo;'
        $null = Write-TestSqlFile -Root $dump -RelativePath 'view/dbo.sp_OAGetErrorInfo.View.sql' -Sql 'CREATE VIEW dbo.sp_OAGetErrorInfo AS SELECT 1 AS Id;'
        $plan = Write-MssqlInstall -DumpPath $dump -SourceDatabase 'Fixture' -ScriptDomPath $scriptDomPath -PlanOnly
        $order = @($plan.Ordered -replace '\\', '/')
        $dependency = [array]::IndexOf($order, 'view/dbo.sp_OAGetErrorInfo.View.sql#main')
        $dependency | Should -BeGreaterThan -1
        [array]::IndexOf($order, 'view/dbo.A.View.sql#main') | Should -BeGreaterThan $dependency
    }

    It 'creates a table trigger before enabling it in a later batch' {
        $dump = Join-Path $TestDrive 'enable-trigger-order'
        $tablePath = 'table/dbo.Items.Table.sql'
        $triggerPath = "ref_triggers/$tablePath"
        $null = Write-TestSqlFile -Root $dump -RelativePath $tablePath -Sql @'
CREATE TABLE dbo.Items (Id int NOT NULL);
GO
CREATE TRIGGER dbo.TrItems ON dbo.Items AFTER INSERT AS SELECT 1;
GO
ENABLE TRIGGER dbo.TrItems ON dbo.Items;
GO
'@
        $result = Write-MssqlInstall -DumpPath $dump -SourceDatabase 'Fixture' -ScriptDomPath $scriptDomPath -PrepareFiles
        $main = [IO.File]::ReadAllText((Join-Path $dump $tablePath))
        $latePath = Join-Path $dump $triggerPath
        $late = [IO.File]::ReadAllText($latePath)
        $main | Should -Not -Match 'ENABLE TRIGGER'
        $late.IndexOf('CREATE TRIGGER') | Should -BeGreaterThan -1
        $late.IndexOf('ENABLE TRIGGER') | Should -BeGreaterThan $late.IndexOf('CREATE TRIGGER')
        $result.WarningCount | Should -Be 0
        $null = Write-MssqlInstall -DumpPath $dump -SourceDatabase 'Fixture' -ScriptDomPath $scriptDomPath -PrepareFiles
        [IO.File]::ReadAllText($latePath) | Should -BeExactly $late
    }


    It 'keeps trigger creation and toggles in order when one toggle shares a batch' {
        $dump = Join-Path $TestDrive 'mixed-trigger-order'
        $null = Write-TestSqlFile -Root $dump -RelativePath 'table/dbo.Items.Table.sql' -Sql @'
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
        $null = Write-TestSqlFile -Root $dump -RelativePath 'view/dbo.ItemReport.View.sql' -Sql 'CREATE VIEW dbo.ItemReport AS SELECT Id FROM dbo.Items;'
        $result = Write-MssqlInstall -DumpPath $dump -SourceDatabase 'Fixture' -ScriptDomPath $scriptDomPath -PrepareFiles
        $mainPath = Join-Path $dump 'table/dbo.Items.Table.sql'
        $latePath = Join-Path $dump 'ref_triggers/table/dbo.Items.Table.sql'
        $main = [IO.File]::ReadAllText($mainPath)
        $late = [IO.File]::ReadAllText($latePath)
        $late | Should -Match 'CREATE TRIGGER dbo.TrReport'
        $sql = $(foreach ($line in (Get-Content -LiteralPath $result.InstallPath)) {
                if ($line -match '^:r "([^"]+)"$') { [IO.File]::ReadAllText((Join-Path $dump $Matches[1])) }
            }) -join [char]10
        $statements = [regex]::Matches($sql, '(?m)^(CREATE|DISABLE|ENABLE) TRIGGER dbo\.TrItems')
        ($statements | ForEach-Object { $_.Groups[1].Value }) -join ', ' | Should -BeExactly 'CREATE, DISABLE, DISABLE, ENABLE'
        $null = Write-MssqlInstall -DumpPath $dump -SourceDatabase 'Fixture' -ScriptDomPath $scriptDomPath -PrepareFiles
        [IO.File]::ReadAllText($mainPath) | Should -BeExactly $main
        [IO.File]::ReadAllText($latePath) | Should -BeExactly $late
    }


    It 'keeps inline trigger creation before operations in an existing split package' {
        $dump = Join-Path $TestDrive 'split-trigger-order'
        $tablePath = 'table/dbo.Items.Table.sql'
        $main = Write-TestSqlFile -Root $dump -RelativePath $tablePath -Sql @'
CREATE TABLE dbo.Items (Id int NOT NULL);
GO
CREATE OR ALTER TRIGGER dbo.TrItems ON dbo.Items AFTER INSERT AS SELECT 1;
GO
DISABLE TRIGGER dbo.TrItems ON dbo.Items;
ALTER TABLE dbo.Items SET (LOCK_ESCALATION = TABLE);
GO
'@
        $late = Write-TestSqlFile -Root $dump -RelativePath "ref_triggers/$tablePath" -Sql "ENABLE TRIGGER dbo.TrItems ON dbo.Items;`nGO`n"
        $original = [IO.File]::ReadAllText($main)
        $result = Write-MssqlInstall -DumpPath $dump -SourceDatabase 'Fixture' -ScriptDomPath $scriptDomPath -PrepareFiles
        [IO.File]::ReadAllText($main).TrimEnd() | Should -BeExactly $original.TrimEnd()
        [IO.File]::ReadAllText($late).TrimEnd() | Should -BeExactly "ENABLE TRIGGER dbo.TrItems ON dbo.Items;`nGO"
        $manifest = [IO.File]::ReadAllText($result.InstallPath)
        $mainIndex = $manifest.IndexOf(":r `"$tablePath`"")
        $mainIndex | Should -BeGreaterThan -1
        $manifest.IndexOf(":r `"ref_triggers/$tablePath`"") | Should -BeGreaterThan $mainIndex
    }


    It 'handles <CaseName> in JOIN type diagnostics' -ForEach @(
        @{ CaseName = 'aliased tables in the source database'; FromClause = 'SourceSample.dbo.JoinLeft AS a JOIN SourceSample.dbo.JoinRight AS b ON a.Id = b.Id'; Expected = 1 }
        @{ CaseName = 'four-part columns in the source database'; FromClause = 'SourceSample.dbo.JoinLeft JOIN SourceSample.dbo.JoinRight ON SourceSample.dbo.JoinLeft.Id = SourceSample.dbo.JoinRight.Id'; Expected = 1 }
        @{ CaseName = 'a similarly named table in another database'; FromClause = 'OtherDb.dbo.JoinLeft AS a JOIN SourceSample.dbo.JoinRight AS b ON a.Id = b.Id'; Expected = 0 }
    ) {
        $dump = Join-Path $TestDrive 'qualified-joins'
        $null = Write-TestSqlFile -Root $dump -RelativePath 'table/dbo.JoinLeft.Table.sql' -Sql 'CREATE TABLE dbo.JoinLeft (Id int NOT NULL);'
        $null = Write-TestSqlFile -Root $dump -RelativePath 'table/dbo.JoinRight.Table.sql' -Sql 'CREATE TABLE dbo.JoinRight (Id bigint NOT NULL);'
        $null = Write-TestSqlFile -Root $dump -RelativePath 'sp/dbo.JoinProbe.StoredProcedure.sql' -Sql "CREATE PROCEDURE dbo.JoinProbe AS SELECT 1 FROM $FromClause;"
        Initialize-MssqlInstallParser $scriptDomPath
        $types = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::Ordinal)
        $types.Add('[dbo].[JoinLeft].[Id]', 'int')
        $types.Add('[dbo].[JoinRight].[Id]', 'bigint')
        $context = [pscustomobject]@{ Collation = ''; ColumnTypes = $types; Notice = '' }

        $plan = Write-MssqlInstall -DumpPath $dump -SourceDatabase 'SourceSample' -ScriptDomPath $scriptDomPath -DiagnosticContext $context -PlanOnly
        $warnings = @($plan.Warnings.Issues | Where-Object { $_ -like 'JOIN type mismatch:*' })

        $warnings.Count | Should -Be $Expected
        if ($Expected) {
            $warnings[0] | Should -Match '\(int\) = .+ \(bigint\)'
        }
    }

    It 'keeps SMO trigger order after trigger creation exactly once when rebuilding the installer' {
        $dump = Join-Path $TestDrive 'smo-trigger-order'
        $rel = 'table/dbo.Items.Table.sql'
        $null = Write-TestSqlFile -Root $dump -RelativePath $rel -Sql @'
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
        $result = Write-MssqlInstall -DumpPath $dump -SourceDatabase 'Fixture' -ScriptDomPath $scriptDomPath -PrepareFiles
        $phasePath = Join-Path $dump "ref_triggers/$rel"
        $triggerSql = [IO.File]::ReadAllText($phasePath)
        $triggerSql | Should -Match '(?is)CREATE TRIGGER dbo\.TrFirst\b.*sp_settriggerorder @triggername=N''\[dbo\]\.\[TrFirst\]'''
        $triggerSql | Should -Match '(?is)CREATE TRIGGER dbo\.TrLast\b.*sp_settriggerorder @triggername=N''\[dbo\]\.\[TrLast\]'''
        [regex]::Matches($triggerSql, '\bsp_settriggerorder\b').Count | Should -Be 2
        $result.WarningCount | Should -Be 0

        $null = Write-MssqlInstall -DumpPath $dump -SourceDatabase 'Fixture' -ScriptDomPath $scriptDomPath -PrepareFiles
        [IO.File]::ReadAllText($phasePath) | Should -BeExactly $triggerSql
    }

    It 'runs legacy SMO bindings after the table, standalone rule and default' {
        $dump = Join-Path $TestDrive 'smo-legacy-bindings'
        $table = 'table/dbo.Items.Table.sql'
        $rule = 'rule/dbo.Positive.Rule.sql'
        $default = 'default/dbo.One.Default.sql'
        $null = Write-TestSqlFile -Root $dump -RelativePath $rule -Sql 'CREATE RULE dbo.Positive AS @value > 0;'
        $null = Write-TestSqlFile -Root $dump -RelativePath $default -Sql 'CREATE DEFAULT dbo.One AS 1;'
        $null = Write-TestSqlFile -Root $dump -RelativePath $table -Sql @'
CREATE TABLE dbo.Items (Id int, Quantity int);
GO
EXEC sys.sp_bindefault @defname=N'[dbo].[One]', @objname=N'[dbo].[Items].[Quantity]', @futureonly='futureonly';
GO
EXEC sys.sp_bindrule @rulename=N'[dbo].[Positive]', @objname=N'[dbo].[Items].[Quantity]', @futureonly='futureonly';
GO
'@
        $result = Write-MssqlInstall -DumpPath $dump -SourceDatabase 'Fixture' -ScriptDomPath $scriptDomPath -PrepareFiles
        $manifest = @(Get-Content -LiteralPath $result.InstallPath)
        $bindingPosition = [array]::IndexOf($manifest, ":r ""ref_properties/$table""")
        $bindingPosition | Should -BeGreaterThan -1
        foreach ($declaration in $table, $rule, $default) {
            $position = [array]::IndexOf($manifest, ":r ""$declaration""")
            $position | Should -BeGreaterThan -1
            $position | Should -BeLessThan $bindingPosition
        }
        $sql = [IO.File]::ReadAllText((Join-Path $dump "ref_properties/$table"))
        [regex]::Matches($sql, '\bsp_bindefault\b').Count | Should -Be 1
        [regex]::Matches($sql, '\bsp_bindrule\b').Count | Should -Be 1
        $result.WarningCount | Should -Be 0
    }

    It 'inlines one graph identity index and preserves additional indexes and SQL' {
        $dump = Join-Path $TestDrive 'graph-index-order'
        $node = Write-TestSqlFile -Root $dump -RelativePath 'table/dbo.Nodes.Table.sql' -Sql @'
CREATE TABLE [dbo].[Nodes] ([Id] int NOT NULL) AS NODE ON [PRIMARY];
GO
CREATE UNIQUE NONCLUSTERED INDEX [GraphIdentity] ON [dbo].[Nodes] ($node_id)
WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, SORT_IN_TEMPDB = OFF, IGNORE_DUP_KEY = OFF, DROP_EXISTING = OFF, ONLINE = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON, OPTIMIZE_FOR_SEQUENTIAL_KEY = OFF) ON [PRIMARY];
CREATE UNIQUE NONCLUSTERED INDEX [ExtraIdentity] ON [dbo].[Nodes] ($node_id);
GO
CREATE INDEX [ById] ON [dbo].[Nodes] ([Id]);
GO
'@
        $edge = Write-TestSqlFile -Root $dump -RelativePath 'table/dbo.Edges.Table.sql' -Sql @'
CREATE TABLE [dbo].[Edges] ([Id] int, INDEX [GraphIdentity] UNIQUE NONCLUSTERED ($edge_id)) AS EDGE;
GO
CREATE UNIQUE NONCLUSTERED INDEX [ExtraIdentity] ON [dbo].[Edges] ($edge_id);
GO
'@
        $null = Write-MssqlInstall -DumpPath $dump -SourceDatabase 'Fixture' -ScriptDomPath $scriptDomPath -PrepareFiles
        $nodeSql = [IO.File]::ReadAllText($node)
        $edgeSql = [IO.File]::ReadAllText($edge)
        $nodeSql | Should -Match '(?is)INDEX \[GraphIdentity\] UNIQUE NONCLUSTERED\s*\([$]node_id\).*AS NODE'
        [regex]::Matches($nodeSql, '\[GraphIdentity\]').Count | Should -Be 1
        [regex]::Matches($nodeSql, 'CREATE UNIQUE NONCLUSTERED INDEX \[ExtraIdentity\]').Count | Should -Be 1
        $nodeSql | Should -Match 'CREATE INDEX \[ById\]'
        $edgeSql | Should -Match 'INDEX \[GraphIdentity\] UNIQUE NONCLUSTERED'
        [regex]::Matches($edgeSql, '\[GraphIdentity\]').Count | Should -Be 1
        $edgeSql | Should -Match 'CREATE UNIQUE NONCLUSTERED INDEX \[ExtraIdentity\]'

        $null = Write-MssqlInstall -DumpPath $dump -SourceDatabase 'Fixture' -ScriptDomPath $scriptDomPath -PrepareFiles
        [IO.File]::ReadAllText($node) | Should -BeExactly $nodeSql
        [IO.File]::ReadAllText($edge) | Should -BeExactly $edgeSql
    }

    It 'retains graph index clustering and included columns without a second index' {
        $dump = Join-Path $TestDrive 'graph-index-options'
        $node = Write-TestSqlFile -Root $dump -RelativePath 'table/dbo.WithIncludes.Table.sql' -Sql @'
CREATE TABLE dbo.WithIncludes (Id int NOT NULL, Label int) AS NODE;
GO
CREATE UNIQUE NONCLUSTERED INDEX [IX_Graph] ON dbo.WithIncludes ($node_id) INCLUDE ([Label]);
GO
'@
        $edge = Write-TestSqlFile -Root $dump -RelativePath 'table/dbo.WithClustered.Table.sql' -Sql @'
CREATE TABLE dbo.WithClustered (Id int NOT NULL) AS EDGE;
GO
CREATE UNIQUE CLUSTERED INDEX [IX_Graph] ON dbo.WithClustered ($edge_id);
GO
'@
        $null = Write-MssqlInstall -DumpPath $dump -SourceDatabase 'Fixture' -ScriptDomPath $scriptDomPath -PrepareFiles
        $nodeSql = [IO.File]::ReadAllText($node)
        $edgeSql = [IO.File]::ReadAllText($edge)
        $nodeSql | Should -Match '(?is)INDEX \[IX_Graph\] UNIQUE NONCLUSTERED\s*\([$]node_id\)\s*INCLUDE \(\[Label\]\).*AS NODE'
        $edgeSql | Should -Match '(?is)INDEX \[IX_Graph\] UNIQUE CLUSTERED\s*\([$]edge_id\).*AS EDGE'
        [regex]::Matches($nodeSql, '\[IX_Graph\]').Count | Should -Be 1
        [regex]::Matches($edgeSql, '\[IX_Graph\]').Count | Should -Be 1
    }

    It 'refuses <CaseName> in a schema package' -ForEach @(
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
        $dump = Join-Path $TestDrive 'refused-schema-call'
        $sqlText = 'CREATE TABLE dbo.Items (Id int);' + [char]10 + 'GO' + [char]10 + $Sql
        $null = Write-TestSqlFile -Root $dump -RelativePath 'table/dbo.Items.Table.sql' -Sql $sqlText
        {
            Write-MssqlInstall -DumpPath $dump -SourceDatabase 'Fixture' -ScriptDomPath $scriptDomPath -PlanOnly
        } | Should -Throw '*Unexpected top-level EXEC*'
    }
}
