@echo off
chcp 65001 >nul
cd /d "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0src\WeChatAutoReply.ps1" -ConfigPath "%~dp0config.json" -TestAI
echo.
echo API test finished. Press any key to close.
pause >nul

