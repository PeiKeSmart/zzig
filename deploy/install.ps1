#Requires -Version 5.1
<#
.SYNOPSIS
  YuanJianBang（Zig 版）安装入口（Windows）：注册到本机星尘（Pek.RAgent）并启动。
.DESCRIPTION
  薄封装：原样转调同目录（或上级 deploy 目录）的 install-to-ragent.ps1，参数全透传。
  站点目录自动判定：脚本在发布目录 → 用它；否则用默认 C:\YuanJianBang（可用 -SiteDir 覆盖）。
.EXAMPLE
  powershell -ExecutionPolicy Bypass -File install.ps1 -DryRun
.EXAMPLE
  powershell -ExecutionPolicy Bypass -File install.ps1 -AgentExe C:\StarAgent\pek-ragent.exe
.EXAMPLE
  powershell -ExecutionPolicy Bypass -File install.ps1 -Unregister
.NOTES
  含中文，必须以 UTF-8 with BOM 保存。
#>
$engine = Join-Path $PSScriptRoot 'install-to-ragent.ps1'
if (-not (Test-Path $engine)) { $engine = Join-Path $PSScriptRoot '..\deploy\install-to-ragent.ps1' }
if (-not (Test-Path $engine)) {
    throw "缺少安装引擎 install-to-ragent.ps1（本目录或 ..\deploy）：$engine"
}
& $engine @args
