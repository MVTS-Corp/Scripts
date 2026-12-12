@echo off
rem Shows what Sync-DellFirmwareRepo.ps1 would download. Downloads only the catalog.
rem Uses dell-firmware.json by default. To use another config, drag its .json onto this file.
pushd "%~dp0"
set "CFG=%~dp0dell-firmware.json"
if not "%~1"=="" set "CFG=%~1"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Sync-DellFirmwareRepo.ps1" -ConfigPath "%CFG%" -ListOnly
echo.
echo Exit code: %ERRORLEVEL%
popd
pause
