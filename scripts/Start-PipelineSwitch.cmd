@echo off
setlocal EnableExtensions
REM DISPATCH-041 launcher. The switch home is this file's directory.
set "SWITCH_HOME=%~dp0"
echo PIPELINE_SWITCH_LAUNCHER=EXTERNAL_CMD
echo SWITCH_HOME=%SWITCH_HOME%
start "" powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%SWITCH_HOME%Show-PipelineSwitch.ps1"
exit /b 0