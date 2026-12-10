SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE VIEW lab.JoinQualifiedTypeWarning AS
SELECT lab.JoinLeft.RefId FROM lab.JoinLeft JOIN lab.JoinRight
ON lab.JoinLeft.RefId = lab.JoinRight.RefId;
GO
