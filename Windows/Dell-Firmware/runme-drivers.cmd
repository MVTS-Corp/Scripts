@echo off
rem Downloads OS drivers and apps (Enterprise catalog) for the models in dell-firmware.drivers.json.
pushd "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Sync-DellFirmwareRepo.ps1" -ConfigPath "%~dp0dell-firmware.drivers.json"
echo.
echo Exit code: %ERRORLEVEL%
popd
pause
