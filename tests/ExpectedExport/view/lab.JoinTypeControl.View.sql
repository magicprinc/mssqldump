SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE VIEW lab.JoinTypeControl AS
SELECT a.RefId FROM lab.JoinLeft AS a JOIN lab.JoinRight AS b
ON CAST(a.RefId AS bigint) = b.RefId AND a.SafeId = b.SafeId
WHERE a.RefId = b.RefId AND EXISTS (
	SELECT 1 FROM lab.JoinLeft AS a JOIN lab.JoinRight AS b ON a.SafeId = b.SafeId
	WHERE a.RefId = b.RefId
);
GO
