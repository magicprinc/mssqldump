SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TRIGGER ParcelDdlLast ON DATABASE FOR CREATE_TABLE, ALTER_TABLE, CREATE_TRIGGER, ALTER_TRIGGER AS
	INSERT lab.DdlOrderLog (StepName) VALUES ('last');
GO
DISABLE TRIGGER ParcelDdlLast ON DATABASE;
GO
EXEC sys.sp_settriggerorder @triggername=N'ParcelDdlLast', @order=N'Last', @stmttype=N'ALTER_TABLE', @namespace=N'DATABASE';
GO
EXEC sys.sp_settriggerorder @triggername=N'ParcelDdlLast', @order=N'Last', @stmttype=N'CREATE_TABLE', @namespace=N'DATABASE';
GO
