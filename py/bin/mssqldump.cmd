@echo off
rem Copyright © 2026 Andrej Fink (magicprinc)
setlocal DisableDelayedExpansion
set "helpSwitch="
if "%~1"=="" set "helpSwitch=--help"
set "ERRORLEVEL="
python "%~dp0..\mssqldump" %helpSwitch% %*
exit /b %errorlevel%
