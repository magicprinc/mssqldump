SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TRIGGER [lab].[ParcelFirst] ON [lab].[ParcelSearch] AFTER INSERT AS
BEGIN
	INSERT lab.ParcelTriggerLog(ParcelId, StepName) SELECT ParcelId, 'first' FROM inserted;
END;
GO
ALTER TABLE [lab].[ParcelSearch] ENABLE TRIGGER [ParcelFirst]
GO
EXEC sp_settriggerorder @triggername=N'[lab].[ParcelFirst]', @order=N'First', @stmttype=N'INSERT'
GO
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TRIGGER [lab].[ParcelLast] ON [lab].[ParcelSearch] AFTER INSERT AS
BEGIN
	INSERT lab.ParcelTriggerLog(ParcelId, StepName) SELECT ParcelId, 'last' FROM inserted;
END;
GO
ALTER TABLE [lab].[ParcelSearch] ENABLE TRIGGER [ParcelLast]
GO
EXEC sp_settriggerorder @triggername=N'[lab].[ParcelLast]', @order=N'Last', @stmttype=N'INSERT'
GO
