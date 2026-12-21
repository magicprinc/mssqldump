ALTER TABLE [lab].[Child]  WITH CHECK ADD  CONSTRAINT [FK_Child_Parent] FOREIGN KEY([ParentId])
REFERENCES [lab].[Parent] ([ParentId])
GO
ALTER TABLE [lab].[Child] CHECK CONSTRAINT [FK_Child_Parent]
GO
