@echo off
rem Copyright © 2026 Andrej Fink (magicprinc)
setlocal DisableDelayedExpansion
rem Use the exporter's built-in help when started without arguments.
set "helpSwitch="
if "%~1"=="" set "helpSwitch=-?"

rem Find the exporter at the root of the checkout and preserve the caller's directory.
rem Let CMD report the process status even if the caller set ERRORLEVEL.
set "ERRORLEVEL="
pwsh -NoLogo -NoProfile -File "%~dp0..\Export-MssqlDump.ps1" %helpSwitch% %*
exit /b %errorlevel%
