-- Creates the synthetic parcel schema and seed rows used in the round trip.
-- Run after ProvisionFixture.sql, with the fixture database selected. See tests/README.md.
:ON ERROR EXIT
CREATE SCHEMA lab;
GO
CREATE TYPE lab.KeyList AS TABLE (ParentId int NOT NULL PRIMARY KEY);
GO
CREATE TABLE lab.Parent (
	ParentId int IDENTITY(1,1) NOT NULL CONSTRAINT PK_Parent PRIMARY KEY,
	Name nvarchar(60) NOT NULL,
	NameLength AS LEN(Name) PERSISTED,
	CreatedAt datetime2(0) NOT NULL CONSTRAINT DF_Parent_CreatedAt DEFAULT (sysutcdatetime()),
	CONSTRAINT UQ_Parent_Name UNIQUE (Name)
);
GO
CREATE TABLE lab.Child (
	ChildId int IDENTITY(1,1) NOT NULL CONSTRAINT PK_Child PRIMARY KEY,
	ParentId int NOT NULL,
	Label nvarchar(60) NOT NULL,
	IsActive bit NOT NULL CONSTRAINT DF_Child_IsActive DEFAULT (1),
	CONSTRAINT FK_Child_Parent FOREIGN KEY (ParentId) REFERENCES lab.Parent(ParentId)
);
GO
CREATE PARTITION FUNCTION FixtureRange(int) AS RANGE RIGHT FOR VALUES (10, 20);
GO
CREATE PARTITION SCHEME FixtureLayout AS PARTITION FixtureRange TO ([PRIMARY], [FixtureArchive], [FixtureArchive]);
GO
CREATE TABLE lab.FixturePartitioned (Id int NOT NULL) ON FixtureLayout(Id);
GO
ALTER TABLE lab.FixturePartitioned REBUILD PARTITION = 1 WITH (DATA_COMPRESSION = ROW);
ALTER TABLE lab.FixturePartitioned REBUILD PARTITION = 2 WITH (DATA_COMPRESSION = PAGE);
GO
CREATE INDEX IX_FixturePartitioned_Id ON lab.FixturePartitioned(Id)
	WITH (DATA_COMPRESSION = ROW ON PARTITIONS(1), DATA_COMPRESSION = PAGE ON PARTITIONS(2))
	ON FixtureLayout(Id);
GO
CREATE TABLE lab.ParcelCompressed (
	ParcelId int NOT NULL CONSTRAINT PK_ParcelCompressed PRIMARY KEY,
	LegacyCode varchar(30) COLLATE SQL_Latin1_General_CP1_CI_AS NOT NULL,
	Utf8Code varchar(30) COLLATE Latin1_General_100_CI_AS_SC_UTF8 NOT NULL,
	Payload nvarchar(200) NULL
);
GO
ALTER TABLE lab.ParcelCompressed REBUILD WITH (DATA_COMPRESSION = ROW);
GO
CREATE INDEX IX_ParcelCompressed_Payload ON lab.ParcelCompressed(LegacyCode) INCLUDE (Payload)
	WITH (DATA_COMPRESSION = PAGE);
GO
CREATE TABLE lab.ParcelNode (
	ParcelId int NOT NULL,
	Label nvarchar(40) NOT NULL,
	INDEX UX_ParcelNode_GraphId UNIQUE NONCLUSTERED ($node_id) INCLUDE (Label)
) AS NODE;
GO
CREATE UNIQUE INDEX UX_ParcelNode_GraphId_Extra ON lab.ParcelNode($node_id);
GO
CREATE TABLE lab.ParcelRoute (
	RouteName nvarchar(40) NOT NULL,
	INDEX UX_ParcelRoute_GraphId UNIQUE CLUSTERED ($edge_id),
	CONSTRAINT EC_ParcelRoute CONNECTION (lab.ParcelNode TO lab.ParcelNode)
) AS EDGE;
GO
CREATE TABLE lab.ParcelPoint (ParcelId int NOT NULL) AS NODE;
GO
-- Keep the implicit graph index while making its exported name repeatable.
DECLARE @graphIndex nvarchar(400);
SELECT @graphIndex = N'lab.ParcelPoint.' + QUOTENAME(name)
FROM sys.indexes WHERE object_id = OBJECT_ID(N'lab.ParcelPoint') AND index_id > 0 AND is_unique = 1;
IF @@ROWCOUNT <> 1 THROW 51002, 'Expected one implicit graph index.', 1;
EXEC sys.sp_rename @objname = @graphIndex, @newname = N'UX_ParcelPoint_GraphId', @objtype = N'INDEX';
GO
CREATE TABLE lab.ParcelMetric (
	MetricId int NOT NULL CONSTRAINT PK_ParcelMetric PRIMARY KEY,
	ParcelId int NOT NULL,
	Weight decimal(12,2) NOT NULL,
	Zone int NULL
);
GO
CREATE NONCLUSTERED COLUMNSTORE INDEX IX_ParcelMetric_Columnstore ON lab.ParcelMetric(ParcelId, Weight, Zone);
GO
CREATE TABLE lab.ParcelExtras (
	ParcelId int NOT NULL CONSTRAINT PK_ParcelExtras PRIMARY KEY,
	Tag nvarchar(40) SPARSE NULL,
	NextId AS (ParcelId + 1) PERSISTED,
	Stamp rowversion,
	Recipient nvarchar(60) MASKED WITH (FUNCTION = 'partial(1,"XXXX",2)') NULL
);
GO
CREATE INDEX IX_ParcelExtras_Tag ON lab.ParcelExtras(Tag) INCLUDE (NextId);
GO
CREATE TABLE lab.ParcelTemporal (
	ParcelId int NOT NULL CONSTRAINT PK_ParcelTemporal PRIMARY KEY,
	Status nvarchar(30) NOT NULL,
	ValidFrom datetime2 GENERATED ALWAYS AS ROW START NOT NULL,
	ValidTo datetime2 GENERATED ALWAYS AS ROW END NOT NULL,
	PERIOD FOR SYSTEM_TIME (ValidFrom, ValidTo)
) WITH (SYSTEM_VERSIONING = ON (HISTORY_TABLE = lab.ParcelHistory));
GO
CREATE TABLE lab.ParcelTriggerLog (
	LogId int IDENTITY(1,1) NOT NULL CONSTRAINT PK_ParcelTriggerLog PRIMARY KEY,
	ParcelId int NOT NULL,
	StepName varchar(10) NOT NULL
);
GO
CREATE TABLE lab.ParcelSearch (
	ParcelId int NOT NULL CONSTRAINT PK_ParcelSearch PRIMARY KEY,
	Description nvarchar(200) NOT NULL
);
GO
IF '$(FullTextEnabled)' = '1'
BEGIN
	EXEC(N'CREATE FULLTEXT CATALOG ParcelCatalog;');
	EXEC(N'CREATE FULLTEXT STOPLIST ParcelStoplist;');
	EXEC(N'ALTER FULLTEXT STOPLIST ParcelStoplist ADD ''parcelword'' LANGUAGE 1033;');
	EXEC(N'CREATE SEARCH PROPERTY LIST ParcelProperties;');
	EXEC(N'CREATE FULLTEXT INDEX ON lab.ParcelSearch(Description LANGUAGE 1033) KEY INDEX PK_ParcelSearch ON ParcelCatalog WITH STOPLIST = ParcelStoplist;');
END;
GO
CREATE TRIGGER lab.ParcelFirst ON lab.ParcelSearch AFTER INSERT AS
BEGIN
	INSERT lab.ParcelTriggerLog(ParcelId, StepName) SELECT ParcelId, 'first' FROM inserted;
END;
GO
CREATE TRIGGER lab.ParcelLast ON lab.ParcelSearch AFTER INSERT AS
BEGIN
	INSERT lab.ParcelTriggerLog(ParcelId, StepName) SELECT ParcelId, 'last' FROM inserted;
END;
GO
EXEC sys.sp_settriggerorder @triggername = N'lab.ParcelFirst', @order = N'First', @stmttype = N'INSERT';
EXEC sys.sp_settriggerorder @triggername = N'lab.ParcelLast', @order = N'Last', @stmttype = N'INSERT';
GO
CREATE RULE lab.PositiveScore AS @value > 0;
GO
CREATE DEFAULT lab.StandardScore AS 1;
GO
CREATE TABLE lab.ParcelLegacy (ParcelId int NOT NULL CONSTRAINT PK_ParcelLegacy PRIMARY KEY, Score int NULL);
GO
EXEC sys.sp_bindrule N'lab.PositiveScore', N'lab.ParcelLegacy.Score';
EXEC sys.sp_bindefault N'lab.StandardScore', N'lab.ParcelLegacy.Score';
GO
CREATE TABLE lab.ParcelMemory (
	ParcelId int NOT NULL CONSTRAINT PK_ParcelMemory PRIMARY KEY NONCLUSTERED HASH WITH (BUCKET_COUNT = 32),
	Status nvarchar(30) NOT NULL
) WITH (MEMORY_OPTIMIZED = ON, DURABILITY = SCHEMA_AND_DATA);
GO
CREATE INDEX IX_Child_Active ON lab.Child(ParentId) WHERE IsActive = 1;
GO
CREATE VIEW lab.ParentNames AS
	SELECT ParentId, Name FROM [$(SourceDatabase)].lab.Parent;
GO
CREATE FUNCTION lab.ParentCount() RETURNS int AS
BEGIN
	RETURN (SELECT COUNT(*) FROM lab.Parent);
END;
GO
CREATE PROCEDURE lab.ReadParentCount AS
	SELECT COUNT(*) AS Total FROM lab.ParentNames;
GO
CREATE TRIGGER lab.RejectForbiddenChild ON lab.Child AFTER INSERT AS
BEGIN
	IF EXISTS (SELECT 1 FROM inserted WHERE Label = N'forbidden')
		THROW 51020, 'Forbidden fixture child', 1;
END;
GO
CREATE SYNONYM lab.ParentAlias FOR lab.Parent;
GO
CREATE XML SCHEMA COLLECTION lab.ParcelXml AS
N'<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema"><xs:element name="parcel" type="xs:string"/></xs:schema>';
GO
CREATE TABLE lab.ParcelDocument (
	DocumentId int NOT NULL CONSTRAINT PK_ParcelDocument PRIMARY KEY CLUSTERED,
	Payload xml(lab.ParcelXml) NULL,
	Position geometry NULL,
	IsActive bit NOT NULL CONSTRAINT DF_ParcelDocument_Active DEFAULT (1),
	CONSTRAINT CK_ParcelDocument_Id CHECK (DocumentId > 0)
);
GO
CREATE PRIMARY XML INDEX IX_ParcelDocument_Xml ON lab.ParcelDocument(Payload);
GO
CREATE SPATIAL INDEX IX_ParcelDocument_Position ON lab.ParcelDocument(Position)
	USING GEOMETRY_GRID WITH (BOUNDING_BOX = (-180, -90, 180, 90));
GO
CREATE INDEX IX_ParcelDocument_Active ON lab.ParcelDocument(DocumentId) WHERE IsActive = 1;
GO
CREATE SEQUENCE lab.ParcelSequence AS bigint START WITH 100 INCREMENT BY 5;
GO
CREATE TYPE lab.ParcelCode FROM varchar(20) NOT NULL;
GO
EXEC sys.sp_addextendedproperty @name = N'MS_Description', @value = N'Fictional parcel tracking fixture',
	@level0type = N'SCHEMA', @level0name = N'lab', @level1type = N'TABLE', @level1name = N'ParcelCompressed';
GO
CREATE TABLE lab.TenantRows (
	TenantId int NOT NULL,
	RowName nvarchar(60) NOT NULL,
	CONSTRAINT PK_TenantRows PRIMARY KEY (TenantId, RowName)
);
GO
INSERT lab.TenantRows (TenantId, RowName) VALUES (1, N'tenant-one'), (2, N'tenant-two');
GO
CREATE FUNCTION lab.TenantPredicate(@TenantId int)
RETURNS TABLE WITH SCHEMABINDING AS
	RETURN SELECT 1 AS Allowed WHERE @TenantId = CONVERT(int, SESSION_CONTEXT(N'TenantId'));
GO
CREATE SECURITY POLICY lab.TenantPolicy
	ADD FILTER PREDICATE lab.TenantPredicate(TenantId) ON lab.TenantRows
	WITH (STATE = ON);
GO
INSERT lab.Parent(Name) VALUES (N'alpha'), (N'beta');
INSERT lab.Child(ParentId, Label) VALUES (1, N'first');
GO
CREATE TABLE lab.DdlOrderLog (StepNo int IDENTITY CONSTRAINT PK_DdlOrderLog PRIMARY KEY, StepName varchar(5) NOT NULL);
GO
CREATE TRIGGER ParcelDdlMarker ON DATABASE FOR CREATE_TABLE, ALTER_TABLE, CREATE_TRIGGER, ALTER_TRIGGER AS
	INSERT lab.DdlOrderLog (StepName) VALUES ('first');
GO
CREATE TRIGGER ParcelDdlLast ON DATABASE FOR CREATE_TABLE, ALTER_TABLE, CREATE_TRIGGER, ALTER_TRIGGER AS
	INSERT lab.DdlOrderLog (StepName) VALUES ('last');
GO
CREATE TRIGGER ParcelDdlDisabled ON DATABASE FOR CREATE_TABLE AS
	INSERT lab.DdlOrderLog (StepName) VALUES ('off');
GO
DISABLE TRIGGER ParcelDdlDisabled ON DATABASE;
EXEC sys.sp_settriggerorder @triggername=N'ParcelDdlMarker', @order=N'First', @stmttype=N'CREATE_TABLE', @namespace=N'DATABASE';
EXEC sys.sp_settriggerorder @triggername=N'ParcelDdlMarker', @order=N'First', @stmttype=N'ALTER_TABLE', @namespace=N'DATABASE';
EXEC sys.sp_settriggerorder @triggername=N'ParcelDdlLast', @order=N'Last', @stmttype=N'CREATE_TABLE', @namespace=N'DATABASE';
EXEC sys.sp_settriggerorder @triggername=N'ParcelDdlLast', @order=N'Last', @stmttype=N'ALTER_TABLE', @namespace=N'DATABASE';
GO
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
SELECT a.RefId FROM [$(SourceDatabase)].lab.JoinLeft AS a JOIN [$(SourceDatabase)].lab.JoinRight AS b
ON (a.RefId = b.RefId AND (NOT (a.Amount = b.Amount) OR a.SafeId = b.SafeId));
GO
CREATE VIEW lab.JoinQualifiedTypeWarning AS
SELECT [$(SourceDatabase)].lab.JoinLeft.RefId FROM [$(SourceDatabase)].lab.JoinLeft JOIN [$(SourceDatabase)].lab.JoinRight
ON [$(SourceDatabase)].lab.JoinLeft.RefId = [$(SourceDatabase)].lab.JoinRight.RefId;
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
-- Construct both newline sequences so the test is independent of checkout line endings.
DECLARE @crlf nvarchar(2) = NCHAR(13) + NCHAR(10), @lf nchar(1) = NCHAR(10);
EXEC(N'CREATE VIEW lab.LineEndingValues AS' + @crlf + N'SELECT N''A' + @crlf + N'B'' AS CrLfValue, N''A' + @lf + N'B'' AS LfValue;');
GO
