"""Tests for SQL package layout, statement handling, and diagnostics."""

from __future__ import annotations

import re
from pathlib import Path
from types import SimpleNamespace
from typing import TYPE_CHECKING

import pytest

from mssqldump import common
from mssqldump.errors import MssqlDumpError
from mssqldump.install import (
    convert_to_mssql_scoped_permission,
    is_mssql_trigger_order_call,
    read_install_sql,
    scriptdom,
    write_mssql_install,
)
from mssqldump.models import DiagnosticContext, SourceObject

if TYPE_CHECKING:
    from collections.abc import Sequence


def add_test_source_object(
    objects: list[SourceObject],
    root: Path,
    relative_path: str,
    sql: str,
) -> Path:
    folder, leaf = relative_path.split("/", 1)
    key = re.sub(r"\.[^.]+\.sql$", "", leaf)
    key = re.sub(r"\.sql$", "", key)
    schema = key.split(".", 1)[0] if "." in key else ""
    objects.append(SourceObject(relative_path, folder, schema, sql, None, len(objects)))
    return root / relative_path


def write_test_install(
    objects: Sequence[SourceObject],
    root: Path,
    source_database: str = "SourceSample",
    diagnostic_context: DiagnosticContext | None = None,
    **kwargs: object,
):
    root.mkdir(parents=True, exist_ok=True)
    return write_mssql_install(
        dump_path=root,
        source_database=source_database,
        source_objects=objects,
        diagnostic_context=diagnostic_context,
        **kwargs,
    )


def _permission(grantee: str, grantor: str, state: str, action: str) -> SimpleNamespace:
    return SimpleNamespace(
        Grantee=grantee,
        Grantor=grantor,
        PermissionState=SimpleNamespace(ToString=lambda s=state: s),
        PermissionType=SimpleNamespace(ToString=lambda a=action: a),
    )


class TestRolePermissionScripting:
    def test_issues_retained_database_grants_and_denies_as_dbo(self) -> None:
        database = SimpleNamespace(
            EnumDatabasePermissions=lambda: [
                _permission("FixtureReader", "FixtureDelegator", "GrantWithGrant", "EXECUTE"),
                _permission("FixtureReader", "FixtureDelegator", "Deny", "CREATE TABLE"),
            ],
        )
        parser = scriptdom().TSql160Parser(True)
        statements = common.get_database_permission_script(
            database,
            parser,
            {"FixtureReader"},
            True,
        )
        assert "\n".join(statements) == (
            "DENY CREATE TABLE TO FixtureReader AS dbo;\n"
            "GRANT EXECUTE TO FixtureReader WITH GRANT OPTION AS dbo;"
        )

    def test_does_not_silently_replace_original_grantor_in_full(self) -> None:
        database = SimpleNamespace(
            EnumDatabasePermissions=lambda: [
                _permission("FixtureReader", "FixtureDelegator", "GrantWithGrant", "EXECUTE"),
            ],
        )
        parser = scriptdom().TSql160Parser(True)
        with pytest.raises(Exception, match="Delegated database permissions"):
            common.get_database_permission_script(database, parser, {"FixtureReader"}, False)

    def test_changes_only_grantor_of_column_exception_in_roles(self) -> None:
        parser = scriptdom().TSql160Parser(True)
        sql = (
            "REVOKE SELECT ON [dbo].[PermissionsProbe] ([Label]) FROM [FixtureReader] "
            "AS [FixtureDelegator];"
        )
        assert convert_to_mssql_scoped_permission(sql, parser, {"FixtureReader"}) == (
            "REVOKE SELECT ON [dbo].[PermissionsProbe] ([Label]) FROM [FixtureReader] AS dbo;"
        )


class TestLiveInstallPackage:
    def test_replaces_only_static_source_database_references(self, tmp_path: Path) -> None:
        objects: list[SourceObject] = []
        dump = tmp_path / "references"
        view = add_test_source_object(
            objects,
            dump,
            "view/dbo.Lookup.View.sql",
            "CREATE VIEW [dbo].[Lookup] AS\n"
            "SELECT a.[Id], 'SourceSample.dbo.Items' AS [LiteralName]\n"
            "FROM [SourceSample].[dbo].[Items] AS a\n"
            "JOIN [OtherDb].[dbo].[Items] AS b ON b.[Id] = a.[Id];\n",
        )
        procedure = add_test_source_object(
            objects,
            dump,
            "sp/dbo.DynamicLookup.StoredProcedure.sql",
            "CREATE PROCEDURE [dbo].[DynamicLookup] AS\nBEGIN\n"
            "    EXEC (N'SELECT * FROM SourceSample.dbo.Items');\nEND;\n",
        )
        add_test_source_object(
            objects,
            dump,
            "table/dbo.Items.Table.sql",
            "CREATE TABLE [dbo].[Items] ([Id] int NOT NULL);",
        )
        result = write_test_install(objects, dump, source_database="SourceSample")
        rewritten = view.read_text(encoding="utf-8")
        assert re.search(r"FROM\s+\[dbo\]\.\[Items\]", rewritten)
        assert re.search(r"\[OtherDb\]\.\[dbo\]\.\[Items\]", rewritten)
        assert "'SourceSample.dbo.Items'" in rewritten
        assert "EXEC (N'SELECT * FROM SourceSample.dbo.Items')" in procedure.read_text()
        assert result.portable_self_references is True
        assert result.warning_count == 1

    def test_uses_lf_and_preserves_multiline_literal_line_endings(self, tmp_path: Path) -> None:
        objects: list[SourceObject] = []
        dump = tmp_path / "sql-line-endings"
        sql = "CREATE VIEW [dbo].[Lookup] AS\r\nSELECT N'A\r\nB' AS [Value] FROM [Fixture].[dbo].[Items];"
        view = add_test_source_object(objects, dump, "view/dbo.Lookup.View.sql", sql)
        add_test_source_object(
            objects,
            dump,
            "table/dbo.Items.Table.sql",
            "CREATE TABLE [dbo].[Items] (Id int NOT NULL);",
        )
        result = write_test_install(objects, dump, source_database="Fixture")
        assert view.read_bytes() == (sql.replace("[Fixture].", "") + "\nGO\n").encode("utf-8")
        assert "\r" not in Path(result.install_path).read_text(encoding="utf-8", newline="")

    def test_reports_partition_filegroup_once_and_keeps_scheme_intact(self, tmp_path: Path) -> None:
        objects: list[SourceObject] = []
        dump = tmp_path / "partition-filegroups"
        add_test_source_object(
            objects,
            dump,
            "partition/FixtureRange.PartitionFunction.sql",
            "CREATE PARTITION FUNCTION FixtureRange(int) AS RANGE RIGHT FOR VALUES (10, 20);",
        )
        sql = (
            "CREATE PARTITION SCHEME FixtureLayout AS PARTITION FixtureRange TO "
            "([PRIMARY], [FixtureArchive], [FixtureArchive]);"
        )
        scheme = add_test_source_object(
            objects,
            dump,
            "partition/FixtureLayout.PartitionScheme.sql",
            sql,
        )
        result = write_test_install(objects, dump, source_database="Fixture")
        report = Path(result.warnings_report).read_text(encoding="utf-8")
        assert report.count("Required filegroup: FixtureArchive.") == 1
        assert "Required filegroup: PRIMARY." not in report
        assert scheme.read_text(encoding="utf-8") == sql

    def test_preserves_different_case_database_reference_as_external(self, tmp_path: Path) -> None:
        objects: list[SourceObject] = []
        dump = tmp_path / "case-sensitive-database-reference"
        procedure = add_test_source_object(
            objects,
            dump,
            "sp/dbo.ReadItems.StoredProcedure.sql",
            "CREATE PROCEDURE dbo.ReadItems AS\n"
            "SELECT Id FROM [Orders].dbo.Items\n"
            "UNION ALL SELECT Id FROM [orders].dbo.Items;\n",
        )
        context = DiagnosticContext(database_name_comparer=_scriptdom_ordinal())
        result = write_test_install(
            objects,
            dump,
            source_database="Orders",
            diagnostic_context=context,
        )
        definition = procedure.read_text(encoding="utf-8")
        assert "FROM dbo.Items" in definition
        assert "FROM [orders].dbo.Items" in definition
        assert "FROM [Orders].dbo.Items" not in definition
        assert "External prerequisite: orders.dbo.Items" in Path(result.warnings_report).read_text()

    def test_reports_named_filegroups_once_and_ignores_defaults(self, tmp_path: Path) -> None:
        objects: list[SourceObject] = []
        dump = tmp_path / "ordinary-filegroups"
        sql = (
            "CREATE TABLE dbo.Archived (Id int NOT NULL) ON [Archive];\n"
            "CREATE NONCLUSTERED INDEX IX_Archived ON dbo.Archived(Id) ON [IndexArchive];\n"
            "CREATE NONCLUSTERED INDEX IX_ArchivedCopy ON dbo.Archived(Id) ON [IndexArchive];\n"
            "CREATE TABLE dbo.Constrained (Id int NOT NULL,\n"
            "    CONSTRAINT PK_Constrained PRIMARY KEY NONCLUSTERED (Id) ON [ConstraintArchive]) "
            "ON [PRIMARY];\n"
            "CREATE TABLE dbo.WithLob (Id int NOT NULL, Payload nvarchar(max)) ON [PRIMARY] "
            "TEXTIMAGE_ON [LobArchive];\n"
            "CREATE TABLE dbo.Partitioned (Id int NOT NULL) ON [FixtureLayout](Id);\n"
            "CREATE TABLE dbo.DefaultPlacement (Id int NOT NULL) ON [default];\n"
        )
        file = add_test_source_object(objects, dump, "table/dbo.Archived.Table.sql", sql)
        result = write_test_install(objects, dump, source_database="Fixture")
        report = Path(result.warnings_report).read_text(encoding="utf-8")
        for group in ("Archive", "IndexArchive", "ConstraintArchive", "LobArchive"):
            assert report.count(f"Required filegroup: {group}.") == 1
        assert re.search(r"Required filegroup: (FixtureLayout|default|PRIMARY)\.", report) is None
        assert file.read_text(encoding="utf-8") == sql

    def test_reports_only_actual_legacy_collate_clauses(self, tmp_path: Path) -> None:
        objects: list[SourceObject] = []
        dump = tmp_path / "legacy-collations"
        add_test_source_object(
            objects,
            dump,
            "table/dbo.Collations.Table.sql",
            "CREATE TABLE dbo.Collations (\n"
            "    OldCase varchar(20) COLLATE Cyrillic_General_CS_AS,\n"
            "    OldSql varchar(20) COLLATE SQL_Latin1_General_CP1_CI_AS,\n"
            "    Modern varchar(20) COLLATE Cyrillic_General_100_CI_AS_SC,\n"
            "    Inherited varchar(20) COLLATE DATABASE_DEFAULT\n"
            ");\n-- COLLATE SQL_Latin1_General_CP437_CI_AS\nGO\n",
        )
        add_test_source_object(
            objects,
            dump,
            "view/dbo.CollationExpression.View.sql",
            "CREATE VIEW dbo.CollationExpression AS\n"
            "SELECT OldCase COLLATE Cyrillic_General_CI_AS AS DisplayName,\n"
            "       N'COLLATE SQL_Latin1_General_CP437_CI_AS' AS SqlText\n"
            "FROM dbo.Collations;\nGO\n",
        )
        result = write_test_install(objects, dump, source_database="Fixture")
        legacy = [
            item
            for _, issues in result.warnings
            for item in issues
            if item.startswith("Legacy collation:")
        ]
        assert len(legacy) == 3
        joined = " ".join(legacy)
        assert "Cyrillic_General_100_CS_AS_SC" in joined
        assert "Cyrillic_General_100_CI_AS_SC" in joined
        assert "Latin1_General_100_CI_AS_SC" in joined
        assert "CP437" not in joined
        assert "DATABASE_DEFAULT" not in joined
        assert Path(result.install_path).exists()

    def test_orders_foreign_keys_after_tables_and_fulltext_outside_transaction(
        self, tmp_path: Path
    ) -> None:
        objects: list[SourceObject] = []
        dump = tmp_path / "ordering"
        add_test_source_object(
            objects,
            dump,
            "table/dbo.Child.sql",
            "CREATE TABLE [dbo].[Child] ([Id] int NOT NULL, [LinkId] int NULL, "
            "CONSTRAINT [PK_Child] PRIMARY KEY ([Id]));\nGO\n"
            "ALTER TABLE [dbo].[Child] ADD CONSTRAINT [FK_Child_Link] FOREIGN KEY ([LinkId]) "
            "REFERENCES [dbo].[Link] ([Id]);\n",
        )
        add_test_source_object(
            objects,
            dump,
            "table/dbo.Parent.sql",
            "CREATE TABLE [dbo].[Parent] ([Id] int NOT NULL, CONSTRAINT [PK_Parent] "
            "PRIMARY KEY ([Id]));",
        )
        add_test_source_object(
            objects,
            dump,
            "table/dbo.Link.sql",
            "CREATE TABLE [dbo].[Link] ([Id] int NOT NULL, [ChildId] int NULL);\nGO\n"
            "ALTER TABLE [dbo].[Link] ADD CONSTRAINT [FK_Link_Child] FOREIGN KEY ([ChildId]) "
            "REFERENCES [dbo].[Child] ([Id]);\n",
        )
        add_test_source_object(
            objects,
            dump,
            "fulltext/Catalog.sql",
            "CREATE FULLTEXT CATALOG [Catalog];",
        )
        add_test_source_object(
            objects,
            dump,
            "fulltext/ChildIndex.sql",
            "CREATE FULLTEXT INDEX ON [dbo].[Child] ([Id] LANGUAGE 1033) KEY INDEX [PK_Child] "
            "ON [Catalog];",
        )
        result = write_test_install(objects, dump, source_database="SourceSample")
        order = result.ordered
        child = next(item for item in order if item.endswith("dbo.Child.sql#main"))
        link = next(item for item in order if item.endswith("dbo.Link.sql#main"))
        child_key = next(item for item in order if item.endswith("dbo.Child.sql#defer"))
        link_key = next(item for item in order if item.endswith("dbo.Link.sql#defer"))
        assert order.index(link_key) > order.index(child)
        assert order.index(child_key) > order.index(link)
        install = Path(result.install_path).read_text(encoding="utf-8")
        assert ':r "table/dbo.Child.sql.defer"' in install
        assert ':r "table/dbo.Link.sql.defer"' in install
        assert ".keys.sql" not in install
        assert re.search(r"(?:BEGIN|COMMIT) TRANSACTION;", install) is None
        assert install.index("fulltext/ChildIndex.fulltext.sql") > install.index(
            "fulltext/Catalog.sql",
        )

    def test_reports_parser_errors_and_includes_original_sql(self, tmp_path: Path) -> None:
        objects: list[SourceObject] = []
        dump = tmp_path / "invalid-definition"
        invalid = "CREATE VIEW [dbo].[Broken] AS SELECT FROM;"
        file = add_test_source_object(objects, dump, "view/dbo.Broken.View.sql", invalid)
        plan = write_test_install(objects, dump, source_database="SourceSample")
        assert plan.warning_count > 0
        assert any("ScriptDom error" in issue for _, issues in plan.warnings for issue in issues)
        assert file.read_text(encoding="utf-8") == invalid
        assert "view/dbo.Broken.View.sql" in Path(plan.install_path).read_text(encoding="utf-8")

    def test_rejects_unparseable_table_sql_before_publishing(self, tmp_path: Path) -> None:
        objects: list[SourceObject] = []
        dump = tmp_path / "invalid-table"
        add_test_source_object(
            objects, dump, "table/dbo.Broken.Table.sql", "CREATE TABLE [dbo].[Broken] ([Id] int;"
        )
        with pytest.raises(MssqlDumpError, match="table SQL must be parseable"):
            write_test_install(objects, dump, source_database="SourceSample")
        assert not (dump / "Install.sql").exists()

    def test_keeps_companion_sql_beside_object_in_dependency_order(self, tmp_path: Path) -> None:
        objects: list[SourceObject] = []
        dump = tmp_path / "adjacent-companions"
        add_test_source_object(
            objects,
            dump,
            "table/dbo.Parent.Table.sql",
            "CREATE TABLE dbo.Parent (Id int PRIMARY KEY);",
        )
        add_test_source_object(
            objects,
            dump,
            "table/dbo.Child.Table.sql",
            "CREATE TABLE dbo.Child (ParentId int);\nGO\n"
            "ALTER TABLE dbo.Child ADD CONSTRAINT FK_Child FOREIGN KEY (ParentId) "
            "REFERENCES dbo.Parent (Id);\nGO\n",
        )
        add_test_source_object(
            objects,
            dump,
            "view/dbo.Lookup.View.sql",
            "CREATE VIEW dbo.Lookup AS SELECT ParentId FROM dbo.Child;\nGO\n"
            "EXEC sys.sp_addextendedproperty @name=N'Description', @value=N'Lookup view';\nGO\n",
        )
        add_test_source_object(
            objects,
            dump,
            "sp/dbo.ReadLookup.StoredProcedure.sql",
            "CREATE PROCEDURE dbo.ReadLookup AS SELECT ParentId FROM dbo.Lookup;\nGO\n"
            "GRANT EXECUTE ON dbo.ReadLookup TO public;\nGO\n",
        )
        result = write_test_install(objects, dump, source_database="Fixture")
        includes = [
            line
            for line in Path(result.install_path).read_text(encoding="utf-8").splitlines()
            if line.startswith(":r ")
        ]
        expected = [
            ':r "table/dbo.Parent.Table.sql"',
            ':r "table/dbo.Child.Table.sql"',
            ':r "view/dbo.Lookup.View.sql"',
            ':r "sp/dbo.ReadLookup.StoredProcedure.sql"',
            ':r "table/dbo.Child.Table.sql.defer"',
            ':r "view/dbo.Lookup.View.properties.sql"',
            ':r "sp/dbo.ReadLookup.StoredProcedure.security.sql"',
        ]
        assert includes == expected
        assert "FOREIGN KEY" in (dump / "table/dbo.Child.Table.sql.defer").read_text(
            encoding="utf-8"
        )
        assert "sp_addextendedproperty" in (dump / "view/dbo.Lookup.View.properties.sql").read_text(
            encoding="utf-8"
        )
        assert "GRANT EXECUTE" in (
            dump / "sp/dbo.ReadLookup.StoredProcedure.security.sql"
        ).read_text(encoding="utf-8")

    def test_never_overwrites_existing_output_or_publishes_manifest_on_failure(
        self,
        tmp_path: Path,
    ) -> None:
        objects: list[SourceObject] = []
        dump = tmp_path / "publish-conflict"
        target = add_test_source_object(
            objects,
            dump,
            "table/dbo.Items.Table.sql",
            "CREATE TABLE dbo.Items (Id int);",
        )
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text("existing content", encoding="utf-8")
        with pytest.raises(FileExistsError):
            write_test_install(objects, dump, source_database="Fixture")
        assert target.read_text(encoding="utf-8") == "existing content"
        assert not (dump / "Install.sql").exists()

    def test_warns_about_case_distinct_table_types(self, tmp_path: Path) -> None:
        objects: list[SourceObject] = []
        dump = tmp_path / "case-distinct-types"
        add_test_source_object(
            objects,
            dump,
            "type/dbo.ItemList.UserDefinedTableType.sql",
            "CREATE TYPE dbo.ItemList AS TABLE (Id int);",
        )
        add_test_source_object(
            objects,
            dump,
            "type/dbo.ITEMLIST.UserDefinedTableType~2.sql",
            "CREATE TYPE dbo.ITEMLIST AS TABLE (Id bigint);",
        )
        result = write_test_install(objects, dump, source_database="Fixture")
        lines = [
            issue
            for _, issues in result.warnings
            for issue in issues
            if "may collide under a case-insensitive target collation" in issue
        ]
        assert len(lines) == 1
        assert "[dbo].[ItemList]" in lines[0]
        assert "[dbo].[ITEMLIST]" in lines[0]

    def test_uses_parent_schema_for_unqualified_dml_trigger_names(self, tmp_path: Path) -> None:
        objects: list[SourceObject] = []
        dump = tmp_path / "case-distinct-triggers"
        add_test_source_object(objects, dump, "schema/lab.Schema.sql", "CREATE SCHEMA lab;")
        add_test_source_object(
            objects, dump, "table/lab.Item.Table.sql", "CREATE TABLE lab.Item (Id int);"
        )
        add_test_source_object(
            objects,
            dump,
            "trigger/lab.TriggerCase.Trigger.sql",
            "CREATE TRIGGER TriggerCase ON lab.Item AFTER INSERT AS RETURN;",
        )
        add_test_source_object(
            objects,
            dump,
            "trigger/lab.triggercase.Trigger~2.sql",
            "CREATE TRIGGER lab.triggercase ON lab.Item AFTER UPDATE AS RETURN;",
        )
        plan = write_test_install(objects, dump, source_database="Fixture")
        warning = [
            issue
            for _, issues in plan.warnings
            for issue in issues
            if "may collide under a case-insensitive target collation" in issue
        ]
        assert len(warning) == 1
        assert "[lab].[TriggerCase]" in warning[0]
        assert "[lab].[triggercase]" in warning[0]

    def test_preserves_insert_exec_with_recompile(self, tmp_path: Path) -> None:
        objects: list[SourceObject] = []
        dump = tmp_path / "insert-exec-recompile"
        consumer = add_test_source_object(
            objects,
            dump,
            "sp/dbo.AConsumer.StoredProcedure.sql",
            "CREATE PROCEDURE [dbo].[AConsumer] AS\nBEGIN\n"
            "    DECLARE @captured TABLE (Id int);\n"
            "    INSERT INTO @captured EXEC [SourceSample].[dbo].[ZProducer] WITH /*hint*/ RECOMPILE;\n"
            "END;\nGO\n",
        )
        add_test_source_object(
            objects,
            dump,
            "sp/dbo.ZProducer.StoredProcedure.sql",
            "CREATE PROCEDURE [dbo].[ZProducer] AS SELECT 1 AS Id;\nGO\n",
        )
        result = write_test_install(objects, dump, source_database="SourceSample")
        expected = (
            "CREATE PROCEDURE [dbo].[AConsumer] AS\nBEGIN\n"
            "    DECLARE @captured TABLE (Id int);\n"
            "    INSERT INTO @captured EXEC [dbo].[ZProducer] WITH /*hint*/ RECOMPILE;\n"
            "END;\nGO\n"
        )
        assert consumer.read_text(encoding="utf-8").rstrip() == expected.rstrip()
        assert result.warning_count == 0

    def test_accepts_lock_escalation_and_ole_error_procedure(self, tmp_path: Path) -> None:
        objects: list[SourceObject] = []
        dump = tmp_path / "common-schema-operations"
        add_test_source_object(
            objects,
            dump,
            "table/dbo.Items.Table.sql",
            "CREATE TABLE dbo.Items (Id int NOT NULL);\nGO\n"
            "ALTER TABLE dbo.Items SET (LOCK_ESCALATION = TABLE);\nGO\n",
        )
        add_test_source_object(
            objects,
            dump,
            "sp/dbo.UseOle.StoredProcedure.sql",
            "CREATE PROCEDURE dbo.UseOle AS\nBEGIN\n    EXEC dbo.sp_OAGetErrorInfo 1;\nEND;\nGO\n",
        )
        plan = write_test_install(objects, dump, source_database="Fixture")
        assert plan.warning_count == 0

    def test_creates_table_trigger_before_enabling_in_later_batch(self, tmp_path: Path) -> None:
        objects: list[SourceObject] = []
        dump = tmp_path / "enable-trigger-order"
        table_path = "table/dbo.Items.Table.sql"
        trigger_path = "table/dbo.Items.Table.sql.defer"
        add_test_source_object(
            objects,
            dump,
            table_path,
            "CREATE TABLE dbo.Items (Id int NOT NULL);\nGO\n"
            "CREATE TRIGGER dbo.TrItems ON dbo.Items AFTER INSERT AS SELECT 1;\nGO\n"
            "ENABLE TRIGGER dbo.TrItems ON dbo.Items;\nGO\n",
        )
        result = write_test_install(objects, dump, source_database="Fixture")
        main = (dump / table_path).read_text(encoding="utf-8")
        late = (dump / trigger_path).read_text(encoding="utf-8")
        assert "ENABLE TRIGGER" not in main
        assert late.index("ENABLE TRIGGER") > late.index("CREATE TRIGGER") > -1
        assert result.warning_count == 0
        write_test_install(
            objects, dump.parent / "enable-trigger-order-again", source_database="Fixture"
        )
        assert (dump.parent / "enable-trigger-order-again" / trigger_path).read_text(
            encoding="utf-8"
        ) == late

    def test_keeps_trigger_creation_and_toggles_in_order_in_mixed_batch(
        self, tmp_path: Path
    ) -> None:
        objects: list[SourceObject] = []
        dump = tmp_path / "mixed-trigger-order"
        add_test_source_object(
            objects,
            dump,
            "table/dbo.Items.Table.sql",
            "CREATE TABLE dbo.Items (Id int NOT NULL);\nGO\n"
            "CREATE TRIGGER dbo.TrItems ON dbo.Items AFTER INSERT AS SELECT 1;\nGO\n"
            "DISABLE TRIGGER dbo.TrItems ON dbo.Items;\nGO\n"
            "DISABLE TRIGGER dbo.TrItems ON dbo.Items;\n"
            "ENABLE TRIGGER dbo.TrItems ON dbo.Items;\n"
            "ALTER TABLE dbo.Items SET (LOCK_ESCALATION = TABLE);\nGO\n"
            "CREATE TRIGGER dbo.TrReport ON dbo.Items AFTER INSERT AS SELECT Id FROM dbo.ItemReport;\nGO\n",
        )
        add_test_source_object(
            objects,
            dump,
            "view/dbo.ItemReport.View.sql",
            "CREATE VIEW dbo.ItemReport AS SELECT Id FROM dbo.Items;",
        )
        with pytest.raises(MssqlDumpError, match="Mixed table batch"):
            write_test_install(objects, dump, source_database="Fixture")
        assert not (dump / "Install.sql").exists()
        assert not (dump / "table/dbo.Items.Table.sql").exists()

    @pytest.mark.parametrize(
        ("from_clause", "expected"),
        [
            (
                "SourceSample.dbo.JoinLeft AS a JOIN SourceSample.dbo.JoinRight AS b ON a.Id = b.Id",
                1,
            ),
            (
                "SourceSample.dbo.JoinLeft JOIN SourceSample.dbo.JoinRight "
                "ON SourceSample.dbo.JoinLeft.Id = SourceSample.dbo.JoinRight.Id",
                1,
            ),
            (
                "OtherDb.dbo.JoinLeft AS a JOIN SourceSample.dbo.JoinRight AS b ON a.Id = b.Id",
                0,
            ),
        ],
    )
    def test_handles_join_type_diagnostics(
        self,
        tmp_path: Path,
        from_clause: str,
        expected: int,
    ) -> None:
        objects: list[SourceObject] = []
        dump = tmp_path / "qualified-joins"
        add_test_source_object(
            objects,
            dump,
            "table/dbo.JoinLeft.Table.sql",
            "CREATE TABLE dbo.JoinLeft (Id int NOT NULL);",
        )
        add_test_source_object(
            objects,
            dump,
            "table/dbo.JoinRight.Table.sql",
            "CREATE TABLE dbo.JoinRight (Id bigint NOT NULL);",
        )
        add_test_source_object(
            objects,
            dump,
            "sp/dbo.JoinProbe.StoredProcedure.sql",
            f"CREATE PROCEDURE dbo.JoinProbe AS SELECT 1 FROM {from_clause};",
        )
        context = DiagnosticContext(
            column_types={"[dbo].[JoinLeft].[Id]": "int", "[dbo].[JoinRight].[Id]": "bigint"},
        )
        plan = write_test_install(
            objects, dump, source_database="SourceSample", diagnostic_context=context
        )
        warnings = [
            issue
            for _, issues in plan.warnings
            for issue in issues
            if issue.startswith("JOIN type mismatch:")
        ]
        assert len(warnings) == expected
        if expected:
            assert re.search(r"\(int\) = .+ \(bigint\)", warnings[0])

    def test_compares_schema_qualified_join_tables_with_same_base_name(
        self, tmp_path: Path
    ) -> None:
        objects: list[SourceObject] = []
        dump = tmp_path / "same-name-join"
        add_test_source_object(
            objects, dump, "table/a.Item.Table.sql", "CREATE TABLE a.Item (Id int NOT NULL);"
        )
        add_test_source_object(
            objects,
            dump,
            "table/b.Item.Table.sql",
            "CREATE TABLE b.Item (Id bigint NOT NULL);",
        )
        add_test_source_object(
            objects,
            dump,
            "view/dbo.ItemJoin.View.sql",
            "CREATE VIEW dbo.ItemJoin AS SELECT a.Item.Id FROM a.Item JOIN b.Item "
            "ON a.Item.Id=b.Item.Id;",
        )
        context = DiagnosticContext(
            column_types={"[a].[Item].[Id]": "int", "[b].[Item].[Id]": "bigint"},
        )
        plan = write_test_install(
            objects, dump, source_database="Fixture", diagnostic_context=context
        )
        warnings = [
            issue
            for _, issues in plan.warnings
            for issue in issues
            if issue.startswith("JOIN type mismatch:")
        ]
        assert len(warnings) == 1
        assert re.search(r"a\.Item\.Id \(int\) = b\.Item\.Id \(bigint\)", warnings[0])

    def test_keeps_smo_trigger_order_after_creation_once(self, tmp_path: Path) -> None:
        objects: list[SourceObject] = []
        dump = tmp_path / "smo-trigger-order"
        rel = "table/dbo.Items.Table.sql"
        add_test_source_object(
            objects,
            dump,
            rel,
            "CREATE TABLE dbo.Items (Id int NOT NULL);\nGO\n"
            "CREATE TRIGGER dbo.TrFirst ON dbo.Items AFTER INSERT AS SELECT 1;\nGO\n"
            "EXEC sp_settriggerorder @triggername=N'[dbo].[TrFirst]', @order=N'First', "
            "@stmttype=N'INSERT';\nGO\n"
            "CREATE TRIGGER dbo.TrLast ON dbo.Items AFTER INSERT AS SELECT 1;\nGO\n"
            "EXEC sys.sp_settriggerorder @triggername=N'[dbo].[TrLast]', @order=N'Last', "
            "@stmttype=N'INSERT';\nGO\n",
        )
        result = write_test_install(objects, dump, source_database="Fixture")
        trigger_sql = (dump / "table/dbo.Items.Table.sql.defer").read_text(encoding="utf-8")
        assert re.search(
            r"(?is)CREATE TRIGGER dbo\.TrFirst\b.*sp_settriggerorder @triggername=N'\[dbo\]\.\[TrFirst\]'",
            trigger_sql,
        )
        assert re.search(
            r"(?is)CREATE TRIGGER dbo\.TrLast\b.*sp_settriggerorder @triggername=N'\[dbo\]\.\[TrLast\]'",
            trigger_sql,
        )
        assert len(re.findall(r"\bsp_settriggerorder\b", trigger_sql)) == 2
        assert result.warning_count == 0
        write_test_install(
            objects, dump.parent / "smo-trigger-order-again", source_database="Fixture"
        )
        assert (dump.parent / "smo-trigger-order-again/table/dbo.Items.Table.sql.defer").read_text(
            encoding="utf-8"
        ) == trigger_sql

    def test_runs_legacy_smo_bindings_after_table_rule_and_default(self, tmp_path: Path) -> None:
        objects: list[SourceObject] = []
        dump = tmp_path / "smo-legacy-bindings"
        table = "table/dbo.Items.Table.sql"
        rule = "rule/dbo.Positive.Rule.sql"
        default = "default/dbo.One.Default.sql"
        add_test_source_object(objects, dump, rule, "CREATE RULE dbo.Positive AS @value > 0;")
        add_test_source_object(objects, dump, default, "CREATE DEFAULT dbo.One AS 1;")
        add_test_source_object(
            objects,
            dump,
            table,
            "CREATE TABLE dbo.Items (Id int, Quantity int);\nGO\n"
            "EXEC sys.sp_bindefault @defname=N'[dbo].[One]', @objname=N'[dbo].[Items].[Quantity]', "
            "@futureonly='futureonly';\nGO\n"
            "EXEC sys.sp_bindrule @rulename=N'[dbo].[Positive]', "
            "@objname=N'[dbo].[Items].[Quantity]', @futureonly='futureonly';\nGO\n",
        )
        result = write_test_install(objects, dump, source_database="Fixture")
        manifest = Path(result.install_path).read_text(encoding="utf-8").splitlines()
        bindings = "table/dbo.Items.Table.sql.defer"
        binding_position = manifest.index(f':r "{bindings}"')
        for declaration in (table, rule, default):
            assert manifest.index(f':r "{declaration}"') < binding_position
        sql = (dump / bindings).read_text(encoding="utf-8")
        assert len(re.findall(r"\bsp_bindefault\b", sql)) == 1
        assert len(re.findall(r"\bsp_bindrule\b", sql)) == 1
        assert result.warning_count == 0

    def test_inlines_one_graph_identity_index_and_preserves_rest(self, tmp_path: Path) -> None:
        objects: list[SourceObject] = []
        dump = tmp_path / "graph-index-order"
        node = add_test_source_object(
            objects,
            dump,
            "table/dbo.Nodes.Table.sql",
            "CREATE TABLE [dbo].[Nodes] ([Id] int NOT NULL) AS NODE ON [PRIMARY];\nGO\n"
            "CREATE UNIQUE NONCLUSTERED INDEX [GraphIdentity] ON [dbo].[Nodes] ($node_id)\n"
            "WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, SORT_IN_TEMPDB = OFF, "
            "IGNORE_DUP_KEY = OFF, DROP_EXISTING = OFF, ONLINE = OFF, ALLOW_ROW_LOCKS = ON, "
            "ALLOW_PAGE_LOCKS = ON, OPTIMIZE_FOR_SEQUENTIAL_KEY = OFF) ON [PRIMARY];\n"
            "CREATE UNIQUE NONCLUSTERED INDEX [ExtraIdentity] ON [dbo].[Nodes] ($node_id);\nGO\n"
            "CREATE INDEX [ById] ON [dbo].[Nodes] ([Id]);\nGO\n",
        )
        edge = add_test_source_object(
            objects,
            dump,
            "table/dbo.Edges.Table.sql",
            "CREATE TABLE [dbo].[Edges] ([Id] int, INDEX [GraphIdentity] UNIQUE "
            "NONCLUSTERED ($edge_id)) AS EDGE;\nGO\n"
            "CREATE UNIQUE NONCLUSTERED INDEX [ExtraIdentity] ON [dbo].[Edges] ($edge_id);\nGO\n",
        )
        write_test_install(objects, dump, source_database="Fixture")
        node_sql = node.read_text(encoding="utf-8")
        edge_sql = edge.read_text(encoding="utf-8")
        assert re.search(
            r"(?is)INDEX \[GraphIdentity\] UNIQUE NONCLUSTERED\s*\([$]node_id\).*AS NODE", node_sql
        )
        assert node_sql.count("[GraphIdentity]") == 1
        assert len(re.findall(r"CREATE UNIQUE NONCLUSTERED INDEX \[ExtraIdentity\]", node_sql)) == 1
        assert "CREATE INDEX [ById]" in node_sql
        assert "INDEX [GraphIdentity] UNIQUE NONCLUSTERED" in edge_sql
        assert edge_sql.count("[GraphIdentity]") == 1
        assert "CREATE UNIQUE NONCLUSTERED INDEX [ExtraIdentity]" in edge_sql

    def test_retains_graph_index_clustering_and_included_columns(self, tmp_path: Path) -> None:
        objects: list[SourceObject] = []
        dump = tmp_path / "graph-index-options"
        node = add_test_source_object(
            objects,
            dump,
            "table/dbo.WithIncludes.Table.sql",
            "CREATE TABLE dbo.WithIncludes (Id int NOT NULL, Label int) AS NODE;\nGO\n"
            "CREATE UNIQUE NONCLUSTERED INDEX [IX_Graph] ON dbo.WithIncludes ($node_id) "
            "INCLUDE ([Label]);\nGO\n",
        )
        edge = add_test_source_object(
            objects,
            dump,
            "table/dbo.WithClustered.Table.sql",
            "CREATE TABLE dbo.WithClustered (Id int NOT NULL) AS EDGE;\nGO\n"
            "CREATE UNIQUE CLUSTERED INDEX [IX_Graph] ON dbo.WithClustered ($edge_id);\nGO\n",
        )
        write_test_install(objects, dump, source_database="Fixture")
        node_sql = node.read_text(encoding="utf-8")
        edge_sql = edge.read_text(encoding="utf-8")
        assert re.search(
            r"(?is)INDEX \[IX_Graph\] UNIQUE NONCLUSTERED\s*\([$]node_id\)\s*INCLUDE \(\[Label\]\).*AS NODE",
            node_sql,
        )
        assert re.search(
            r"(?is)INDEX \[IX_Graph\] UNIQUE CLUSTERED\s*\([$]edge_id\).*AS EDGE",
            edge_sql,
        )
        assert node_sql.count("[IX_Graph]") == 1
        assert edge_sql.count("[IX_Graph]") == 1

    @pytest.mark.parametrize(
        "sql",
        [
            "EXEC dbo.Unexpected;",
            "EXEC OtherDb.sys.sp_bindrule @rulename=N'dbo.Positive', @objname=N'dbo.Items.Quantity';",
            "EXEC sys.sp_settriggerorder @triggername=N'T', @order=N'First', @stmttype=N'LOGON', "
            "@namespace=N'SERVER';",
            "IF 1=1 EXEC sys.sp_settriggerorder @triggername=N'dbo.T', @order=N'First', @stmttype=N'INSERT';",
            "EXEC sys.sp_bindrule @rulename=N'dbo.Positive', @objname=@target;",
            "EXEC sys.sp_settriggerorder @triggername=N'dbo.T', @order=N'First', @stmttype=N'INSERT', "
            "@bogus=N'Y';",
            "EXEC @status = sys.sp_settriggerorder @triggername=N'dbo.T', @order=N'First', "
            "@stmttype=N'INSERT';",
            "EXEC sys.sp_settriggerorder @triggername=N'dbo.T', @order=N'First', @stmttype=N'INSERT' "
            "WITH RECOMPILE;",
            "EXEC TestLink.OtherDb.sys.sp_bindrule @rulename=N'dbo.Positive', @objname=N'dbo.Items.Quantity';",
            "EXEC (N'SELECT 1;') AT TestLink;",
        ],
    )
    def test_does_not_move_other_executes_to_trigger_phase(self, sql: str) -> None:
        parser = scriptdom().TSql160Parser(True)
        ast, errors = read_install_sql(sql, parser)
        assert not errors
        assert not is_mssql_trigger_order_call(next(iter(ast.Batches)).Statements[0], parser)


def _scriptdom_ordinal():
    from System import StringComparer

    return StringComparer.Ordinal


class TestTableDeferLayout:
    def test_table_comments_and_checks_stay_in_main_file(self, tmp_path: Path) -> None:
        objects: list[SourceObject] = []
        dump = tmp_path / "table-main"
        table = add_test_source_object(
            objects,
            dump,
            "table/dbo.Items.Table.sql",
            "CREATE TABLE dbo.Items (Id int NOT NULL);\nGO\n"
            "ALTER TABLE dbo.Items WITH CHECK ADD CONSTRAINT CK_Items CHECK (Id > 0);\nGO\n"
            "ALTER TABLE dbo.Items CHECK CONSTRAINT CK_Items;\nGO\n"
            "EXEC sys.sp_addextendedproperty @name=N'MS_Description', @value=N'Items', "
            "@level0type=N'SCHEMA', @level0name=N'dbo', @level1type=N'TABLE', @level1name=N'Items';\nGO\n"
            "EXEC sys.sp_addextendedproperty @name=N'MS_Description', @value=N'Id', "
            "@level0type=N'SCHEMA', @level0name=N'dbo', @level1type=N'TABLE', @level1name=N'Items', "
            "@level2type=N'COLUMN', @level2name=N'Id';\nGO\n",
        )
        result = write_test_install(objects, dump, source_database="Fixture")
        sql = table.read_text(encoding="utf-8")
        assert "CHECK CONSTRAINT CK_Items" in sql
        assert "sp_addextendedproperty" in sql
        assert not (dump / "table/dbo.Items.Table.keys.sql").exists()
        assert not (dump / "table/dbo.Items.Table.properties.sql").exists()
        assert not (dump / "table/dbo.Items.Table.sql.defer").exists()
        install = Path(result.install_path).read_text(encoding="utf-8")
        assert ':r "table/dbo.Items.Table.sql"' in install
        assert ".keys.sql" not in install and ".properties.sql" not in install

    def test_table_defer_name_and_property_on_deferred_child(self, tmp_path: Path) -> None:
        objects: list[SourceObject] = []
        dump = tmp_path / "table-defer"
        add_test_source_object(
            objects,
            dump,
            "table/dbo.Parent.Table.sql",
            "CREATE TABLE dbo.Parent (Id int NOT NULL);",
        )
        add_test_source_object(
            objects,
            dump,
            "table/dbo.Child.Table.sql",
            "CREATE TABLE dbo.Child (Id int NOT NULL, ParentId int NULL);\nGO\n"
            "ALTER TABLE dbo.Child WITH CHECK ADD CONSTRAINT FK_Child_Parent FOREIGN KEY "
            "(ParentId) REFERENCES dbo.Parent (Id);\nGO\n"
            "ALTER TABLE dbo.Child CHECK CONSTRAINT FK_Child_Parent;\nGO\n"
            "EXEC sys.sp_addextendedproperty @name=N'MS_Description', @value=N'FK', "
            "@level0type=N'SCHEMA', @level0name=N'dbo', @level1type=N'TABLE', @level1name=N'Child', "
            "@level2type=N'CONSTRAINT', @level2name=N'FK_Child_Parent';\nGO\n",
        )
        result = write_test_install(objects, dump, source_database="Fixture")
        main = (dump / "table/dbo.Child.Table.sql").read_text(encoding="utf-8")
        defer = (dump / "table/dbo.Child.Table.sql.defer").read_text(encoding="utf-8")
        assert "FOREIGN KEY" not in main
        assert "sp_addextendedproperty" not in main
        assert defer.index("FOREIGN KEY") < defer.index("sp_addextendedproperty")
        assert "CHECK CONSTRAINT FK_Child_Parent" in defer
        assert result.ordered.index("table/dbo.Child.Table.sql#main") < result.ordered.index(
            "table/dbo.Child.Table.sql#defer",
        )
        install = Path(result.install_path).read_text(encoding="utf-8")
        assert ':r "table/dbo.Child.Table.sql.defer"' in install
        assert ".keys.sql" not in install

    def test_all_constraint_considers_only_eligible_check_and_fk(self, tmp_path: Path) -> None:
        objects: list[SourceObject] = []
        dump = tmp_path / "all-fk"
        add_test_source_object(
            objects,
            dump,
            "table/dbo.Parent.Table.sql",
            "CREATE TABLE dbo.Parent (Id int NOT NULL);",
        )
        add_test_source_object(
            objects,
            dump,
            "table/dbo.Child.Table.sql",
            "CREATE TABLE dbo.Child (Id int NOT NULL CONSTRAINT PK_Child PRIMARY KEY, ParentId int NULL);\nGO\n"
            "ALTER TABLE dbo.Child WITH CHECK ADD CONSTRAINT FK_Child_Parent FOREIGN KEY "
            "(ParentId) REFERENCES dbo.Parent (Id);\nGO\n"
            "ALTER TABLE dbo.Child NOCHECK CONSTRAINT ALL;\nGO\n",
        )
        write_test_install(objects, dump, source_database="Fixture")
        defer = (dump / "table/dbo.Child.Table.sql.defer").read_text(encoding="utf-8")
        assert "NOCHECK CONSTRAINT ALL" in defer
        assert "NOCHECK CONSTRAINT ALL" not in (dump / "table/dbo.Child.Table.sql").read_text(
            encoding="utf-8"
        )

    def test_all_constraint_spanning_check_and_fk_fails_closed(self, tmp_path: Path) -> None:
        objects: list[SourceObject] = []
        dump = tmp_path / "all-mixed"
        add_test_source_object(
            objects,
            dump,
            "table/dbo.Parent.Table.sql",
            "CREATE TABLE dbo.Parent (Id int NOT NULL);",
        )
        add_test_source_object(
            objects,
            dump,
            "table/dbo.Child.Table.sql",
            "CREATE TABLE dbo.Child (Id int NOT NULL CONSTRAINT PK_Child PRIMARY KEY, ParentId int NULL);\nGO\n"
            "ALTER TABLE dbo.Child WITH CHECK ADD CONSTRAINT CK_Child CHECK (Id > 0);\nGO\n"
            "ALTER TABLE dbo.Child WITH CHECK ADD CONSTRAINT FK_Child_Parent FOREIGN KEY "
            "(ParentId) REFERENCES dbo.Parent (Id);\nGO\n"
            "ALTER TABLE dbo.Child CHECK CONSTRAINT ALL;\nGO\n",
        )
        with pytest.raises(MssqlDumpError, match="span both main and deferred"):
            write_test_install(objects, dump, source_database="Fixture")
        assert not (dump / "Install.sql").exists()

    def test_mixed_table_batches_fail_closed(self, tmp_path: Path) -> None:
        cases = [
            (
                "check-fk",
                "CREATE TABLE dbo.Parent (Id int NOT NULL);",
                "CREATE TABLE dbo.Child (Id int NOT NULL, ParentId int NULL);\nGO\n"
                "ALTER TABLE dbo.Child WITH CHECK ADD CONSTRAINT CK_Child CHECK (Id > 0);\n"
                "ALTER TABLE dbo.Child WITH CHECK ADD CONSTRAINT FK_Child_Parent FOREIGN KEY "
                "(ParentId) REFERENCES dbo.Parent (Id);\nGO\n",
            ),
            (
                "comment-fk",
                "CREATE TABLE dbo.Parent (Id int NOT NULL);",
                "CREATE TABLE dbo.Child (Id int NOT NULL, ParentId int NULL);\nGO\n"
                "ALTER TABLE dbo.Child WITH CHECK ADD CONSTRAINT FK_Child_Parent FOREIGN KEY "
                "(ParentId) REFERENCES dbo.Parent (Id);\n"
                "EXEC sys.sp_addextendedproperty @name=N'MS_Description', @value=N'Child', "
                "@level0type=N'SCHEMA', @level0name=N'dbo', @level1type=N'TABLE', @level1name=N'Child';\nGO\n",
            ),
            (
                "column-fk",
                "CREATE TABLE dbo.Parent (Id int NOT NULL);",
                "CREATE TABLE dbo.Child (Id int NOT NULL);\nGO\n"
                "ALTER TABLE dbo.Child ADD ParentId int NULL;\n"
                "ALTER TABLE dbo.Child WITH CHECK ADD CONSTRAINT FK_Child_Parent FOREIGN KEY "
                "(ParentId) REFERENCES dbo.Parent (Id);\nGO\n",
            ),
            (
                "security-local",
                "",
                "CREATE TABLE dbo.Child (Id int NOT NULL);\nGO\n"
                "GRANT SELECT ON dbo.Child TO public;\n"
                "ALTER TABLE dbo.Child SET (LOCK_ESCALATION = TABLE);\nGO\n",
            ),
        ]
        for name, parent_sql, child_sql in cases:
            objects: list[SourceObject] = []
            dump = tmp_path / name
            if parent_sql:
                add_test_source_object(objects, dump, "table/dbo.Parent.Table.sql", parent_sql)
            add_test_source_object(objects, dump, "table/dbo.Child.Table.sql", child_sql)
            with pytest.raises(MssqlDumpError, match="Mixed table batch"):
                write_test_install(objects, dump, source_database="Fixture")
            assert not (dump / "Install.sql").exists()

    def test_inline_cross_table_fk_in_create_table_fails_closed(self, tmp_path: Path) -> None:
        objects: list[SourceObject] = []
        dump = tmp_path / "inline-fk"
        add_test_source_object(
            objects,
            dump,
            "table/dbo.Parent.Table.sql",
            "CREATE TABLE dbo.Parent (Id int NOT NULL);",
        )
        add_test_source_object(
            objects,
            dump,
            "table/dbo.Child.Table.sql",
            "CREATE TABLE dbo.Child (Id int NOT NULL, ParentId int NULL, "
            "CONSTRAINT FK_Child FOREIGN KEY (ParentId) REFERENCES dbo.Parent (Id));",
        )
        with pytest.raises(MssqlDumpError, match="inline cross-table foreign key"):
            write_test_install(objects, dump, source_database="Fixture")
        assert not (dump / "Install.sql").exists()

    def test_udf_check_goes_to_defer_and_check_all_follows(self, tmp_path: Path) -> None:
        objects: list[SourceObject] = []
        dump = tmp_path / "udf-check"
        add_test_source_object(
            objects,
            dump,
            "table/dbo.Items.Table.sql",
            "CREATE TABLE dbo.Items (Id int NOT NULL);\nGO\n"
            "ALTER TABLE dbo.Items WITH CHECK ADD CONSTRAINT CK_Items CHECK (dbo.ItemAllowed(Id) > 0);\nGO\n"
            "ALTER TABLE dbo.Items NOCHECK CONSTRAINT ALL;\nGO\n",
        )
        write_test_install(objects, dump, source_database="Fixture")
        defer = (dump / "table/dbo.Items.Table.sql.defer").read_text(encoding="utf-8")
        assert "CK_Items" in defer
        assert "NOCHECK CONSTRAINT ALL" in defer

    def test_table_fulltext_index_stays_in_main_with_pre_smo_key(self, tmp_path: Path) -> None:
        objects: list[SourceObject] = []
        dump = tmp_path / "table-fulltext"
        add_test_source_object(
            objects,
            dump,
            "table/dbo.Documents.Table.sql",
            "CREATE TABLE dbo.Documents (Id int NOT NULL CONSTRAINT PK_Documents PRIMARY KEY, "
            "Body nvarchar(200) NOT NULL);\nGO\n"
            "CREATE FULLTEXT INDEX ON dbo.Documents (Body LANGUAGE 1033) "
            "KEY INDEX PK_Documents ON TestCatalog;\nGO\n",
        )
        result = write_test_install(objects, dump, source_database="Fixture")
        main = (dump / "table/dbo.Documents.Table.sql").read_text(encoding="utf-8")
        assert "CREATE FULLTEXT INDEX" in main
        assert not (dump / "table/dbo.Documents.Table.fulltext.sql").exists()
        install = Path(result.install_path).read_text(encoding="utf-8")
        assert "BEGIN TRANSACTION" not in install
        assert "COMMIT TRANSACTION" not in install

    def test_table_fulltext_missing_or_late_key_and_alter_fail_closed(self, tmp_path: Path) -> None:
        for name, sql, pattern in [
            (
                "missing-key",
                "CREATE TABLE dbo.Documents (Id int NOT NULL, Body nvarchar(200) NOT NULL);\nGO\n"
                "CREATE FULLTEXT INDEX ON dbo.Documents (Body LANGUAGE 1033) "
                "KEY INDEX PK_Documents ON TestCatalog;\nGO\n",
                "KEY INDEX",
            ),
            (
                "alter-before-create",
                "CREATE TABLE dbo.Documents (Id int NOT NULL, Body nvarchar(200) NOT NULL);\nGO\n"
                "ALTER FULLTEXT INDEX ON dbo.Documents ENABLE;\nGO\n",
                "ALTER FULLTEXT INDEX",
            ),
        ]:
            objects: list[SourceObject] = []
            dump = tmp_path / name
            add_test_source_object(objects, dump, "table/dbo.Documents.Table.sql", sql)
            with pytest.raises(MssqlDumpError, match=pattern):
                write_test_install(objects, dump, source_database="Fixture")
            assert not (dump / "Install.sql").exists()

    def test_table_security_stays_last_and_warning_ids_use_defer(self, tmp_path: Path) -> None:
        objects: list[SourceObject] = []
        dump = tmp_path / "security-defer"
        add_test_source_object(
            objects,
            dump,
            "table/dbo.Parent.Table.sql",
            "CREATE TABLE dbo.Parent (Id int NOT NULL);",
        )
        add_test_source_object(
            objects,
            dump,
            "table/dbo.Child.Table.sql",
            "CREATE TABLE dbo.Child (Id int NOT NULL, ParentId int NULL);\nGO\n"
            "ALTER TABLE dbo.Child WITH CHECK ADD CONSTRAINT FK_Child_Parent FOREIGN KEY "
            "(ParentId) REFERENCES dbo.Parent (Id);\nGO\n"
            "CREATE TRIGGER dbo.TrChild ON dbo.Child AFTER INSERT AS "
            "SELECT Id FROM OtherDb.dbo.Unknown;\nGO\n"
            "GRANT SELECT ON dbo.Child TO public;\nGO\n",
        )
        result = write_test_install(objects, dump, source_database="Fixture")
        install = Path(result.install_path).read_text(encoding="utf-8")
        assert install.index(':r "table/dbo.Child.Table.sql.defer"') < install.index(
            ':r "table/dbo.Child.Table.security.sql"',
        )
        assert ':r "table/dbo.Child.Table.security.sql"' in install
        report = Path(result.warnings_report).read_text(encoding="utf-8")
        assert "table/dbo.Child.Table.sql#defer:" in report
        assert "#keys" not in report
        assert "External prerequisite: OtherDb.dbo.Unknown." in report
        assert result.batch_count == 5

    def test_column_producing_ddl_stays_main_and_requires_earlier_udf(self, tmp_path: Path) -> None:
        table_sql = (
            "CREATE TABLE dbo.Items (Id int NOT NULL);\nGO\n"
            "ALTER TABLE dbo.Items ADD Computed AS (dbo.ItemAllowed(Id)) PERSISTED;\nGO\n"
        )
        for name, add_udf_first, should_fail in [
            ("udf-first", True, False),
            ("udf-late", False, True),
        ]:
            objects: list[SourceObject] = []
            dump = tmp_path / name
            if add_udf_first:
                add_test_source_object(
                    objects,
                    dump,
                    "udf/dbo.ItemAllowed.UserDefinedFunction.sql",
                    "CREATE FUNCTION dbo.ItemAllowed(@Id int) RETURNS int AS BEGIN RETURN @Id; END;",
                )
            add_test_source_object(objects, dump, "table/dbo.Items.Table.sql", table_sql)
            if not add_udf_first:
                add_test_source_object(
                    objects,
                    dump,
                    "udf/dbo.ItemAllowed.UserDefinedFunction.sql",
                    "CREATE FUNCTION dbo.ItemAllowed(@Id int) RETURNS int AS BEGIN RETURN @Id; END;",
                )
            if should_fail:
                with pytest.raises(
                    MssqlDumpError, match=r"column-producing DDL depends on dbo\.ItemAllowed"
                ):
                    write_test_install(objects, dump, source_database="Fixture")
                assert not (dump / "Install.sql").exists()
            else:
                write_test_install(objects, dump, source_database="Fixture")
                main = (dump / "table/dbo.Items.Table.sql").read_text(encoding="utf-8")
                assert "Computed AS (dbo.ItemAllowed(Id))" in main
                assert not (dump / "table/dbo.Items.Table.sql.defer").exists()

    def test_inline_add_column_fk_and_trigger_forms_fail_or_defer_safely(
        self, tmp_path: Path
    ) -> None:
        objects: list[SourceObject] = []
        dump = tmp_path / "inline-add-column-fk"
        add_test_source_object(
            objects,
            dump,
            "table/dbo.Parent.Table.sql",
            "CREATE TABLE dbo.Parent (Id int NOT NULL);",
        )
        add_test_source_object(
            objects,
            dump,
            "table/dbo.Child.Table.sql",
            "CREATE TABLE dbo.Child (Id int NOT NULL);\nGO\n"
            "ALTER TABLE dbo.Child ADD ParentId int NULL REFERENCES dbo.Parent (Id);\nGO\n",
        )
        with pytest.raises(MssqlDumpError, match="Mixed table batch"):
            write_test_install(objects, dump, source_database="Fixture")
        assert not (dump / "Install.sql").exists()

        objects = []
        dump = tmp_path / "trigger-forms"
        add_test_source_object(
            objects,
            dump,
            "table/dbo.Items.Table.sql",
            "CREATE TABLE dbo.Items (Id int NOT NULL);\nGO\n"
            "CREATE TRIGGER dbo.TrItems ON dbo.Items AFTER INSERT AS SELECT 1;\nGO\n"
            "ALTER TRIGGER dbo.TrItems ON dbo.Items AFTER UPDATE AS SELECT 1;\nGO\n"
            "CREATE OR ALTER TRIGGER dbo.TrItems2 ON dbo.Items AFTER DELETE AS SELECT 1;\nGO\n",
        )
        write_test_install(objects, dump, source_database="Fixture")
        main = (dump / "table/dbo.Items.Table.sql").read_text(encoding="utf-8")
        defer = (dump / "table/dbo.Items.Table.sql.defer").read_text(encoding="utf-8")
        assert "TRIGGER" not in main
        assert defer.index("CREATE TRIGGER dbo.TrItems") < defer.index("ALTER TRIGGER dbo.TrItems")
        assert "CREATE OR ALTER TRIGGER dbo.TrItems2" in defer

    def test_add_column_nullability_and_spatial_check_route_to_main(self, tmp_path: Path) -> None:
        objects: list[SourceObject] = []
        dump = tmp_path / "column-nullability-spatial-check"
        add_test_source_object(
            objects,
            dump,
            "table/dbo.Items.Table.sql",
            """CREATE TABLE dbo.Items (Id int NOT NULL, Location geometry NOT NULL);
GO
ALTER TABLE dbo.Items ADD Name nvarchar(50) NULL;
GO
ALTER TABLE dbo.Items ADD Code nvarchar(20) NOT NULL;
GO
ALTER TABLE dbo.Items WITH CHECK ADD CONSTRAINT CK_Items_Location CHECK (Location.STIsValid() = 1);
GO
ALTER TABLE dbo.Items CHECK CONSTRAINT CK_Items_Location;
GO
""",
        )
        write_test_install(objects, dump, source_database="Fixture")
        main = (dump / "table/dbo.Items.Table.sql").read_text(encoding="utf-8")
        assert "ADD Name nvarchar(50) NULL" in main
        assert "ADD Code nvarchar(20) NOT NULL" in main
        assert main.index("CK_Items_Location CHECK") < main.index(
            "CHECK CONSTRAINT CK_Items_Location"
        )
        assert not (dump / "table/dbo.Items.Table.sql.defer").exists()

    def test_sequence_defaults_defer_or_require_earlier_sequence(self, tmp_path: Path) -> None:
        sequence = "CREATE SEQUENCE dbo.Seq AS int START WITH 1 INCREMENT BY 1;"
        table = """CREATE TABLE dbo.Items (Id int NOT NULL DEFAULT (NEXT VALUE FOR dbo.Seq));
GO
ALTER TABLE dbo.Items ADD CONSTRAINT DF_Items DEFAULT (NEXT VALUE FOR dbo.Seq) FOR Id;
GO
"""
        objects: list[SourceObject] = []
        dump = tmp_path / "sequence-earlier"
        add_test_source_object(objects, dump, "seq/dbo.Seq.Sequence.sql", sequence)
        add_test_source_object(objects, dump, "table/dbo.Items.Table.sql", table)
        write_test_install(objects, dump, source_database="Fixture")
        main = (dump / "table/dbo.Items.Table.sql").read_text(encoding="utf-8")
        defer = (dump / "table/dbo.Items.Table.sql.defer").read_text(encoding="utf-8")
        assert "DEFAULT (NEXT VALUE FOR dbo.Seq)" in main
        assert "DF_Items" not in main and "DF_Items" in defer

        objects = []
        dump = tmp_path / "sequence-later"
        add_test_source_object(objects, dump, "table/dbo.Items.Table.sql", table)
        add_test_source_object(objects, dump, "seq/dbo.Seq.Sequence.sql", sequence)
        with pytest.raises(MssqlDumpError, match=r"depends on dbo\.Seq"):
            write_test_install(objects, dump, source_database="Fixture")
        assert not (dump / "Install.sql").exists()

    def test_property_on_xml_index_validates_kind_and_owner(self, tmp_path: Path) -> None:
        valid = """CREATE TABLE dbo.Items (Id int NOT NULL PRIMARY KEY, Payload xml NOT NULL);
GO
CREATE PRIMARY XML INDEX IX_Xml ON dbo.Items (Payload);
GO
EXEC sys.sp_addextendedproperty @name=N'MS_Description', @value=N'XML index',
 @level0type=N'SCHEMA', @level0name=N'dbo', @level1type=N'TABLE', @level1name=N'Items',
 @level2type=N'INDEX', @level2name=N'IX_Xml';
GO
"""
        objects: list[SourceObject] = []
        dump = tmp_path / "xml-index-property"
        add_test_source_object(objects, dump, "table/dbo.Items.Table.sql", valid)
        write_test_install(objects, dump, source_database="Fixture")
        assert "IX_Xml" in (dump / "table/dbo.Items.Table.sql.defer").read_text(encoding="utf-8")

        objects = []
        dump = tmp_path / "xml-index-wrong-owner"
        add_test_source_object(
            objects,
            dump,
            "table/dbo.Items.Table.sql",
            valid.replace("@level1name=N'Items'", "@level1name=N'Other'"),
        )
        with pytest.raises(
            MssqlDumpError, match="deferred extended property targets another table"
        ):
            write_test_install(objects, dump, source_database="Fixture")
        assert not (dump / "Install.sql").exists()

    def test_fulltext_key_and_target_must_belong_to_owning_table(self, tmp_path: Path) -> None:
        objects: list[SourceObject] = []
        dump = tmp_path / "fulltext-owner"
        add_test_source_object(
            objects,
            dump,
            "table/dbo.Documents.Table.sql",
            """CREATE TABLE dbo.Documents (Id int NOT NULL, Body nvarchar(200) NOT NULL);
GO
CREATE INDEX IX_Docs ON other.Documents (Id);
GO
CREATE FULLTEXT INDEX ON dbo.Documents (Body LANGUAGE 1033) KEY INDEX IX_Docs ON TestCatalog;
GO
""",
        )
        with pytest.raises(MssqlDumpError, match=r"targets another table|KEY INDEX"):
            write_test_install(objects, dump, source_database="Fixture")
        assert not (dump / "Install.sql").exists()

        objects = []
        dump = tmp_path / "fulltext-wrong-target"
        add_test_source_object(
            objects,
            dump,
            "table/dbo.Documents.Table.sql",
            """CREATE TABLE dbo.Documents (Id int NOT NULL PRIMARY KEY, Body nvarchar(200) NOT NULL);
GO
CREATE FULLTEXT INDEX ON other.Documents (Body LANGUAGE 1033) KEY INDEX PK_Documents ON TestCatalog;
GO
""",
        )
        with pytest.raises(MssqlDumpError, match="targets another table"):
            write_test_install(objects, dump, source_database="Fixture")
        assert not (dump / "Install.sql").exists()

    def test_case_sensitive_prerequisite_lookup_keeps_distinct_names(self, tmp_path: Path) -> None:
        objects: list[SourceObject] = []
        dump = tmp_path / "case-sensitive-prerequisite"
        add_test_source_object(
            objects,
            dump,
            "table/dbo.Items.Table.sql",
            "CREATE TABLE dbo.Items (Id int NOT NULL, Computed AS (dbo.ItemAllowed(Id)));",
        )
        add_test_source_object(
            objects,
            dump,
            "udf/dbo.ItemAllowed.UserDefinedFunction.sql",
            "CREATE FUNCTION dbo.ItemAllowed(@Id int) RETURNS int AS BEGIN RETURN @Id; END;",
        )
        add_test_source_object(
            objects,
            dump,
            "udf/dbo.itemallowed.UserDefinedFunction.sql",
            "CREATE FUNCTION dbo.itemallowed(@Id int) RETURNS int AS BEGIN RETURN @Id; END;",
        )
        context = DiagnosticContext(identifier_comparer=_scriptdom_ordinal())
        with pytest.raises(MssqlDumpError, match=r"depends on dbo\.ItemAllowed"):
            write_test_install(
                objects,
                dump,
                source_database="Fixture",
                diagnostic_context=context,
            )
        assert not (dump / "Install.sql").exists()
