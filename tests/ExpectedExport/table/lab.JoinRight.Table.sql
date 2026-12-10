SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TABLE [lab].[JoinRight](
	[RefId] [bigint] NOT NULL,
	[SafeId] [int] NOT NULL,
	[Amount] [decimal](12, 3) NULL
) ON [PRIMARY]
GO
