@echo off
rem Downloads and verifies the standalone Dell files in dell-extras.json and checks existing SUU ISOs.
pushd "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Get-DellExtras.ps1" -ConfigPath "%~dp0dell-extras.json"
echo.
echo Exit code: %ERRORLEVEL%
popd
pause
