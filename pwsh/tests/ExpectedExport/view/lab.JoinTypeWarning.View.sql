SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE VIEW lab.JoinTypeWarning AS
SELECT a.RefId FROM lab.JoinLeft AS a JOIN lab.JoinRight AS b
ON (a.RefId = b.RefId AND (NOT (a.Amount = b.Amount) OR a.SafeId = b.SafeId));
GO
