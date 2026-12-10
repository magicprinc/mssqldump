:ON ERROR EXIT
-- Schema only. Included steps: 50. Steps with warnings: 17; see Install.warnings.txt.
IF @@TRANCOUNT <> 0 THROW 51002, 'Run the memory-optimized installation outside a transaction.', 1;
SET IMPLICIT_TRANSACTIONS OFF;
IF ISNULL(USER_NAME(), N'') <> N'dbo' THROW 51001, 'Run as the owner (dbo) of the empty target database.', 1;
IF DB_ID() <= 4 OR EXISTS (SELECT 1 FROM sys.objects WHERE is_ms_shipped=0) OR EXISTS (SELECT 1 FROM sys.types WHERE is_user_defined=1) THROW 51000, 'Select an empty, non-system target database.', 1;
IF NOT EXISTS (SELECT 1 FROM sys.filegroups AS fg JOIN sys.database_files AS f ON f.data_space_id=fg.data_space_id WHERE fg.type='FX' AND f.state=0) THROW 51003, 'Prepare a MEMORY_OPTIMIZED_DATA filegroup with an online container in the target database.', 1;
SET NOCOUNT ON; SET XACT_ABORT ON;
GO
:r "schema/lab.Schema.sql"
GO
:r "default/lab.StandardScore.Default.sql"
GO
:r "partition/FixtureRange.PartitionFunction.sql"
GO
:r "partition/FixtureLayout.PartitionScheme.sql"
GO
:r "rule/lab.PositiveScore.Rule.sql"
GO
:r "xmlschema/lab.ParcelXml.XmlSchemaCollection.sql"
GO
:r "type/lab.ParcelCode.UserDefinedDataType.sql"
GO
:r "seq/lab.ParcelSequence.Sequence.sql"
GO
:r "type/lab.KeyList.UserDefinedTableType.sql"
GO
:r "synonym/lab.ParentAlias.Synonym.sql"
GO
:r "udf/lab.ParentCount.UserDefinedFunction.sql"
GO
:r "table/lab.ParcelHistory.Table.sql"
GO
:r "table/lab.ParcelTemporal.Table.sql"
GO
:r "table/lab.Parent.Table.sql"
GO
:r "view/lab.ParentNames.View.sql"
GO
:r "table/lab.JoinLeft.Table.sql"
GO
:r "table/lab.JoinRight.Table.sql"
GO
:r "view/lab.JoinTypeWarning.View.sql"
GO
:r "view/lab.JoinQualifiedTypeWarning.View.sql"
GO
:r "view/lab.JoinTypeControl.View.sql"
GO
:r "view/lab.JoinAliasScopeControl.View.sql"
GO
:r "udf/lab.TenantPredicate.UserDefinedFunction.sql"
GO
:r "view/lab.LineEndingValues.View.sql"
GO
:r "table/lab.Child.Table.sql"
GO
:r "table/lab.DdlOrderLog.Table.sql"
GO
:r "table/lab.FixturePartitioned.Table.sql"
GO
:r "table/lab.ParcelCompressed.Table.sql"
GO
:r "table/lab.ParcelDocument.Table.sql"
GO
:r "table/lab.ParcelExtras.Table.sql"
GO
:r "table/lab.ParcelLegacy.Table.sql"
GO
:r "table/lab.ParcelMemory.Table.sql"
GO
:r "table/lab.ParcelMetric.Table.sql"
GO
:r "table/lab.ParcelNode.Table.sql"
GO
:r "table/lab.ParcelPoint.Table.sql"
GO
:r "table/lab.ParcelRoute.Table.sql"
GO
:r "table/lab.ParcelSearch.Table.sql"
GO
:r "table/lab.ParcelTriggerLog.Table.sql"
GO
:r "table/lab.TenantRows.Table.sql"
GO
:r "securitypolicy/lab.TenantPolicy.SecurityPolicy.sql"
GO
:r "sp/lab.ReadParentCount.StoredProcedure.sql"
GO
:r "security/Database.sql"
GO
:r "table/lab.Child.Table.keys.sql"
GO
:r "table/lab.ParcelDocument.Table.keys.sql"
GO
:r "table/lab.Child.Table.triggers.sql"
GO
:r "table/lab.ParcelSearch.Table.triggers.sql"
GO
:r "table/lab.ParcelCompressed.Table.properties.sql"
GO
:r "table/lab.ParcelLegacy.Table.properties.sql"
GO
:r "trigger/ParcelDdlDisabled.DatabaseDdlTrigger.sql"
GO
:r "trigger/ParcelDdlLast.DatabaseDdlTrigger.sql"
GO
:r "trigger/ParcelDdlMarker.DatabaseDdlTrigger.sql"
GO
ENABLE TRIGGER ParcelDdlLast, ParcelDdlMarker ON DATABASE;
GO
