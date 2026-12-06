# mssqldump
Turn a SQL Server schema into Git-friendly SQL. This PowerShell CLI exports one UTF-8 file per object, generates a dependency-ordered SQLCMD Install.sql, and reports deferred steps. No SSMS required. Scriptable for CI and AI agents.
