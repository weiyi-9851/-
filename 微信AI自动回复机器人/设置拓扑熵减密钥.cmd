@echo off
chcp 65001 >nul
cd /d "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0src\SetToporeduceKey.ps1"
echo.
echo Key setup finished. Press any key to close.
pause >nul

