# Copyright © 2026 Andrej Fink (magicprince)

<#
.SYNOPSIS
Builds Install.sql and Install.warnings.txt from an exported schema.
.DESCRIPTION
The exporter calls this helper. It reads object SQL files, discovers dependencies,
and orders object creation. It does not connect to SQL Server or execute SQL.
.NOTES
Install.sql targets a new, empty database and runs with Invoke-Sqlcmd as dbo.
Review warnings and external dependencies before installation. See README.md.
#>

#requires -Version 7.3
function ConvertTo-MssqlFileLabel([string]$Name) {
    $Name -replace '[<>:"/\\|?*\x00-\x1F]', '_'
}

function Get-MssqlFullTextPhase([string]$StatementType) {
    switch -Regex ($StatementType) {
        '^(Create|Alter)FullTextIndexStatement$' { 2; break }
        '^(Create|Alter)(FullTextCatalog|FullTextStopList|SearchPropertyList)Statement$' { 1; break }
        default { 0 }
    }
}

function Get-MssqlPartitionFilegroupWarning($Statements) {
    foreach ($statement in $Statements) {
        if ($statement -is [Microsoft.SqlServer.TransactSql.ScriptDom.CreatePartitionSchemeStatement]) {
            foreach ($filegroup in $statement.FileGroups) {
                if ($filegroup.Value -ine 'PRIMARY') { "Required filegroup: $($filegroup.Value)." }
            }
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

function Get-MssqlJoinTypeWarning($Joins, $ColumnTypes, [string]$SourceDatabase) {
    if (!$ColumnTypes -or !$ColumnTypes.Count) { return }
    foreach ($join in $Joins) {
        [MssqlInstallAstVisitor]::JoinTypeWarnings($join, $ColumnTypes, $SourceDatabase)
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
            $qualified = '[' + $name.Value.Replace(']', ']]') + ']'
        } else {
            $scope = if ($kind -like 'CreateType*') { 'type' }else { 'object' }
            $schema = if ($name.SchemaIdentifier) { $name.SchemaIdentifier.Value }
            elseif ($kind -like '*TriggerStatement' -and $statement.TriggerObject.Name.SchemaIdentifier) { $statement.TriggerObject.Name.SchemaIdentifier.Value }
            elseif ($DefaultSchema) { $DefaultSchema }else { 'dbo' }
            $qualified = '[' + $schema.Replace(']', ']]') + '].[' + $name.BaseIdentifier.Value.Replace(']', ']]') + ']'
        }
        $Names.Add([pscustomobject]@{Key = $scope + $qualified.ToUpperInvariant(); Name = $qualified; Step = $Step })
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

function Get-MssqlInstallPreamble([bool]$MemoryOptimized) {
    if ($MemoryOptimized) {
        "IF @@TRANCOUNT <> 0 THROW 51002, 'Run the memory-optimized installation outside a transaction.', 1;"
        'SET IMPLICIT_TRANSACTIONS OFF;'
    }
    "IF ISNULL(USER_NAME(), N'') <> N'dbo' THROW 51001, 'Run as the owner (dbo) of the empty target database.', 1;"
    "IF DB_ID() <= 4 OR EXISTS (SELECT 1 FROM sys.objects WHERE is_ms_shipped=0) OR EXISTS (SELECT 1 FROM sys.types WHERE is_user_defined=1) THROW 51000, 'Select an empty, non-system target database.', 1;"
    if ($MemoryOptimized) {
        "IF NOT EXISTS (SELECT 1 FROM sys.filegroups AS fg JOIN sys.database_files AS f ON f.data_space_id=fg.data_space_id WHERE fg.type='FX' AND f.state=0) THROW 51003, 'Prepare a MEMORY_OPTIMIZED_DATA filegroup with an online container in the target database.', 1;"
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
// Collect references, CTE names, aliases and qualified function names.
public sealed class MssqlInstallAstVisitor : TSqlFragmentVisitor {
 private static readonly HashSet<string> SystemTypes = new HashSet<string>(System.StringComparer.OrdinalIgnoreCase) {
     "sysname", "geometry", "geography", "hierarchyid"
 };
 private static readonly HashSet<string> OleProcedures = new HashSet<string>(System.StringComparer.OrdinalIgnoreCase) {
     "sp_OACreate", "sp_OADestroy", "sp_OAGetProperty", "sp_OAMethod", "sp_OAGetErrorInfo"
 };
 public readonly List<SchemaObjectName> Names = new List<SchemaObjectName>();
 public readonly List<SchemaObjectName> RequiredNames = new List<SchemaObjectName>();
 public readonly List<string> Aliases = new List<string>();
 public readonly List<string> Ctes = new List<string>();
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
 private static void AddJoinAlias(TableReference reference, Dictionary<string, NamedTableReference> aliases, string sourceDatabase) {
     if (reference is JoinTableReference nested) {
         AddJoinAlias(nested.FirstTableReference, aliases, sourceDatabase);
         AddJoinAlias(nested.SecondTableReference, aliases, sourceDatabase);
         return;
     }
     if (reference is JoinParenthesisTableReference parenthesized) {
         AddJoinAlias(parenthesized.Join, aliases, sourceDatabase);
         return;
     }
     var named = reference as NamedTableReference;
     var aliased = reference as TableReferenceWithAlias;
     string spelling = aliased?.Alias?.Value ?? named?.SchemaObject?.BaseIdentifier?.Value;
     if (spelling == null) return;
     var name = named?.SchemaObject;
     bool local = name?.Identifiers.Count == 2 ||
         (name?.Identifiers.Count == 3 && !string.IsNullOrEmpty(name.SchemaIdentifier?.Value) &&
          string.Equals(name.DatabaseIdentifier?.Value, sourceDatabase, System.StringComparison.OrdinalIgnoreCase));
     aliases[spelling] = !aliases.ContainsKey(spelling) && local ? named : null;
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
                                      Dictionary<string, string> columnTypes, string sourceDatabase, out string reference) {
     reference = null;
     var parts = (operand as ColumnReferenceExpression)?.MultiPartIdentifier?.Identifiers;
     if (parts == null || parts.Count < 2 || parts.Count > 4) return null;
     if (parts.Count == 4 && !string.Equals(parts[0].Value, sourceDatabase, System.StringComparison.OrdinalIgnoreCase)) return null;
     int qualifier = parts.Count - 2;
     if (!aliases.TryGetValue(parts[qualifier].Value, out var table) || table == null) return null;
     var name = table.SchemaObject;
     if (qualifier > 0 && (table.Alias != null || parts[qualifier - 1].Value != name.SchemaIdentifier.Value ||
                          parts[qualifier].Value != name.BaseIdentifier.Value)) return null;
     string column = parts[qualifier + 1].Value;
     reference = parts[qualifier].Value + "." + column;
     if (qualifier > 0) reference = parts[qualifier - 1].Value + "." + reference;
     string key = ColumnKey(name.SchemaIdentifier.Value, name.BaseIdentifier.Value, column);
     return columnTypes.TryGetValue(key, out var type) ? type : null;
 }
 public static IEnumerable<string> JoinTypeWarnings(QualifiedJoin join, Dictionary<string, string> columnTypes, string sourceDatabase) {
     var aliases = new Dictionary<string, NamedTableReference>(System.StringComparer.Ordinal);
     AddJoinAlias(join, aliases, sourceDatabase);
     foreach (var equality in JoinEqualities(join.SearchCondition)) {
         string left = JoinColumnType(equality.FirstExpression, aliases, columnTypes, sourceDatabase, out var leftColumn);
         string right = JoinColumnType(equality.SecondExpression, aliases, columnTypes, sourceDatabase, out var rightColumn);
         if (left != null && right != null && left != right) {
             yield return $"JOIN type mismatch: {leftColumn} ({left}) = {rightColumn} ({right}) at line {equality.StartLine}. SQL Server may convert a column implicitly.";
         }
     }
 }
 public readonly List<ExecuteInsertSource> InsertExecutions = new List<ExecuteInsertSource>();
 public readonly List<string> Functions = new List<string>();
 public readonly List<string> Remote = new List<string>();
 // These references require an external database, linked server or cross-database object.
 public override void ExplicitVisit(OpenQueryTableReference n) { Remote.Add("Linked server: " + n.LinkedServer.Value); base.ExplicitVisit(n); }
 public override void ExplicitVisit(ExecuteSpecification n) { if(n.LinkedServer != null) Remote.Add("Linked server: " + n.LinkedServer.Value); base.ExplicitVisit(n); }
 public override void ExplicitVisit(OpenRowsetTableReference n) { Remote.Add("OPENROWSET provider; review outside this database"); base.ExplicitVisit(n); }
 public override void ExplicitVisit(AdHocTableReference n) { Remote.Add("OPENDATASOURCE provider; review outside this database"); base.ExplicitVisit(n); }
 public override void ExplicitVisit(BulkOpenRowset n) { Remote.Add("OPENROWSET BULK file; review outside this database"); base.ExplicitVisit(n); }
 // Track required references separately from the full reference list.
 public override void ExplicitVisit(SchemaObjectName n) { Names.Add(n); base.ExplicitVisit(n); }
 public override void ExplicitVisit(ColumnReferenceExpression n) {
     if (n.MultiPartIdentifier?.Identifiers.Count == 4) QualifiedColumns.Add(n.MultiPartIdentifier);
     base.ExplicitVisit(n);
 }
 public override void ExplicitVisit(ExecuteInsertSource n) { InsertExecutions.Add(n); base.ExplicitVisit(n); }
 public override void ExplicitVisit(NamedTableReference n) { RequiredNames.Add(n.SchemaObject); if(n.Alias != null) Aliases.Add(n.Alias.Value); base.ExplicitVisit(n); }
 public override void ExplicitVisit(QueryDerivedTable n) { if(n.Alias != null) Aliases.Add(n.Alias.Value); base.ExplicitVisit(n); }
 public override void ExplicitVisit(ProcedureReference n) {
     if (n.Name != null) {
         var parts = n.Name.Identifiers;
         var name = n.Name.BaseIdentifier.Value;
         bool systemOle = parts.Count == 1 && OleProcedures.Contains(name);
         bool dboOleError = parts.Count == 2 && parts[0].Value.Equals("dbo", System.StringComparison.OrdinalIgnoreCase) &&
             name.Equals("sp_OAGetErrorInfo", System.StringComparison.OrdinalIgnoreCase);
         if (!systemOle && !dboOleError) RequiredNames.Add(n.Name);
     }
     base.ExplicitVisit(n);
 }
 public override void ExplicitVisit(UserDataTypeReference n) {
     if (n.Name.Identifiers.Count != 1 || !SystemTypes.Contains(n.Name.BaseIdentifier.Value)) {
         RequiredNames.Add(n.Name);
     }
     base.ExplicitVisit(n);
 }
 public override void ExplicitVisit(CommonTableExpression n) { Ctes.Add(n.ExpressionName.Value); base.ExplicitVisit(n); }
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

function Convert-MssqlSelfReferenceText([string]$Sql, $Ast, [int]$Origin, [string]$SourceDatabase) {
    $visitor = [MssqlInstallAstVisitor]::new()
    $Ast.Accept($visitor)
    $prefixes = @(
        foreach ($reference in $visitor.Names) {
            $ids = $reference.Identifiers
            if ($ids.Count -eq 3 -and $ids[0].Value -ieq $SourceDatabase) {
                [pscustomobject]@{First = $ids[0]; Next = if ($ids[1].Value) { $ids[1] }else { $ids[2] } }
            }
        }
        foreach ($target in $visitor.FunctionTargets) {
            $ids = $target.Identifiers
            if ($ids.Count -eq 2 -and $ids[0].Value -ieq $SourceDatabase) {
                [pscustomobject]@{First = $ids[0]; Next = $ids[1] }
            }
        }
        foreach ($column in $visitor.QualifiedColumns) {
            $ids = $column.Identifiers
            if ($ids[0].Value -ieq $SourceDatabase -and $ids[1].Value -and $ids[2].Value -and $ids[3].Value) {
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

function Get-MssqlTriggerBatchName($Statements, $MetadataCalls) {
    foreach ($statement in $Statements) {
        if ($MetadataCalls.ContainsKey($statement) -and $MetadataCalls[$statement].Trigger) {
            $MetadataCalls[$statement].Trigger
        } elseif ($statement -is [Microsoft.SqlServer.TransactSql.ScriptDom.TriggerStatementBody]) {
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
                    $tables[$key] = [pscustomobject]@{ Batch = $i; Offset = $stmt.Definition.StartOffset + $stmt.Definition.FragmentLength; Identity = $identity }
                }
            } elseif ($stmt -is [Microsoft.SqlServer.TransactSql.ScriptDom.CreateIndexStatement] -and $stmt.Unique -and
                $stmt.Columns.Count -eq 1 -and !$stmt.FilterPredicate -and
                !$stmt.FileStreamOn -and $stmt.OnName.Identifiers.Count -eq 2) {
                $key = $stmt.OnName.Identifiers.Value -join [char]0
                if (!$tables.ContainsKey($key) -or $stmt.Columns[0].Column.ColumnType -ne $tables[$key].Identity) { continue }
                $clause = Get-MssqlInlineGraphIndexSql -Index $stmt -Sql $sql
                if (!$clause) { continue }
                $table = $tables[$key]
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
# The exporter calls this function; PlanOnly checks the plan without writing.
function ConvertTo-MssqlInstallStep([string]$Path, [string]$Phase, [int]$Rank, [string]$Schema, [string]$Key) {
    [pscustomobject]@{
        Id="$Path#$Phase"; Path=$Path; Phase=$Phase; Rank=$Rank; Schema=$Schema; Key=$Key
        Deps    =[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        Issues  =[Collections.Generic.HashSet[string]]::new()
        Sql     =[Collections.Generic.List[string]]::new()
        Batches =[Collections.Generic.List[object]]::new()
        IncludePath=''; Unchanged=$true
    }
}

function Get-MssqlExecutableStatement($Statement) {
    if (!$Statement) { return }
    $Statement
    switch ($Statement.GetType().Name) {
        'BeginEndBlockStatement' { foreach ($child in $Statement.StatementList.Statements) { Get-MssqlExecutableStatement $child } }
        'IfStatement' {
            Get-MssqlExecutableStatement $Statement.ThenStatement
            if ($Statement.ElseStatement) { Get-MssqlExecutableStatement $Statement.ElseStatement }
        }
        'WhileStatement' { Get-MssqlExecutableStatement $Statement.Statement }
        'TryCatchStatement' {
            foreach ($child in @($Statement.TryStatements.Statements) + @($Statement.CatchStatements.Statements)) {
                Get-MssqlExecutableStatement $child
            }
        }
    }
}

function Read-MssqlLocalLiteralName($Literal, $Parser, [int]$MaxParts) {
    if ($Literal -isnot [Microsoft.SqlServer.TransactSql.ScriptDom.StringLiteral]) { return }
    $value = $Literal.Value.Trim()
    if (!$value) { return }
    $errors = $null
    $name = $Parser.ParseSchemaObjectName([IO.StringReader]::new($value), [ref]$errors)
    if (!$errors.Count -and $name -and $name.FragmentLength -eq $value.Length -and
        $name.Identifiers.Count -le $MaxParts -and !($name.Identifiers | Where-Object { !$_.Value })) { $name }
}

function Get-MssqlSchemaMetadataCall($Statement, $Parser) {
    $spec = $Statement.ExecuteSpecification
    if ($spec.Variable -or $spec.ExecuteContext -or $Statement.Options.Count) { return }
    $entity = $spec.ExecutableEntity
    if ($entity -isnot [Microsoft.SqlServer.TransactSql.ScriptDom.ExecutableProcedureReference]) { return }
    $procedure = $entity.ProcedureReference.ProcedureReference
    if (!$procedure) { return }
    $name = $procedure.Name
    if ($spec.LinkedServer -or !$name -or $name.Identifiers.Count -gt 2 -or
        ($name.Identifiers.Count -eq 2 -and $name.SchemaIdentifier.Value -ine 'sys') -or
        $procedure.FragmentLength -ne $name.FragmentLength) { return }
    $operation = $name.BaseIdentifier.Value.ToLowerInvariant()
    $nameParameter = switch ($operation) {
        'sp_settriggerorder' { '@triggername' }
        'sp_bindrule' { '@rulename' }
        'sp_bindefault' { '@defname' }
        default { return }
    }
    $allowed = if ($operation -eq 'sp_settriggerorder') {
        $nameParameter, '@order', '@stmttype', '@namespace'
    } else {
        $nameParameter, '@objname', '@futureonly'
    }
    $arguments = @{}
    foreach ($parameter in $entity.Parameters) {
        if (!$parameter.Variable -or $parameter.IsOutput) { return }
        $key = $parameter.Variable.Name
        if ($key -notin $allowed -or $arguments.ContainsKey($key)) { return }
        $arguments[$key] = $parameter.ParameterValue
    }
    if ($operation -eq 'sp_settriggerorder') {
        $trigger = Read-MssqlLocalLiteralName -Literal $arguments[$nameParameter] -Parser $Parser -MaxParts 2
        if (!$trigger -or ($arguments.ContainsKey('@namespace') -and
                $arguments['@namespace'] -isnot [Microsoft.SqlServer.TransactSql.ScriptDom.NullLiteral]) -or
            $arguments['@order'] -isnot [Microsoft.SqlServer.TransactSql.ScriptDom.StringLiteral] -or
            $arguments['@order'].Value -notin 'First', 'Last', 'None' -or
            $arguments['@stmttype'] -isnot [Microsoft.SqlServer.TransactSql.ScriptDom.StringLiteral] -or
            $arguments['@stmttype'].Value -notin 'INSERT', 'UPDATE', 'DELETE') { return }
        return [pscustomobject]@{Phase = 'triggers'; Trigger = $trigger.BaseIdentifier.Value; Procedure = $name }
    }
    if ((Read-MssqlLocalLiteralName -Literal $arguments[$nameParameter] -Parser $Parser -MaxParts 2) -and
        (Read-MssqlLocalLiteralName -Literal $arguments['@objname'] -Parser $Parser -MaxParts 3) -and
        (!$arguments.ContainsKey('@futureonly') -or
        ($arguments['@futureonly'] -is [Microsoft.SqlServer.TransactSql.ScriptDom.StringLiteral] -and
        $arguments['@futureonly'].Value -ieq 'futureonly'))) {
        [pscustomobject]@{Phase = 'properties'; Trigger = $null; Procedure = $name }
    }
}

function Assert-MssqlSchemaInput([string]$Sql, $Ast, [string]$Path, $Parser, $MetadataCalls) {
    foreach ($token in $Ast.ScriptTokenStream) {
        if ($token.TokenType -notin @('Colon', 'Bang')) { continue }
        $start = 1 + [Math]::Max($Sql.LastIndexOf([char]10, $token.Offset), $Sql.LastIndexOf([char]13, $token.Offset))
        if ([string]::IsNullOrWhiteSpace($Sql.Substring($start, $token.Offset - $start))) {
            throw "SQLCMD commands are not allowed in object files: $Path (line $($token.Line))."
        }
    }
    $topLevel = @($Ast.Batches.Statements)
    foreach ($stmt in ($topLevel | ForEach-Object { Get-MssqlExecutableStatement $_ })) {
        $kind = $stmt.GetType().Name
        if ($kind -match '^(Use|BeginTransaction|CommitTransaction|RollbackTransaction|SaveTransaction|CreateDatabase|AlterDatabase.*|Drop.*|Insert|Update|Delete|Merge|TruncateTable|Grant|Deny|Revoke|CreateLogin|AlterLogin.*|CreateServerRole|AlterServerRole|CreateEndpoint|AlterEndpoint|AlterServerConfiguration.*|CreateServerAudit(?:Specification)?|AlterServerAudit(?:Specification)?|AlterResourceGovernor|(?:Create|Alter)(?:External)?ResourcePool|(?:Create|Alter)WorkloadGroup|(?:Create|Alter)AvailabilityGroup)Statement$' -or
            ($kind -eq 'SelectStatement' -and $stmt.Into) -or
            ($kind -in @('CreateTriggerStatement', 'CreateOrAlterTriggerStatement', 'AlterTriggerStatement', 'EnableDisableTriggerStatement') -and $stmt.TriggerObject.TriggerScope -eq 'AllServer') -or
            ($kind -in @('CreateEventSessionStatement', 'AlterEventSessionStatement') -and $stmt.SessionScope -eq 'Server') -or
            ($kind -eq 'AlterAuthorizationStatement' -and !$stmt.ToSchemaOwner)) {
            throw "Statement outside a schema-only installation: $kind in $Path."
        }
        if ($kind -eq 'ExecuteStatement') {
            $spec = $stmt.ExecuteSpecification
            $entity = $spec.ExecutableEntity
            $name = if ($entity -is [Microsoft.SqlServer.TransactSql.ScriptDom.ExecutableProcedureReference] -and
                $entity.ProcedureReference.ProcedureReference) { $entity.ProcedureReference.ProcedureReference.Name }
            if (!$spec.LinkedServer -and $name -and $name.BaseIdentifier.Value -ieq 'sp_addextendedproperty' -and
                ($name.Identifiers.Count -eq 1 -or ($name.Identifiers.Count -eq 2 -and $name.SchemaIdentifier.Value -ieq 'sys'))) { continue }
            $call = if ($stmt -in $topLevel) { Get-MssqlSchemaMetadataCall -Statement $stmt -Parser $Parser }
            if (!$call) { throw "Unexpected top-level EXEC in $Path." }
            # Phase planning uses the statement; dependency analysis uses its procedure name.
            $MetadataCalls[$stmt] = $call
            $MetadataCalls[$call.Procedure] = $call
        }
    }
}

function Publish-MssqlInstallPackage([string[]]$Paths, $Writes, [Text.Encoding]$Encoding) {
    $staged = [Collections.Generic.List[object]]::new()
    $published = $false
    try {
        foreach ($path in $Paths) {
            $directory = [IO.Path]::GetDirectoryName($path)
            $null = [IO.Directory]::CreateDirectory($directory)
            $temporary = Join-Path $directory ('.mssqldump-' + [Guid]::NewGuid().ToString('N'))
            $entry = [pscustomobject]@{
                Path = $path; Temporary = $temporary; Backup = $temporary + '.bak'
                Replaced = $false; Created = $false
            }
            $staged.Add($entry)
            [IO.File]::WriteAllText($temporary, $Writes[$path], $Encoding)
        }

        # Replace in the same directory and keep the previous bytes until the manifest succeeds.
        foreach ($entry in $staged) {
            if ([IO.File]::Exists($entry.Path)) {
                [IO.File]::Replace($entry.Temporary, $entry.Path, $entry.Backup)
                $entry.Replaced = $true
            } else {
                [IO.File]::Move($entry.Temporary, $entry.Path)
                $entry.Created = $true
            }
        }
        $published = $true
    } catch {
        for ($i = $staged.Count - 1; $i -ge 0; $i--) {
            $entry = $staged[$i]
            try {
                if ($entry.Replaced -or [IO.File]::Exists($entry.Backup)) {
                    [IO.File]::Move($entry.Backup, $entry.Path, $true)
                } elseif ($entry.Created) {
                    [IO.File]::Delete($entry.Path)
                }
            } catch {
                Write-Warning "Could not roll back $($entry.Path). Any backup is retained at $($entry.Backup)." -WarningAction Continue
            }
        }
        throw
    } finally {
        foreach ($entry in $staged) {
            $cleanup = @($entry.Temporary)
            if ($published) { $cleanup += $entry.Backup }
            foreach ($path in $cleanup) {
                try { [IO.File]::Delete($path) }
                catch { Write-Warning "Could not remove temporary file: $path." -WarningAction Continue }
            }
        }
    }
}

function Write-MssqlInstall {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$DumpPath,
        [Parameter(Mandatory)][string]$SourceDatabase,
        [Parameter(Mandatory)][string]$ScriptDomPath,
        [switch]$PlanOnly,
        [switch]$PrepareFiles,
        [string]$OutputPath,
        [Alias('KnownDeferrals')][hashtable]$KnownWarnings = @{},
        $DiagnosticContext
    )
    # Read strict UTF-8. Rank orders only independent steps.
    Initialize-MssqlInstallParser $ScriptDomPath
    $root = (Get-Item -LiteralPath $DumpPath -Force -ErrorAction Stop).FullName
    $enc = [Text.UTF8Encoding]::new($false, $true)
    $parser = [Microsoft.SqlServer.TransactSql.ScriptDom.TSql160Parser]::new($true)
    $rank = @{schema = 0; type = 10; xmlschema = 10; seq = 10; rule = 10; default = 10; partition = 15; table = 30; udf = 20; view = 40; sp = 50; synonym = 35; trigger = 70; securitypolicy = 75; fulltext = 85 }
    $lateRank = @{keys = 60; triggers = 70; properties = 80; fulltext = 90 }
    $phaseDirectories = [ordered]@{}
    $legacyLayout = [IO.Directory]::Exists((Join-Path $root '_late'))
    foreach ($phase in 'keys', 'triggers', 'properties', 'fulltext') {
        $phaseDirectories[$phase] = if ($legacyLayout) { Join-Path '_late' $phase }else { "ref_$phase" }
    }
    $defaultSchemas = @('dbo', 'guest', 'sys', 'INFORMATION_SCHEMA', 'db_owner', 'db_accessadmin', 'db_securityadmin', 'db_ddladmin', 'db_backupoperator', 'db_datareader', 'db_datawriter', 'db_denydatareader', 'db_denydatawriter')
    $map = @{}
    $nodes = [Collections.Generic.List[object]]::new()
    $metadataCalls = [Collections.Generic.Dictionary[object, object]]::new()
    $usesOwnName = $false
    $hasMemoryOptimizedDdl = $false
    # Expected folders match the groups created by the exporter.
    $dirs = @(Get-ChildItem -LiteralPath $root -Directory -ErrorAction Stop)
    foreach ($dir in $dirs) {
        if (!$rank.ContainsKey($dir.Name)) { continue }
        foreach ($f in Get-ChildItem -LiteralPath $dir.FullName -File -Filter '*.sql' -ErrorAction Stop) {
            $rel = [IO.Path]::GetRelativePath($root, $f.FullName)
            $base = $f.BaseName -replace '\.[^.]+$', ''
            $folder = $dir.Name
            $schema = ''
            $short = $base
            # Derive schema and object name from the filename for dependency lookup.
            if ($folder -in @('type', 'xmlschema', 'seq', 'rule', 'default', 'table', 'udf', 'view', 'sp', 'synonym', 'securitypolicy') -and $base.Contains('.')) {
                $schema = $base.Substring(0, $base.IndexOf('.'))
                $short = $base.Substring($schema.Length + 1)
            }
            $key = if ($schema) { "$schema.$short" }else { $short }
            $main = ConvertTo-MssqlInstallStep -Path $rel -Phase 'main' -Rank $rank[$folder] -Schema $schema -Key $key
            $nodes.Add($main)
            if ($KnownWarnings.ContainsKey($key)) { $main.Issues.Add([string]$KnownWarnings[$key]) | Out-Null }
            $lookup = if ($folder -eq 'schema') { "schema:$key" }elseif ($folder -eq 'fulltext') { "fulltext:$($f.BaseName)" }else { $key }
            if (!$map.ContainsKey($lookup)) { $map[$lookup] = [Collections.Generic.List[object]]::new() }
            $map[$lookup].Add($main)
            $sql = [IO.File]::ReadAllText($f.FullName, $enc)
            if ($folder -eq 'table' -and $sql -match '\bAS\s+(?:NODE|EDGE)\b') {
                $rewritten = Convert-MssqlGraphIndex -Batches @($sql) -Parser $parser
                $main.Unchanged = $rewritten -ceq $sql
                $sql = $rewritten
            }
            $mainLength = $sql.Length
            $existingParts = [ordered]@{}
            foreach ($phase in $phaseDirectories.psbase.Keys) {
                $part = Join-Path $root (Join-Path $phaseDirectories[$phase] $rel)
                try {
                    $partSql = [IO.File]::ReadAllText($part, $enc)
                } catch [IO.FileNotFoundException], [IO.DirectoryNotFoundException] {
                    continue
                }
                $existingParts[$phase] = $part
                $sql += [char]10 + $partSql
            }
            $errs = $null
            $ast = Read-MssqlInstallSql -Sql $sql -Parser $parser -Errors ([ref]$errs)
            Assert-MssqlSchemaInput -Sql $sql -Ast $ast -Path $rel -Parser $parser -MetadataCalls $metadataCalls
            if (!$hasMemoryOptimizedDdl) { $hasMemoryOptimizedDdl = Test-MssqlMemoryOptimizedDdl $ast }
            if ($errs.Count) {
                $main.Issues.Add("ScriptDom error $($errs[0].Number) at line $($errs[0].Line). Original SQL included unchanged.") | Out-Null
                $main.IncludePath = $f.FullName
                foreach ($phase in $existingParts.psbase.Keys) {
                    $partStep = ConvertTo-MssqlInstallStep -Path $rel -Phase $phase -Rank $lateRank[$phase] -Schema $schema -Key $key
                    $partStep.IncludePath = $existingParts[$phase]
                    $null = $partStep.Deps.Add($main.Id)
                    $nodes.Add($partStep)
                }
                continue
            }
            # Keep batches intact; GO boundaries can matter to SQL Server.
            $stage = @{main = $main }
            $hasTableTriggers = $folder -in @('table', 'view')
            $inlineTriggerNames = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
            foreach ($span in (Get-MssqlBatchSpan $sql $ast)) {
                $batch = $span.Ast
                $stmts = @($batch.Statements)
                if (!$stmts.Count) { continue }
                $groups = @(@(foreach ($stmt in $stmts) {
                            $kind = $stmt.GetType().Name
                            if ($kind -eq 'CreatePartitionFunctionStatement') { $main.Rank = $rank['partition'] - 1 }
                            $ftPhase = Get-MssqlFullTextPhase $kind
                            $allowed = '^(Create(Schema|Table|Procedure|Function|View|Trigger|Index|XmlIndex|SpatialIndex|ColumnStoreIndex|Sequence|Rule|Default|Synonym|XmlSchemaCollection|PartitionFunction|PartitionScheme|TypeTable|TypeUddt|TypeUdt|SecurityPolicy)|AlterSecurityPolicy|AlterTable(AddTableElement|ConstraintModification|TriggerModification|AlterColumn|Set)|CreateOrAlterTrigger|AlterTrigger|EnableDisableTrigger|PredicateSet|AlterAuthorization|Execute)Statement$'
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
                            if ($kind -eq 'PredicateSetStatement') { 'set' }
                            elseif ($ftPhase -eq 2) { 'fulltext' }
                            elseif ($kind -eq 'AlterTableAddTableElementStatement' -and @($stmt.Definition.TableConstraints | Where-Object { $_ -is [Microsoft.SqlServer.TransactSql.ScriptDom.ForeignKeyConstraintDefinition] }).Count) { 'keys' }
                            elseif ($kind -eq 'AlterTableConstraintModificationStatement') { 'keys' }
                            elseif ($hasTableTriggers -and $kind -in @('CreateTriggerStatement', 'AlterTableTriggerModificationStatement', 'EnableDisableTriggerStatement')) { 'triggers' }
                            elseif ($metadataCalls.ContainsKey($stmt)) { $metadataCalls[$stmt].Phase }
                            elseif ($kind -eq 'ExecuteStatement') { 'properties' }
                            else { 'main' }
                        }) | Sort-Object -Unique)
                # Keep mixed batches intact in the main phase.
                if ($groups.Count -ne 1) {
                    $main.Issues.Add('Mixed SQL batch kept together; review execution order.') | Out-Null
                }
                $group = if ($groups.Count -eq 1) { $groups[0] }else { 'main' }
                $triggerNames = [string[]]@(if ($hasTableTriggers) { Get-MssqlTriggerBatchName $stmts $metadataCalls })
                $fromMain = $stmts[0].StartOffset -lt $mainLength
                if ($group -eq 'main' -and $fromMain) { $inlineTriggerNames.UnionWith($triggerNames) }
                $main.Batches.Add([pscustomobject]@{Group = $group; Ast = $batch; Text = $span.Text; Start = $span.Start; HasGo = $span.HasGo; TriggerNames = $triggerNames; FromMain = $fromMain })
            }
            $fileBatches = @($main.Batches.ToArray())
            $main.Batches.Clear()
            if ($inlineTriggerNames.Count) {
                # A batch naming several triggers links their ordering. An ALL operation links every trigger.
                $candidates = @($fileBatches | Where-Object { $_.Group -eq 'triggers' -and $_.FromMain })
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
                    $n = ConvertTo-MssqlInstallStep -Path $rel -Phase $group -Rank $lateRank[$group] -Schema $schema -Key $key
                    $n.Deps.Add($main.Id) | Out-Null
                    $stage[$group] = $n
                    $nodes.Add($n)
                }
                $step = $stage[$group]
                foreach ($setting in $sets) { $step.Batches.Add($setting) }
                $sets.Clear()
                $step.Batches.Add($batch)
            }
            foreach ($setting in $sets) { $main.Batches.Add($setting) }
            # Extended properties can refer to constraints or triggers.
            if ($stage.ContainsKey('properties')) {
                foreach ($group in @('keys', 'triggers')) { if ($stage.ContainsKey($group)) { $stage['properties'].Deps.Add($stage[$group].Id) | Out-Null } }
            }
        }
    }
    if (!$nodes.Count) { throw 'No SQL object files were found.' }
    $filegroupWarnings = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $declaredNames = [Collections.Generic.List[object]]::new()
    # Build the dependency graph after collecting all objects.
    foreach ($n in $nodes) {
        if ($n.Schema -and $n.Schema -notin $defaultSchemas) {
            $dep = "schema:$($n.Schema)"
            if ($map.ContainsKey($dep)) { $n.Deps.Add($map[$dep][0].Id) | Out-Null }
            else { $n.Issues.Add("Missing schema declaration: $($n.Schema).") | Out-Null }
        }
        # Read references from the SQL syntax tree, not similar words in comments.
        $visitor = [MssqlInstallAstVisitor]::new()
        foreach ($batch in $n.Batches) {
            $batch.Ast.Accept($visitor)
            Add-MssqlDeclaredName -Names $declaredNames -Statements $batch.Ast.Statements -DefaultSchema $n.Schema -Step $n
            foreach ($warning in (Get-MssqlSqlCollationWarning $batch.Ast)) { $n.Issues.Add($warning) | Out-Null }
            foreach ($warning in (Get-MssqlPartitionFilegroupWarning $batch.Ast.Statements)) {
                if ($filegroupWarnings.Add($warning)) { $n.Issues.Add($warning) | Out-Null }
            }
            foreach ($stmt in $batch.Ast.Statements) {
                $options = @()
                $catalog = $null
                if ($stmt -is [Microsoft.SqlServer.TransactSql.ScriptDom.CreateFullTextIndexStatement]) {
                    $catalog = $stmt.CatalogAndFileGroup.CatalogName
                    $options = $stmt.Options
                } elseif ($stmt -is [Microsoft.SqlServer.TransactSql.ScriptDom.AlterFullTextIndexStatement]) {
                    if ($stmt.Action -is [Microsoft.SqlServer.TransactSql.ScriptDom.SetStopListAlterFullTextIndexAction]) { $options = @($stmt.Action.StopListOption) }
                    if ($stmt.Action -is [Microsoft.SqlServer.TransactSql.ScriptDom.SetSearchPropertyListAlterFullTextIndexAction]) { $options = @($stmt.Action.SearchPropertyListOption) }
                } else { continue }
                $prerequisites = @(if ($catalog) { "$($catalog.Value).FullTextCatalog" }
                    foreach ($option in $options) {
                        if ($option.PSObject.Properties['StopListName'] -and $option.StopListName) {
                            $stopList = $option.StopListName
                            if ($stopList.Value -ine 'SYSTEM' -or $stopList.QuoteType -ne 'NotQuoted') { "$($stopList.Value).FullTextStopList" }
                        }
                        if ($option.PSObject.Properties['PropertyListName'] -and $option.PropertyListName) { "$($option.PropertyListName.Value).SearchPropertyList" }
                    })
                foreach ($prerequisite in $prerequisites) {
                    $dependency = 'fulltext:' + (ConvertTo-MssqlFileLabel $prerequisite)
                    if ($map.ContainsKey($dependency)) { $n.Deps.Add($map[$dependency][0].Id) | Out-Null }
                    else { $n.Issues.Add("Missing full-text prerequisite: $prerequisite.") | Out-Null }
                }
            }
        }
        if ($DiagnosticContext) {
            foreach ($warning in (Get-MssqlJoinTypeWarning -Joins $visitor.Joins -ColumnTypes $DiagnosticContext.ColumnTypes -SourceDatabase $SourceDatabase)) { $n.Issues.Add($warning) | Out-Null }
        }
        foreach ($remote in $visitor.Remote) { $n.Issues.Add("External prerequisite: $remote.") | Out-Null }
        $refs = [Collections.Generic.List[object]]::new()
        $required = [Collections.Generic.HashSet[object]]::new()
        foreach ($ref in $visitor.RequiredNames) { $required.Add($ref) | Out-Null }
        foreach ($ref in $visitor.Names) {
            if ($metadataCalls.ContainsKey($ref)) { continue }
            $tokens = @($ref.Identifiers | ForEach-Object Value)
            if ($tokens.Count) { $refs.Add([pscustomobject]@{Id = $tokens; Required = $required.Contains($ref) }) }
        }
        # Add qualified function dependencies by full name.
        for ($j = 0; $j -lt $visitor.FunctionTargets.Count; $j++) {
            $parts = @($visitor.FunctionTargets[$j].Identifiers | ForEach-Object Value) + @($visitor.Functions[$j])
            $refs.Add([pscustomobject]@{Id = $parts; Required = $true })
        }
        foreach ($ref in $refs) {
            $parts = $ref.Id
            $leaf = $parts[-1]
            # Exclude pseudo tables, temporary objects and external references from the local graph.
            if (($parts.Count -eq 1 -and $leaf -in @('inserted', 'deleted')) -or $leaf.StartsWith('#') -or $leaf.StartsWith('@')) { continue }
            if ($parts.Count -gt 3 -or ($parts.Count -eq 3 -and $parts[0] -ine $SourceDatabase)) {
                $n.Issues.Add("External prerequisite: $($parts -join '.').") | Out-Null
                continue
            }
            if ($parts.Count -eq 3) { $usesOwnName = $true }
            if ($parts.Count -ge 2 -and $parts[-2] -in @('sys', 'INFORMATION_SCHEMA')) { continue }
            if ($parts.Count -eq 1 -and ($visitor.Ctes -contains $leaf -or $leaf -in @('sp_executesql', 'sp_addextendedproperty', 'sp_getapplock', 'sp_releaseapplock', 'sp_xml_preparedocument', 'sp_xml_removedocument'))) { continue }
            # Resolve an unqualified name in its object schema, then dbo.
            # CREATE SCHEMA names and schema-qualified object names are separate graph keys.
            $fileLeaf = ConvertTo-MssqlFileLabel $leaf
            $target = if ($parts.Count -ge 2 -and $parts[-2]) { (ConvertTo-MssqlFileLabel $parts[-2]) + '.' + $fileLeaf }elseif ($n.Schema -and $map.ContainsKey("$($n.Schema).$fileLeaf")) { "$($n.Schema).$fileLeaf" }else { "dbo.$fileLeaf" }
            if (!$map.ContainsKey($target) -and $parts.Count -eq 1 -and $map.ContainsKey($fileLeaf)) { $target = $fileLeaf }
            $candidates = @(if ($map.ContainsKey($target)) { $map[$target] })
            # A single spelling keeps the usual case-insensitive lookup.
            if ($candidates.Count -gt 1 -and @($candidates | Where-Object { $_.Key -cne $candidates[0].Key }).Count) {
                $candidates = @($candidates | Where-Object Key -CEQ $target)
            }
            if ($candidates.Count) {
                foreach ($d in $candidates) {
                    if ($d.Key -cne $n.Key -and $d.Id -cne $n.Id) { $n.Deps.Add($d.Id) | Out-Null }
                }
            } elseif ($ref.Required -and !($parts.Count -eq 1 -and $visitor.Aliases -contains $leaf)) {
                $n.Issues.Add("Unresolved local reference: $target.") | Out-Null
            }
        }
        # Shorten only static references to the source database, never literals.
        foreach ($batch in $n.Batches) {
            $text = Convert-MssqlSelfReferenceText -Sql $batch.Text -Ast $batch.Ast -Origin $batch.Start -SourceDatabase $SourceDatabase
            if ($text -cne $batch.Text) {
                if ($n.Phase -eq 'main') { $n.Unchanged = $false }
            }
            if (!$batch.HasGo) { $text = $text.TrimEnd() + [Environment]::NewLine + 'GO' + [Environment]::NewLine }
            elseif (!$text.EndsWith("`n") -and !$text.EndsWith("`r")) { $text += [Environment]::NewLine }
            $n.Sql.Add($text)
        }
    }
    foreach ($warning in (Get-MssqlCaseDistinctNameWarning $declaredNames)) {
        $warning.Step.Issues.Add($warning.Text) | Out-Null
    }
    # Known dependencies determine order; warnings keep SQL in the plan.
    $pending = [Collections.Generic.List[object]]::new()
    $byId = @{}
    foreach ($n in $nodes) { $pending.Add($n); $byId[$n.Id] = $n }
    $done = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $ordered = [Collections.Generic.List[object]]::new()
    while ($pending.Count) {
        $ready = $pending | Where-Object { $_.Deps.IsSubsetOf($done) } | Sort-Object Rank, Id | Select-Object -First 1
        if (!$ready) {
            # Follow pending dependencies until a cycle repeats to select a cycle member.
            $ready = $pending | Sort-Object Rank, Id | Select-Object -First 1
            $visited = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
            while ($visited.Add($ready.Id)) {
                $next = $ready.Deps | Where-Object { !$done.Contains($_) } | Sort-Object | Select-Object -First 1
                $ready = $byId[$next]
            }
            $waiting = @($ready.Deps | Where-Object { !$done.Contains($_) } | Sort-Object)
            $null = $ready.Issues.Add("Dependency cycle. This step precedes: $($waiting -join ', ').")
        }
        $ordered.Add($ready)
        $null = $done.Add($ready.Id)
        $null = $pending.Remove($ready)
    }
    $warnings = @($ordered | Where-Object { $_.Issues.Count } | Sort-Object Path, Phase)
    # Place both files beside the export unless another output path is supplied.
    $outRoot = if ($OutputPath) { (Get-Item -LiteralPath $OutputPath -Force -ErrorAction Stop).FullName }else { $root }
    $install = Join-Path $outRoot 'Install.sql'
    $report = Join-Path $outRoot 'Install.warnings.txt'
    if (!$PlanOnly) {
        $nl = [Environment]::NewLine
        $out = [Collections.Generic.List[string]]::new()
        # Require an owned, empty, non-system target database.
        $out.Add(':ON ERROR EXIT')
        $out.Add("-- Schema only. Included steps: $($ordered.Count). Steps with warnings: $($warnings.Count); see Install.warnings.txt.")
        foreach ($line in (Get-MssqlInstallPreamble $hasMemoryOptimizedDdl)) { $out.Add($line) }
        # Separate late batches without duplicating definitions.
        $writes = [ordered]@{}
        foreach ($file in ($nodes | Group-Object Path)) {
            $main = @($file.Group | Where-Object Phase -EQ 'main')[0]
            $late = @($file.Group | Where-Object Phase -NE 'main')
            foreach ($n in $file.Group) {
                if ($n.IncludePath) { continue }
                $path = if ($n.Phase -eq 'main') { $n.Path }else { Join-Path $phaseDirectories[$n.Phase] $n.Path }
                $abs = Join-Path $root $path
                $original = if ([IO.File]::Exists($abs)) { [IO.File]::ReadAllText($abs, $enc) }else { '' }
                $body = ($n.Sql -join '').TrimStart([char[]]"`r`n")
                if ($n.Phase -eq 'main' -and !$late.Count -and $n.Unchanged -and $original) { $body = $original }
                if ($body -cne $original) {
                    if (!$PrepareFiles) { throw "Run with -PrepareFiles on a writable copy to split or normalize: $path" }
                    $writes[$abs] = $body
                }
                $n.IncludePath = $abs
            }
        }
        # Run SQLCMD from the Install.sql directory; includes use relative forward-slash paths.
        $afterCommit = [Collections.Generic.List[string]]::new()
        foreach ($n in $ordered) {
            if (!$n.IncludePath) { throw "Missing include path: $($n.Id)" }
            $path = [IO.Path]::GetRelativePath($outRoot, $n.IncludePath).Replace('\', '/')
            $includes = if ($n.Phase -eq 'fulltext' -or ($n.Path -split '[/\\]', 2)[0] -eq 'fulltext') { , $afterCommit }else { , $out }
            $includes.Add(':r "' + $path + '"')
            $includes.Add('GO')
        }
        if (!$hasMemoryOptimizedDdl) {
            $out.Add('COMMIT TRANSACTION;')
            $out.Add('GO')
        }
        $out.AddRange($afterCommit)
        $lines = [Collections.Generic.List[string]]::new()
        # The report explains static analysis limits; it does not verify deployment.
        $lines.Add("Source DB: $SourceDatabase. Included steps: $($ordered.Count). Steps with warnings: $($warnings.Count).")
        $lines.Add('Warnings are advisory. SQL Server determines the result of installation. External dependencies must be available. Literal and dynamic references are kept as written.')
        if ($DiagnosticContext) {
            if ($DiagnosticContext.Notice) { $lines.Add($DiagnosticContext.Notice) }
            $databaseWarning = Get-MssqlLegacyCollationWarning $DiagnosticContext.Collation
            if ($databaseWarning) { $lines.Add("Source database: $databaseWarning") }
        }
        foreach ($n in $warnings) { foreach ($problem in ($n.Issues | Sort-Object)) { $lines.Add("$($n.Id): $problem") } }
        # Publish deferred batches before their main file and Install.sql last.
        $phasePrefix = Join-Path $root $(if ($legacyLayout) { '_late\' }else { 'ref_' })
        $publishOrder = @($writes.Keys | Sort-Object { if ($_.StartsWith($phasePrefix, [StringComparison]::OrdinalIgnoreCase)) { 0 }else { 1 } })
        $writes[$report] = ($lines -join $nl) + $nl
        $writes[$install] = ($out -join $nl) + $nl
        Publish-MssqlInstallPackage -Paths ($publishOrder + @($report, $install)) -Writes $writes -Encoding $enc
    }
    [pscustomobject]@{InstallPath = $install; WarningsReport = $report; Planned = $ordered.Count; WarningCount = $warnings.Count; Ordered = @($ordered.Id); Warnings = @($warnings | Select-Object Id, Issues); PortableSelfReferences = $usesOwnName }
}
