"""Build SQL Server schema packages and Install.sql with ScriptDom."""

from __future__ import annotations

import os
import posixpath
import re
import unicodedata
from dataclasses import dataclass, field
from pathlib import Path
from typing import TYPE_CHECKING, Any

from mssqldump import dotnet
from mssqldump.common import column_key
from mssqldump.errors import MssqlDumpError
from mssqldump.models import InstallResult

if TYPE_CHECKING:
    from collections.abc import Iterable, Sequence

    from mssqldump.models import DiagnosticContext, SourceObject

_SD: Any = None
_PROPERTY_CACHE: dict[type, list[tuple[str, bool]]] = {}


def scriptdom() -> Any:
    """Import and cache the ScriptDom namespace after the runtime is loaded."""
    global _SD
    if _SD is not None:
        return _SD
    dotnet.ensure_loaded()
    import Microsoft.SqlServer.TransactSql.ScriptDom as scriptdom_module

    _SD = scriptdom_module
    return _SD


def _enum_name(value: Any) -> str:
    return value.ToString() if value is not None else ""


def _all_statements(ast: Any) -> list[Any]:
    return [statement for batch in ast.Batches for statement in batch.Statements]


def _compare_names(comparer: Any, left: str, right: str) -> int:
    if comparer is not None:
        return int(comparer.Compare(left, right))
    from System import StringComparer

    return int(StringComparer.OrdinalIgnoreCase.Compare(left, right))


def convert_to_mssql_file_label(name: str) -> str:
    """Replace characters that are invalid in Windows filenames."""
    return re.sub(r'[<>:"/\\|?*\x00-\x1f]', "_", name)


def _valid_identifier_char(character: str, *, first: bool) -> bool:
    if character == "_" or unicodedata.category(character).startswith("L"):
        return True
    if first:
        return False
    if character in "@$#":
        return True
    return unicodedata.category(character) == "Nd"


def convert_to_mssql_identifier(name: str, parser: Any) -> str:
    """Bracket a SQL identifier only when ScriptDom does not accept it bare."""
    valid = bool(name) and all(
        _valid_identifier_char(character, first=index == 0) for index, character in enumerate(name)
    )
    if valid and parser.ValidateIdentifier(name):
        return name
    return "[" + name.replace("]", "]]") + "]"


def full_text_phase(statement_type: str) -> int:
    """Return the Full-Text installation phase for a statement class name."""
    if re.match(r"^(Create|Alter)FullTextIndexStatement$", statement_type, re.IGNORECASE):
        return 2
    if re.match(
        r"^(Create|Alter)(FullTextCatalog|FullTextStopList|SearchPropertyList)Statement$",
        statement_type,
        re.IGNORECASE,
    ):
        return 1
    return 0


def get_filegroup_warnings(statements: Iterable[Any]) -> Iterable[str]:
    """Report explicit filegroups that a restored database must prepare."""
    sd = scriptdom()
    for statement in statements:
        filegroups: list[Any] = []
        if isinstance(statement, sd.CreatePartitionSchemeStatement):
            filegroups = list(statement.FileGroups)
        else:
            if isinstance(statement, sd.CreateTableStatement):
                text_image = statement.TextImageOn
                if text_image is not None and text_image.Value.lower() != "default":
                    filegroups.append(text_image)
            definitions: list[Any] = [statement]
            definition = getattr(statement, "Definition", None)
            if isinstance(definition, sd.TableDefinition):
                definitions.extend(definition.TableConstraints)
                definitions.extend(definition.Indexes)
                for column in definition.ColumnDefinitions:
                    definitions.extend(column.Constraints)
            for item in definitions:
                if not hasattr(item, "OnFileGroupOrPartitionScheme"):
                    continue
                placement = item.OnFileGroupOrPartitionScheme
                if placement is None:
                    continue
                columns = placement.PartitionSchemeColumns
                if (columns is None or len(list(columns)) == 0) and (
                    placement.Name.Value.lower() != "default"
                ):
                    filegroups.append(placement.Name)
        for filegroup in filegroups:
            if filegroup.Value.lower() != "primary":
                yield f"Required filegroup: {filegroup.Value}."


_LEGACY_COLLATIONS = {
    "sql_latin1_general_cp1_ci_as": (
        "SQL_Latin1_General_CP1_CI_AS",
        "Latin1_General_100_CI_AS_SC",
    ),
    "cyrillic_general_ci_as": (
        "Cyrillic_General_CI_AS",
        "Cyrillic_General_100_CI_AS_SC",
    ),
    "cyrillic_general_cs_as": (
        "Cyrillic_General_CS_AS",
        "Cyrillic_General_100_CS_AS_SC",
    ),
}


def legacy_collation_warning(name: str, line: int = 0) -> str | None:
    """Return a legacy collation warning when the name matches known patterns."""
    if not name:
        return None
    known = _LEGACY_COLLATIONS.get(name.lower())
    if known is None and not name.lower().startswith("sql_"):
        return None
    location = f" (line {line})" if line else ""
    if known is not None:
        canonical, candidate = known
        return (
            f"Legacy collation: {canonical}{location}. Consider {candidate} after checking "
            "comparison and sort behavior."
        )
    return (
        f"Legacy collation: {name}{location}. Review a Windows collation with the same locale, "
        "code page and sensitivity."
    )


def collation_tokens(ast: Any) -> Iterable[Any]:
    """Yield collation name tokens referenced by COLLATE clauses in a fragment."""
    tokens = ast.ScriptTokenStream
    first = ast.FirstTokenIndex
    last = ast.LastTokenIndex
    index = first
    trivia = {"WhiteSpace", "SingleLineComment", "MultilineComment"}
    while 0 <= index < last:
        token = tokens[index]
        if _enum_name(token.TokenType) != "Collate":
            index += 1
            continue
        name_index = index + 1
        while name_index < last and _enum_name(tokens[name_index].TokenType) in trivia:
            name_index += 1
        if name_index < last and _enum_name(tokens[name_index].TokenType) in {
            "Identifier",
            "QuotedIdentifier",
        }:
            yield tokens[name_index]
        index = name_index + 1


def get_sql_collation_warnings(ast: Any) -> Iterable[str]:
    for token in collation_tokens(ast):
        warning = legacy_collation_warning(token.Text.strip('[]"'), token.Line)
        if warning is not None:
            yield warning


def _join_table_key(schema: str, table: str) -> str:
    return f"{schema}\0{table}"


def _add_join_alias(
    reference: Any,
    aliases: dict[str, Any],
    source_database: str,
    database_names: Any,
) -> None:
    sd = scriptdom()
    if reference is None:
        return
    if isinstance(reference, sd.JoinTableReference):
        _add_join_alias(reference.FirstTableReference, aliases, source_database, database_names)
        _add_join_alias(reference.SecondTableReference, aliases, source_database, database_names)
        return
    if isinstance(reference, sd.JoinParenthesisTableReference):
        _add_join_alias(reference.Join, aliases, source_database, database_names)
        return
    named = reference if isinstance(reference, sd.NamedTableReference) else None
    aliased = reference if isinstance(reference, sd.TableReferenceWithAlias) else None
    spelling = None
    if aliased is not None and aliased.Alias is not None:
        spelling = aliased.Alias.Value
    elif (
        named is not None
        and named.SchemaObject is not None
        and named.SchemaObject.BaseIdentifier is not None
    ):
        spelling = named.SchemaObject.BaseIdentifier.Value
    if spelling is None:
        return
    name = named.SchemaObject if named is not None else None
    local = False
    if name is not None:
        identifiers = name.Identifiers
        if len(identifiers) == 2 or (
            len(identifiers) == 3
            and name.SchemaIdentifier is not None
            and name.SchemaIdentifier.Value
            and _compare_names(database_names, name.DatabaseIdentifier.Value, source_database) == 0
        ):
            local = True
    aliases[spelling] = named if (spelling not in aliases and local) else None
    if (
        aliased is not None
        and aliased.Alias is None
        and name is not None
        and name.SchemaIdentifier is not None
    ):
        qualified = _join_table_key(name.SchemaIdentifier.Value, spelling)
        aliases[qualified] = named if (qualified not in aliases and local) else None


def _join_equalities(expression: Any) -> Iterable[Any]:
    sd = scriptdom()
    if expression is None:
        return
    if isinstance(expression, sd.BooleanComparisonExpression):
        if _enum_name(expression.ComparisonType) == "Equals":
            yield expression
    elif isinstance(expression, sd.BooleanBinaryExpression):
        yield from _join_equalities(expression.FirstExpression)
        yield from _join_equalities(expression.SecondExpression)
    elif isinstance(expression, (sd.BooleanParenthesisExpression, sd.BooleanNotExpression)):
        yield from _join_equalities(expression.Expression)


def _join_column_type(
    operand: Any,
    aliases: dict[str, Any],
    column_types: dict[str, str],
    source_database: str,
    database_names: Any,
) -> tuple[str | None, str | None]:
    sd = scriptdom()
    if not isinstance(operand, sd.ColumnReferenceExpression):
        return None, None
    multi_part = operand.MultiPartIdentifier
    if multi_part is None:
        return None, None
    parts = list(multi_part.Identifiers)
    if len(parts) < 2 or len(parts) > 4:
        return None, None
    if len(parts) == 4 and _compare_names(database_names, parts[0].Value, source_database) != 0:
        return None, None
    qualifier = len(parts) - 2
    table_key = (
        _join_table_key(parts[qualifier - 1].Value, parts[qualifier].Value)
        if qualifier > 0
        else parts[qualifier].Value
    )
    table = aliases.get(table_key)
    if table is None:
        return None, None
    name = table.SchemaObject
    column = parts[qualifier + 1].Value
    reference = f"{parts[qualifier].Value}.{column}"
    if qualifier > 0:
        reference = f"{parts[qualifier - 1].Value}.{reference}"
    key = column_key(name.SchemaIdentifier.Value, name.BaseIdentifier.Value, column)
    return column_types.get(key), reference


def join_type_warnings(
    join: Any,
    column_types: dict[str, str],
    source_database: str,
    database_names: Any,
) -> Iterable[str]:
    """Warn about simple JOIN equalities whose source column types differ."""
    if not column_types:
        return
    aliases: dict[str, Any] = {}
    _add_join_alias(join, aliases, source_database, database_names)
    for equality in _join_equalities(join.SearchCondition):
        left, left_column = _join_column_type(
            equality.FirstExpression,
            aliases,
            column_types,
            source_database,
            database_names,
        )
        right, right_column = _join_column_type(
            equality.SecondExpression,
            aliases,
            column_types,
            source_database,
            database_names,
        )
        if left is not None and right is not None and left != right:
            yield (
                f"JOIN type mismatch: {left_column} ({left}) = {right_column} ({right}) "
                f"at line {equality.StartLine}. SQL Server may convert a column implicitly."
            )


@dataclass
class AstInfo:
    """AST references collected in visitor pre-order."""

    names: list[Any] = field(default_factory=list)
    function_targets: list[Any] = field(default_factory=list)
    functions: list[str] = field(default_factory=list)
    qualified_columns: list[Any] = field(default_factory=list)
    joins: list[Any] = field(default_factory=list)
    remote: list[str] = field(default_factory=list)
    insert_executions: list[Any] = field(default_factory=list)
    sequences: list[Any] = field(default_factory=list)


def _child_properties(node: Any) -> list[tuple[str, bool]]:
    sd = scriptdom()
    cls = type(node)
    cached = _PROPERTY_CACHE.get(cls)
    if cached is not None:
        return cached
    runtime = dotnet.ensure_loaded()
    fragment_type = runtime.clr.GetClrType(sd.TSqlFragment)
    result: list[tuple[str, bool]] = []
    for prop in runtime.clr.GetClrType(cls).GetProperties():
        if prop.GetIndexParameters().Length:
            continue
        prop_type = prop.PropertyType
        if prop_type == fragment_type or prop_type.IsSubclassOf(fragment_type):
            result.append((prop.Name, False))
            continue
        try:
            if prop_type.IsGenericType:
                args = prop_type.GetGenericArguments()
                if len(args) == 1 and (
                    args[0] == fragment_type or args[0].IsSubclassOf(fragment_type)
                ):
                    result.append((prop.Name, True))
            elif prop_type.IsArray:
                element = prop_type.GetElementType()
                if element == fragment_type or element.IsSubclassOf(fragment_type):
                    result.append((prop.Name, True))
        except Exception:
            continue
    _PROPERTY_CACHE[cls] = result
    return result


def collect_ast(fragment: Any, info: AstInfo | None = None) -> AstInfo:
    """Walk a ScriptDom fragment and collect the references the C# visitor collected."""
    sd = scriptdom()
    if info is None:
        info = AstInfo()

    def visit(node: Any) -> None:
        if node is None:
            return
        if isinstance(node, sd.SchemaObjectName):
            info.names.append(node)
        elif isinstance(node, sd.FunctionCall):
            target = node.CallTarget
            if isinstance(target, sd.MultiPartIdentifierCallTarget):
                info.function_targets.append(target.MultiPartIdentifier)
                info.functions.append(node.FunctionName.Value)
        elif isinstance(node, sd.ColumnReferenceExpression):
            multi_part = node.MultiPartIdentifier
            if multi_part is not None and len(multi_part.Identifiers) == 4:
                info.qualified_columns.append(multi_part)
        elif isinstance(node, sd.QualifiedJoin):
            info.joins.append(node)
        elif isinstance(node, sd.OpenQueryTableReference):
            info.remote.append("Linked server: " + node.LinkedServer.Value)
        elif isinstance(node, sd.ExecuteSpecification):
            if node.LinkedServer is not None:
                info.remote.append("Linked server: " + node.LinkedServer.Value)
        elif isinstance(node, sd.OpenRowsetTableReference):
            info.remote.append("OPENROWSET provider; review outside this database")
        elif isinstance(node, sd.AdHocTableReference):
            info.remote.append("OPENDATASOURCE provider; review outside this database")
        elif isinstance(node, sd.BulkOpenRowset):
            info.remote.append("OPENROWSET BULK file; review outside this database")
        elif isinstance(node, sd.ExecuteInsertSource):
            info.insert_executions.append(node)
        elif isinstance(node, sd.NextValueForExpression):
            info.sequences.append(node.SequenceName)
        for name, is_list in _child_properties(node):
            value = getattr(node, name, None)
            if value is None:
                continue
            if is_list:
                for item in value:
                    if item is not None:
                        visit(item)
            else:
                visit(value)

    if isinstance(fragment, (list, tuple)):
        for item in fragment:
            visit(item)
    else:
        visit(fragment)
    return info


def read_install_sql(sql: str, parser: Any) -> tuple[Any, list[Any]]:
    """Parse SQL, tolerating INSERT EXEC WITH RECOMPILE errors from ScriptDom."""
    from System.IO import StringReader

    ast, raw_errors = parser.Parse(StringReader(sql), None)
    errors = list(raw_errors) if raw_errors is not None else []
    if not errors:
        return ast, []

    tokens = ast.ScriptTokenStream
    trivia = {"WhiteSpace", "SingleLineComment", "MultilineComment"}
    analysis = sql
    expected_ends: set[int] = set()
    token_list = list(tokens)
    for error in errors:
        if error.Number != 46010:
            return ast, errors
        option = next((token for token in token_list if token.Offset == error.Offset), None)
        if (
            option is None
            or _enum_name(option.TokenType) != "Identifier"
            or option.Text.lower() != "recompile"
        ):
            return ast, errors
        option_index = next(
            (
                idx
                for idx, token in enumerate(token_list)
                if token.Offset == option.Offset and token.Text == option.Text
            ),
            -1,
        )
        index = option_index - 1
        while index >= 0 and _enum_name(token_list[index].TokenType) in trivia:
            index -= 1
        if index < 0 or _enum_name(token_list[index].TokenType) != "With":
            return ast, errors
        with_token = token_list[index]
        index -= 1
        while index >= 0 and _enum_name(token_list[index].TokenType) in trivia:
            index -= 1
        if index < 0:
            return ast, errors
        expected_ends.add(token_list[index].Offset + len(token_list[index].Text))
        for token in (with_token, option):
            offset = token.Offset
            analysis = (
                analysis[:offset] + " " * len(token.Text) + analysis[offset + len(token.Text) :]
            )

    remaining_raw: Any
    candidate, remaining_raw = parser.Parse(StringReader(analysis), None)
    remaining = list(remaining_raw) if remaining_raw is not None else []
    if remaining:
        return ast, errors
    info = collect_ast(candidate)
    for execution in info.insert_executions:
        expected_ends.discard(execution.StartOffset + execution.FragmentLength)
    if not expected_ends:
        return candidate, []
    return ast, errors


def convert_to_mssql_scoped_permission(
    sql: str,
    parser: Any,
    principals: set[str] | None,
) -> str | None:
    """Filter a GRANT/DENY/REVOKE statement to the selected principals."""
    if re.match(r"^\s*(?:GRANT|DENY|REVOKE)\b", sql, re.IGNORECASE) is None:
        return sql
    tree, errors = read_install_sql(sql, parser)
    statements = _all_statements(tree)
    if errors or len(statements) != 1 or not statements[0].Principals:
        raise MssqlDumpError(
            "SMO returned a permission statement whose grantee scope could not be verified.",
        )
    statement = statements[0]
    kept = 0
    for principal in statement.Principals:
        identifier = principal.Identifier
        name = identifier.Value if identifier is not None else _enum_name(principal.PrincipalType)
        if principals is None or name in principals or name.lower() == "public":
            kept += 1
    if kept == 0:
        return None
    if kept != len(statement.Principals):
        raise MssqlDumpError("SMO combined roles and users in one permission statement.")
    grantor = statement.AsClause
    if grantor is not None and grantor.Value != "dbo":
        if principals is None:
            raise MssqlDumpError(
                "Delegated object permissions require explicit grant ordering. Use "
                "-Security None for a package without permissions.",
            )
        return (
            sql[: grantor.StartOffset] + "dbo" + sql[grantor.StartOffset + grantor.FragmentLength :]
        )
    return sql


def _module_name_for_statement(statement: Any) -> Any:
    kind = statement.GetType().Name
    if re.match(r"^Create(OrAlter)?ProcedureStatement$", kind, re.IGNORECASE):
        return statement.ProcedureReference.Name
    if re.match(r"^Create(OrAlter)?ViewStatement$", kind, re.IGNORECASE):
        return statement.SchemaObjectName
    if re.match(r"^Create(OrAlter)?FunctionStatement$", kind, re.IGNORECASE):
        return statement.Name
    if re.match(r"^Create(OrAlter)?TriggerStatement$", kind, re.IGNORECASE):
        trigger_object = getattr(statement, "TriggerObject", None)
        if trigger_object is not None and getattr(trigger_object, "Name", None) is not None:
            return statement.Name
    return None


def get_unqualified_module_names(ast: Any) -> Iterable[Any]:
    """Yield identifier tokens for module names missing their schema."""
    for statement in _all_statements(ast):
        name = _module_name_for_statement(statement)
        if name is not None and len(name.Identifiers) == 1:
            yield name.Identifiers[0]


def convert_mssql_self_reference_text(
    sql: str,
    ast: Any,
    origin: int,
    source_database: str,
    database_name_comparer: Any = None,
) -> str:
    """Shorten static three-part references to the source database."""
    info = collect_ast(ast)
    prefixes: list[tuple[Any, Any]] = []
    for reference in info.names:
        identifiers = list(reference.Identifiers)
        if (
            len(identifiers) == 3
            and _compare_names(
                database_name_comparer,
                identifiers[0].Value,
                source_database,
            )
            == 0
        ):
            next_identifier = identifiers[1] if identifiers[1].Value else identifiers[2]
            prefixes.append((identifiers[0], next_identifier))
    for target in info.function_targets:
        identifiers = list(target.Identifiers)
        if (
            len(identifiers) == 2
            and _compare_names(
                database_name_comparer,
                identifiers[0].Value,
                source_database,
            )
            == 0
        ):
            prefixes.append((identifiers[0], identifiers[1]))
    for column in info.qualified_columns:
        identifiers = list(column.Identifiers)
        if (
            _compare_names(database_name_comparer, identifiers[0].Value, source_database) == 0
            and identifiers[1].Value
            and identifiers[2].Value
            and identifiers[3].Value
        ):
            prefixes.append((identifiers[0], identifiers[1]))

    edits: dict[int, tuple[int, str]] = {}
    tokens = ast.ScriptTokenStream
    for first, next_identifier in prefixes:
        start = first.StartOffset - origin
        end = next_identifier.StartOffset - origin
        trivia_parts: list[str] = []
        for index in range(first.LastTokenIndex + 1, next_identifier.FirstTokenIndex):
            token = tokens[index]
            if _enum_name(token.TokenType) != "Dot":
                trivia_parts.append(token.Text)
        trivia = "".join(trivia_parts)
        if (
            not trivia
            and start > 0
            and end < len(sql)
            and re.match(r"[\w@#$]", sql[start - 1])
            and re.match(r"[\w@#$]", sql[end])
        ):
            trivia = " "
        edits[start] = (end - start, trivia)
    for start in sorted(edits, reverse=True):
        length, text = edits[start]
        sql = sql[:start] + text + sql[start + length :]
    return sql


def get_trigger_batch_names(statements: Sequence[Any]) -> list[str]:
    """Return trigger names referenced by a batch, or '' for ALL."""
    sd = scriptdom()
    names: list[str] = []
    for statement in statements:
        if isinstance(statement, sd.TriggerStatementBody):
            names.append(statement.Name.BaseIdentifier.Value)
        elif isinstance(
            statement,
            (sd.EnableDisableTriggerStatement, sd.AlterTableTriggerModificationStatement),
        ):
            if statement.All:
                names.append("")
                continue
            for name in statement.TriggerNames:
                if isinstance(name, sd.Identifier):
                    names.append(name.Value)
                else:
                    names.append(name.BaseIdentifier.Value)
    return names


def get_inline_graph_index_sql(index: Any, sql: str) -> str | None:
    """Build an inline CREATE TABLE index clause for a graph identity index."""
    options: list[str] = []
    for option in index.IndexOptions:
        kind = _enum_name(option.OptionKind)
        if kind in {"SortInTempDB", "DropExisting", "Online"}:
            if _enum_name(option.OptionState) != "Off":
                return None
            continue
        if kind not in {
            "PadIndex",
            "FillFactor",
            "IgnoreDupKey",
            "StatisticsNoRecompute",
            "StatisticsIncremental",
            "AllowRowLocks",
            "AllowPageLocks",
            "OptimizeForSequentialKey",
            "DataCompression",
        }:
            return None
        options.append(sql[option.StartOffset : option.StartOffset + option.FragmentLength])
    name = sql[index.Name.StartOffset : index.Name.StartOffset + index.Name.FragmentLength]
    column = index.Columns[0]
    key = sql[column.StartOffset : column.StartOffset + column.FragmentLength]
    suffix = f" WITH ({', '.join(options)})" if options else ""
    placement = index.OnFileGroupOrPartitionScheme
    if placement is not None:
        suffix += (
            " ON " + sql[placement.StartOffset : placement.StartOffset + placement.FragmentLength]
        )
    include = ""
    if len(index.IncludeColumns):
        include = (
            " INCLUDE ("
            + ", ".join(
                sql[item.StartOffset : item.StartOffset + item.FragmentLength]
                for item in index.IncludeColumns
            )
            + ")"
        )
    kind = "CLUSTERED" if index.Clustered else "NONCLUSTERED"
    return f"INDEX {name} UNIQUE {kind} ({key}){include}{suffix}"


def convert_mssql_graph_index(batches: list[str], parser: Any) -> list[str]:
    """Inline implicit graph identity indexes into CREATE TABLE for restore."""
    sd = scriptdom()
    tables: dict[str, dict[str, Any]] = {}
    edits: list[dict[str, Any]] = []
    for batch_index, sql in enumerate(batches):
        if re.search(r"\bAS\s+(?:NODE|EDGE)\b|\$(?:node|edge)_id\b", sql, re.IGNORECASE) is None:
            continue
        ast, errors = read_install_sql(sql, parser)
        if errors:
            continue
        for statement in _all_statements(ast):
            if (
                isinstance(statement, sd.CreateTableStatement)
                and (statement.AsNode or statement.AsEdge)
                and len(statement.SchemaObjectName.Identifiers) == 2
                and statement.Definition is not None
            ):
                key = "\0".join(
                    identifier.Value for identifier in statement.SchemaObjectName.Identifiers
                )
                identity = (
                    "PseudoColumnGraphNodeId" if statement.AsNode else "PseudoColumnGraphEdgeId"
                )
                definition = statement.Definition
                inline = [item for item in definition.Indexes if item.Unique] + [
                    item
                    for item in definition.TableConstraints
                    if isinstance(item, sd.UniqueConstraintDefinition)
                ]
                has_inline = any(
                    len(item.Columns) == 1
                    and _enum_name(item.Columns[0].Column.ColumnType) == identity
                    for item in inline
                )
                if not has_inline:
                    tables[key] = {
                        "batch": batch_index,
                        "offset": definition.StartOffset + definition.FragmentLength,
                        "identity": identity,
                        "columns": [
                            column.ColumnIdentifier.Value for column in definition.ColumnDefinitions
                        ],
                    }
            elif (
                isinstance(statement, sd.CreateIndexStatement)
                and statement.Unique
                and len(statement.Columns) == 1
                and statement.FilterPredicate is None
                and statement.FileStreamOn is None
                and len(statement.OnName.Identifiers) == 2
            ):
                key = "\0".join(identifier.Value for identifier in statement.OnName.Identifiers)
                table = tables.get(key)
                if table is None:
                    continue
                if _enum_name(statement.Columns[0].Column.ColumnType) != table["identity"]:
                    continue
                skip = False
                for include_column in statement.IncludeColumns:
                    col_type = getattr(include_column, "ColumnType", None)
                    if col_type is not None and _enum_name(col_type) == "Regular":
                        mpi = include_column.MultiPartIdentifier
                        identifiers = list(mpi.Identifiers)
                        last_value = identifiers[-1].Value if identifiers else ""
                        if last_value not in table["columns"]:
                            skip = True
                            break
                if skip:
                    continue
                clause = get_inline_graph_index_sql(statement, sql)
                if clause is None:
                    continue
                edits.append(
                    {
                        "batch": table["batch"],
                        "offset": table["offset"],
                        "length": 0,
                        "text": f", {clause}",
                    },
                )
                edits.append(
                    {
                        "batch": batch_index,
                        "offset": statement.StartOffset,
                        "length": statement.FragmentLength,
                        "text": "",
                    },
                )
                del tables[key]
    grouped: dict[int, list[dict[str, Any]]] = {}
    for edit in edits:
        grouped.setdefault(edit["batch"], []).append(edit)
    for batch_index, group in grouped.items():
        sql = batches[batch_index]
        for edit in sorted(group, key=lambda item: item["offset"], reverse=True):
            offset = edit["offset"]
            length = edit["length"]
            sql = sql[:offset] + edit["text"] + sql[offset + length :]
        batches[batch_index] = sql
    return batches


@dataclass(frozen=True)
class BatchSpan:
    """A batch and the exact source text span that owns it."""

    ast: Any
    start: int
    text: str
    has_go: bool


def get_mssql_batch_span(sql: str, ast: Any) -> list[BatchSpan]:
    """Split SQL into batches while preserving original bytes and GO boundaries."""
    batches = [batch for batch in ast.Batches if len(batch.Statements)]
    separators = [token for token in ast.ScriptTokenStream if _enum_name(token.TokenType) == "Go"]
    separator_index = 0
    start = 0
    spans: list[BatchSpan] = []
    for index, batch in enumerate(batches):
        batch_end = batch.StartOffset + batch.FragmentLength
        while separator_index < len(separators) and separators[separator_index].Offset < batch_end:
            separator_index += 1
        has_go = separator_index < len(separators)
        end = len(sql)
        if has_go and index < len(batches) - 1:
            go_offset = separators[separator_index].Offset
            cr = sql.find("\r", go_offset)
            lf = sql.find("\n", go_offset)
            candidates = [value for value in (cr, lf) if value >= 0]
            if not candidates:
                end = len(sql)
            else:
                line_end = min(candidates)
                end = line_end + 1
                if sql[line_end] == "\r" and end < len(sql) and sql[end] == "\n":
                    end += 1
        spans.append(BatchSpan(batch, start, sql[start:end], has_go))
        start = end
    return spans


@dataclass
class InstallBatch:
    """A classified batch inside an installation step."""

    group: str
    ast: Any
    text: str
    start: int
    has_go: bool
    trigger_names: list[str]


@dataclass
class InstallStep:
    """One generated SQL file or deferred companion step."""

    path: str
    phase: str
    schema: str
    issues: set[str] = field(default_factory=set)
    sql: list[str] = field(default_factory=list)
    batches: list[InstallBatch] = field(default_factory=list)
    include_path: str = ""
    unchanged: bool = True
    original: str = ""
    source_rank: int = 0
    ddl_trigger: bool = False

    @property
    def id(self) -> str:
        return f"{self.path}#{self.phase}"


def is_mssql_trigger_order_call(statement: Any, parser: Any) -> bool:
    """Recognize a top-level EXEC sys.sp_settriggerorder call for DML triggers."""
    sd = scriptdom()
    from System.IO import StringReader

    spec = getattr(statement, "ExecuteSpecification", None)
    if spec is None or spec.Variable is not None or spec.ExecuteContext is not None:
        return False
    if len(statement.Options):
        return False
    entity = spec.ExecutableEntity
    if not isinstance(entity, sd.ExecutableProcedureReference):
        return False
    procedure_reference = entity.ProcedureReference
    procedure = procedure_reference.ProcedureReference if procedure_reference is not None else None
    if procedure is None:
        return False
    name = procedure.Name
    if (
        spec.LinkedServer is not None
        or name is None
        or len(name.Identifiers) > 2
        or (len(name.Identifiers) == 2 and name.SchemaIdentifier.Value.lower() != "sys")
        or procedure.FragmentLength != name.FragmentLength
        or name.BaseIdentifier.Value.lower() != "sp_settriggerorder"
    ):
        return False

    arguments: dict[str, Any] = {}
    allowed = {"@triggername", "@order", "@stmttype", "@namespace"}
    for parameter in entity.Parameters:
        if parameter.Variable is None or parameter.IsOutput:
            return False
        key = parameter.Variable.Name
        if key not in allowed or key in arguments:
            return False
        arguments[key] = parameter.ParameterValue
    triggername = arguments.get("@triggername")
    if not isinstance(triggername, sd.StringLiteral):
        return False
    if "@namespace" in arguments and not isinstance(arguments["@namespace"], sd.NullLiteral):
        return False
    order = arguments.get("@order")
    if not isinstance(order, sd.StringLiteral) or order.Value not in {"First", "Last", "None"}:
        return False
    stmttype = arguments.get("@stmttype")
    if not isinstance(stmttype, sd.StringLiteral) or stmttype.Value not in {
        "INSERT",
        "UPDATE",
        "DELETE",
    }:
        return False
    value = triggername.Value.strip()
    if not value:
        return False
    trigger, raw_errors = parser.ParseSchemaObjectName(StringReader(value), None)
    errors = list(raw_errors) if raw_errors is not None else []
    return (
        not errors
        and trigger is not None
        and trigger.FragmentLength == len(value)
        and len(trigger.Identifiers) <= 2
        and all(identifier.Value for identifier in trigger.Identifiers)
    )


def is_memory_optimized_ddl(ast: Any) -> bool:
    """Return whether parsed SQL creates a memory-optimized table or table type."""
    sd = scriptdom()
    for statement in _all_statements(ast):
        if isinstance(statement, (sd.CreateTableStatement, sd.CreateTypeTableStatement)):
            options = list(statement.Options) if statement.Options is not None else []
            for option in options:
                if (
                    _enum_name(option.OptionKind) == "MemoryOptimized"
                    and _enum_name(option.OptionState) == "On"
                ):
                    return True
    return False


def get_mssql_install_preamble(memory_optimized: bool, full_text: bool) -> list[str]:
    """Build the empty-target guards and transaction preamble."""
    lines: list[str] = []
    if memory_optimized or full_text:
        kind = "memory-optimized" if memory_optimized else "Full-Text"
        lines.append(
            f"IF @@TRANCOUNT <> 0 THROW 51002, 'Run the {kind} installation outside a "
            "transaction.', 1;",
        )
        lines.append("SET IMPLICIT_TRANSACTIONS OFF;")
    lines.append(
        "IF ISNULL(USER_NAME(), N'') <> N'dbo' THROW 51001, 'Run as the owner (dbo) of the "
        "empty target database.', 1;",
    )
    lines.append(
        "IF DB_ID() <= 4 OR EXISTS (SELECT 1 FROM sys.objects WHERE is_ms_shipped=0) OR "
        "EXISTS (SELECT 1 FROM sys.types WHERE is_user_defined=1) THROW 51000, 'Select an "
        "empty, non-system target database.', 1;",
    )
    if memory_optimized:
        lines.append(
            "IF NOT EXISTS (SELECT 1 FROM sys.filegroups AS fg JOIN sys.database_files AS f ON "
            "f.data_space_id=fg.data_space_id WHERE fg.type='FX' AND f.state=0) THROW 51003, "
            "'Prepare a MEMORY_OPTIMIZED_DATA filegroup with an online container in the target "
            "database.', 1;",
        )
    if memory_optimized or full_text:
        lines.append("SET NOCOUNT ON; SET XACT_ABORT ON;")
    else:
        lines.append("SET NOCOUNT ON; SET XACT_ABORT ON; BEGIN TRANSACTION;")
    lines.append("GO")
    return lines


@dataclass
class _DeclaredName:
    key: str
    name: str
    step: InstallStep
    scope: str = ""
    schema: str = ""
    base: str = ""


def _add_declared_name(
    names: list[_DeclaredName],
    statements: Iterable[Any],
    default_schema: str,
    step: InstallStep,
) -> None:
    for statement in statements:
        kind = statement.GetType().Name
        name: Any = None
        if re.match(r"^Create(OrAlter)?ProcedureStatement$", kind, re.IGNORECASE):
            name = statement.ProcedureReference.Name
        elif re.match(
            r"^(?:Create(OrAlter)?ViewStatement|CreateTableStatement)$",
            kind,
            re.IGNORECASE,
        ):
            name = statement.SchemaObjectName
        elif re.match(r"^Create(OrAlter)?TriggerStatement$", kind, re.IGNORECASE):
            trigger_object = getattr(statement, "TriggerObject", None)
            if trigger_object is not None and getattr(trigger_object, "Name", None) is not None:
                name = statement.Name
        elif (
            re.match(
                r"^(?:Create(OrAlter)?FunctionStatement|"
                r"Create(TypeTable|TypeUddt|TypeUdt|Synonym|Sequence)Statement)$",
                kind,
                re.IGNORECASE,
            )
            or kind.lower() == "createschemastatement"
        ):
            name = statement.Name
        if name is None:
            continue
        if kind.lower() == "createschemastatement":
            scope = "schema"
            declared_schema = ""
            base_value = str(name.Value)
            qualified = "[" + name.Value.replace("]", "]]") + "]"
            if name.Value.lower() == "dbo" and name.Value != "dbo":
                step.issues.add(
                    f"Schema {qualified} differs from built-in [dbo] only by case. Use a "
                    "case-sensitive target and avoid this schema name in new databases.",
                )
        else:
            scope = "type" if kind.lower().startswith("createtype") else "object"
            schema_identifier = getattr(name, "SchemaIdentifier", None)
            schema = None
            if schema_identifier is not None:
                schema = schema_identifier.Value
            elif kind.lower().endswith("triggerstatement"):
                trigger_object = getattr(statement, "TriggerObject", None)
                trigger_name = getattr(trigger_object, "Name", None)
                trigger_schema = getattr(trigger_name, "SchemaIdentifier", None)
                if trigger_schema is not None:
                    schema = trigger_schema.Value
            if not schema:
                schema = default_schema or "dbo"
            base_identifier = name.BaseIdentifier
            declared_schema = str(schema)
            base_value = str(base_identifier.Value)
            qualified = (
                "["
                + schema.replace("]", "]]")
                + "].["
                + base_identifier.Value.replace("]", "]]")
                + "]"
            )
        names.append(
            _DeclaredName(
                scope + qualified.upper(),
                qualified,
                step,
                scope=scope,
                schema=declared_schema,
                base=base_value,
            )
        )


def _case_distinct_name_warnings(
    names: Sequence[_DeclaredName],
) -> Iterable[tuple[str, InstallStep]]:
    groups: dict[str, list[_DeclaredName]] = {}
    for entry in names:
        groups.setdefault(entry.key, []).append(entry)
    for group in groups.values():
        spellings = sorted({entry.name for entry in group})
        if len(spellings) > 1:
            yield (
                "These names may collide under a case-insensitive target collation: "
                + ", ".join(spellings)
                + ".",
                group[0].step,
            )


def _group_nodes_by_path(nodes: Sequence[InstallStep]) -> list[tuple[str, list[InstallStep]]]:
    grouped: dict[str, list[InstallStep]] = {}
    for node in nodes:
        grouped.setdefault(node.path, []).append(node)
    return list(grouped.items())


_EXTENDED_PROPERTY_PROCEDURES = {
    "sp_addextendedproperty",
    "sp_updateextendedproperty",
    "sp_dropextendedproperty",
}


def _has_external_function_reference(
    fragment: Any,
    column_names: set[str] | None = None,
) -> bool:
    info = collect_ast(fragment)
    if info.remote:
        return True
    folded_columns = {name.casefold() for name in column_names or ()}
    for target in info.function_targets:
        identifiers = [identifier.Value for identifier in target.Identifiers]
        if folded_columns and len(identifiers) == 1 and identifiers[0].casefold() in folded_columns:
            continue
        return True
    return bool(info.sequences)


def _constraint_definition_phase(
    constraint: Any,
    column_names: set[str] | None = None,
) -> tuple[str, bool]:
    """Return (defer or main phase, eligible for CHECK/NOCHECK CONSTRAINT ALL)."""
    kind = constraint.GetType().Name
    if kind in {"ForeignKeyConstraintDefinition", "GraphConnectionConstraintDefinition"}:
        return "defer", True
    if kind == "CheckConstraintDefinition":
        return (
            "defer" if _has_external_function_reference(constraint, column_names) else "main"
        ), True
    if kind == "DefaultConstraintDefinition":
        return (
            "defer" if _has_external_function_reference(constraint, column_names) else "main"
        ), False
    if kind in {"UniqueConstraintDefinition", "NullableConstraintDefinition"}:
        return "main", False
    return "defer", False


def _constraint_name(constraint: Any) -> str | None:
    identifier = getattr(constraint, "ConstraintIdentifier", None)
    value = getattr(identifier, "Value", None)
    return str(value) if value else None


def _table_column_names(ast: Any, sd: Any) -> set[str]:
    column_names: set[str] = set()
    for statement in _all_statements(ast):
        definition = getattr(statement, "Definition", None)
        if definition is not None and isinstance(
            statement,
            (sd.CreateTableStatement, sd.AlterTableAddTableElementStatement),
        ):
            for column in definition.ColumnDefinitions:
                column_names.add(column.ColumnIdentifier.Value)
    return column_names


def _table_constraint_entries(ast: Any, sd: Any) -> list[dict[str, Any]]:
    statements = _all_statements(ast)
    column_names = _table_column_names(ast, sd)
    entries: list[dict[str, Any]] = []
    for statement in statements:
        candidates: list[tuple[Any, bool]] = []
        if isinstance(statement, sd.CreateTableStatement) and statement.Definition is not None:
            candidates.extend(
                (constraint, True) for constraint in statement.Definition.TableConstraints
            )
            for column in statement.Definition.ColumnDefinitions:
                candidates.extend((constraint, True) for constraint in column.Constraints)
                if column.DefaultConstraint is not None:
                    candidates.append((column.DefaultConstraint, True))
        elif isinstance(statement, sd.AlterTableAddTableElementStatement):
            definition = statement.Definition
            if definition is not None:
                candidates.extend((constraint, False) for constraint in definition.TableConstraints)
                for column in definition.ColumnDefinitions:
                    candidates.extend((constraint, True) for constraint in column.Constraints)
                    if column.DefaultConstraint is not None:
                        candidates.append((column.DefaultConstraint, True))
        for constraint, physically_main in candidates:
            name = _constraint_name(constraint)
            phase, eligible = _constraint_definition_phase(constraint, column_names)
            if physically_main and constraint.GetType().Name not in {
                "ForeignKeyConstraintDefinition",
                "GraphConnectionConstraintDefinition",
            }:
                phase = "main"
            entries.append(
                {
                    "name": name,
                    "phase": phase,
                    "eligible": eligible,
                    "kind": constraint.GetType().Name,
                },
            )
    return entries


def _table_identity(ast: Any, sd: Any, fallback_schema: str) -> tuple[str, str]:
    for statement in _all_statements(ast):
        if isinstance(statement, sd.CreateTableStatement):
            identifiers = [
                identifier.Value for identifier in statement.SchemaObjectName.Identifiers
            ]
            if identifiers:
                table = identifiers[-1]
                schema = identifiers[-2] if len(identifiers) > 1 else fallback_schema
                return schema, table
    return fallback_schema, ""


def _extended_property_levels(statement: Any, sd: Any) -> dict[str, str] | None:
    """Return lower-case extended property parameters, or None for non-property EXEC."""
    spec = getattr(statement, "ExecuteSpecification", None)
    if spec is None or getattr(spec, "Variable", None) is not None:
        return None
    if (
        getattr(spec, "ExecuteContext", None) is not None
        or getattr(spec, "LinkedServer", None) is not None
    ):
        return None
    if len(statement.Options):
        return None
    entity = getattr(spec, "ExecutableEntity", None)
    if not isinstance(entity, sd.ExecutableProcedureReference):
        return None
    procedure_reference = getattr(entity, "ProcedureReference", None)
    procedure = getattr(procedure_reference, "ProcedureReference", None)
    if procedure is None:
        return None
    name = getattr(procedure, "Name", None)
    if name is None:
        return None
    identifiers = [identifier.Value for identifier in name.Identifiers]
    if not identifiers:
        return None
    base = identifiers[-1].lower()
    if base not in _EXTENDED_PROPERTY_PROCEDURES:
        return None
    if len(identifiers) > 2 or (
        len(identifiers) == 2 and identifiers[0].lower() not in {"sys", "dbo"}
    ):
        return None
    if procedure.FragmentLength != name.FragmentLength:
        return None
    levels: dict[str, str] = {}
    for parameter in entity.Parameters:
        if getattr(parameter, "Variable", None) is None or parameter.IsOutput:
            levels["@unknown"] = "1"
            continue
        key = parameter.Variable.Name.lower()
        value = parameter.ParameterValue
        if isinstance(value, sd.StringLiteral):
            levels[key] = value.Value
        elif isinstance(value, sd.NullLiteral):
            levels[key] = ""
        elif key in {
            "@level0type",
            "@level1type",
            "@level1name",
            "@level2type",
            "@level2name",
        }:
            levels["@unknown"] = "1"
    return levels


def _extended_property_phase(
    statement: Any,
    sd: Any,
    table_name: str,
    comparer: Any,
) -> str:
    levels = _extended_property_levels(statement, sd)
    if levels is None:
        return "defer"
    if "@unknown" in levels:
        return "defer"
    level1_type = levels.get("@level1type", "").strip().upper()
    level1_name = levels.get("@level1name", "")
    level2_type = levels.get("@level2type", "").strip().upper()
    if (
        level1_type == "TABLE"
        and table_name
        and _compare_names(comparer, level1_name, table_name) == 0
        and level2_type in {"", "COLUMN"}
    ):
        return "main"
    return "defer"


def _table_statement_groups(
    statement: Any,
    sd: Any,
    parser: Any,
    entries: list[dict[str, Any]],
    comparer: Any,
    table_schema: str,
    table_name: str,
    column_names: set[str] | None = None,
) -> set[str]:
    kind = statement.GetType().Name
    if kind == "PredicateSetStatement":
        return {"set"}
    if kind in {"GrantStatement", "DenyStatement", "RevokeStatement", "AlterRoleStatement"}:
        return {"security"}
    if kind == "CreateTableStatement":
        definition = statement.Definition
        constraints = list(definition.TableConstraints)
        for column in definition.ColumnDefinitions:
            constraints.extend(column.Constraints)
        if any(
            item.GetType().Name
            in {"ForeignKeyConstraintDefinition", "GraphConnectionConstraintDefinition"}
            for item in constraints
        ):
            raise MssqlDumpError(
                f"Table {table_schema}.{table_name}: inline cross-table foreign key cannot be "
                "exported safely; script it as a separate ALTER TABLE batch.",
            )
        return {"main"}
    if kind == "AlterTableAddTableElementStatement":
        groups: set[str] = set()
        definition = statement.Definition
        if definition is not None:
            if len(definition.ColumnDefinitions):
                groups.add("main")
            for column in definition.ColumnDefinitions:
                column_constraints = list(column.Constraints)
                if column.DefaultConstraint is not None:
                    column_constraints.append(column.DefaultConstraint)
                for constraint in column_constraints:
                    if constraint.GetType().Name in {
                        "ForeignKeyConstraintDefinition",
                        "GraphConnectionConstraintDefinition",
                    }:
                        groups.add("defer")
            for constraint in definition.TableConstraints:
                phase, _ = _constraint_definition_phase(constraint, column_names)
                groups.add(phase)
        return groups or {"main"}
    if kind == "AlterTableConstraintModificationStatement":
        if statement.All:
            eligible = [entry for entry in entries if entry["eligible"]]
            phases = {entry["phase"] for entry in eligible}
        else:
            phases = set()
            names = [identifier.Value for identifier in statement.ConstraintNames]
            if not names:
                raise MssqlDumpError(
                    f"Table {table_schema}.{table_name}: CHECK/NOCHECK CONSTRAINT has no target.",
                )
            for name in names:
                matches = [
                    entry
                    for entry in entries
                    if entry["name"] is not None
                    and _compare_names(comparer, entry["name"], name) == 0
                ]
                if not matches:
                    raise MssqlDumpError(
                        f"Table {table_schema}.{table_name}: constraint {name!r} in "
                        "CHECK/NOCHECK CONSTRAINT was not declared in the table export.",
                    )
                phases.update(entry["phase"] for entry in matches)
        if len(phases) > 1:
            raise MssqlDumpError(
                f"Table {table_schema}.{table_name}: CHECK/NOCHECK CONSTRAINT ALL/names span "
                "both main and deferred constraints; split or regenerate the batch.",
            )
        return phases or {"main"}
    if kind in {
        "CreateTriggerStatement",
        "CreateOrAlterTriggerStatement",
        "AlterTriggerStatement",
        "AlterTableTriggerModificationStatement",
        "EnableDisableTriggerStatement",
    }:
        return {"defer"}
    if kind == "ExecuteStatement":
        if is_mssql_trigger_order_call(statement, parser):
            return {"defer"}
        if _extended_property_levels(statement, sd) is not None:
            return {_extended_property_phase(statement, sd, table_name, comparer)}
        return {"defer"}
    if full_text_phase(kind) == 2:
        return {"main"}
    if kind == "CreateIndexStatement" and _has_external_function_reference(statement):
        return {"defer"}
    return {"main"}


def _declared_child_names(statement: Any, sd: Any) -> list[tuple[str, str]]:
    names: list[tuple[str, str]] = []
    kind = statement.GetType().Name
    if isinstance(statement, sd.CreateTableStatement) and statement.Definition is not None:
        constraints = list(statement.Definition.TableConstraints)
        for column in statement.Definition.ColumnDefinitions:
            constraints.extend(column.Constraints)
            if column.DefaultConstraint is not None:
                constraints.append(column.DefaultConstraint)
        for constraint in constraints:
            name = _constraint_name(constraint)
            if name:
                names.append(("CONSTRAINT", name))
        for index in statement.Definition.Indexes:
            name = getattr(index, "Name", None)
            if name is not None and getattr(name, "Value", None):
                names.append(("INDEX", str(name.Value)))
    elif isinstance(statement, sd.AlterTableAddTableElementStatement) and statement.Definition:
        constraints = list(statement.Definition.TableConstraints)
        for column in statement.Definition.ColumnDefinitions:
            constraints.extend(column.Constraints)
            if column.DefaultConstraint is not None:
                constraints.append(column.DefaultConstraint)
        for constraint in constraints:
            name = _constraint_name(constraint)
            if name:
                names.append(("CONSTRAINT", name))
    elif kind in {
        "CreateIndexStatement",
        "CreateXmlIndexStatement",
        "CreateSpatialIndexStatement",
        "CreateColumnStoreIndexStatement",
    }:
        name = getattr(statement, "Name", None)
        if name is not None and getattr(name, "Value", None):
            names.append(("INDEX", str(name.Value)))
    elif kind in {"CreateTriggerStatement", "CreateOrAlterTriggerStatement"}:
        for name in get_trigger_batch_names([statement]):
            if name:
                names.append(("TRIGGER", name))
    return names


def _validate_table_plan(
    rel: str,
    batches: Sequence[InstallBatch],
    sd: Any,
    comparer: Any,
    table_schema: str,
    table_name: str,
) -> None:
    main_children: list[tuple[str, str]] = []
    defer_children: list[tuple[int, int, str, str]] = []
    main_index_events: list[tuple[int, int, str]] = []
    main_column_events: list[tuple[int, int, str]] = []
    table_create_events: list[tuple[int, int]] = []
    fts_events: list[tuple[int, int, Any]] = []
    property_events: list[tuple[int, int, str, dict[str, str], InstallBatch]] = []

    for batch_index, batch in enumerate(batches):
        for statement_index, statement in enumerate(batch.ast.Statements):
            if isinstance(statement, sd.CreateTableStatement):
                table_create_events.append((batch_index, statement_index))
                for column in statement.Definition.ColumnDefinitions:
                    main_column_events.append(
                        (batch_index, statement_index, column.ColumnIdentifier.Value),
                    )
                constraints = list(statement.Definition.TableConstraints)
                for column in statement.Definition.ColumnDefinitions:
                    constraints.extend(column.Constraints)
                    if column.DefaultConstraint is not None:
                        constraints.append(column.DefaultConstraint)
                for constraint in constraints:
                    name = _constraint_name(constraint)
                    if name:
                        main_children.append(("CONSTRAINT", name))
                        if constraint.GetType().Name == "UniqueConstraintDefinition":
                            main_index_events.append((batch_index, statement_index, name))
                for index in statement.Definition.Indexes:
                    name = getattr(getattr(index, "Name", None), "Value", None)
                    if name:
                        main_children.append(("INDEX", str(name)))
                        main_index_events.append((batch_index, statement_index, str(name)))
            elif isinstance(statement, sd.AlterTableAddTableElementStatement):
                definition = statement.Definition
                if definition is not None:
                    for column in definition.ColumnDefinitions:
                        if batch.group == "main":
                            main_column_events.append(
                                (batch_index, statement_index, column.ColumnIdentifier.Value),
                            )
                    constraints = list(definition.TableConstraints)
                    for column in definition.ColumnDefinitions:
                        constraints.extend(column.Constraints)
                        if column.DefaultConstraint is not None:
                            constraints.append(column.DefaultConstraint)
                    for constraint in constraints:
                        name = _constraint_name(constraint)
                        if not name:
                            continue
                        if batch.group == "main":
                            main_children.append(("CONSTRAINT", name))
                            if constraint.GetType().Name == "UniqueConstraintDefinition":
                                main_index_events.append((batch_index, statement_index, name))
                        else:
                            defer_children.append(
                                (batch_index, statement_index, "CONSTRAINT", name)
                            )
            elif isinstance(statement, sd.CreateIndexStatement):
                name = getattr(getattr(statement, "Name", None), "Value", None)
                on_name = getattr(getattr(statement, "OnName", None), "Identifiers", None)
                on_ids = [identifier.Value for identifier in on_name] if on_name is not None else []
                on_table = on_ids[-1] if on_ids else table_name
                on_schema = on_ids[-2] if len(on_ids) > 1 else table_schema
                if name and (
                    (table_name and _compare_names(comparer, on_table, table_name) != 0)
                    or (table_schema and _compare_names(comparer, on_schema, table_schema) != 0)
                ):
                    raise MssqlDumpError(
                        f"Table {table_schema}.{table_name}: index {name} targets another table.",
                    )
                if (
                    name
                    and _compare_names(comparer, on_table, table_name) == 0
                    and (not table_schema or _compare_names(comparer, on_schema, table_schema) == 0)
                ):
                    if batch.group == "main":
                        main_index_events.append((batch_index, statement_index, str(name)))
                        main_children.append(("INDEX", str(name)))
                    else:
                        defer_children.append((batch_index, statement_index, "INDEX", str(name)))
            else:
                child_names = _declared_child_names(statement, sd)
                for child_kind, name in child_names:
                    if batch.group == "main":
                        main_children.append((child_kind, name))
                    else:
                        defer_children.append((batch_index, statement_index, child_kind, name))

            kind = statement.GetType().Name
            if full_text_phase(kind) == 2:
                if batch.group != "main":
                    raise MssqlDumpError(
                        f"Table {table_schema}.{table_name}: Full-Text index batch must remain in "
                        "the table main file.",
                    )
                fts_events.append((batch_index, statement_index, statement))
            if kind == "ExecuteStatement":
                levels = _extended_property_levels(statement, sd)
                if levels is not None:
                    property_events.append(
                        (batch_index, statement_index, batch.group, levels, batch),
                    )

    table_created: tuple[int, int] | None = None
    if table_create_events:
        table_created = min(table_create_events)
    fts_created = False
    for batch_index, statement_index, statement in fts_events:
        kind = statement.GetType().Name
        if kind == "CreateFullTextIndexStatement":
            on_name = getattr(statement, "OnName", None)
            identifiers = (
                [identifier.Value for identifier in on_name.Identifiers] if on_name else []
            )
            if (
                identifiers
                and table_name
                and (
                    _compare_names(comparer, identifiers[-1], table_name) != 0
                    or (
                        len(identifiers) > 1
                        and table_schema
                        and _compare_names(comparer, identifiers[-2], table_schema) != 0
                    )
                )
            ):
                raise MssqlDumpError(
                    f"Table {table_schema}.{table_name}: CREATE FULLTEXT INDEX targets another table.",
                )
            key_name = getattr(getattr(statement, "KeyIndexName", None), "Value", None)
            if not key_name:
                raise MssqlDumpError(
                    f"Table {table_schema}.{table_name}: Full-Text index has no KEY INDEX.",
                )
            available = any(
                (bi, si) < (batch_index, statement_index)
                and _compare_names(comparer, name, str(key_name)) == 0
                for bi, si, name in main_index_events
            )
            if not available:
                raise MssqlDumpError(
                    f"Table {table_schema}.{table_name}: Full-Text KEY INDEX {key_name!r} "
                    "must be created earlier in the table main file.",
                )
            fts_created = True
        else:
            on_name = getattr(statement, "OnName", None)
            identifiers = (
                [identifier.Value for identifier in on_name.Identifiers] if on_name else []
            )
            if (
                identifiers
                and table_name
                and (
                    _compare_names(comparer, identifiers[-1], table_name) != 0
                    or (
                        len(identifiers) > 1
                        and table_schema
                        and _compare_names(comparer, identifiers[-2], table_schema) != 0
                    )
                )
            ):
                raise MssqlDumpError(
                    f"Table {table_schema}.{table_name}: ALTER FULLTEXT INDEX targets another table.",
                )
            if not fts_created:
                raise MssqlDumpError(
                    f"Table {table_schema}.{table_name}: ALTER FULLTEXT INDEX has no earlier "
                    "CREATE FULLTEXT INDEX in the table main file.",
                )

    for batch_index, statement_index, group, levels, _batch in property_events:
        if "@unknown" in levels:
            raise MssqlDumpError(
                f"{rel}: extended property arguments could not be validated; "
                "script it with literal level arguments.",
            )
        level1_type = levels.get("@level1type", "").strip().upper()
        level1_name = levels.get("@level1name", "")
        level2_type = levels.get("@level2type", "").strip().upper()
        level2_name = levels.get("@level2name", "")
        if group == "main":
            if table_created is None or table_created > (batch_index, statement_index):
                raise MssqlDumpError(
                    f"Table {table_schema}.{table_name}: extended property appears before CREATE TABLE.",
                )
            if (
                level1_type != "TABLE"
                or not table_name
                or _compare_names(comparer, level1_name, table_name) != 0
                or level2_type not in {"", "COLUMN"}
                or (
                    levels.get("@level0type", "").strip().upper() == "SCHEMA"
                    and table_schema
                    and "@level0name" in levels
                    and _compare_names(comparer, levels["@level0name"], table_schema) != 0
                )
            ):
                raise MssqlDumpError(
                    f"Table {table_schema}.{table_name}: extended property target is not a "
                    "table/column main target.",
                )
            if level2_type == "COLUMN" and not any(
                (bi, si) < (batch_index, statement_index)
                and _compare_names(comparer, name, level2_name) == 0
                for bi, si, name in main_column_events
            ):
                raise MssqlDumpError(
                    f"Table {table_schema}.{table_name}: extended property targets unknown or "
                    f"not-yet-created column {level2_name!r}.",
                )
        else:
            if (
                level1_type != "TABLE"
                or not table_name
                or _compare_names(comparer, level1_name, table_name) != 0
                or (
                    levels.get("@level0type", "").strip().upper() == "SCHEMA"
                    and table_schema
                    and "@level0name" in levels
                    and _compare_names(comparer, levels["@level0name"], table_schema) != 0
                )
            ):
                raise MssqlDumpError(
                    f"Table {table_schema}.{table_name}: deferred extended property targets another table.",
                )
            if level2_type not in {"CONSTRAINT", "INDEX", "TRIGGER"} or not level2_name:
                raise MssqlDumpError(
                    f"Table {table_schema}.{table_name}: deferred extended property target "
                    f"{level1_type}/{level2_type} {level1_name}.{level2_name} cannot be validated.",
                )
            in_main = any(
                child_kind == level2_type and _compare_names(comparer, name, level2_name) == 0
                for child_kind, name in main_children
            )
            in_earlier_defer = any(
                (bi, si) < (batch_index, statement_index)
                and child_kind == level2_type
                and _compare_names(comparer, name, level2_name) == 0
                for bi, si, child_kind, name in defer_children
            )
            if not (in_main or in_earlier_defer):
                raise MssqlDumpError(
                    f"Table {table_schema}.{table_name}: deferred extended property targets "
                    f"missing or later {level2_type.lower()} {level2_name!r}.",
                )


def _json_string(value: str) -> str:
    parts = ['"']
    for character in value:
        code = ord(character)
        if character == '"':
            parts.append('\\"')
        elif character == "\\":
            parts.append("\\\\")
        elif code == 8:
            parts.append("\\b")
        elif code == 9:
            parts.append("\\t")
        elif code == 10:
            parts.append("\\n")
        elif code == 12:
            parts.append("\\f")
        elif code == 13:
            parts.append("\\r")
        elif code < 32 or code > 126:
            if code <= 0xFFFF:
                parts.append(f"\\u{code:04x}")
            else:
                value16 = code - 0x10000
                high = 0xD800 + (value16 >> 10)
                low = 0xDC00 + (value16 & 0x3FF)
                parts.append(f"\\u{high:04x}\\u{low:04x}")
        else:
            parts.append(character)
    parts.append('"')
    return "".join(parts)


def format_database_settings(diagnostic_context: DiagnosticContext | None) -> str:
    """Format database metadata for database.settings without applying it on restore."""
    collation = diagnostic_context.collation if diagnostic_context is not None else ""
    compatibility = (
        diagnostic_context.compatibility_level if diagnostic_context is not None else None
    )
    filegroups = diagnostic_context.filegroups if diagnostic_context is not None else []
    lines = [
        "{",
        f'  "collation": {_json_string(collation)},',
        f'  "compatibility_level": {"null" if compatibility is None else int(compatibility)},',
    ]
    if not filegroups:
        lines.append('  "filegroups": []')
    else:
        lines.append('  "filegroups": [')
        for index, (name, type_name) in enumerate(filegroups):
            lines.extend(
                [
                    "    {",
                    f'      "name": {_json_string(str(name))},',
                    f'      "type": {_json_string(str(type_name))}',
                    "    }" + ("," if index + 1 < len(filegroups) else ""),
                ],
            )
        lines.append("  ]")
    lines.append("}")
    return "\n".join(lines) + "\n"


def write_mssql_install(
    *,
    dump_path: str | os.PathLike[str],
    source_database: str,
    source_objects: Sequence[SourceObject],
    report_name: str = "Install.warnings.txt",
    qualified_references: Sequence[str] = (),
    enabled_ddl_triggers: Sequence[str] = (),
    database_permissions: Sequence[str] = (),
    diagnostic_context: DiagnosticContext | None = None,
) -> InstallResult:
    """Write Install.sql, object files, installers, and the advisory report."""
    sd = scriptdom()
    root = str(Path(dump_path).resolve(strict=True))
    parser = sd.TSql160Parser(True)
    comparer = diagnostic_context.database_name_comparer if diagnostic_context is not None else None
    identifier_comparer = (
        diagnostic_context.identifier_comparer
        if diagnostic_context is not None and diagnostic_context.identifier_comparer is not None
        else comparer
    )
    nodes: list[InstallStep] = []
    table_column_refs: list[tuple[InstallStep, list[str]]] = []
    uses_own_name = False
    has_memory_optimized_ddl = False

    allowed_statement = re.compile(
        r"^(?:Create(?:Schema|Table|Procedure|Function|View|Trigger|Index|XmlIndex|"
        r"SpatialIndex|ColumnStoreIndex|Sequence|Rule|Default|Synonym|XmlSchemaCollection|"
        r"PartitionFunction|PartitionScheme|TypeTable|TypeUddt|TypeUdt|SecurityPolicy|Role|User)|"
        r"AlterSecurityPolicy|AlterTable(?:AddTableElement|ConstraintModification|"
        r"TriggerModification|AlterColumn|Set)|CreateOrAlterTrigger|AlterTrigger|"
        r"EnableDisableTrigger|PredicateSet|AlterAuthorization|Execute|Grant|Deny|Revoke|"
        r"AlterRole)Statement$",
        re.IGNORECASE,
    )

    for source in source_objects:
        rel = source.path
        folder = source.folder
        schema = source.schema or ""
        main = InstallStep(path=rel, phase="main", schema=schema)
        main.original = source.sql
        main.source_rank = source.rank
        urn = source.urn
        main.ddl_trigger = bool(
            urn is not None and str(getattr(urn, "Type", "")).lower() == "ddltrigger",
        )
        nodes.append(main)
        sql = source.sql
        if folder == "table" and re.search(r"\bAS\s+(?:NODE|EDGE)\b", sql, re.IGNORECASE):
            rewritten = convert_mssql_graph_index([sql], parser)
            main.unchanged = rewritten[0] == sql
            sql = rewritten[0]
        ast, errors = read_install_sql(sql, parser)
        if not has_memory_optimized_ddl:
            has_memory_optimized_ddl = is_memory_optimized_ddl(ast)
        if errors:
            if folder == "table":
                raise MssqlDumpError(
                    f"{rel}: ScriptDom error {errors[0].Number} at line {errors[0].Line}; "
                    "table SQL must be parseable so batches can be routed safely.",
                )
            main.issues.add(
                f"ScriptDom error {errors[0].Number} at line {errors[0].Line}. Original SQL "
                "included unchanged.",
            )
            main.sql.append(source.sql)
            continue

        stage: dict[str, InstallStep] = {"main": main}
        has_table_triggers = folder in {"table", "view"}
        inline_trigger_names: set[str] = set()
        table_schema = schema
        table_name = ""
        table_entries: list[dict[str, Any]] = []
        table_column_names: set[str] = set()
        if folder == "table":
            table_schema, table_name = _table_identity(ast, sd, schema)
            table_entries = _table_constraint_entries(ast, sd)
            table_column_names = _table_column_names(ast, sd)
        for span in get_mssql_batch_span(sql, ast):
            batch = span.ast
            statements = list(batch.Statements)
            if not statements:
                continue
            groups: set[str] = set()
            if folder == "table":
                for statement in statements:
                    kind = statement.GetType().Name
                    ft_phase = full_text_phase(kind)
                    if not allowed_statement.match(kind) and not ft_phase:
                        main.issues.add(f"Unclassified schema statement: {kind}.")
                    if isinstance(
                        statement,
                        (sd.CreateTableStatement, sd.AlterTableAddTableElementStatement),
                    ):
                        definition = getattr(statement, "Definition", None)
                        if definition is not None and len(definition.ColumnDefinitions):
                            info = collect_ast(statement)
                            own_name = getattr(statement, "SchemaObjectName", None)
                            own_ids = (
                                [identifier.Value for identifier in own_name.Identifiers]
                                if own_name is not None
                                else []
                            )
                            own_schema = own_ids[-2] if len(own_ids) > 1 else table_schema
                            own_table = own_ids[-1] if own_ids else table_name
                            for reference in info.names:
                                parts = [identifier.Value for identifier in reference.Identifiers]
                                if len(parts) < 2:
                                    continue
                                if (
                                    len(parts) == 2
                                    and parts[0].casefold() == (own_schema or "").casefold()
                                    and parts[1].casefold() == own_table.casefold()
                                ):
                                    continue
                                table_column_refs.append((main, parts))
                            for index, target in enumerate(info.function_targets):
                                parts = [identifier.Value for identifier in target.Identifiers]
                                parts.append(info.functions[index])
                                table_column_refs.append((main, parts))
                    groups.update(
                        _table_statement_groups(
                            statement,
                            sd,
                            parser,
                            table_entries,
                            identifier_comparer,
                            table_schema,
                            table_name,
                            table_column_names,
                        ),
                    )
                groups.discard("set")
                if not groups:
                    group = "set"
                elif len(groups) == 1:
                    group = next(iter(groups))
                else:
                    raise MssqlDumpError(
                        f"Mixed table batch in '{rel}' combines {sorted(groups)}; split it into "
                        "separate GO batches before export.",
                    )
                trigger_names: list[str] = []
            else:
                for statement in statements:
                    kind = statement.GetType().Name
                    ft_phase = full_text_phase(kind)
                    if not allowed_statement.match(kind) and not ft_phase:
                        main.issues.add(f"Unclassified schema statement: {kind}.")
                    if kind == "CreateTableStatement":
                        constraints = list(statement.Definition.TableConstraints)
                        for column in statement.Definition.ColumnDefinitions:
                            constraints.extend(column.Constraints)
                        if any(
                            isinstance(item, sd.ForeignKeyConstraintDefinition)
                            for item in constraints
                        ):
                            main.issues.add(
                                "Inline foreign key needs a separate ALTER TABLE before this "
                                "table can be installed.",
                            )
                    if main.ddl_trigger:
                        group = "main"
                    elif kind == "PredicateSetStatement":
                        group = "set"
                    elif kind in {
                        "GrantStatement",
                        "DenyStatement",
                        "RevokeStatement",
                        "AlterRoleStatement",
                    }:
                        group = "security"
                    elif ft_phase == 2:
                        group = "fulltext"
                    elif (
                        kind == "AlterTableAddTableElementStatement"
                        and any(
                            isinstance(item, sd.ForeignKeyConstraintDefinition)
                            for item in statement.Definition.TableConstraints
                        )
                    ) or kind == "AlterTableConstraintModificationStatement":
                        group = "keys"
                    elif has_table_triggers and kind in {
                        "CreateTriggerStatement",
                        "AlterTableTriggerModificationStatement",
                        "EnableDisableTriggerStatement",
                    }:
                        group = "triggers"
                    elif kind == "ExecuteStatement":
                        group = (
                            "triggers"
                            if is_mssql_trigger_order_call(statement, parser)
                            else "properties"
                        )
                    else:
                        group = "main"
                    groups.add(group)
                if len(groups) != 1:
                    main.issues.add("Mixed SQL batch kept together; review execution order.")
                group = next(iter(groups)) if len(groups) == 1 else "main"
                trigger_names = get_trigger_batch_names(statements) if has_table_triggers else []
                if group == "main":
                    inline_trigger_names.update(name.casefold() for name in trigger_names)
            main.batches.append(
                InstallBatch(group, batch, span.text, span.start, span.has_go, trigger_names),
            )

        file_batches = list(main.batches)
        main.batches.clear()
        if folder == "table":
            _validate_table_plan(
                rel, file_batches, sd, identifier_comparer, table_schema, table_name
            )
        if inline_trigger_names:
            candidates = [batch for batch in file_batches if batch.group == "triggers"]
            previous_count = -1
            while "" not in inline_trigger_names and previous_count != len(inline_trigger_names):
                previous_count = len(inline_trigger_names)
                for batch in candidates:
                    names = {name.casefold() for name in batch.trigger_names}
                    if "" in names or inline_trigger_names & names:
                        inline_trigger_names.update(names)
            for batch in candidates:
                names = {name.casefold() for name in batch.trigger_names}
                if "" in inline_trigger_names or inline_trigger_names & names:
                    batch.group = "main"

        pending_sets: list[InstallBatch] = []
        for batch in file_batches:
            if batch.group == "set":
                pending_sets.append(batch)
                continue
            group = batch.group
            if group not in stage:
                new_step = InstallStep(path=rel, phase=group, schema=schema)
                new_step.source_rank = source.rank
                stage[group] = new_step
                nodes.append(new_step)
            step = stage[group]
            for setting in pending_sets:
                step.batches.append(setting)
            pending_sets.clear()
            step.batches.append(batch)
        for setting in pending_sets:
            main.batches.append(setting)

    if not nodes:
        raise MssqlDumpError("No SQL objects were supplied.")

    filegroup_warnings: set[str] = set()
    declared_names: list[_DeclaredName] = []
    for node in nodes:
        info = AstInfo()
        for batch in node.batches:
            collect_ast(batch.ast, info)
            _add_declared_name(declared_names, batch.ast.Statements, node.schema, node)
            for warning in get_sql_collation_warnings(batch.ast):
                node.issues.add(warning)
            for warning in get_filegroup_warnings(batch.ast.Statements):
                if warning not in filegroup_warnings:
                    filegroup_warnings.add(warning)
                    node.issues.add(warning)
        if diagnostic_context is not None and diagnostic_context.column_types:
            for join in info.joins:
                for warning in join_type_warnings(
                    join,
                    diagnostic_context.column_types,
                    source_database,
                    comparer,
                ):
                    node.issues.add(warning)
        for remote in info.remote:
            node.issues.add(f"External prerequisite: {remote}.")
        refs: list[list[str]] = []
        for reference in info.names:
            tokens = [identifier.Value for identifier in reference.Identifiers]
            if tokens:
                refs.append(tokens)
        for index, target in enumerate(info.function_targets):
            parts = [identifier.Value for identifier in target.Identifiers]
            parts.append(info.functions[index])
            refs.append(parts)
        for parts in refs:
            leaf = parts[-1]
            if (len(parts) == 1 and leaf in {"inserted", "deleted"}) or leaf.startswith(
                ("#", "@"),
            ):
                continue
            if len(parts) > 3 or (
                len(parts) == 3 and _compare_names(comparer, parts[0], source_database) != 0
            ):
                node.issues.add(f"External prerequisite: {'.'.join(parts)}.")
                continue
            if len(parts) == 3:
                uses_own_name = True
        for batch in node.batches:
            text = convert_mssql_self_reference_text(
                batch.text,
                batch.ast,
                batch.start,
                source_database,
                comparer,
            )
            if text != batch.text and node.phase == "main":
                node.unchanged = False
            if not batch.has_go:
                text = text.rstrip() + "\nGO\n"
            elif not text.endswith(("\n", "\r")):
                text += "\n"
            node.sql.append(text)

    for step, parts in table_column_refs:
        if len(parts) < 2:
            continue
        schema_part = parts[-2]
        object_part = parts[-1]
        matches = [
            entry
            for entry in declared_names
            if entry.scope in {"object", "type"}
            and _compare_names(identifier_comparer, entry.schema, schema_part) == 0
            and _compare_names(identifier_comparer, entry.base, object_part) == 0
        ]
        if matches and not any(
            entry.step.phase == "main" and entry.step.source_rank < step.source_rank
            for entry in matches
        ):
            raise MssqlDumpError(
                f"{step.path}: column-producing DDL depends on {parts[-2]}.{parts[-1]}, "
                "whose main object is not created earlier in the SMO source order.",
            )

    for warning_text, step in _case_distinct_name_warnings(declared_names):
        step.issues.add(warning_text)

    if database_permissions:
        permission_step = InstallStep(path="security/Database.sql", phase="main", schema="")
        permission_step.source_rank = 2147483647
        for permission in database_permissions:
            permission_step.sql.append(f"{permission}\nGO\n")
        nodes.append(permission_step)

    has_fulltext_index = any(
        full_text_phase(statement.GetType().Name) == 2
        for node in nodes
        for batch in node.batches
        for statement in batch.ast.Statements
    )
    phase_order = {
        "main": 0,
        "fulltext": 0,
        "keys": 1,
        "defer": 1,
        "triggers": 2,
        "properties": 3,
        "security": 4,
    }
    ordered = sorted(
        nodes,
        key=lambda node: (
            bool(node.ddl_trigger),
            phase_order[node.phase],
            node.source_rank,
            node.phase == "fulltext",
        ),
    )
    warnings = sorted(
        (node for node in ordered if node.issues),
        key=lambda node: (node.path, node.phase),
    )
    install_path = os.path.join(root, "Install.sql")
    report_path = os.path.join(root, report_name)
    settings_path = os.path.join(root, "database.settings")
    out: list[str] = [
        ":ON ERROR EXIT",
        f"-- Schema only. Included steps: {len(ordered)}. Steps with warnings: {len(warnings)}; "
        f"see {report_name}.",
    ]
    out.extend(get_mssql_install_preamble(has_memory_optimized_ddl, has_fulltext_index))

    writes: dict[str, str] = {}
    for _, file_group in _group_nodes_by_path(nodes):
        late = [node for node in file_group if node.phase != "main"]
        for node in file_group:
            if node.phase == "main":
                path = node.path
            elif node.phase == "defer":
                path = f"{node.path}.defer"
            else:
                base, _ = posixpath.splitext(node.path)
                path = f"{base}.{node.phase}.sql"
            absolute = os.path.join(root, path)
            body = "".join(node.sql).lstrip("\r\n")
            if node.phase == "main" and not late and node.unchanged and node.original:
                body = node.original
            writes[absolute] = body
            node.include_path = absolute

    for node in ordered:
        relative = os.path.relpath(node.include_path, root).replace("\\", "/")
        out.append(f':r "{relative}"')
        out.append("GO")
    if enabled_ddl_triggers:
        out.append("ENABLE TRIGGER " + ", ".join(enabled_ddl_triggers) + " ON DATABASE;")
        out.append("GO")
    if not has_memory_optimized_ddl and not has_fulltext_index:
        out.append("COMMIT TRANSACTION;")
        out.append("GO")

    report_lines: list[str] = [
        f"Source DB: {source_database}. Included steps: {len(ordered)}. Steps with warnings: "
        f"{len(warnings)}.",
        "Warnings are advisory. SQL Server determines the result of installation. External "
        "dependencies must be available. Literal and dynamic references are kept as written.",
    ]
    if qualified_references:
        report_lines.append(
            "Database-qualified references from the source catalog. Static self-references are "
            "shortened in the generated SQL.",
        )
        report_lines.extend(qualified_references)
    if diagnostic_context is not None:
        if diagnostic_context.notice:
            report_lines.append(diagnostic_context.notice)
        database_warning = legacy_collation_warning(diagnostic_context.collation)
        if database_warning:
            report_lines.append(f"Source database: {database_warning}")
    for node in warnings:
        for problem in sorted(node.issues):
            report_lines.append(f"{node.id}: {problem}")

    publish_order = [
        node.include_path for node in sorted(nodes, key=lambda node: node.phase == "main")
    ]
    report_newline = os.linesep
    writes[settings_path] = format_database_settings(diagnostic_context)
    writes[report_path] = report_newline.join(report_lines) + report_newline
    writes[install_path] = "\n".join(out) + "\n"
    for path in [*publish_order, settings_path, report_path, install_path]:
        parent = os.path.dirname(path)
        if parent:
            os.makedirs(parent, exist_ok=True)
        with open(path, "xb") as stream:
            stream.write(writes[path].encode("utf-8"))

    return InstallResult(
        install_path=install_path,
        warnings_report=report_path,
        planned=len(ordered),
        warning_count=len(warnings),
        ordered=[node.id for node in ordered],
        warnings=[(node.id, sorted(node.issues)) for node in warnings],
        portable_self_references=uses_own_name,
        batch_count=sum(len(node.sql) for node in ordered),
    )
