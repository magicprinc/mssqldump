"""Tests for SQL package layout, statement handling, and diagnostics."""

from __future__ import annotations

import re
from pathlib import Path
from types import SimpleNamespace
from typing import TYPE_CHECKING

import pytest

from mssqldump import common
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
        child_key = next(item for item in order if item.endswith("dbo.Child.sql#keys"))
        link_key = next(item for item in order if item.endswith("dbo.Link.sql#keys"))
        assert order.index(link_key) > order.index(child)
        assert order.index(child_key) > order.index(link)
        install = Path(result.install_path).read_text(encoding="utf-8")
        assert re.search(r"(?:BEGIN|COMMIT) TRANSACTION;", install) is None
        assert install.index("fulltext/ChildIndex.fulltext.sql") > install.index(
            "fulltext/Catalog.sql",
        )

    def test_reports_parser_errors_and_includes_original_sql(self, tmp_path: Path) -> None:
        objects: list[SourceObject] = []
        dump = tmp_path / "invalid-definition"
        invalid = "CREATE TABLE [dbo].[Broken] ([Id] int;"
        file = add_test_source_object(objects, dump, "table/dbo.Broken.sql", invalid)
        plan = write_test_install(objects, dump, source_database="SourceSample")
        assert plan.warning_count > 0
        assert any("ScriptDom error" in issue for _, issues in plan.warnings for issue in issues)
        assert file.read_text(encoding="utf-8") == invalid
        assert "table/dbo.Broken.sql" in Path(plan.install_path).read_text(encoding="utf-8")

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
            ':r "table/dbo.Child.Table.keys.sql"',
            ':r "view/dbo.Lookup.View.properties.sql"',
            ':r "sp/dbo.ReadLookup.StoredProcedure.security.sql"',
        ]
        assert includes == expected
        assert "FOREIGN KEY" in (dump / "table/dbo.Child.Table.keys.sql").read_text(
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
        trigger_path = "table/dbo.Items.Table.triggers.sql"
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
        write_test_install(objects, dump, source_database="Fixture")
        main = (dump / "table/dbo.Items.Table.sql").read_text(encoding="utf-8")
        late = (dump / "table/dbo.Items.Table.triggers.sql").read_text(encoding="utf-8")
        assert "CREATE TRIGGER dbo.TrReport" in late
        combined = main + "\n" + late
        assert re.findall(r"(?m)^(CREATE|DISABLE|ENABLE) TRIGGER dbo\.TrItems", combined) == [
            "CREATE",
            "DISABLE",
            "DISABLE",
            "ENABLE",
        ]
        write_test_install(
            objects, dump.parent / "mixed-trigger-order-again", source_database="Fixture"
        )
        again = dump.parent / "mixed-trigger-order-again"
        assert (again / "table/dbo.Items.Table.sql").read_text(encoding="utf-8") == main
        assert (again / "table/dbo.Items.Table.triggers.sql").read_text(encoding="utf-8") == late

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
        trigger_sql = (dump / "table/dbo.Items.Table.triggers.sql").read_text(encoding="utf-8")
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
        assert (
            dump.parent / "smo-trigger-order-again/table/dbo.Items.Table.triggers.sql"
        ).read_text(encoding="utf-8") == trigger_sql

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
        bindings = "table/dbo.Items.Table.properties.sql"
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
