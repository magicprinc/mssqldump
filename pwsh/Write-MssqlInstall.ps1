# Copyright © 2026 Andrej Fink (magicprinc)

<#
.SYNOPSIS
Writes a schema package using the order supplied by live SQL Server metadata.
.DESCRIPTION
The exporter loads this file after connecting and passes the object definitions
and their order in memory. The writer emits the SQL files, report, and installer.
.NOTES
Install.sql targets a new, empty database and runs with Invoke-Sqlcmd as dbo.
Review warnings and external dependencies before installation. See README.md.
#>

#requires -Version 7.3
function ConvertTo-MssqlFileLabel([string]$Name) {
    $Name -replace '[<>:"/\\|?*\x00-\x1F]', '_'
}

function ConvertTo-MssqlIdentifier([string]$Name, $Parser) {
    if ($Name -cmatch '\A[\p{L}_][\p{L}\p{Nd}_@$#]*\z' -and $Parser.ValidateIdentifier($Name)) { return $Name }
    '[' + $Name.Replace(']', ']]') + ']'
}

function Get-MssqlFullTextPhase([string]$StatementType) {
    switch -Regex ($StatementType) {
        '^(Create|Alter)FullTextIndexStatement$' { 2; break }
        '^(Create|Alter)(FullTextCatalog|FullTextStopList|SearchPropertyList)Statement$' { 1; break }
        default { 0 }
    }
}

function Get-MssqlFilegroupWarning($Statements) {
    foreach ($statement in $Statements) {
        $filegroups = if ($statement -is [Microsoft.SqlServer.TransactSql.ScriptDom.CreatePartitionSchemeStatement]) {
            $statement.FileGroups
        } else {
            if ($statement -is [Microsoft.SqlServer.TransactSql.ScriptDom.CreateTableStatement] -and
                $statement.TextImageOn -and $statement.TextImageOn.Value -ine 'default') {
                $statement.TextImageOn
            }
            $definitions = @(
                $statement
                if ($statement.PSObject.Properties['Definition'] -and $statement.Definition -is [Microsoft.SqlServer.TransactSql.ScriptDom.TableDefinition]) {
                    $statement.Definition.TableConstraints
                    $statement.Definition.Indexes
                    foreach ($column in $statement.Definition.ColumnDefinitions) { $column.Constraints }
                }
            )
            foreach ($definition in $definitions) {
                if (!$definition.PSObject.Properties['OnFileGroupOrPartitionScheme']) { continue }
                $placement = $definition.OnFileGroupOrPartitionScheme
                if ($placement -and !$placement.PartitionSchemeColumns.Count -and $placement.Name.Value -ine 'default') {
                    $placement.Name
                }
            }
        }
        foreach ($filegroup in $filegroups) {
            if ($filegroup.Value -ine 'PRIMARY') { "Required filegroup: $($filegroup.Value)." }
        }
    }
}

function Get-MssqlLegacyCollationWarning([string]$Name, [int]$Line) {
    $candidate = switch ($Name) {
        'SQL_Latin1_General_CP1_CI_AS' { 'Latin1_General_100_CI_AS_SC' }
        'Cyrillic_General_CI_AS' { 'Cyrillic_General_100_CI_AS_SC' }
        'Cyrillic_General_CS_AS' { 'Cyrillic_General_100_CS_AS_SC' }
    }
    if (!$candidate -and $Name -notlike 'SQL_*') { return }
    $location = if ($Line) { " (line $Line)" }else { '' }
    if ($candidate) {
        "Legacy collation: $Name$location. Consider $candidate after checking comparison and sort behavior."
    } else {
        "Legacy collation: $Name$location. Review a Windows collation with the same locale, code page and sensitivity."
    }
}

function Get-MssqlSqlCollationWarning($Ast) {
    foreach ($token in [MssqlInstallAstVisitor]::CollationTokens($Ast)) {
        Get-MssqlLegacyCollationWarning -Name $token.Text.Trim([char[]]'[]"') -Line $token.Line
    }
}

function Get-MssqlJoinTypeWarning($Joins, $ColumnTypes, [string]$SourceDatabase, $DatabaseNameComparer) {
    if (!$ColumnTypes -or !$ColumnTypes.Count) { return }
    foreach ($join in $Joins) {
        [MssqlInstallAstVisitor]::JoinTypeWarnings($join, $ColumnTypes, $SourceDatabase, $DatabaseNameComparer)
    }
}

function Add-MssqlDeclaredName($Names, $Statements, [string]$DefaultSchema, $Step) {
    foreach ($statement in $Statements) {
        $kind = $statement.GetType().Name
        $name = switch -Regex ($kind) {
            '^Create(OrAlter)?ProcedureStatement$' { $statement.ProcedureReference.Name }
            '^Create(OrAlter)?ViewStatement$|^CreateTableStatement$' { $statement.SchemaObjectName }
            '^Create(OrAlter)?TriggerStatement$' { if ($statement.TriggerObject.Name) { $statement.Name } }
            '^Create(OrAlter)?FunctionStatement$|^Create(TypeTable|TypeUddt|TypeUdt|Synonym|Sequence)Statement$' { $statement.Name }
            '^CreateSchemaStatement$' { $statement.Name }
        }
        if (!$name) { continue }
        if ($kind -eq 'CreateSchemaStatement') {
            $scope = 'schema'
            $declaredSchema = ''
            $baseValue = [string]$name.Value
            $qualified = '[' + $name.Value.Replace(']', ']]') + ']'
            if ($name.Value -ieq 'dbo' -and $name.Value -cne 'dbo') {
                $null = $Step.Issues.Add("Schema $qualified differs from built-in [dbo] only by case. Use a case-sensitive target and avoid this schema name in new databases.")
            }
        } else {
            $scope = if ($kind -like 'CreateType*') { 'type' }else { 'object' }
            $schema = if ($name.SchemaIdentifier) { $name.SchemaIdentifier.Value }
            elseif ($kind -like '*TriggerStatement' -and $statement.TriggerObject.Name.SchemaIdentifier) { $statement.TriggerObject.Name.SchemaIdentifier.Value }
            elseif ($DefaultSchema) { $DefaultSchema }else { 'dbo' }
            $declaredSchema = [string]$schema
            $baseValue = [string]$name.BaseIdentifier.Value
            $qualified = '[' + $schema.Replace(']', ']]') + '].[' + $name.BaseIdentifier.Value.Replace(']', ']]') + ']'
        }
        $Names.Add([pscustomobject]@{Key = $scope + $qualified.ToUpperInvariant(); Name = $qualified; Step = $Step; Scope = $scope; Schema = $declaredSchema; Base = $baseValue })
    }
}

function Get-MssqlCaseDistinctNameWarning($Names) {
    foreach ($group in ($Names | Group-Object -Property Key -CaseSensitive)) {
        $spellings = @($group.Group.Name | Sort-Object -CaseSensitive -Unique)
        if ($spellings.Count -gt 1) {
            [pscustomobject]@{Text = "These names may collide under a case-insensitive target collation: $($spellings -join ', ')."; Step = $group.Group[0].Step }
        }
    }
}

function Test-MssqlMemoryOptimizedDdl($Ast) {
    foreach ($stmt in $Ast.Batches.Statements) {
        if ($stmt -is [Microsoft.SqlServer.TransactSql.ScriptDom.CreateTableStatement] -or
            $stmt -is [Microsoft.SqlServer.TransactSql.ScriptDom.CreateTypeTableStatement]) {
            if (@($stmt.Options | Where-Object { $_.OptionKind -eq 'MemoryOptimized' -and $_.OptionState -eq 'On' }).Count) { return $true }
        }
    }
    return $false
}

function Get-MssqlInstallPreamble([bool]$MemoryOptimized, [bool]$FullText) {
    if ($MemoryOptimized -or $FullText) {
        $kind = if ($MemoryOptimized) { 'memory-optimized' }else { 'Full-Text' }
        "IF @@TRANCOUNT <> 0 THROW 51002, 'Run the $kind installation outside a transaction.', 1;"
        'SET IMPLICIT_TRANSACTIONS OFF;'
    }
    "IF ISNULL(USER_NAME(), N'') <> N'dbo' THROW 51001, 'Run as the owner (dbo) of the empty target database.', 1;"
    "IF DB_ID() <= 4 OR EXISTS (SELECT 1 FROM sys.objects WHERE is_ms_shipped=0) OR EXISTS (SELECT 1 FROM sys.types WHERE is_user_defined=1) THROW 51000, 'Select an empty, non-system target database.', 1;"
    if ($MemoryOptimized) {
        "IF NOT EXISTS (SELECT 1 FROM sys.filegroups AS fg JOIN sys.database_files AS f ON f.data_space_id=fg.data_space_id WHERE fg.type='FX' AND f.state=0) THROW 51003, 'Prepare a MEMORY_OPTIMIZED_DATA filegroup with an online container in the target database.', 1;"
    }
    if ($MemoryOptimized -or $FullText) {
        'SET NOCOUNT ON; SET XACT_ABORT ON;'
    } else {
        'SET NOCOUNT ON; SET XACT_ABORT ON; BEGIN TRANSACTION;'
    }
    'GO'
}

# Load the SQL parser once per PowerShell session.
function Initialize-MssqlInstallParser([string]$ScriptDomPath) {
    if ('MssqlInstallAstVisitor' -as [type]) { return }
    Add-Type -LiteralPath $ScriptDomPath
    Add-Type -ReferencedAssemblies @($ScriptDomPath, (Join-Path $PSHOME 'ref\System.Collections.dll')) -CompilerOptions '/nowarn:1701' -TypeDefinition @'
using System.Collections.Generic;
using Microsoft.SqlServer.TransactSql.ScriptDom;
// Collect references and JOINs for reporting and portable SQL.
public sealed class MssqlInstallAstVisitor : TSqlFragmentVisitor {
 public readonly List<SchemaObjectName> Names = new List<SchemaObjectName>();
 public readonly List<MultiPartIdentifier> FunctionTargets = new List<MultiPartIdentifier>();
 public readonly List<MultiPartIdentifier> QualifiedColumns = new List<MultiPartIdentifier>();
 public readonly List<QualifiedJoin> Joins = new List<QualifiedJoin>();
 public override void ExplicitVisit(QualifiedJoin n) { Joins.Add(n); base.ExplicitVisit(n); }
 public static IEnumerable<TSqlParserToken> CollationTokens(TSqlFragment fragment) {
     var tokens = fragment.ScriptTokenStream;
     for (int i = fragment.FirstTokenIndex; i >= 0 && i < fragment.LastTokenIndex; i++) {
         if (tokens[i].TokenType != TSqlTokenType.Collate) continue;
         TSqlParserToken name;
         do { name = tokens[++i]; }
         while (i < fragment.LastTokenIndex && (name.TokenType == TSqlTokenType.WhiteSpace ||
                name.TokenType == TSqlTokenType.SingleLineComment || name.TokenType == TSqlTokenType.MultilineComment));
         if (name.TokenType == TSqlTokenType.Identifier || name.TokenType == TSqlTokenType.QuotedIdentifier) yield return name;
     }
 }
 private static string QuoteIdentifier(string value) { return "[" + value.Replace("]", "]]") + "]"; }
 public static string ColumnKey(string schema, string table, string column) {
     return QuoteIdentifier(schema) + "." + QuoteIdentifier(table) + "." + QuoteIdentifier(column);
 }
 private static string JoinTableKey(string schema, string table) {
     return schema + "\0" + table;
 }
 private static void AddJoinAlias(TableReference reference, Dictionary<string, NamedTableReference> aliases, string sourceDatabase, IComparer<string> databaseNames) {
     if (reference is JoinTableReference nested) {
         AddJoinAlias(nested.FirstTableReference, aliases, sourceDatabase, databaseNames);
         AddJoinAlias(nested.SecondTableReference, aliases, sourceDatabase, databaseNames);
         return;
     }
     if (reference is JoinParenthesisTableReference parenthesized) {
         AddJoinAlias(parenthesized.Join, aliases, sourceDatabase, databaseNames);
         return;
     }
     var named = reference as NamedTableReference;
     var aliased = reference as TableReferenceWithAlias;
     string spelling = aliased?.Alias?.Value ?? named?.SchemaObject?.BaseIdentifier?.Value;
     if (spelling == null) return;
     var name = named?.SchemaObject;
     bool local = name?.Identifiers.Count == 2 ||
         (name?.Identifiers.Count == 3 && !string.IsNullOrEmpty(name.SchemaIdentifier?.Value) &&
          databaseNames.Compare(name.DatabaseIdentifier?.Value, sourceDatabase) == 0);
     aliases[spelling] = !aliases.ContainsKey(spelling) && local ? named : null;
     if (aliased?.Alias == null && name?.SchemaIdentifier != null) {
         string qualified = JoinTableKey(name.SchemaIdentifier.Value, spelling);
         aliases[qualified] = !aliases.ContainsKey(qualified) && local ? named : null;
     }
 }
 private static IEnumerable<BooleanComparisonExpression> JoinEqualities(BooleanExpression expression) {
     if (expression is BooleanComparisonExpression comparison && comparison.ComparisonType == BooleanComparisonType.Equals) {
         yield return comparison;
     } else if (expression is BooleanBinaryExpression binary) {
         foreach (var item in JoinEqualities(binary.FirstExpression)) yield return item;
         foreach (var item in JoinEqualities(binary.SecondExpression)) yield return item;
     } else if (expression is BooleanParenthesisExpression group) {
         foreach (var item in JoinEqualities(group.Expression)) yield return item;
     } else if (expression is BooleanNotExpression negated) {
         foreach (var item in JoinEqualities(negated.Expression)) yield return item;
     }
 }
 private static string JoinColumnType(ScalarExpression operand, Dictionary<string, NamedTableReference> aliases,
                                      Dictionary<string, string> columnTypes, string sourceDatabase, IComparer<string> databaseNames, out string reference) {
     reference = null;
     var parts = (operand as ColumnReferenceExpression)?.MultiPartIdentifier?.Identifiers;
     if (parts == null || parts.Count < 2 || parts.Count > 4) return null;
     if (parts.Count == 4 && databaseNames.Compare(parts[0].Value, sourceDatabase) != 0) return null;
     int qualifier = parts.Count - 2;
     string tableKey = qualifier > 0 ? JoinTableKey(parts[qualifier - 1].Value, parts[qualifier].Value) : parts[qualifier].Value;
     if (!aliases.TryGetValue(tableKey, out var table) || table == null) return null;
     var name = table.SchemaObject;
     string column = parts[qualifier + 1].Value;
     reference = parts[qualifier].Value + "." + column;
     if (qualifier > 0) reference = parts[qualifier - 1].Value + "." + reference;
     string key = ColumnKey(name.SchemaIdentifier.Value, name.BaseIdentifier.Value, column);
     return columnTypes.TryGetValue(key, out var type) ? type : null;
 }
 public static IEnumerable<string> JoinTypeWarnings(QualifiedJoin join, Dictionary<string, string> columnTypes, string sourceDatabase, IComparer<string> databaseNames) {
     var aliases = new Dictionary<string, NamedTableReference>(System.StringComparer.Ordinal);
     AddJoinAlias(join, aliases, sourceDatabase, databaseNames);
     foreach (var equality in JoinEqualities(join.SearchCondition)) {
         string left = JoinColumnType(equality.FirstExpression, aliases, columnTypes, sourceDatabase, databaseNames, out var leftColumn);
         string right = JoinColumnType(equality.SecondExpression, aliases, columnTypes, sourceDatabase, databaseNames, out var rightColumn);
         if (left != null && right != null && left != right) {
             yield return $"JOIN type mismatch: {leftColumn} ({left}) = {rightColumn} ({right}) at line {equality.StartLine}. SQL Server may convert a column implicitly.";
         }
     }
 }
 public readonly List<ExecuteInsertSource> InsertExecutions = new List<ExecuteInsertSource>();
 public readonly List<string> Functions = new List<string>();
 public readonly List<string> Remote = new List<string>();
 public readonly List<SchemaObjectName> Sequences = new List<SchemaObjectName>();
 public override void ExplicitVisit(NextValueForExpression n) { if (n.SequenceName != null) Sequences.Add(n.SequenceName); base.ExplicitVisit(n); }
 // These references require an external database, linked server or cross-database object.
 public override void ExplicitVisit(OpenQueryTableReference n) { Remote.Add("Linked server: " + n.LinkedServer.Value); base.ExplicitVisit(n); }
 public override void ExplicitVisit(ExecuteSpecification n) { if(n.LinkedServer != null) Remote.Add("Linked server: " + n.LinkedServer.Value); base.ExplicitVisit(n); }
 public override void ExplicitVisit(OpenRowsetTableReference n) { Remote.Add("OPENROWSET provider; review outside this database"); base.ExplicitVisit(n); }
 public override void ExplicitVisit(AdHocTableReference n) { Remote.Add("OPENDATASOURCE provider; review outside this database"); base.ExplicitVisit(n); }
 public override void ExplicitVisit(BulkOpenRowset n) { Remote.Add("OPENROWSET BULK file; review outside this database"); base.ExplicitVisit(n); }
 // Keep reference offsets for removing static source-database qualifiers.
 public override void ExplicitVisit(SchemaObjectName n) { Names.Add(n); base.ExplicitVisit(n); }
 public override void ExplicitVisit(ColumnReferenceExpression n) {
     if (n.MultiPartIdentifier?.Identifiers.Count == 4) QualifiedColumns.Add(n.MultiPartIdentifier);
     base.ExplicitVisit(n);
 }
 public override void ExplicitVisit(ExecuteInsertSource n) { InsertExecutions.Add(n); base.ExplicitVisit(n); }
 // Record the qualified name of a function call separately.
 public override void ExplicitVisit(FunctionCall n) {
  var t = n.CallTarget as MultiPartIdentifierCallTarget;
  if (t != null) { FunctionTargets.Add(t.MultiPartIdentifier); Functions.Add(n.FunctionName.Value); }
  base.ExplicitVisit(n);
 }
}
'@
}

function Read-MssqlInstallSql([string]$Sql, $Parser, [ref]$Errors) {
    $ast = $Parser.Parse([IO.StringReader]::new($Sql), $Errors)
    if (!$Errors.Value.Count) { return $ast }
    $tokens = $ast.ScriptTokenStream
    $trivia = @('WhiteSpace', 'SingleLineComment', 'MultilineComment')
    # ScriptDom rejects this INSERT EXEC option. Keep offsets and the original SQL.
    $analysis = $Sql
    $expectedEnds = [Collections.Generic.HashSet[int]]::new()
    foreach ($errorItem in $Errors.Value) {
        if ($errorItem.Number -ne 46010) { return $ast }
        $option = @($tokens | Where-Object Offset -EQ $errorItem.Offset)[0]
        if ($option.TokenType -ne 'Identifier' -or $option.Text -ine 'RECOMPILE') { return $ast }
        $index = $tokens.IndexOf($option) - 1
        while ($index -ge 0 -and $tokens[$index].TokenType -in $trivia) { $index-- }
        if ($index -lt 0 -or $tokens[$index].TokenType -ne 'With') { return $ast }
        $with = $tokens[$index]
        do { $index-- } while ($index -ge 0 -and $tokens[$index].TokenType -in $trivia)
        if ($index -lt 0) { return $ast }
        $null = $expectedEnds.Add($tokens[$index].Offset + $tokens[$index].Text.Length)
        foreach ($token in $with, $option) {
            $analysis = $analysis.Remove($token.Offset, $token.Text.Length).Insert($token.Offset, ' ' * $token.Text.Length)
        }
    }
    $remaining = $null
    $candidate = $Parser.Parse([IO.StringReader]::new($analysis), [ref]$remaining)
    if ($remaining.Count) { return $ast }
    $visitor = [MssqlInstallAstVisitor]::new()
    $candidate.Accept($visitor)
    foreach ($execution in $visitor.InsertExecutions) {
        $null = $expectedEnds.Remove($execution.StartOffset + $execution.FragmentLength)
    }
    if (!$expectedEnds.Count) { $Errors.Value = $remaining; return $candidate }
    return $ast
}

function ConvertTo-MssqlScopedPermission([string]$Sql, $Parser, $Principals) {
    if ($Sql -notmatch '\A\s*(?:GRANT|DENY|REVOKE)\b') { return $Sql }
    $errors = $null
    $tree = Read-MssqlInstallSql -Sql $Sql -Parser $Parser -Errors ([ref]$errors)
    $statements = @($tree.Batches.Statements)
    if ($errors.Count -or $statements.Count -ne 1 -or !$statements[0].Principals.Count) {
        throw 'SMO returned a permission statement whose grantee scope could not be verified.'
    }
    $kept = 0
    foreach ($principal in $statements[0].Principals) {
        $name = if ($principal.Identifier) { $principal.Identifier.Value } else { [string]$principal.PrincipalType }
        if (!$Principals -or $Principals.Contains($name) -or $name -ieq 'public') { $kept++ }
    }
    if (!$kept) { return }
    if ($kept -ne $statements[0].Principals.Count) { throw 'SMO combined roles and users in one permission statement.' }
    $grantor = $statements[0].AsClause
    if ($grantor -and $grantor.Value -cne 'dbo') {
        if (!$Principals) {
            throw 'Delegated object permissions require explicit grant ordering. Use -Security None for a package without permissions.'
        }
        return $Sql.Remove($grantor.StartOffset, $grantor.FragmentLength).Insert($grantor.StartOffset, 'dbo')
    }
    return $Sql
}

function Get-MssqlUnqualifiedModuleName($Ast) {
    foreach ($stmt in $Ast.Batches.Statements) {
        $name = switch -Regex ($stmt.GetType().Name) {
            '^Create(OrAlter)?ProcedureStatement$' { $stmt.ProcedureReference.Name }
            '^Create(OrAlter)?ViewStatement$' { $stmt.SchemaObjectName }
            '^Create(OrAlter)?FunctionStatement$' { $stmt.Name }
            '^Create(OrAlter)?TriggerStatement$' { if ($stmt.TriggerObject.Name) { $stmt.Name } }
        }
        if ($name -and $name.Identifiers.Count -eq 1) { $name.Identifiers[0] }
    }
}

function Convert-MssqlSelfReferenceText([string]$Sql, $Ast, [int]$Origin, [string]$SourceDatabase, $DatabaseNameComparer = [StringComparer]::OrdinalIgnoreCase) {
    $visitor = [MssqlInstallAstVisitor]::new()
    $Ast.Accept($visitor)
    $prefixes = @(
        foreach ($reference in $visitor.Names) {
            $ids = $reference.Identifiers
            if ($ids.Count -eq 3 -and $DatabaseNameComparer.Compare($ids[0].Value, $SourceDatabase) -eq 0) {
                [pscustomobject]@{First = $ids[0]; Next = if ($ids[1].Value) { $ids[1] }else { $ids[2] } }
            }
        }
        foreach ($target in $visitor.FunctionTargets) {
            $ids = $target.Identifiers
            if ($ids.Count -eq 2 -and $DatabaseNameComparer.Compare($ids[0].Value, $SourceDatabase) -eq 0) {
                [pscustomobject]@{First = $ids[0]; Next = $ids[1] }
            }
        }
        foreach ($column in $visitor.QualifiedColumns) {
            $ids = $column.Identifiers
            if ($DatabaseNameComparer.Compare($ids[0].Value, $SourceDatabase) -eq 0 -and $ids[1].Value -and $ids[2].Value -and $ids[3].Value) {
                [pscustomobject]@{First = $ids[0]; Next = $ids[1] }
            }
        }
    )
    $edits = @{}
    foreach ($prefix in $prefixes) {
        $start = $prefix.First.StartOffset - $Origin
        $end = $prefix.Next.StartOffset - $Origin
        $trivia = $(for ($i = $prefix.First.LastTokenIndex + 1; $i -lt $prefix.Next.FirstTokenIndex; $i++) {
                $token = $Ast.ScriptTokenStream[$i]
                if ($token.TokenType -ne 'Dot') { $token.Text }
            }) -join ''
        if (!$trivia -and $start -gt 0 -and $Sql[$start - 1] -match '[\w@#$]' -and $Sql[$end] -match '[\w@#$]') {
            $trivia = ' '
        }
        $edits[$start] = [pscustomobject]@{Length = $end - $start; Text = $trivia }
    }
    # Process offsets from the end to preserve SQL and string literals.
    foreach ($start in ($edits.Keys | Sort-Object -Descending)) {
        $edit = $edits[$start]
        $Sql = $Sql.Remove($start, $edit.Length).Insert($start, $edit.Text)
    }
    return $Sql
}

function Get-MssqlTriggerBatchName($Statements) {
    foreach ($statement in $Statements) {
        if ($statement -is [Microsoft.SqlServer.TransactSql.ScriptDom.TriggerStatementBody]) {
            $statement.Name.BaseIdentifier.Value
        } elseif ($statement -is [Microsoft.SqlServer.TransactSql.ScriptDom.EnableDisableTriggerStatement] -or
            $statement -is [Microsoft.SqlServer.TransactSql.ScriptDom.AlterTableTriggerModificationStatement]) {
            if ($statement.All) { ''; continue }
            foreach ($name in $statement.TriggerNames) {
                if ($name -is [Microsoft.SqlServer.TransactSql.ScriptDom.Identifier]) { $name.Value }
                else { $name.BaseIdentifier.Value }
            }
        }
    }
}

function Get-MssqlInlineGraphIndexSql($Index, [string]$Sql) {
    $options = @(foreach ($option in $Index.IndexOptions) {
            if ($option.OptionKind -in 'SortInTempDB', 'DropExisting', 'Online') {
                if ($option.OptionState -ne 'Off') { return }
                continue
            }
            if ($option.OptionKind -notin 'PadIndex', 'FillFactor', 'IgnoreDupKey', 'StatisticsNoRecompute',
                'StatisticsIncremental', 'AllowRowLocks', 'AllowPageLocks', 'OptimizeForSequentialKey', 'DataCompression') { return }
            $Sql.Substring($option.StartOffset, $option.FragmentLength)
        })
    $name = $Sql.Substring($Index.Name.StartOffset, $Index.Name.FragmentLength)
    $column = $Index.Columns[0]
    $key = $Sql.Substring($column.StartOffset, $column.FragmentLength)
    $suffix = if ($options.Count) { ' WITH (' + ($options -join ', ') + ')' }else { '' }
    $placement = $Index.OnFileGroupOrPartitionScheme
    if ($placement) {
        $suffix += ' ON ' + $Sql.Substring($placement.StartOffset, $placement.FragmentLength)
    }
    $include = if ($Index.IncludeColumns.Count) {
        ' INCLUDE (' + (($Index.IncludeColumns | ForEach-Object { $Sql.Substring($_.StartOffset, $_.FragmentLength) }) -join ', ') + ')'
    } else { '' }
    $kind = if ($Index.Clustered) { 'CLUSTERED' }else { 'NONCLUSTERED' }
    "INDEX $name UNIQUE $kind ($key)$include$suffix"
}

function Convert-MssqlGraphIndex([string[]]$Batches, $Parser) {
    $tables = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
    $edits = [Collections.Generic.List[object]]::new()
    for ($i = 0; $i -lt $Batches.Count; $i++) {
        $sql = $Batches[$i]
        if ($sql -notmatch '\bAS\s+(?:NODE|EDGE)\b|\$(?:node|edge)_id\b') { continue }
        $errors = $null
        $ast = Read-MssqlInstallSql -Sql $sql -Parser $Parser -Errors ([ref]$errors)
        if ($errors.Count) { continue }
        foreach ($stmt in $ast.Batches.Statements) {
            if ($stmt -is [Microsoft.SqlServer.TransactSql.ScriptDom.CreateTableStatement] -and ($stmt.AsNode -or $stmt.AsEdge) -and
                $stmt.SchemaObjectName.Identifiers.Count -eq 2 -and $stmt.Definition) {
                $key = $stmt.SchemaObjectName.Identifiers.Value -join [char]0
                $identity = if ($stmt.AsNode) { 'PseudoColumnGraphNodeId' }else { 'PseudoColumnGraphEdgeId' }
                $inline = @($stmt.Definition.Indexes | Where-Object Unique) + @($stmt.Definition.TableConstraints | Where-Object {
                        $_ -is [Microsoft.SqlServer.TransactSql.ScriptDom.UniqueConstraintDefinition]
                    })
                if (!($inline | Where-Object { $_.Columns.Count -eq 1 -and $_.Columns[0].Column.ColumnType -eq $identity })) {
                    $tables[$key] = [pscustomobject]@{
                        Batch = $i; Offset = $stmt.Definition.StartOffset + $stmt.Definition.FragmentLength; Identity = $identity
                        Columns = @($stmt.Definition.ColumnDefinitions | ForEach-Object { $_.ColumnIdentifier.Value })
                    }
                }
            } elseif ($stmt -is [Microsoft.SqlServer.TransactSql.ScriptDom.CreateIndexStatement] -and $stmt.Unique -and
                $stmt.Columns.Count -eq 1 -and !$stmt.FilterPredicate -and
                !$stmt.FileStreamOn -and $stmt.OnName.Identifiers.Count -eq 2) {
                $key = $stmt.OnName.Identifiers.Value -join [char]0
                if (!$tables.ContainsKey($key) -or $stmt.Columns[0].Column.ColumnType -ne $tables[$key].Identity) { continue }
                $table = $tables[$key]
                # An INCLUDE column added by a later ALTER TABLE is unavailable in CREATE TABLE.
                if ($stmt.IncludeColumns | Where-Object { $_.ColumnType -eq 'Regular' -and [Array]::IndexOf($table.Columns, $_.MultiPartIdentifier.Identifiers[-1].Value) -lt 0 }) { continue }
                $clause = Get-MssqlInlineGraphIndexSql -Index $stmt -Sql $sql
                if (!$clause) { continue }
                # SQL Server generates its own unique graph index if CREATE TABLE has none.
                $edits.Add([pscustomobject]@{ Batch = $table.Batch; Offset = $table.Offset; Length = 0; Text = ", $clause" })
                $edits.Add([pscustomobject]@{ Batch = $i; Offset = $stmt.StartOffset; Length = $stmt.FragmentLength; Text = '' })
                $null = $tables.Remove($key)
            }
        }
    }
    foreach ($group in ($edits | Group-Object Batch)) {
        $index = $group.Group[0].Batch
        $sql = $Batches[$index]
        foreach ($edit in ($group.Group | Sort-Object Offset -Descending)) {
            $sql = $sql.Remove($edit.Offset, $edit.Length).Insert($edit.Offset, $edit.Text)
        }
        $Batches[$index] = $sql
    }
    $Batches
}

function Get-MssqlBatchSpan([string]$Sql, $Ast) {
    $batches = @($Ast.Batches | Where-Object { $_.Statements.Count })
    $separators = @($Ast.ScriptTokenStream | Where-Object TokenType -EQ 'Go')
    $separator = 0
    $start = 0
    for ($i = 0; $i -lt $batches.Count; $i++) {
        $batch = $batches[$i]
        $batchEnd = $batch.StartOffset + $batch.FragmentLength
        while ($separator -lt $separators.Count -and $separators[$separator].Offset -lt $batchEnd) { $separator++ }
        $hasGo = $separator -lt $separators.Count
        $end = $Sql.Length
        if ($hasGo -and $i -lt $batches.Count - 1) {
            $lineEnd = $Sql.IndexOfAny([char[]]"`r`n", $separators[$separator].Offset)
            $end = $lineEnd + 1
            if ($Sql[$lineEnd] -eq [char]13 -and $end -lt $Sql.Length -and $Sql[$end] -eq [char]10) { $end++ }
        }
        [pscustomobject]@{Ast = $batch; Start = $start; Text = $Sql.Substring($start, $end - $start); HasGo = $hasGo }
        $start = $end
    }
}
# Keep logical step identities independent of the paths of separated batches.
function ConvertTo-MssqlInstallStep([string]$Path, [string]$Phase, [string]$Schema) {
    [pscustomobject]@{
        Id="$Path#$Phase"; Path=$Path; Phase=$Phase; Schema=$Schema
        Issues  =[Collections.Generic.HashSet[string]]::new()
        Sql     =[Collections.Generic.List[string]]::new()
        Batches =[Collections.Generic.List[object]]::new()
        IncludePath=''; Unchanged=$true; Original=''; SourceRank=0; DdlTrigger=$false
    }
}

function Test-MssqlTriggerOrderCall($Statement, $Parser) {
    $spec = $Statement.ExecuteSpecification
    if ($spec.Variable -or $spec.ExecuteContext -or $Statement.Options.Count) { return }
    $entity = $spec.ExecutableEntity
    if ($entity -isnot [Microsoft.SqlServer.TransactSql.ScriptDom.ExecutableProcedureReference]) { return }
    $procedure = $entity.ProcedureReference.ProcedureReference
    if (!$procedure) { return }
    $name = $procedure.Name
    if ($spec.LinkedServer -or !$name -or $name.Identifiers.Count -gt 2 -or
        ($name.Identifiers.Count -eq 2 -and $name.SchemaIdentifier.Value -ine 'sys') -or
        $procedure.FragmentLength -ne $name.FragmentLength -or $name.BaseIdentifier.Value -ine 'sp_settriggerorder') { return }

    $arguments = @{}
    foreach ($parameter in $entity.Parameters) {
        if (!$parameter.Variable -or $parameter.IsOutput) { return }
        $key = $parameter.Variable.Name
        if ($key -notin '@triggername', '@order', '@stmttype', '@namespace' -or $arguments.ContainsKey($key)) { return }
        $arguments[$key] = $parameter.ParameterValue
    }
    if ($arguments['@triggername'] -isnot [Microsoft.SqlServer.TransactSql.ScriptDom.StringLiteral] -or
        ($arguments.ContainsKey('@namespace') -and $arguments['@namespace'] -isnot [Microsoft.SqlServer.TransactSql.ScriptDom.NullLiteral]) -or
        $arguments['@order'] -isnot [Microsoft.SqlServer.TransactSql.ScriptDom.StringLiteral] -or
        $arguments['@order'].Value -notin 'First', 'Last', 'None' -or
        $arguments['@stmttype'] -isnot [Microsoft.SqlServer.TransactSql.ScriptDom.StringLiteral] -or
        $arguments['@stmttype'].Value -notin 'INSERT', 'UPDATE', 'DELETE') { return }

    $value = $arguments['@triggername'].Value.Trim()
    if (!$value) { return }
    $errors = $null
    $trigger = $Parser.ParseSchemaObjectName([IO.StringReader]::new($value), [ref]$errors)
    if (!$errors.Count -and $trigger -and $trigger.FragmentLength -eq $value.Length -and
        $trigger.Identifiers.Count -le 2 -and !($trigger.Identifiers | Where-Object { !$_.Value })) { $true }
}

function Test-MssqlExternalReference($Fragment, $ColumnNames, $Comparer) {
    $visitor = [MssqlInstallAstVisitor]::new()
    $Fragment.Accept($visitor)
    if ($visitor.Remote.Count -gt 0 -or $visitor.Sequences.Count -gt 0) { return $true }
    foreach ($target in $visitor.FunctionTargets) {
        $ids = @($target.Identifiers | ForEach-Object Value)
        if ($ids.Count -eq 1 -and $ColumnNames -and @($ColumnNames | Where-Object { $Comparer.Compare($_, $ids[0]) -eq 0 }).Count) { continue }
        return $true
    }
    return $false
}

function Test-MssqlExternalFunctionReference($Fragment) {
    return (Test-MssqlExternalReference -Fragment $Fragment -ColumnNames @() -Comparer ([StringComparer]::OrdinalIgnoreCase))
}

function Get-MssqlConstraintDefinitionPhase($Constraint, $ColumnNames = @(), $Comparer = [StringComparer]::OrdinalIgnoreCase) {
    $kind = $Constraint.GetType().Name
    if ($kind -in 'ForeignKeyConstraintDefinition', 'GraphConnectionConstraintDefinition') {
        return [pscustomobject]@{ Phase = 'defer'; Eligible = $true }
    }
    if ($kind -eq 'CheckConstraintDefinition') {
        $phase = if (Test-MssqlExternalReference -Fragment $Constraint -ColumnNames $ColumnNames -Comparer $Comparer) { 'defer' } else { 'main' }
        return [pscustomobject]@{ Phase = $phase; Eligible = $true }
    }
    if ($kind -eq 'DefaultConstraintDefinition') {
        $phase = if (Test-MssqlExternalReference -Fragment $Constraint -ColumnNames $ColumnNames -Comparer $Comparer) { 'defer' } else { 'main' }
        return [pscustomobject]@{ Phase = $phase; Eligible = $false }
    }
    if ($kind -in 'UniqueConstraintDefinition', 'NullableConstraintDefinition') {
        return [pscustomobject]@{ Phase = 'main'; Eligible = $false }
    }
    return [pscustomobject]@{ Phase = 'defer'; Eligible = $false }
}

function Get-MssqlConstraintName($Constraint) {
    if ($Constraint.PSObject.Properties['ConstraintIdentifier'] -and $Constraint.ConstraintIdentifier) {
        return [string]$Constraint.ConstraintIdentifier.Value
    }
    return $null
}

function Get-MssqlTableConstraintEntry($Ast, $Comparer = [StringComparer]::OrdinalIgnoreCase) {
    $statements = @($Ast.Batches.Statements)
    $columnNames = [Collections.Generic.List[string]]::new()
    foreach ($statement in $statements) {
        if (($statement -is [Microsoft.SqlServer.TransactSql.ScriptDom.CreateTableStatement] -or
                $statement -is [Microsoft.SqlServer.TransactSql.ScriptDom.AlterTableAddTableElementStatement]) -and $statement.Definition) {
            foreach ($column in $statement.Definition.ColumnDefinitions) { $columnNames.Add([string]$column.ColumnIdentifier.Value) }
        }
    }
    $entries = [Collections.Generic.List[object]]::new()
    foreach ($statement in $statements) {
        $candidates = [Collections.Generic.List[object]]::new()
        if ($statement -is [Microsoft.SqlServer.TransactSql.ScriptDom.CreateTableStatement] -and $statement.Definition) {
            foreach ($constraint in $statement.Definition.TableConstraints) { $candidates.Add([pscustomobject]@{ Constraint = $constraint; Main = $true }) }
            foreach ($column in $statement.Definition.ColumnDefinitions) {
                foreach ($constraint in $column.Constraints) { $candidates.Add([pscustomobject]@{ Constraint = $constraint; Main = $true }) }
                if ($column.DefaultConstraint) { $candidates.Add([pscustomobject]@{ Constraint = $column.DefaultConstraint; Main = $true }) }
            }
        } elseif ($statement -is [Microsoft.SqlServer.TransactSql.ScriptDom.AlterTableAddTableElementStatement] -and $statement.Definition) {
            foreach ($constraint in $statement.Definition.TableConstraints) { $candidates.Add([pscustomobject]@{ Constraint = $constraint; Main = $false }) }
            foreach ($column in $statement.Definition.ColumnDefinitions) {
                foreach ($constraint in $column.Constraints) { $candidates.Add([pscustomobject]@{ Constraint = $constraint; Main = $true }) }
                if ($column.DefaultConstraint) { $candidates.Add([pscustomobject]@{ Constraint = $column.DefaultConstraint; Main = $true }) }
            }
        }
        foreach ($candidate in $candidates) {
            $constraint = $candidate.Constraint
            $name = Get-MssqlConstraintName $constraint
            $phase = Get-MssqlConstraintDefinitionPhase -Constraint $constraint -ColumnNames $columnNames -Comparer $Comparer
            $actualPhase = $phase.Phase
            if ($candidate.Main -and $constraint.GetType().Name -notin 'ForeignKeyConstraintDefinition', 'GraphConnectionConstraintDefinition') {
                $actualPhase = 'main'
            }
            $entries.Add([pscustomobject]@{ Name = $name; Phase = $actualPhase; Eligible = $phase.Eligible; Kind = $constraint.GetType().Name })
        }
    }
    return $entries
}

function Get-MssqlTableIdentity($Ast, [string]$FallbackSchema) {
    foreach ($statement in $Ast.Batches.Statements) {
        if ($statement -is [Microsoft.SqlServer.TransactSql.ScriptDom.CreateTableStatement]) {
            $ids = @($statement.SchemaObjectName.Identifiers | ForEach-Object Value)
            if ($ids.Count) {
                $table = $ids[-1]
                $schema = if ($ids.Count -gt 1) { $ids[-2] } else { $FallbackSchema }
                return [pscustomobject]@{ Schema = $schema; Table = $table }
            }
        }
    }
    return [pscustomobject]@{ Schema = $FallbackSchema; Table = '' }
}

function Get-MssqlExtendedPropertyLevel($Statement) {
    if (!$Statement.ExecuteSpecification) { return $null }
    $spec = $Statement.ExecuteSpecification
    if ($spec.Variable -or $spec.ExecuteContext -or $spec.LinkedServer -or $Statement.Options.Count) { return $null }
    $entity = $spec.ExecutableEntity
    if ($entity -isnot [Microsoft.SqlServer.TransactSql.ScriptDom.ExecutableProcedureReference]) { return $null }
    $procedureReference = $entity.ProcedureReference
    $procedure = if ($procedureReference) { $procedureReference.ProcedureReference } else { $null }
    if (!$procedure -or !$procedure.Name) { return $null }
    $name = $procedure.Name
    $ids = @($name.Identifiers | ForEach-Object Value)
    if (!$ids.Count) { return $null }
    $base = $ids[-1].ToLowerInvariant()
    if ($base -notin 'sp_addextendedproperty', 'sp_updateextendedproperty', 'sp_dropextendedproperty') { return $null }
    if ($ids.Count -gt 2 -or ($ids.Count -eq 2 -and $ids[0].ToLowerInvariant() -notin 'sys', 'dbo')) { return $null }
    if ($procedure.FragmentLength -ne $name.FragmentLength) { return $null }
    $levels = @{}
    foreach ($parameter in $entity.Parameters) {
        if (!$parameter.Variable -or $parameter.IsOutput) { $levels['@unknown'] = '1'; continue }
        $key = $parameter.Variable.Name.ToLowerInvariant()
        $value = $parameter.ParameterValue
        if ($value -is [Microsoft.SqlServer.TransactSql.ScriptDom.StringLiteral]) {
            $levels[$key] = $value.Value
        } elseif ($value -is [Microsoft.SqlServer.TransactSql.ScriptDom.NullLiteral]) {
            $levels[$key] = ''
        } elseif ($key -in '@level0type', '@level1type', '@level1name', '@level2type', '@level2name') {
            $levels['@unknown'] = '1'
        }
    }
    return $levels
}

function Get-MssqlExtendedPropertyPhase($Statement, [string]$TableName, $Comparer) {
    $levels = Get-MssqlExtendedPropertyLevel $Statement
    if (!$levels -or $levels.ContainsKey('@unknown')) { return 'defer' }
    $level1Type = if ($levels.ContainsKey('@level1type')) { $levels['@level1type'].Trim().ToUpperInvariant() } else { '' }
    $level1Name = if ($levels.ContainsKey('@level1name')) { $levels['@level1name'] } else { '' }
    $level2Type = if ($levels.ContainsKey('@level2type')) { $levels['@level2type'].Trim().ToUpperInvariant() } else { '' }
    if ($level1Type -eq 'TABLE' -and $TableName -and $Comparer.Compare($level1Name, $TableName) -eq 0 -and $level2Type -in '', 'COLUMN') {
        return 'main'
    }
    return 'defer'
}

function Get-MssqlTableStatementGroup($Statement, $Parser, $Entries, $Comparer, [string]$TableSchema, [string]$TableName, $ColumnNames = @()) {
    $kind = $Statement.GetType().Name
    if ($kind -eq 'PredicateSetStatement') { return @('set') }
    if ($kind -in 'GrantStatement', 'DenyStatement', 'RevokeStatement', 'AlterRoleStatement') { return @('security') }
    if ($kind -eq 'CreateTableStatement') {
        $constraints = [Collections.Generic.List[object]]::new()
        foreach ($item in $Statement.Definition.TableConstraints) { $constraints.Add($item) }
        foreach ($column in $Statement.Definition.ColumnDefinitions) {
            foreach ($item in $column.Constraints) { $constraints.Add($item) }
        }
        foreach ($item in $constraints) {
            if ($item.GetType().Name -in 'ForeignKeyConstraintDefinition', 'GraphConnectionConstraintDefinition') {
                throw "Table $TableSchema.$TableName`: inline cross-table foreign key cannot be exported safely; script it as a separate ALTER TABLE batch."
            }
        }
        return @('main')
    }
    if ($kind -eq 'AlterTableAddTableElementStatement') {
        $groups = [Collections.Generic.List[string]]::new()
        if ($Statement.Definition) {
            if ($Statement.Definition.ColumnDefinitions.Count) { $groups.Add('main') }
            foreach ($column in $Statement.Definition.ColumnDefinitions) {
                foreach ($constraint in $column.Constraints) {
                    if ($constraint.GetType().Name -in 'ForeignKeyConstraintDefinition', 'GraphConnectionConstraintDefinition') { $groups.Add('defer') }
                }
            }
            foreach ($constraint in $Statement.Definition.TableConstraints) {
                $groups.Add((Get-MssqlConstraintDefinitionPhase -Constraint $constraint -ColumnNames $ColumnNames -Comparer $Comparer).Phase)
            }
        }
        if (!$groups.Count) { return @('main') }
        return @($groups | Sort-Object -Unique)
    }
    if ($kind -eq 'AlterTableConstraintModificationStatement') {
        $phases = [Collections.Generic.List[string]]::new()
        if ($Statement.All) {
            foreach ($entry in $Entries) { if ($entry.Eligible) { $phases.Add($entry.Phase) } }
        } else {
            $names = @($Statement.ConstraintNames | ForEach-Object Value)
            if (!$names.Count) { throw "Table $TableSchema.$TableName`: CHECK/NOCHECK CONSTRAINT has no target." }
            foreach ($name in $names) {
                $foundEntries = @($Entries | Where-Object { $_.Name -and $Comparer.Compare($_.Name, $name) -eq 0 })
                if (!$foundEntries.Count) {
                    throw "Table $TableSchema.$TableName`: constraint '$name' in CHECK/NOCHECK CONSTRAINT was not declared in the table export."
                }
                foreach ($entry in $foundEntries) { $phases.Add($entry.Phase) }
            }
        }
        $unique = @($phases | Sort-Object -Unique)
        if ($unique.Count -gt 1) {
            throw "Table $TableSchema.$TableName`: CHECK/NOCHECK CONSTRAINT ALL/names span both main and deferred constraints; split or regenerate the batch."
        }
        if (!$unique.Count) { return @('main') }
        return @($unique[0])
    }
    if ($kind -in 'CreateTriggerStatement', 'CreateOrAlterTriggerStatement', 'AlterTriggerStatement', 'AlterTableTriggerModificationStatement', 'EnableDisableTriggerStatement') {
        return @('defer')
    }
    if ($kind -eq 'ExecuteStatement') {
        if (Test-MssqlTriggerOrderCall -Statement $Statement -Parser $Parser) { return @('defer') }
        if ($null -ne (Get-MssqlExtendedPropertyLevel $Statement)) {
            return @((Get-MssqlExtendedPropertyPhase -Statement $Statement -TableName $TableName -Comparer $Comparer))
        }
        return @('defer')
    }
    if ((Get-MssqlFullTextPhase $kind) -eq 2) { return @('main') }
    if ($kind -eq 'CreateIndexStatement' -and (Test-MssqlExternalReference -Fragment $Statement -ColumnNames $ColumnNames -Comparer $Comparer)) { return @('defer') }
    return @('main')
}

function Get-MssqlDeclaredChild($Statement) {
    $names = [Collections.Generic.List[object]]::new()
    if ($Statement -is [Microsoft.SqlServer.TransactSql.ScriptDom.CreateTableStatement] -and $Statement.Definition) {
        $constraints = [Collections.Generic.List[object]]::new()
        foreach ($constraint in $Statement.Definition.TableConstraints) { $constraints.Add($constraint) }
        foreach ($column in $Statement.Definition.ColumnDefinitions) {
            foreach ($constraint in $column.Constraints) { $constraints.Add($constraint) }
            if ($column.DefaultConstraint) { $constraints.Add($column.DefaultConstraint) }
        }
        foreach ($constraint in $constraints) {
            $name = Get-MssqlConstraintName $constraint
            if ($name) { $names.Add([pscustomobject]@{ Kind = 'CONSTRAINT'; Name = $name }) }
        }
        foreach ($index in $Statement.Definition.Indexes) {
            if ($index.Name -and $index.Name.Value) { $names.Add([pscustomobject]@{ Kind = 'INDEX'; Name = [string]$index.Name.Value }) }
        }
    } elseif ($Statement -is [Microsoft.SqlServer.TransactSql.ScriptDom.AlterTableAddTableElementStatement] -and $Statement.Definition) {
        $constraints = [Collections.Generic.List[object]]::new()
        foreach ($constraint in $Statement.Definition.TableConstraints) { $constraints.Add($constraint) }
        foreach ($column in $Statement.Definition.ColumnDefinitions) {
            foreach ($constraint in $column.Constraints) { $constraints.Add($constraint) }
            if ($column.DefaultConstraint) { $constraints.Add($column.DefaultConstraint) }
        }
        foreach ($constraint in $constraints) {
            $name = Get-MssqlConstraintName $constraint
            if ($name) { $names.Add([pscustomobject]@{ Kind = 'CONSTRAINT'; Name = $name }) }
        }
    } elseif ($Statement.GetType().Name -in 'CreateIndexStatement', 'CreateXmlIndexStatement', 'CreateSpatialIndexStatement', 'CreateColumnStoreIndexStatement') {
        if ($Statement.Name -and $Statement.Name.Value) { $names.Add([pscustomobject]@{ Kind = 'INDEX'; Name = [string]$Statement.Name.Value }) }
    } elseif ($Statement.GetType().Name -in 'CreateTriggerStatement', 'CreateOrAlterTriggerStatement') {
        foreach ($name in (Get-MssqlTriggerBatchName @($Statement))) { if ($name) { $names.Add([pscustomobject]@{ Kind = 'TRIGGER'; Name = $name }) } }
    }
    return @($names)
}

function Assert-MssqlTablePlan([string]$Rel, $Batches, $Comparer, [string]$TableSchema, [string]$TableName) {
    $mainChildren = [Collections.Generic.List[object]]::new()
    $deferChildren = [Collections.Generic.List[object]]::new()
    $mainIndexEvents = [Collections.Generic.List[object]]::new()
    $mainColumnEvents = [Collections.Generic.List[object]]::new()
    $tableCreateEvents = [Collections.Generic.List[object]]::new()
    $ftsEvents = [Collections.Generic.List[object]]::new()
    $propertyEvents = [Collections.Generic.List[object]]::new()
    for ($batchIndex = 0; $batchIndex -lt @($Batches).Count; $batchIndex++) {
        $batch = @($Batches)[$batchIndex]
        $statements = @($batch.Ast.Statements)
        for ($statementIndex = 0; $statementIndex -lt $statements.Count; $statementIndex++) {
            $statement = $statements[$statementIndex]
            if ($statement -is [Microsoft.SqlServer.TransactSql.ScriptDom.CreateTableStatement]) {
                $tableCreateEvents.Add([pscustomobject]@{ Batch = $batchIndex; Statement = $statementIndex })
                foreach ($column in $statement.Definition.ColumnDefinitions) {
                    $mainColumnEvents.Add([pscustomobject]@{ Batch = $batchIndex; Statement = $statementIndex; Name = $column.ColumnIdentifier.Value })
                }
                $constraints = [Collections.Generic.List[object]]::new()
                foreach ($constraint in $statement.Definition.TableConstraints) { $constraints.Add($constraint) }
                foreach ($column in $statement.Definition.ColumnDefinitions) {
                    foreach ($constraint in $column.Constraints) { $constraints.Add($constraint) }
                    if ($column.DefaultConstraint) { $constraints.Add($column.DefaultConstraint) }
                }
                foreach ($constraint in $constraints) {
                    $name = Get-MssqlConstraintName $constraint
                    if ($name) {
                        $mainChildren.Add([pscustomobject]@{ Kind = 'CONSTRAINT'; Name = $name })
                        if ($constraint.GetType().Name -eq 'UniqueConstraintDefinition') {
                            $mainIndexEvents.Add([pscustomobject]@{ Batch = $batchIndex; Statement = $statementIndex; Name = $name; Schema = $TableSchema; Table = $TableName })
                        }
                    }
                }
                foreach ($index in $statement.Definition.Indexes) {
                    if ($index.Name -and $index.Name.Value) {
                        $mainChildren.Add([pscustomobject]@{ Kind = 'INDEX'; Name = [string]$index.Name.Value })
                        $mainIndexEvents.Add([pscustomobject]@{ Batch = $batchIndex; Statement = $statementIndex; Name = [string]$index.Name.Value })
                    }
                }
            } elseif ($statement -is [Microsoft.SqlServer.TransactSql.ScriptDom.AlterTableAddTableElementStatement]) {
                if ($statement.Definition) {
                    foreach ($column in $statement.Definition.ColumnDefinitions) {
                        if ($batch.Group -eq 'main') {
                            $mainColumnEvents.Add([pscustomobject]@{ Batch = $batchIndex; Statement = $statementIndex; Name = $column.ColumnIdentifier.Value })
                        }
                    }
                    $constraints = [Collections.Generic.List[object]]::new()
                    foreach ($constraint in $statement.Definition.TableConstraints) { $constraints.Add($constraint) }
                    foreach ($column in $statement.Definition.ColumnDefinitions) {
                        foreach ($constraint in $column.Constraints) { $constraints.Add($constraint) }
                        if ($column.DefaultConstraint) { $constraints.Add($column.DefaultConstraint) }
                    }
                    foreach ($constraint in $constraints) {
                        $name = Get-MssqlConstraintName $constraint
                        if (!$name) { continue }
                        if ($batch.Group -eq 'main') {
                            $mainChildren.Add([pscustomobject]@{ Kind = 'CONSTRAINT'; Name = $name })
                            if ($constraint.GetType().Name -eq 'UniqueConstraintDefinition') {
                                $mainIndexEvents.Add([pscustomobject]@{ Batch = $batchIndex; Statement = $statementIndex; Name = $name; Schema = $TableSchema; Table = $TableName })
                            }
                        } else {
                            $deferChildren.Add([pscustomobject]@{ Batch = $batchIndex; Statement = $statementIndex; Kind = 'CONSTRAINT'; Name = $name })
                        }
                    }
                }
            } elseif ($statement -is [Microsoft.SqlServer.TransactSql.ScriptDom.CreateIndexStatement]) {
                if ($statement.Name -and $statement.Name.Value) {
                    $name = [string]$statement.Name.Value
                    if ($statement.OnName) {
                        $onIds = @($statement.OnName.Identifiers | ForEach-Object Value)
                        $onTable = if ($onIds.Count) { $onIds[-1] } else { $TableName }
                        $onSchema = if ($onIds.Count -gt 1) { $onIds[-2] } else { $TableSchema }
                        if ((!$TableName -or $Comparer.Compare($onTable, $TableName) -ne 0) -or
                            ($TableSchema -and $Comparer.Compare($onSchema, $TableSchema) -ne 0)) {
                            throw "Table $TableSchema.$TableName`: index $name targets another table."
                        }
                    }
                    if ($batch.Group -eq 'main') {
                        $mainIndexEvents.Add([pscustomobject]@{ Batch = $batchIndex; Statement = $statementIndex; Name = $name; Schema = $TableSchema; Table = $TableName })
                        $mainChildren.Add([pscustomobject]@{ Kind = 'INDEX'; Name = $name })
                    } else {
                        $deferChildren.Add([pscustomobject]@{ Batch = $batchIndex; Statement = $statementIndex; Kind = 'INDEX'; Name = $name })
                    }
                }
            } else {
                foreach ($child in (Get-MssqlDeclaredChild $statement)) {
                    if ($batch.Group -eq 'main') { $mainChildren.Add($child) }
                    else { $deferChildren.Add([pscustomobject]@{ Batch = $batchIndex; Statement = $statementIndex; Kind = $child.Kind; Name = $child.Name }) }
                }
            }
            $kind = $statement.GetType().Name
            if ((Get-MssqlFullTextPhase $kind) -eq 2) {
                if ($batch.Group -ne 'main') {
                    throw "Table $TableSchema.$TableName`: Full-Text index batch must remain in the table main file."
                }
                $ftsEvents.Add([pscustomobject]@{ Batch = $batchIndex; Statement = $statementIndex; Ast = $statement })
            }
            if ($kind -eq 'ExecuteStatement') {
                $levels = Get-MssqlExtendedPropertyLevel $statement
                if ($null -ne $levels) {
                    $propertyEvents.Add([pscustomobject]@{ Batch = $batchIndex; Statement = $statementIndex; Group = $batch.Group; Levels = $levels })
                }
            }
        }
    }
    $tableCreated = $null
    if ($tableCreateEvents.Count) {
        $tableCreated = @($tableCreateEvents | Sort-Object Batch, Statement)[0]
    }
    $ftsCreated = $false
    foreach ($eventItem in $ftsEvents) {
        $onName = $eventItem.Ast.OnName
        if ($onName) {
            $ids = @($onName.Identifiers | ForEach-Object Value)
            if ($ids.Count -and $TableName -and ($Comparer.Compare($ids[-1], $TableName) -ne 0 -or
                    ($ids.Count -gt 1 -and $TableSchema -and $Comparer.Compare($ids[-2], $TableSchema) -ne 0))) {
                throw "Table $TableSchema.$TableName`: Full-Text statement targets another table."
            }
        }
        if ($eventItem.Ast -is [Microsoft.SqlServer.TransactSql.ScriptDom.CreateFullTextIndexStatement]) {
            $keyName = if ($eventItem.Ast.KeyIndexName) { $eventItem.Ast.KeyIndexName.Value } else { $null }
            if (!$keyName) { throw "Table $TableSchema.$TableName`: Full-Text index has no KEY INDEX." }
            $available = @($mainIndexEvents | Where-Object {
                    ($_.Batch -lt $eventItem.Batch -or ($_.Batch -eq $eventItem.Batch -and $_.Statement -lt $eventItem.Statement)) -and
                    $Comparer.Compare($_.Name, [string]$keyName) -eq 0 -and
                    $Comparer.Compare([string]$_.Schema, $TableSchema) -eq 0 -and $Comparer.Compare([string]$_.Table, $TableName) -eq 0
                }).Count -gt 0
            if (!$available) {
                throw "Table $TableSchema.$TableName`: Full-Text KEY INDEX '$keyName' must be created earlier in the table main file."
            }
            $ftsCreated = $true
        } else {
            if (!$ftsCreated) {
                throw "Table $TableSchema.$TableName`: ALTER FULLTEXT INDEX has no earlier CREATE FULLTEXT INDEX in the table main file."
            }
        }
    }
    foreach ($eventItem in $propertyEvents) {
        $levels = $eventItem.Levels
        if ($levels.ContainsKey('@unknown')) {
            throw "$Rel`: extended property arguments could not be validated; script it with literal level arguments."
        }
        $level1Type = if ($levels.ContainsKey('@level1type')) { $levels['@level1type'].Trim().ToUpperInvariant() } else { '' }
        $level1Name = if ($levels.ContainsKey('@level1name')) { $levels['@level1name'] } else { '' }
        $level2Type = if ($levels.ContainsKey('@level2type')) { $levels['@level2type'].Trim().ToUpperInvariant() } else { '' }
        $level2Name = if ($levels.ContainsKey('@level2name')) { $levels['@level2name'] } else { '' }
        $schemaMismatch = $levels.ContainsKey('@level0type') -and $levels.ContainsKey('@level0name') -and
        $levels['@level0type'].Trim().ToUpperInvariant() -eq 'SCHEMA' -and $TableSchema -and
        $Comparer.Compare($levels['@level0name'], $TableSchema) -ne 0
        if ($eventItem.Group -eq 'main') {
            if (!$tableCreated -or $tableCreated.Batch -gt $eventItem.Batch -or
                ($tableCreated.Batch -eq $eventItem.Batch -and $tableCreated.Statement -gt $eventItem.Statement)) {
                throw "Table $TableSchema.$TableName`: extended property appears before CREATE TABLE."
            }
            if ($level1Type -ne 'TABLE' -or !$TableName -or $Comparer.Compare($level1Name, $TableName) -ne 0 -or
                $level2Type -notin '', 'COLUMN' -or $schemaMismatch) {
                throw "Table $TableSchema.$TableName`: extended property target is not a table/column main target."
            }
            if ($level2Type -eq 'COLUMN') {
                $columnAvailable = @($mainColumnEvents | Where-Object {
                        ($_.Batch -lt $eventItem.Batch -or ($_.Batch -eq $eventItem.Batch -and $_.Statement -lt $eventItem.Statement)) -and
                        $Comparer.Compare($_.Name, $level2Name) -eq 0
                    }).Count -gt 0
                if (!$columnAvailable) {
                    throw "Table $TableSchema.$TableName`: extended property targets unknown or not-yet-created column '$level2Name'."
                }
            }
        } else {
            if ($level1Type -ne 'TABLE' -or !$TableName -or $Comparer.Compare($level1Name, $TableName) -ne 0 -or $schemaMismatch) {
                throw "Table $TableSchema.$TableName`: deferred extended property targets another table."
            }
            if ($level2Type -notin 'CONSTRAINT', 'INDEX', 'TRIGGER' -or !$level2Name) {
                throw "Table $TableSchema.$TableName`: deferred extended property target $level1Type/$level2Type $level1Name.$level2Name cannot be validated."
            }
            $inMain = @($mainChildren | Where-Object { $_.Kind -eq $level2Type -and $Comparer.Compare($_.Name, $level2Name) -eq 0 }).Count -gt 0
            $inEarlierDefer = @($deferChildren | Where-Object {
                    ($_.Batch -lt $eventItem.Batch -or ($_.Batch -eq $eventItem.Batch -and $_.Statement -lt $eventItem.Statement)) -and
                    $_.Kind -eq $level2Type -and $Comparer.Compare($_.Name, $level2Name) -eq 0
                }).Count -gt 0
            if (!$inMain -and !$inEarlierDefer) {
                throw "Table $TableSchema.$TableName`: deferred extended property targets missing or later $($level2Type.ToLowerInvariant()) '$level2Name'."
            }
        }
    }
}

function ConvertTo-MssqlJsonString([string]$Value) {
    $builder = [Text.StringBuilder]::new()
    $null = $builder.Append('"')
    foreach ($character in $Value.ToCharArray()) {
        $code = [int]$character
        if ($code -eq 34) {
            $null = $builder.Append('\"')
        } elseif ($code -eq 92) {
            $null = $builder.Append('\\')
        } elseif ($code -eq 8) {
            $null = $builder.Append('\b')
        } elseif ($code -eq 9) {
            $null = $builder.Append('\t')
        } elseif ($code -eq 10) {
            $null = $builder.Append('\n')
        } elseif ($code -eq 12) {
            $null = $builder.Append('\f')
        } elseif ($code -eq 13) {
            $null = $builder.Append('\r')
        } elseif ($code -lt 32 -or $code -gt 126) {
            if ($code -le 0xFFFF) {
                $null = $builder.Append(('\u{0:x4}' -f $code))
            } else {
                $value16 = $code - 0x10000
                $high = 0xD800 + ($value16 -shr 10)
                $low = 0xDC00 + ($value16 -band 0x3FF)
                $null = $builder.Append(('\u{0:x4}\u{1:x4}' -f $high, $low))
            }
        } else {
            $null = $builder.Append($character)
        }
    }
    $null = $builder.Append('"')
    return $builder.ToString()
}

function Format-MssqlDatabaseSetting($Context) {
    $collation = if ($Context -and $Context.PSObject.Properties['Collation']) { [string]$Context.Collation } else { '' }
    $compatibility = $null
    if ($Context -and $Context.PSObject.Properties['CompatibilityLevel'] -and $null -ne $Context.CompatibilityLevel) {
        $compatibility = [int]$Context.CompatibilityLevel
    }
    $filegroups = @()
    if ($Context -and $Context.PSObject.Properties['FileGroups'] -and $Context.FileGroups) {
        $filegroups = @($Context.FileGroups)
    }
    $lines = [Collections.Generic.List[string]]::new()
    $lines.Add('{')
    $lines.Add('  "collation": ' + (ConvertTo-MssqlJsonString $collation) + ',')
    $lines.Add('  "compatibility_level": ' + $(if ($null -eq $compatibility) { 'null' } else { [string]$compatibility }) + ',')
    if (!$filegroups.Count) {
        $lines.Add('  "filegroups": []')
    } else {
        $lines.Add('  "filegroups": [')
        for ($index = 0; $index -lt $filegroups.Count; $index++) {
            $filegroup = $filegroups[$index]
            $name = if ($filegroup.PSObject.Properties['Name']) { [string]$filegroup.Name } else { [string]$filegroup.name }
            $type = if ($filegroup.PSObject.Properties['Type']) { [string]$filegroup.Type } else { [string]$filegroup.type }
            $lines.Add('    {')
            $lines.Add('      "name": ' + (ConvertTo-MssqlJsonString $name) + ',')
            $lines.Add('      "type": ' + (ConvertTo-MssqlJsonString $type))
            $lines.Add('    }' + $(if ($index + 1 -lt $filegroups.Count) { ',' } else { '' }))
        }
        $lines.Add('  ]')
    }
    $lines.Add('}')
    return ($lines -join "`n") + "`n"
}

function Write-MssqlInstall {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$DumpPath,
        [Parameter(Mandatory)][string]$SourceDatabase,
        [Parameter(Mandatory)][string]$ScriptDomPath,
        $DiagnosticContext,
        [Parameter(Mandatory)][object[]]$SourceObjects,
        [ValidateSet('Install.warnings.txt', 'Install.dependencies.txt')][string]$ReportName = 'Install.warnings.txt',
        [string[]]$QualifiedReferences = @(),
        [string[]]$EnabledDdlTriggers = @(),
        [string[]]$DatabasePermissions = @()
    )
    # Write UTF-8 without a BOM and preserve the original SQL text.
    Initialize-MssqlInstallParser $ScriptDomPath
    $root = (Get-Item -LiteralPath $DumpPath -Force -ErrorAction Stop).FullName
    $enc = [Text.UTF8Encoding]::new($false, $true)
    $parser = [Microsoft.SqlServer.TransactSql.ScriptDom.TSql160Parser]::new($true)
    $nodes = [Collections.Generic.List[object]]::new()
    $databaseNameComparer = if ($DiagnosticContext -and $DiagnosticContext.PSObject.Properties['DatabaseNameComparer']) {
        $DiagnosticContext.DatabaseNameComparer
    } else {
        [StringComparer]::OrdinalIgnoreCase
    }
    $identifierComparer = if ($DiagnosticContext -and $DiagnosticContext.PSObject.Properties['IdentifierComparer'] -and $DiagnosticContext.IdentifierComparer) {
        $DiagnosticContext.IdentifierComparer
    } elseif ($DiagnosticContext -and $DiagnosticContext.PSObject.Properties['Collation'] -and $DiagnosticContext.Collation -match '_(CS|BIN)') {
        [StringComparer]::Ordinal
    } else {
        [StringComparer]::OrdinalIgnoreCase
    }
    $usesOwnName = $false
    $hasMemoryOptimizedDdl = $false
    $tableColumnRefs = [Collections.Generic.List[object]]::new()
    foreach ($entry in $SourceObjects) {
        $rel = $entry.Path
        $folder = $entry.Folder
        $schema = $entry.Schema
        $main = ConvertTo-MssqlInstallStep -Path $rel -Phase 'main' -Schema $schema
        $main.Original = $entry.Sql
        $main.SourceRank = $entry.Rank
        $main.DdlTrigger = $entry.Urn.Type -eq 'DdlTrigger'
        $nodes.Add($main)
        $sql = $entry.Sql
        if ($folder -eq 'table' -and $sql -match '\bAS\s+(?:NODE|EDGE)\b') {
            $rewritten = Convert-MssqlGraphIndex -Batches @($sql) -Parser $parser
            $main.Unchanged = $rewritten -ceq $sql
            $sql = $rewritten
        }
        $errs = $null
        $ast = Read-MssqlInstallSql -Sql $sql -Parser $parser -Errors ([ref]$errs)
        if (!$hasMemoryOptimizedDdl) { $hasMemoryOptimizedDdl = Test-MssqlMemoryOptimizedDdl $ast }
        if ($errs.Count) {
            if ($folder -eq 'table') {
                throw "$rel`: ScriptDom error $($errs[0].Number) at line $($errs[0].Line); table SQL must be parseable so batches can be routed safely."
            }
            $main.Issues.Add("ScriptDom error $($errs[0].Number) at line $($errs[0].Line). Original SQL included unchanged.") | Out-Null
            $main.Sql.Add($entry.Sql)
            continue
        }
        # Keep batches intact; GO boundaries can matter to SQL Server.
        $stage = @{main = $main }
        $hasTableTriggers = $folder -in @('table', 'view')
        $inlineTriggerNames = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        $tableSchema = $schema
        $tableName = ''
        $tableEntries = @()
        $tableColumnNames = @()
        if ($folder -eq 'table') {
            $identity = Get-MssqlTableIdentity -Ast $ast -FallbackSchema $schema
            $tableSchema = $identity.Schema
            $tableName = $identity.Table
            $tableEntries = @(Get-MssqlTableConstraintEntry -Ast $ast -Comparer $identifierComparer)
            $tableColumnNames = @(foreach ($st in $ast.Batches.Statements) {
                    if (($st -is [Microsoft.SqlServer.TransactSql.ScriptDom.CreateTableStatement] -or
                            $st -is [Microsoft.SqlServer.TransactSql.ScriptDom.AlterTableAddTableElementStatement]) -and $st.Definition) {
                        foreach ($column in $st.Definition.ColumnDefinitions) { [string]$column.ColumnIdentifier.Value }
                    }
                })
        }
        $allowed = '^(Create(Schema|Table|Procedure|Function|View|Trigger|Index|XmlIndex|SpatialIndex|ColumnStoreIndex|Sequence|Rule|Default|Synonym|XmlSchemaCollection|PartitionFunction|PartitionScheme|TypeTable|TypeUddt|TypeUdt|SecurityPolicy|Role|User)|AlterSecurityPolicy|AlterTable(AddTableElement|ConstraintModification|TriggerModification|AlterColumn|Set)|CreateOrAlterTrigger|AlterTrigger|EnableDisableTrigger|PredicateSet|AlterAuthorization|Execute|Grant|Deny|Revoke|AlterRole)Statement$'
        foreach ($span in (Get-MssqlBatchSpan $sql $ast)) {
            $batch = $span.Ast
            $stmts = @($batch.Statements)
            if (!$stmts.Count) { continue }
            if ($folder -eq 'table') {
                $groups = [Collections.Generic.List[string]]::new()
                foreach ($stmt in $stmts) {
                    $kind = $stmt.GetType().Name
                    $ftPhase = Get-MssqlFullTextPhase $kind
                    if ($kind -notmatch $allowed -and !$ftPhase) {
                        $main.Issues.Add("Unclassified schema statement: $kind.") | Out-Null
                    }
                    if (($stmt -is [Microsoft.SqlServer.TransactSql.ScriptDom.CreateTableStatement] -or
                            $stmt -is [Microsoft.SqlServer.TransactSql.ScriptDom.AlterTableAddTableElementStatement]) -and
                        $stmt.Definition -and $stmt.Definition.ColumnDefinitions.Count) {
                        $columnVisitor = [MssqlInstallAstVisitor]::new()
                        $stmt.Accept($columnVisitor)
                        $ownIds = @($stmt.SchemaObjectName.Identifiers | ForEach-Object Value)
                        $ownSchema = if ($ownIds.Count -gt 1) { $ownIds[-2] } else { $tableSchema }
                        $ownTable = if ($ownIds.Count) { $ownIds[-1] } else { $tableName }
                        foreach ($refName in $columnVisitor.Names) {
                            $parts = @($refName.Identifiers | ForEach-Object Value)
                            if ($parts.Count -lt 2) { continue }
                            if ($parts.Count -eq 2 -and $ownSchema -and $ownTable -and
                                $identifierComparer.Compare($parts[0], $ownSchema) -eq 0 -and
                                $identifierComparer.Compare($parts[1], $ownTable) -eq 0) { continue }
                            $tableColumnRefs.Add([pscustomobject]@{ Step = $main; Parts = $parts })
                        }
                        for ($j = 0; $j -lt $columnVisitor.FunctionTargets.Count; $j++) {
                            $parts = @($columnVisitor.FunctionTargets[$j].Identifiers | ForEach-Object Value) + @($columnVisitor.Functions[$j])
                            $tableColumnRefs.Add([pscustomobject]@{ Step = $main; Parts = $parts })
                        }
                    }
                    foreach ($itemGroup in (Get-MssqlTableStatementGroup -Statement $stmt -Parser $parser -Entries $tableEntries -Comparer $identifierComparer -TableSchema $tableSchema -TableName $tableName -ColumnNames $tableColumnNames)) {
                        if ($itemGroup -ne 'set') { $groups.Add($itemGroup) }
                    }
                }
                $uniqueGroups = @($groups | Sort-Object -Unique)
                if (!$uniqueGroups.Count) { $group = 'set' }
                elseif ($uniqueGroups.Count -eq 1) { $group = $uniqueGroups[0] }
                else {
                    throw "Mixed table batch in '$rel' combines $($uniqueGroups -join ', '); split it into separate GO batches before export."
                }
                $triggerNames = [string[]]@()
            } else {
                $groups = @(@(foreach ($stmt in $stmts) {
                            $kind = $stmt.GetType().Name
                            $ftPhase = Get-MssqlFullTextPhase $kind
                            if ($kind -notmatch $allowed -and !$ftPhase) {
                                $main.Issues.Add("Unclassified schema statement: $kind.") | Out-Null
                            }
                            if ($kind -eq 'CreateTableStatement') {
                                # Separate foreign keys can run later; do not rewrite inline constraints.
                                $cs = @($stmt.Definition.TableConstraints) + @(foreach ($col in $stmt.Definition.ColumnDefinitions) { $col.Constraints })
                                if (@($cs | Where-Object { $_ -is [Microsoft.SqlServer.TransactSql.ScriptDom.ForeignKeyConstraintDefinition] }).Count) {
                                    $main.Issues.Add('Inline foreign key needs a separate ALTER TABLE before this table can be installed.') | Out-Null
                                }
                            }
                            # Run additional steps after the parent object is created.
                            if ($main.DdlTrigger) { 'main' }
                            elseif ($kind -eq 'PredicateSetStatement') { 'set' }
                            elseif ($kind -in 'GrantStatement', 'DenyStatement', 'RevokeStatement', 'AlterRoleStatement') { 'security' }
                            elseif ($ftPhase -eq 2) { 'fulltext' }
                            elseif ($kind -eq 'AlterTableAddTableElementStatement' -and @($stmt.Definition.TableConstraints | Where-Object { $_ -is [Microsoft.SqlServer.TransactSql.ScriptDom.ForeignKeyConstraintDefinition] }).Count) { 'keys' }
                            elseif ($kind -eq 'AlterTableConstraintModificationStatement') { 'keys' }
                            elseif ($hasTableTriggers -and $kind -in @('CreateTriggerStatement', 'AlterTableTriggerModificationStatement', 'EnableDisableTriggerStatement')) { 'triggers' }
                            elseif ($kind -eq 'ExecuteStatement') {
                                if (Test-MssqlTriggerOrderCall -Statement $stmt -Parser $parser) { 'triggers' } else { 'properties' }
                            } else { 'main' }
                        }) | Sort-Object -Unique)
                # Keep mixed batches intact in the main phase.
                if ($groups.Count -ne 1) {
                    $main.Issues.Add('Mixed SQL batch kept together; review execution order.') | Out-Null
                }
                $group = if ($groups.Count -eq 1) { $groups[0] }else { 'main' }
                $triggerNames = [string[]]@(if ($hasTableTriggers) { Get-MssqlTriggerBatchName $stmts })
                if ($group -eq 'main') { $inlineTriggerNames.UnionWith($triggerNames) }
            }
            $main.Batches.Add([pscustomobject]@{Group = $group; Ast = $batch; Text = $span.Text; Start = $span.Start; HasGo = $span.HasGo; TriggerNames = $triggerNames })
        }
        $fileBatches = @($main.Batches.ToArray())
        $main.Batches.Clear()
        if ($folder -eq 'table') {
            Assert-MssqlTablePlan -Rel $rel -Batches $fileBatches -Comparer $identifierComparer -TableSchema $tableSchema -TableName $tableName
        }
        if ($inlineTriggerNames.Count) {
            # A batch naming several triggers links their ordering. An ALL operation links every trigger.
            $candidates = @($fileBatches | Where-Object { $_.Group -eq 'triggers' })
            $previousCount = -1
            while (!$inlineTriggerNames.Contains('') -and $previousCount -ne $inlineTriggerNames.Count) {
                $previousCount = $inlineTriggerNames.Count
                foreach ($batch in $candidates) {
                    if ($batch.TriggerNames -contains '' -or $inlineTriggerNames.Overlaps($batch.TriggerNames)) {
                        $inlineTriggerNames.UnionWith($batch.TriggerNames)
                    }
                }
            }
            foreach ($batch in $candidates) {
                if ($inlineTriggerNames.Contains('') -or $inlineTriggerNames.Overlaps($batch.TriggerNames)) { $batch.Group = 'main' }
            }
        }
        # SET options belong to the following batch, especially a separate CREATE TRIGGER.
        $sets = [Collections.Generic.List[object]]::new()
        foreach ($batch in $fileBatches) {
            if ($batch.Group -eq 'set') { $sets.Add($batch); continue }
            $group = $batch.Group
            if (!$stage.ContainsKey($group)) {
                $n = ConvertTo-MssqlInstallStep -Path $rel -Phase $group -Schema $schema
                $n.SourceRank = $entry.Rank
                $stage[$group] = $n
                $nodes.Add($n)
            }
            $step = $stage[$group]
            foreach ($setting in $sets) { $step.Batches.Add($setting) }
            $sets.Clear()
            $step.Batches.Add($batch)
        }
        foreach ($setting in $sets) { $main.Batches.Add($setting) }
    }
    if (!$nodes.Count) { throw 'No SQL objects were supplied.' }
    $filegroupWarnings = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $declaredNames = [Collections.Generic.List[object]]::new()
    # On a live export, SMO supplies order. Use the syntax tree for diagnostics and text preservation.
    foreach ($n in $nodes) {
        # Read references from the SQL syntax tree, not similar words in comments.
        $visitor = [MssqlInstallAstVisitor]::new()
        foreach ($batch in $n.Batches) {
            $batch.Ast.Accept($visitor)
            Add-MssqlDeclaredName -Names $declaredNames -Statements $batch.Ast.Statements -DefaultSchema $n.Schema -Step $n
            foreach ($warning in (Get-MssqlSqlCollationWarning $batch.Ast)) { $n.Issues.Add($warning) | Out-Null }
            foreach ($warning in (Get-MssqlFilegroupWarning $batch.Ast.Statements)) {
                if ($filegroupWarnings.Add($warning)) { $n.Issues.Add($warning) | Out-Null }
            }
        }
        if ($DiagnosticContext) {
            foreach ($warning in (Get-MssqlJoinTypeWarning -Joins $visitor.Joins -ColumnTypes $DiagnosticContext.ColumnTypes -SourceDatabase $SourceDatabase -DatabaseNameComparer $databaseNameComparer)) { $n.Issues.Add($warning) | Out-Null }
        }
        foreach ($remote in $visitor.Remote) { $n.Issues.Add("External prerequisite: $remote.") | Out-Null }
        $refs = [Collections.Generic.List[object]]::new()
        foreach ($ref in $visitor.Names) {
            $tokens = @($ref.Identifiers | ForEach-Object Value)
            if ($tokens.Count) { $refs.Add($tokens) }
        }
        # Add qualified function dependencies by full name.
        for ($j = 0; $j -lt $visitor.FunctionTargets.Count; $j++) {
            $parts = @($visitor.FunctionTargets[$j].Identifiers | ForEach-Object Value) + @($visitor.Functions[$j])
            $refs.Add($parts)
        }
        foreach ($parts in $refs) {
            $leaf = $parts[-1]
            # Exclude pseudo tables, temporary objects and external references from the local graph.
            if (($parts.Count -eq 1 -and $leaf -in @('inserted', 'deleted')) -or $leaf.StartsWith('#') -or $leaf.StartsWith('@')) { continue }
            if ($parts.Count -gt 3 -or ($parts.Count -eq 3 -and $databaseNameComparer.Compare($parts[0], $SourceDatabase) -ne 0)) {
                $n.Issues.Add("External prerequisite: $($parts -join '.').") | Out-Null
                continue
            }
            if ($parts.Count -eq 3) { $usesOwnName = $true }
        }
        # Shorten only static references to the source database, never literals.
        foreach ($batch in $n.Batches) {
            $text = Convert-MssqlSelfReferenceText -Sql $batch.Text -Ast $batch.Ast -Origin $batch.Start -SourceDatabase $SourceDatabase -DatabaseNameComparer $databaseNameComparer
            if ($text -cne $batch.Text) {
                if ($n.Phase -eq 'main') { $n.Unchanged = $false }
            }
            if (!$batch.HasGo) { $text = $text.TrimEnd() + "`nGO`n" }
            elseif (!$text.EndsWith("`n") -and !$text.EndsWith("`r")) { $text += "`n" }
            $n.Sql.Add($text)
        }
    }
    foreach ($refItem in $tableColumnRefs) {
        if ($refItem.Parts.Count -lt 2) { continue }
        $schemaPart = $refItem.Parts[-2]
        $objectPart = $refItem.Parts[-1]
        $found = @($declaredNames | Where-Object {
                $_.Scope -in 'object', 'type' -and
                $identifierComparer.Compare($_.Schema, $schemaPart) -eq 0 -and
                $identifierComparer.Compare($_.Base, $objectPart) -eq 0
            })
        if ($found.Count -and !@($found | Where-Object { $_.Step.Phase -eq 'main' -and $_.Step.SourceRank -lt $refItem.Step.SourceRank }).Count) {
            throw "$($refItem.Step.Path): column-producing DDL depends on $($refItem.Parts[-2]).$($refItem.Parts[-1]), whose main object is not created earlier in the SMO source order."
        }
    }
    foreach ($warning in (Get-MssqlCaseDistinctNameWarning $declaredNames)) {
        $warning.Step.Issues.Add($warning.Text) | Out-Null
    }
    if ($DatabasePermissions.Count) {
        $permissionStep = ConvertTo-MssqlInstallStep -Path 'security/Database.sql' -Phase 'main'
        $permissionStep.SourceRank = [int]::MaxValue
        foreach ($permission in $DatabasePermissions) { $permissionStep.Sql.Add("$permission`nGO`n") }
        $nodes.Add($permissionStep)
    }
    $hasFullTextIndex = $false
    foreach ($n in $nodes) {
        foreach ($batch in $n.Batches) {
            foreach ($stmt in $batch.Ast.Statements) {
                if ((Get-MssqlFullTextPhase $stmt.GetType().Name) -eq 2) { $hasFullTextIndex = $true }
            }
        }
    }
    $phaseOrder = @{ main = 0; fulltext = 0; keys = 1; defer = 1; triggers = 2; properties = 3; security = 4 }
    $ordered = @($nodes | Sort-Object DdlTrigger, { $phaseOrder[$_.Phase] }, SourceRank, @{Expression = { $_.Phase -eq 'fulltext' } })
    $warnings = @($ordered | Where-Object { $_.Issues.Count } | Sort-Object Path, Phase)
    $install = Join-Path $root 'Install.sql'
    $report = Join-Path $root $ReportName
    $settings = Join-Path $root 'database.settings'
    $out = [Collections.Generic.List[string]]::new()
    # Require an owned, empty, non-system target database.
    $out.Add(':ON ERROR EXIT')
    $out.Add("-- Schema only. Included steps: $($ordered.Count). Steps with warnings: $($warnings.Count); see $ReportName.")
    foreach ($line in (Get-MssqlInstallPreamble $hasMemoryOptimizedDdl $hasFullTextIndex)) { $out.Add($line) }
    # Separate late batches without duplicating definitions.
    $writes = [ordered]@{}
    foreach ($file in ($nodes | Group-Object Path)) {
        $late = @($file.Group | Where-Object Phase -NE 'main')
        foreach ($n in $file.Group) {
            $path = if ($n.Phase -eq 'main') { $n.Path } elseif ($n.Phase -eq 'defer') { $n.Path + '.defer' } else { [IO.Path]::ChangeExtension($n.Path, "$($n.Phase).sql") }
            $abs = Join-Path $root $path
            $original = $n.Original
            $body = ($n.Sql -join '').TrimStart([char[]]"`r`n")
            if ($n.Phase -eq 'main' -and !$late.Count -and $n.Unchanged -and $original) { $body = $original }
            $writes[$abs] = $body
            $n.IncludePath = $abs
        }
    }
    # Run SQLCMD from the Install.sql directory; includes use relative forward-slash paths.
    foreach ($n in $ordered) {
        $path = [IO.Path]::GetRelativePath($root, $n.IncludePath).Replace('\', '/')
        $out.Add(':r "' + $path + '"')
        $out.Add('GO')
    }
    if ($EnabledDdlTriggers.Count) {
        $out.Add('ENABLE TRIGGER ' + ($EnabledDdlTriggers -join ', ') + ' ON DATABASE;')
        $out.Add('GO')
    }
    if (!$hasMemoryOptimizedDdl -and !$hasFullTextIndex) {
        $out.Add('COMMIT TRANSACTION;')
        $out.Add('GO')
    }
    $lines = [Collections.Generic.List[string]]::new()
    # The report explains static analysis limits; it does not verify deployment.
    $lines.Add("Source DB: $SourceDatabase. Included steps: $($ordered.Count). Steps with warnings: $($warnings.Count).")
    $lines.Add('Warnings are advisory. SQL Server determines the result of installation. External dependencies must be available. Literal and dynamic references are kept as written.')
    if ($QualifiedReferences.Count) {
        $lines.Add('Database-qualified references from the source catalog. Static self-references are shortened in the generated SQL.')
        $lines.AddRange($QualifiedReferences)
    }
    if ($DiagnosticContext) {
        if ($DiagnosticContext.Notice) { $lines.Add($DiagnosticContext.Notice) }
        $databaseWarning = Get-MssqlLegacyCollationWarning $DiagnosticContext.Collation
        if ($databaseWarning) { $lines.Add("Source database: $databaseWarning") }
    }
    foreach ($n in $warnings) { foreach ($problem in ($n.Issues | Sort-Object)) { $lines.Add("$($n.Id): $problem") } }
    # Publish deferred batches before their main file and Install.sql last.
    $publishOrder = @($nodes | Sort-Object -Stable { $_.Phase -eq 'main' } | ForEach-Object IncludePath)
    $reportNewLine = [Environment]::NewLine
    $writes[$settings] = Format-MssqlDatabaseSetting $DiagnosticContext
    $writes[$report] = ($lines -join $reportNewLine) + $reportNewLine
    $writes[$install] = ($out -join "`n") + "`n"
    foreach ($path in $publishOrder + @($settings, $report, $install)) {
        $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($path))
        $stream = [IO.File]::Open($path, [IO.FileMode]::CreateNew)
        try { $stream.Write($enc.GetBytes($writes[$path])) } finally { $stream.Dispose() }
    }
    [pscustomobject]@{
        InstallPath = $install; WarningsReport = $report; Planned = $ordered.Count; WarningCount = $warnings.Count
        Ordered = @($ordered.Id); Warnings = @($warnings | Select-Object Id, Issues); PortableSelfReferences = $usesOwnName
        BatchCount = ($ordered | Measure-Object -Property { $_.Sql.Count } -Sum).Sum
    }
}
