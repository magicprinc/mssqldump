# Copyright © 2026 Andrej Fink (magicprinc)

<#
.SYNOPSIS
Provides shared SQL Server connections and catalog queries.
.DESCRIPTION
The exporter loads this file before connecting. The profile wizard also uses it to
verify schema access before saving a connection profile.
#>

#requires -Version 7.3

function Assert-MssqlSchemaAccess($Connection, [string]$Database) {
    $verify = $Connection.CreateCommand()
    try {
        $verify.CommandText = "SELECT CASE WHEN DB_ID(@db)=DB_ID() AND HAS_PERMS_BY_NAME(DB_NAME(),'DATABASE','VIEW DEFINITION')=1 THEN 1 ELSE 0 END"
        $verify.Parameters.Add('@db', [System.Data.SqlDbType]::NVarChar, 128).Value = $Database
        if ([int]$verify.ExecuteScalar() -ne 1) {
            throw 'Wrong database or no VIEW DEFINITION; refusing an incomplete dump.'
        }
    } finally {
        $verify.Dispose()
    }
}

function Resolve-MssqlWindowsIdentity([string]$UserName, [string]$Domain) {
    $user = ([string]$UserName).Trim()
    $selectedDomain = ([string]$Domain).Trim()
    if ([string]::IsNullOrWhiteSpace($user)) {
        throw 'Windows domain authentication requires a user name.'
    }
    if ($user.Contains('\')) {
        $parts = $user.Split('\', 2)
        if ([string]::IsNullOrWhiteSpace($parts[0]) -or [string]::IsNullOrWhiteSpace($parts[1])) {
            throw 'Windows user name must be DOMAIN\user.'
        }
        if ($selectedDomain -and $selectedDomain -ine $parts[0]) {
            throw 'Windows user name domain does not match the supplied domain.'
        }
        return [pscustomobject]@{ User = $parts[1].Trim(); Domain = $parts[0].Trim() }
    }
    if ($user.Contains('@')) {
        return [pscustomobject]@{ User = $user; Domain = '' }
    }
    return [pscustomobject]@{ User = $user; Domain = $selectedDomain }
}

function Initialize-MssqlWindowsLogon {
    if ('MssqlWindowsLogon' -as [type]) { return }
    Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
public sealed class MssqlWindowsLogon : IDisposable {
    [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern bool LogonUser(string user, string domain, string password, int type, int provider, out IntPtr token);
    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern bool ImpersonateLoggedOnUser(IntPtr token);
    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern bool RevertToSelf();
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool CloseHandle(IntPtr handle);
    private IntPtr token;
    private bool active;
    public MssqlWindowsLogon(string user, string domain, string password) {
        IntPtr newToken;
        if (!LogonUser(user, string.IsNullOrEmpty(domain) ? null : domain, password, 9, 0, out newToken))
            throw new Win32Exception(Marshal.GetLastWin32Error());
        token = newToken;
        if (!ImpersonateLoggedOnUser(token)) {
            int error = Marshal.GetLastWin32Error();
            CloseHandle(token);
            token = IntPtr.Zero;
            throw new Win32Exception(error);
        }
        active = true;
    }
    public void Dispose() {
        bool revertFailed = false;
        int error = 0;
        if (active) {
            if (!RevertToSelf()) {
                error = Marshal.GetLastWin32Error();
                revertFailed = true;
            }
            active = false;
        }
        if (token != IntPtr.Zero) {
            CloseHandle(token);
            token = IntPtr.Zero;
        }
        if (revertFailed) {
            throw new Win32Exception(error);
        }
    }
}
'@
}

function Open-MssqlWindowsConnection($Builder, [PSCredential]$Credential, [string]$Domain) {
    if (!$IsWindows) {
        throw 'Windows domain authentication requires Windows.'
    }
    if (!$Credential) {
        throw 'Windows domain authentication requires -Credential.'
    }
    $identity = Resolve-MssqlWindowsIdentity -UserName $Credential.UserName -Domain $Domain
    Initialize-MssqlWindowsLogon
    $plainPassword = $Credential.GetNetworkCredential().Password
    $logon = $null
    $connection = $null
    try {
        $logon = [MssqlWindowsLogon]::new($identity.User, $identity.Domain, $plainPassword)
        $integrated = [Microsoft.Data.SqlClient.SqlConnectionStringBuilder]::new($Builder.ConnectionString)
        $integrated['Integrated Security'] = $true
        $connection = [Microsoft.Data.SqlClient.SqlConnection]::new($integrated.ConnectionString)
        $connection.Open()
        return $connection
    } catch {
        if ($null -ne $connection) { $connection.Dispose() }
        throw
    } finally {
        if ($null -ne $logon) { $logon.Dispose() }
    }
}

function Open-MssqlSchemaConnection {
    param(
        [string]$Database, [string]$ApplicationName, [string]$Server, [PSCredential]$Credential,
        [bool]$LocalWindowsAuth, [string]$ModulePath, [bool]$TrustServerCertificate, [switch]$ProfileConnection,
        [switch]$CatalogOnly, [bool]$WindowsDomainAuth, [string]$WindowsDomain
    )
    $skipCertificateCheck = [bool]$TrustServerCertificate
    if ($LocalWindowsAuth) {
        if (!$IsWindows) {
            throw '-LocalWindowsAuth requires Windows shared memory. On Linux, supply -Server and -Credential.'
        }
        $Server = 'lpc:.'
        $skipCertificateCheck = $true # Shared memory is local to this Windows machine.
    }

    if ([string]::IsNullOrWhiteSpace($Server) -or $Server.Contains(';')) {
        throw 'Specify a server or instance, not a connection string.'
    }
    if (!$IsWindows -and !$Credential) {
        throw 'On Linux, supply -Credential for SQL authentication.'
    }

    # Resolve the pinned module from installed modules unless a manifest is supplied.
    if (!$ModulePath) {
        $m = Get-Module -ListAvailable -Name SqlServer | Where-Object { $_.Version -eq [version]'22.4.5.1' } | Select-Object -First 1
        if (!$m) {
            throw 'SqlServer 22.4.5.1 not found. See README.md, or pass its manifest via -ModulePath.'
        }
        $ModulePath = $m.Path
    }

    # SMO scripts SQL and ScriptDom parses it; SSMS is not required.
    $moduleFile = Get-Item -LiteralPath $ModulePath -ErrorAction Stop
    if ($moduleFile.Name -ne 'SqlServer.psd1' -or $moduleFile.PSIsContainer) {
        throw 'Pass a path to the SqlServer.psd1 module manifest.'
    }
    $loadedModule = Import-Module -Name $moduleFile.FullName -PassThru -ErrorAction Stop
    if ($loadedModule.Version -ne [version]'22.4.5.1') {
        throw 'The supplied SqlServer module must be version 22.4.5.1.'
    }

    $c = $null
    $secret = $null
    try {
        $b = [Microsoft.Data.SqlClient.SqlConnectionStringBuilder]::new()
        $b['Data Source'] = $Server
        $b['Initial Catalog'] = $Database
        $b['Encrypt'] = 'True'
        $b['TrustServerCertificate'] = $skipCertificateCheck
        $b['Connect Timeout'] = 15
        $b['Application Name'] = $ApplicationName
        $b['Application Intent'] = 'ReadOnly'
        $b['Pooling'] = $false
        if ($skipCertificateCheck -and !$LocalWindowsAuth) {
            Write-Warning 'TLS remains enabled, but the server certificate will not be verified for this connection.'
        }
        # Without SQL credentials, use the current Windows identity.
        if ($WindowsDomainAuth) {
            $c = Open-MssqlWindowsConnection -Builder $b -Credential $Credential -Domain $WindowsDomain
        } elseif ($Credential) {
            $secret = $Credential.Password.Copy()
            $secret.MakeReadOnly()
            $cred = [Microsoft.Data.SqlClient.SqlCredential]::new($Credential.UserName, $secret)
            $c = [Microsoft.Data.SqlClient.SqlConnection]::new($b.ConnectionString, $cred)
            $c.Open()
        } else {
            $b['Integrated Security'] = $true
            $c = [Microsoft.Data.SqlClient.SqlConnection]::new($b.ConnectionString)
            $c.Open()
        }
        if ($CatalogOnly) {
            return [pscustomobject]@{ Connection = $c; Secret = $secret }
        }
        Assert-MssqlSchemaAccess -Connection $c -Database $Database
        $sc = [Microsoft.SqlServer.Management.Common.ServerConnection]::new($c)
        $sc.StatementTimeout = 45
        $srv = [Microsoft.SqlServer.Management.Smo.Server]::new($sc)
        $db = $srv.Databases[$Database]
        if (!$db) {
            throw 'Database unavailable in SMO.'
        }
        [pscustomobject]@{ Connection = $c; Secret = $secret; Database = $db; ModuleFile = $moduleFile }
    } catch {
        try {
            if ($null -ne $c) {
                $c.Dispose()
            }
        } finally {
            if ($null -ne $secret) {
                $secret.Dispose()
            }
        }
        if ($ProfileConnection) {
            throw 'Cannot verify the SQL connection and schema access. Check the server, database, login, certificate and VIEW DEFINITION permission.'
        }

        throw
    }
}

function Get-MssqlExportDatabase($Connection, [string[]]$Names, [switch]$AllDatabases) {
    $command = $Connection.CreateCommand()
    try {
        $command.CommandText = @'
SELECT database_id, name, state_desc, COALESCE(HAS_DBACCESS(name), 0)
FROM sys.databases
WHERE (@all = 1 AND database_id > 4) OR (@all = 0 AND database_id = DB_ID(@name));
'@
        $command.Parameters.Add('@all', [Data.SqlDbType]::Bit).Value = [bool]$AllDatabases
        $nameParameter = $command.Parameters.Add('@name', [Data.SqlDbType]::NVarChar, 128)
        $lookups = if ($AllDatabases) { '' }else { $Names }
        $seen = [Collections.Generic.HashSet[int]]::new()
        foreach ($name in $lookups) {
            if ($name.Length -gt 128) {
                [pscustomobject]@{ Id = 0; Name = $name; Problem = 'Database name exceeds 128 characters.' }
                continue
            }
            $nameParameter.Value = $name
            $reader = $command.ExecuteReader()
            try {
                $found = $false
                while ($reader.Read()) {
                    $found = $true
                    $id = $reader.GetInt32(0)
                    if (!$seen.Add($id)) { continue }
                    $problem = if ($reader.GetString(2) -ne 'ONLINE') { $reader.GetString(2) }elseif (!$reader.GetInt32(3)) { 'Database is inaccessible.' }
                    [pscustomobject]@{ Id = $id; Name = $reader.GetString(1); Problem = $problem }
                }
                if (!$found -and !$AllDatabases) {
                    [pscustomobject]@{ Id = 0; Name = $name; Problem = 'Database does not exist or is not visible.' }
                }
            } finally { $reader.Dispose() }
        }
    } finally { $command.Dispose() }
}

function Test-MssqlDatabaseFolderName([string]$Name) {
    return ($Name -and $Name -notmatch '[<>:"/\\|?*\x00-\x1f]|[. ]$|^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(\.|$)')
}

function Get-MssqlDiagnosticContext($Connection, $DatabaseNameComparer) {
    $context = [pscustomobject]@{
        Collation            = ''
        CompatibilityLevel   = $null
        FileGroups           = [Collections.Generic.List[object]]::new()
        ColumnTypes          = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::Ordinal)
        DatabaseNameComparer = $DatabaseNameComparer
        MissingDefaultSchema = $false
        Notice               = ''
    }
    $command = $Connection.CreateCommand()
    try {
        $command.CommandTimeout = 15
        $command.CommandText = @'
SELECT CONVERT(nvarchar(128), DATABASEPROPERTYEX(DB_NAME(), 'Collation')), SCHEMA_NAME(),
       CAST((SELECT compatibility_level FROM sys.databases WHERE database_id = DB_ID()) AS int);
SELECT s.name, t.name, c.name, TYPE_NAME(c.system_type_id), c.precision, c.scale
FROM sys.tables AS t
JOIN sys.schemas AS s ON s.schema_id = t.schema_id
JOIN sys.columns AS c ON c.object_id = t.object_id
WHERE t.is_ms_shipped = 0 AND t.is_external = 0;
SELECT name, type_desc FROM sys.filegroups ORDER BY name COLLATE Latin1_General_100_BIN2;
'@
        $reader = $command.ExecuteReader()
        try {
            if ($reader.Read()) {
                if (!$reader.IsDBNull(0)) { $context.Collation = $reader.GetString(0) }
                $context.MissingDefaultSchema = $reader.IsDBNull(1)
                if (!$reader.IsDBNull(2)) { $context.CompatibilityLevel = $reader.GetInt32(2) }
            }
            $null = $reader.NextResult()
            while ($reader.Read()) {
                if ($reader.IsDBNull(3)) { continue }
                $type = $reader.GetString(3)
                if ($type -in 'decimal', 'numeric') {
                    $type = 'decimal({0},{1})' -f $reader.GetByte(4), $reader.GetByte(5)
                }
                $key = [MssqlInstallAstVisitor]::ColumnKey($reader.GetString(0), $reader.GetString(1), $reader.GetString(2))
                $context.ColumnTypes.Add($key, $type)
            }
            if ($reader.NextResult()) {
                while ($reader.Read()) {
                    if (!$reader.IsDBNull(0) -and !$reader.IsDBNull(1)) {
                        $context.FileGroups.Add([pscustomobject]@{ Name = $reader.GetString(0); Type = $reader.GetString(1) })
                    }
                }
            }
        } finally { $reader.Dispose() }
    } catch {
        $context.ColumnTypes.Clear()
        $context.Notice = 'JOIN type diagnostics unavailable: could not read source column metadata.'
    } finally { $command.Dispose() }
    $context
}

function Test-MssqlSecurityPolicySupport($Database) {
    return [Microsoft.SqlServer.Management.Smo.SmoUtility]::IsSupportedObject(
        [Microsoft.SqlServer.Management.Smo.SecurityPolicy], $Database.ServerVersion,
        $Database.DatabaseEngineType, $Database.DatabaseEngineEdition)
}

function Get-MssqlSourceOrder($Database, $Objects, $Groups, [bool]$MissingDefaultSchema) {
    $urns = if ($MissingDefaultSchema) {
        # Transfer creates dummy objects that need a default schema. Script existing URNs to get SMO's order.
        $scripter = [Microsoft.SqlServer.Management.Smo.Scripter]::new($Database.Parent)
        $scripter.Options.ScriptSchema = $true
        $scripter.Options.ScriptData = $false
        $scripter.Options.WithDependencies = $false
        $order = [Collections.Generic.List[Microsoft.SqlServer.Management.Sdk.Sfc.Urn]]::new()
        [Microsoft.SqlServer.Management.Smo.ProgressReportEventHandler]$trackOrder = {
            $order.Add($args[1].Current)
        }.GetNewClosure()
        $scripter.add_ScriptingProgress($trackOrder)
        try {
            $scripter.EnumScriptWithList([Microsoft.SqlServer.Management.Sdk.Sfc.Urn[]]$Objects.Urn) | Out-Null
        } finally { $scripter.remove_ScriptingProgress($trackOrder) }
        $order
    } else {
        $transfer = [Microsoft.SqlServer.Management.Smo.Transfer]::new($Database)
        $transfer.CopyAllObjects = $false
        $transfer.CopySchema = $true
        $transfer.CopyData = $false
        $transfer.Options.WithDependencies = $false
        foreach ($group in $Groups.Values) {
            foreach ($collection in $group) {
                $property = if ($collection -eq 'Triggers') { 'CopyAllDatabaseTriggers' } else { 'CopyAll' + $collection }
                $transfer.$property = $true
            }
        }
        $transfer.EnumObjects($true)
    }
    $byUrn = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
    foreach ($object in $Objects) {
        $byUrn.Add($object.Urn.Value, $object)
    }
    foreach ($urn in $urns) {
        if ($byUrn.ContainsKey($urn.Value)) {
            $byUrn[$urn.Value]
            $null = $byUrn.Remove($urn.Value)
        }
    }
    if ($byUrn.Count) { throw 'SMO did not return a dependency order for all selected schema objects.' }
}

function Get-MssqlDatabaseTriggerOrder($Connection) {
    $command = $Connection.CreateCommand()
    try {
        $command.CommandText = @'
SELECT t.name, e.type_desc, e.is_first
FROM sys.triggers AS t
JOIN sys.trigger_events AS e ON e.object_id = t.object_id
WHERE t.parent_class = 0 AND (e.is_first = 1 OR e.is_last = 1)
ORDER BY t.name COLLATE Latin1_General_100_BIN2, e.type_desc COLLATE Latin1_General_100_BIN2;
'@
        $reader = $command.ExecuteReader()
        try {
            while ($reader.Read()) {
                [pscustomobject]@{
                    Name  = $reader.GetString(0)
                    Event = $reader.GetString(1)
                    Order = if ($reader.GetBoolean(2)) { 'First' } else { 'Last' }
                }
            }
        } finally { $reader.Dispose() }
    } finally { $command.Dispose() }
}

function Get-MssqlQualifiedReference($Connection) {
    $command = $Connection.CreateCommand()
    try {
        $command.CommandText = @'
SELECT QUOTENAME(OBJECT_SCHEMA_NAME(referencing_id)) + '.' + QUOTENAME(OBJECT_NAME(referencing_id)) AS source_name,
       CONCAT(QUOTENAME(referenced_server_name) + '.', QUOTENAME(referenced_database_name) + '.',
              QUOTENAME(referenced_schema_name) + '.', QUOTENAME(referenced_entity_name)) AS target_name
FROM sys.sql_expression_dependencies
WHERE referenced_server_name IS NOT NULL OR referenced_database_name IS NOT NULL
UNION
SELECT QUOTENAME(SCHEMA_NAME(schema_id)) + '.' + QUOTENAME(name), base_object_name
FROM sys.synonyms
WHERE PARSENAME(base_object_name, 4) IS NOT NULL
   OR (PARSENAME(base_object_name, 3) IS NOT NULL AND COALESCE(DB_ID(PARSENAME(base_object_name, 3)), -1) <> DB_ID())
ORDER BY source_name, target_name;
'@
        $reader = $command.ExecuteReader()
        try {
            while ($reader.Read()) { '{0} -> {1}' -f $reader.GetValue(0), $reader.GetValue(1) }
        } finally { $reader.Dispose() }
    } finally { $command.Dispose() }
}

function Assert-MssqlRolePermissionProjection($Connection) {
    $command = $Connection.CreateCommand()
    try {
        # A table grant can overlap a column exception from a different grantor.
        $command.CommandText = @'
SELECT TOP (1) 1
FROM sys.database_permissions AS p
JOIN sys.database_principals AS r ON r.principal_id = p.grantee_principal_id AND r.type = 'R'
JOIN sys.database_permissions AS q ON q.class = p.class AND q.major_id = p.major_id
    AND q.grantee_principal_id = p.grantee_principal_id AND q.type = p.type
    AND q.grantor_principal_id <> p.grantor_principal_id
    AND (q.minor_id = p.minor_id OR q.minor_id = 0 OR p.minor_id = 0);
'@
        if ($command.ExecuteScalar()) {
            throw 'Conflicting role permissions from different grantors cannot be issued together as dbo. Use -Security None for a package without permissions.'
        }
    } finally { $command.Dispose() }
}

function Get-MssqlDatabasePermissionScript($Database, $Parser, $Principals, [bool]$RoleProjection) {
    $sql = [Collections.Generic.List[string]]::new()
    foreach ($permission in $Database.EnumDatabasePermissions()) {
        if (!$Principals.Contains($permission.Grantee)) { continue }
        if (!$RoleProjection -and $permission.Grantor -and $permission.Grantor -cne 'dbo') {
            throw 'Delegated database permissions require explicit grant ordering. Use -Security None for a package without permissions.'
        }
        $identity = ConvertTo-MssqlIdentifier -Name $permission.Grantee -Parser $Parser
        $actions = $permission.PermissionType.ToString()
        $line = switch ($permission.PermissionState) {
            'Grant' { "GRANT $actions TO $identity" }
            'GrantWithGrant' { "GRANT $actions TO $identity WITH GRANT OPTION" }
            'Deny' { "DENY $actions TO $identity" }
            'Revoke' { "REVOKE $actions FROM $identity" }
        }
        if ($RoleProjection) {
            $line += ' AS dbo'
        } elseif ($permission.Grantor) {
            $grantor = ConvertTo-MssqlIdentifier -Name $permission.Grantor -Parser $Parser
            $line += " AS $grantor"
        }
        $sql.Add("$line;")
    }
    $sql.Sort([StringComparer]::Ordinal)
    $sql.ToArray()
}

function Get-MssqlBuiltInUserWithPermission($Connection) {
    $command = $Connection.CreateCommand()
    try {
        $command.CommandText = @'
SELECT DISTINCT u.name
FROM sys.database_permissions AS p
JOIN sys.database_principals AS u ON u.principal_id = p.major_id
WHERE p.class = 4 AND u.principal_id BETWEEN 1 AND 4
ORDER BY u.name;
'@
        $reader = $command.ExecuteReader()
        try {
            while ($reader.Read()) { $reader.GetString(0) }
        } finally { $reader.Dispose() }
    } finally { $command.Dispose() }
}

function Assert-MssqlEmptyOutputDirectory([string]$Path) {
    $directory = [IO.DirectoryInfo]::new($Path)
    if (!$directory.Parent) { throw 'Choose an output directory, not the root of a drive.' }
    for ($entry = $directory; $null -ne $entry; $entry = $entry.Parent) {
        if (!(Test-Path -LiteralPath $entry.FullName)) { continue }
        $item = Get-Item -LiteralPath $entry.FullName -Force
        if (!$item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw 'Unsafe output directory.'
        }
    }
    if ((Test-Path -LiteralPath $Path) -and (Get-ChildItem -LiteralPath $Path -Force | Select-Object -First 1)) {
        throw "Output folder is not empty: $Path. Choose an empty folder."
    }
}
