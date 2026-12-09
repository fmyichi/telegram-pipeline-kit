@echo off
setlocal EnableExtensions
REM Operator launcher for the dispatcher switch window (DISPATCH-036).
REM Opens Show-GitHubResidentDispatcherSwitch.ps1 for this installation clone.

set "SCRIPT_DIR=%~dp0"
set "REPO=%SCRIPT_DIR%.."
for %%I in ("%REPO%") do set "REPO=%%~fI"

echo DISPATCHER_SWITCH_LAUNCHER=EXTERNAL_CMD
echo REPO=%REPO%

cd /d "%REPO%"
start "" powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%REPO%\scripts\Show-GitHubResidentDispatcherSwitch.ps1" -RepoRoot "%REPO%"
set "EC=%ERRORLEVEL%"
echo DISPATCHER_SWITCH_LAUNCHER_EXIT=%EC%
exit /b %EC%
