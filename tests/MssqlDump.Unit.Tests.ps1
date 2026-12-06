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
}
