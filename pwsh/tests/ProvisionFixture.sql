-- Creates an empty fixture database and its required filegroups.
-- Run in master with the SourceDatabase SQLCMD variable before running Fixture.sql.
:ON ERROR EXIT
USE master;
GO
IF DB_ID(N'$(SourceDatabase)') IS NOT NULL
	THROW 51000, 'Fixture database already exists.', 1;
GO
CREATE DATABASE [$(SourceDatabase)] COLLATE SQL_Latin1_General_CP1_CI_AS;
GO
ALTER DATABASE [$(SourceDatabase)] ADD FILEGROUP FixtureArchive;
ALTER DATABASE [$(SourceDatabase)] ADD FILEGROUP FixtureXtp CONTAINS MEMORY_OPTIMIZED_DATA;
GO
DECLARE @primaryFile nvarchar(4000) = (
	SELECT physical_name FROM sys.master_files WHERE database_id = DB_ID(N'$(SourceDatabase)') AND file_id = 1
);
IF @primaryFile IS NULL THROW 51001, 'Primary data file not found.', 1;
DECLARE @archiveFile nvarchar(max) = REPLACE(@primaryFile + N'.archive.ndf', N'''', N''''''),
	@xtpPath nvarchar(max) = REPLACE(@primaryFile + N'.xtp', N'''', N'''''');
EXEC(N'ALTER DATABASE [$(SourceDatabase)] ADD FILE (NAME = FixtureArchiveData, FILENAME = N''' + @archiveFile + N''') TO FILEGROUP FixtureArchive;');
EXEC(N'ALTER DATABASE [$(SourceDatabase)] ADD FILE (NAME = FixtureXtpData, FILENAME = N''' + @xtpPath + N''') TO FILEGROUP FixtureXtp;');
GO
