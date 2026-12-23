# Reproduce the reference SQL export

[`Fixture.sql`](Fixture.sql) creates a fictional parcel-tracking schema with synthetic seed rows. [`ExpectedExport/`](ExpectedExport) contains its schema-only export, including `Install.sql`.

Use Linux x64 PowerShell, `SqlServer` 22.4.5.1, and the SQL Server 2022 Developer image pinned in the [CI workflow](../.github/workflows/ci.yml). The reference uses SQL Server build `16.0.4230.2`, compatibility level 160, `SQL_Latin1_General_CP1_CI_AS`, and Full-Text off. It was generated with PowerShell 7.6.10 and .NET 10.0.15 in a `C.UTF-8` environment.

From the repository root, point this script at a disposable test server. `ProvisionFixture.sql` creates a fresh database and the filegroups. `Fixture.sql` creates the schema and sample data.

```powershell
Import-Module SqlServer -RequiredVersion 22.4.5.1
$server = 'tcp:127.0.0.1,1433'
$credential = Get-Credential
$database = 'MssqlDumpFixture'
$connection = @{
    ServerInstance = $server
    Credential = $credential
    TrustServerCertificate = $true
    AbortOnError = $true
}
Invoke-Sqlcmd @connection -Database master -InputFile ./pwsh/tests/ProvisionFixture.sql -Variable "SourceDatabase=$database"
Invoke-Sqlcmd @connection -Database $database -InputFile ./pwsh/tests/Fixture.sql -Variable @("SourceDatabase=$database", 'FullTextEnabled=0')
./pwsh/Export-MssqlDump.ps1 -Server $server -Credential $credential -Database $database -OutputDirectory /tmp/mssqldump-fixture -TrustServerCertificate
```

Compare the `.sql` and `.sql.defer` files in `/tmp/mssqldump-fixture` with `ExpectedExport/`. Table comments, local checks and indexes stay in the table SQL file; order-sensitive table dependencies and legacy bindings sit in `table/<object>.Table.sql.defer`. Table permissions keep `.security.sql`, and non-table objects keep their existing companion layout. The export also writes a diagnostic report containing the source database name.

For the full check, run `./pwsh/build.ps1`, then `./pwsh/build.ps1 -Integration -Server $server -Credential $credential -TrustServerCertificate` on this profile. The integration run compares every SQL path and byte and tests both installers. It reports file differences and leaves the reference untouched. For an intentional change, review the new export and update the reference with the changed SQL files.
