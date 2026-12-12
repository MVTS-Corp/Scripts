@echo off
rem List-only run for storage, switch and chassis firmware: shows what would be downloaded, downloads nothing.
pushd "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Get-DellExtras.ps1" -ConfigPath "%~dp0dell-storage-network.json" -ListOnly
echo.
echo Exit code: %ERRORLEVEL%
popd
pause
