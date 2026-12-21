-- Creates a graph index on a column dropped and recreated before export.
-- The public integration test runs this in the graph source before export.
CREATE TABLE [dbo].[GraphAfterRecreate] ([Id] int NOT NULL, [Label] int) AS NODE;
GO
ALTER TABLE [dbo].[GraphAfterRecreate] DROP COLUMN [Label];
GO
ALTER TABLE [dbo].[GraphAfterRecreate] ADD [Label] int;
GO
CREATE UNIQUE NONCLUSTERED INDEX [IX_Graph] ON [dbo].[GraphAfterRecreate] ($node_id) INCLUDE ([Label]);
GO
