SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TRIGGER [lab].[RejectForbiddenChild] ON [lab].[Child] AFTER INSERT AS
BEGIN
	IF EXISTS (SELECT 1 FROM inserted WHERE Label = N'forbidden')
		THROW 51020, 'Forbidden fixture child', 1;
END;
GO
ALTER TABLE [lab].[Child] ENABLE TRIGGER [RejectForbiddenChild]
GO
