$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.Encoding]::UTF8

$projectRoot = Split-Path -Parent $PSScriptRoot
$stopPath = Join-Path $projectRoot 'STOP'
$configPath = Join-Path $projectRoot 'config.json'
$botPath = Join-Path $PSScriptRoot 'WeChatAutoReply.ps1'

Remove-Item -LiteralPath $stopPath -Force -ErrorAction SilentlyContinue

try {
    & $botPath -ConfigPath $configPath
}
catch {
    Write-Host ''
    Write-Host ('机器人启动失败：' + $_.Exception.Message) -ForegroundColor Red
}

Write-Host ''
Read-Host '机器人已退出，按回车键关闭窗口'
