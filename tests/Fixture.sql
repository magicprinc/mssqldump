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
