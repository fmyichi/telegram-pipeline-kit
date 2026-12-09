@echo off
setlocal EnableExtensions
REM Fixed launcher for Task Scheduler / external host.
REM No Telegram-provided arguments. No arbitrary command forwarding.

set "SCRIPT_DIR=%~dp0"
set "REPO=%SCRIPT_DIR%.."
for %%I in ("%REPO%") do set "REPO=%%~fI"

echo CONTROL_PLANE_HOST_LAUNCHER=EXTERNAL_CMD
echo CURSOR_OWNED_RECEIVER=NO
echo AI_VENDOR_REQUIRED=NO
echo REPO=%REPO%

cd /d "%REPO%"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%REPO%\scripts\Start-PipelineControlPlaneHost.ps1" -Mode Watch
set "EC=%ERRORLEVEL%"
echo CONTROL_PLANE_HOST_LAUNCHER_EXIT=%EC%
exit /b %EC%
