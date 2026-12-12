@echo off
rem List-only run: shows what would be downloaded, downloads nothing large.
pushd "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Sync-DellFirmwareRepo.ps1" -ConfigPath "%~dp0dell-firmware.drivers.json" -ListOnly
echo.
echo Exit code: %ERRORLEVEL%
popd
pause
