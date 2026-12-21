SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TABLE [lab].[JoinLeft](
	[RefId] [int] NOT NULL,
	[SafeId] [int] NOT NULL,
	[Amount] [decimal](12, 2) NULL,
	[LegacyLabel] [varchar](20) COLLATE SQL_Latin1_General_CP1_CI_AS NULL
) ON [PRIMARY]
GO
