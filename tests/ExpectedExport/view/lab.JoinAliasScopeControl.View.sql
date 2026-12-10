SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE VIEW lab.JoinAliasScopeControl AS
SELECT a.RefId FROM lab.JoinLeft AS a JOIN lab.JoinLeft AS b ON a.RefId = b.RefId
WHERE EXISTS (SELECT 1 FROM lab.JoinLeft AS a JOIN lab.JoinRight AS b ON a.SafeId = b.SafeId);
GO
