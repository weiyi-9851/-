@echo off
cd /d "%~dp0"
type nul > STOP
echo Stop signal created. The bot will stop shortly.
timeout /t 2 /nobreak >nul

