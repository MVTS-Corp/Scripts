@echo off
rem Downloads and verifies the storage, switch and chassis firmware in dell-storage-network.json.
pushd "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Get-DellExtras.ps1" -ConfigPath "%~dp0dell-storage-network.json"
echo.
echo Exit code: %ERRORLEVEL%
popd
pause
