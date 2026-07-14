$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.Encoding]::UTF8

$projectRoot = Split-Path -Parent $PSScriptRoot
$stopPath = Join-Path $projectRoot 'STOP'
New-Item -ItemType File -Path $stopPath -Force | Out-Null
Write-Host '已发送关闭信号，机器人将在几秒内退出。'
Start-Sleep -Seconds 2
