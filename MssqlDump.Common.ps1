# Copyright © 2026 Andrej Fink (magicprince)

#requires -Version 7.3

function Assert-MssqlSchemaAccess($Connection, [string]$Database) {
    $verify = $Connection.CreateCommand()
    try {
        $verify.CommandText = "SELECT CASE WHEN DB_NAME()=@db AND HAS_PERMS_BY_NAME(DB_NAME(),'DATABASE','VIEW DEFINITION')=1 THEN 1 ELSE 0 END"
        $verify.Parameters.Add('@db', [System.Data.SqlDbType]::NVarChar, 128).Value = $Database
        if ([int]$verify.ExecuteScalar() -ne 1) {
            throw 'Wrong database or no VIEW DEFINITION; refusing an incomplete dump.'
        }
    } finally {
        $verify.Dispose()
    }
}

function Open-MssqlSchemaConnection {
    param(
        [string]$Database, [string]$ApplicationName, [string]$Server, [PSCredential]$Credential,
        [bool]$LocalWindowsAuth, [string]$ModulePath, [bool]$TrustServerCertificate, [switch]$ProfileConnection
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
        $b['Pooling'] = $false
        if ($skipCertificateCheck -and !$LocalWindowsAuth) {
            Write-Warning 'TLS remains enabled, but the server certificate will not be verified for this connection.'
        }
        # Without SQL credentials, use the current Windows identity.
        if ($Credential) {
            $secret = $Credential.Password.Copy()
            $secret.MakeReadOnly()
            $cred = [Microsoft.Data.SqlClient.SqlCredential]::new($Credential.UserName, $secret)
            $c = [Microsoft.Data.SqlClient.SqlConnection]::new($b.ConnectionString, $cred)
        } else {
            $b['Integrated Security'] = $true
            $c = [Microsoft.Data.SqlClient.SqlConnection]::new($b.ConnectionString)
        }
        $c.Open()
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

function Get-MssqlDiagnosticContext($Connection) {
    $context = [pscustomobject]@{
        Collation   = ''
        ColumnTypes = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::Ordinal)
        Notice      = ''
    }
    $command = $Connection.CreateCommand()
    try {
        $command.CommandTimeout = 15
        $command.CommandText = @'
SELECT CONVERT(nvarchar(128), DATABASEPROPERTYEX(DB_NAME(), 'Collation'));
SELECT s.name, t.name, c.name, TYPE_NAME(c.system_type_id), c.precision, c.scale
FROM sys.tables AS t
JOIN sys.schemas AS s ON s.schema_id = t.schema_id
JOIN sys.columns AS c ON c.object_id = t.object_id
WHERE t.is_ms_shipped = 0 AND t.is_external = 0;
'@
        $reader = $command.ExecuteReader()
        try {
            if ($reader.Read() -and !$reader.IsDBNull(0)) { $context.Collation = $reader.GetString(0) }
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
