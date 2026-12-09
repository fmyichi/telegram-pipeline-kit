@echo off
setlocal EnableExtensions
REM External Control Plane OneShot launcher.
REM Start from Windows Explorer / Windows Terminal / cmd — NOT from Cursor Agent Run.
REM Does not register Task Scheduler or a Windows Service.

set "SCRIPT_DIR=%~dp0"
set "REPO=%SCRIPT_DIR%.."
for %%I in ("%REPO%") do set "REPO=%%~fI"

set "JOB_ID=%~1"
set "TIMEOUT=%~2"
if "%TIMEOUT%"=="" set "TIMEOUT=180"

if "%JOB_ID%"=="" (
  echo Usage: Start-PipelineControlPlaneOneShot.cmd JOB-ID [TimeoutSeconds]
  echo Example: Start-PipelineControlPlaneOneShot.cmd JOB-CONTROL-PLANE-ONESHOT-POC-001 180
  exit /b 2
)

echo CONTROL_PLANE_LAUNCHER=EXTERNAL_CMD
echo CURSOR_OWNED_RECEIVER=NO
echo PROCESS_BOUNDARY=INDEPENDENT_CONTROL_PLANE
echo REPO=%REPO%
echo JOB_ID=%JOB_ID%
echo TIMEOUT_SECONDS=%TIMEOUT%

cd /d "%REPO%"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%REPO%\scripts\Invoke-PipelineControlPlane.ps1" -Mode OneShotApproval -JobId "%JOB_ID%" -TimeoutSeconds %TIMEOUT%
set "EC=%ERRORLEVEL%"
echo CONTROL_PLANE_LAUNCHER_EXIT=%EC%
exit /b %EC%
