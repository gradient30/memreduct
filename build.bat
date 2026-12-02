@echo off
setlocal
cd /d "%~dp0"
set "APP_VERSION=3.5.6"
call "%~dp0scripts\setup_build_paths.bat"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\build_setup.ps1"
exit /b %ERRORLEVEL%
