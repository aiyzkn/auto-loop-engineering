#requires -Version 7.0
<#
.SYNOPSIS
  Claude in Chrome のために、Chrome が動いているかを確かめ、-Start なら動いていないときに起動する。
.DESCRIPTION
  - -SessionId を付けると、そのセッションが担当しているタスクに chrome: true があるかを先に見る。無ければ何もしない
    （auto-resume-global の resume-session.ps1 が、上限・再起動のあとの再開で --chrome を付けるかを決めるのに使う）
  - 付けなければ、Chrome の状態だけを見る（セッションの中から、Chrome のツールがつながらないときに使う）
  出力は 1 行: <on|off> chrome=<running|started|start|disabled|missing|failed|unsupported|-> tasks=<ID,ID>
    on = --chrome を付ける（-SessionId が無いときは常に on）/ off = 付けない
  拡張機能がつながったかまでは分からない。セッションが tabs_context_mcp などで確かめる
.EXAMPLE
  pwsh -NoProfile -File chrome-check.ps1 -Start
  pwsh -NoProfile -File chrome-check.ps1 -SessionId <ID> -Start
#>
param(
    [string]$SessionId = '',
    [switch]$Start
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib/AutoLoop.psm1') -Force
try { $cfg = Get-LoopConfig } catch { Write-Output "NG $($_.Exception.Message)"; exit 1 }
$kick = Get-KickConfig $cfg
$ids = @()
if ($SessionId) {
    if ([string]$kick.chrome -ne 'inherit') { $ids = @(Get-SessionChromeTasks (Get-ActiveMarks) (Get-LoopTasks $cfg) $SessionId) }
    if (-not $ids.Count) { Write-Output 'off chrome=- tasks='; exit 0 }
}
$state = Start-ChromeIfNeeded $kick -DryRun:(-not $Start)
Write-Output "on chrome=$state tasks=$($ids -join ',')"
exit 0
