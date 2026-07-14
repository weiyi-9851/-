@echo off
chcp 65001 >nul
cd /d "%~dp0"
if exist STOP del /q STOP
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0src\WeChatAutoReply.ps1" -ConfigPath "%~dp0config.json" -SelfTest
echo.
echo Test finished. Press any key to close.
pause >nul

