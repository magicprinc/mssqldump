CREATE SECURITY POLICY [lab].[TenantPolicy] 
ADD FILTER PREDICATE [lab].[TenantPredicate]([TenantId]) ON [lab].[TenantRows]
WITH (STATE = ON, SCHEMABINDING = ON)
GO
