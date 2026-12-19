#requires -Version 7.0
<#
.SYNOPSIS
  Computer use が要るタスク（computer_use）を、Claude Desktop のセッションに引き継ぐ。Desktop の Code の新しい下書きを、
  指令リポジトリのフォルダーと最初の指示 `/auto-loop resume <タスク ID>` で開く。
.DESCRIPTION
  Computer use は Claude Desktop のセッションでしか使えない（CLI・自動起動のセッションでは使えない）。
  Desktop の URI スキーム claude:// の code/new（folder・q）を使う。指示は下書きに入り、送信は利用者が押す（推測。Desktop の版による）。
  - -Task を付けると、そのタスクの URL を出す。-Open なら開いて、開いた記録（~/.claude/auto-loop/state/desktop-handover/<ID>.json）を書く
  - -Task を付けなければ、自分の担当の computer_use のタスク（doing、または waiting かつ wait: command）のうち、
    前に開いてから kick.desktopHandoverHours 時間が経ったものを出す。-Open なら先頭の 1 件だけ開く（窓を一度に増やさない）
  - -Session <CLI のセッション ID> を付けると、code/new の代わりに claude://resume?session=<ID>（CLI のセッションを Desktop に取り込む）にする
  出力は 1 件 1 行: <opened|would|listed|failed|unsupported> <タスク ID> <URL>。対象が無ければ `none`
.EXAMPLE
  pwsh -NoProfile -File desktop-handover.ps1 -Task 20261219-jdbc-issues -Open
  pwsh -NoProfile -File desktop-handover.ps1
#>
param(
    [string]$Task = '',
    [string]$Session = '',
    [switch]$Open,
    [switch]$Force   # -Task なしのとき、開いてからの時間を見ない
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib/AutoLoop.psm1') -Force
try { $cfg = Get-LoopConfig } catch { Write-Output "NG $($_.Exception.Message)"; exit 1 }
$kick = Get-KickConfig $cfg
$folder = [string]$cfg.controlRepoPath
$me = [string]$cfg.agentId

if ($Task) {
    $t = @(Get-LoopTasks $cfg | Where-Object { $_.id -eq $Task } | Select-Object -First 1)
    if (-not $t.Count) { Write-Output "NG タスク $Task が見つからない"; exit 1 }
    $targets = $t
}
else {
    $targets = @(Get-DesktopHandoverTargets (Get-LoopTasks $cfg) $me)
    if (-not $Force) { $targets = @($targets | Where-Object { Test-DesktopHandoverDue $_.id ([double]$kick.desktopHandoverHours) }) }
}
if (-not $targets.Count) { Write-Output 'none'; exit 0 }

$opened = $false
foreach ($t in $targets) {
    $url = Get-DesktopHandoverUrl $folder $t.id $Session
    $state = 'listed'
    if ($Open -and -not $opened) { $state = Open-DesktopHandover $t.id $url; $opened = $true }
    Write-Output "$state $($t.id) $url"
}
exit 0
