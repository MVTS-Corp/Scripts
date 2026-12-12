@echo off
rem Downloads and verifies the Dell firmware repos defined in dell-firmware.json.
pushd "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Sync-DellFirmwareRepo.ps1" -ConfigPath "%~dp0dell-firmware.json"
echo.
echo Exit code: %ERRORLEVEL%
popd
pause
