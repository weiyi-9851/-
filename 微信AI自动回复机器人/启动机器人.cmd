@echo off
chcp 65001 >nul
cd /d "%~dp0"
if exist STOP del /q STOP
echo 正在启动微信 AI 自动回复机器人……
echo 如果微信缩在右下角托盘，程序会尝试自动打开微信主窗口。
echo 看到 [READY] 后，机器人就会等待白名单联系人发来的新消息。
echo.
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0src\WeChatAutoReply.ps1" -ConfigPath "%~dp0config.json"
echo.
echo 机器人已退出。按任意键关闭窗口。
pause >nul
