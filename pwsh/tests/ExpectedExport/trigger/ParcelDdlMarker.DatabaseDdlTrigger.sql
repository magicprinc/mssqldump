SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TRIGGER ParcelDdlMarker ON DATABASE FOR CREATE_TABLE, ALTER_TABLE, CREATE_TRIGGER, ALTER_TRIGGER AS
	INSERT lab.DdlOrderLog (StepName) VALUES ('first');
GO
DISABLE TRIGGER ParcelDdlMarker ON DATABASE;
GO
EXEC sys.sp_settriggerorder @triggername=N'ParcelDdlMarker', @order=N'First', @stmttype=N'ALTER_TABLE', @namespace=N'DATABASE';
GO
EXEC sys.sp_settriggerorder @triggername=N'ParcelDdlMarker', @order=N'First', @stmttype=N'CREATE_TABLE', @namespace=N'DATABASE';
GO
