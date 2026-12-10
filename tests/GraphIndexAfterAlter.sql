CREATE TABLE [dbo].[GraphAfterAlter] ([Id] int NOT NULL) AS NODE;
GO
ALTER TABLE [dbo].[GraphAfterAlter] ADD [Label] int;
GO
CREATE UNIQUE NONCLUSTERED INDEX [IX_Graph] ON [dbo].[GraphAfterAlter] ($node_id) INCLUDE ([Label]);
GO
