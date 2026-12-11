#requires -Version 7.0
<#
.SYNOPSIS
  スリープに入る予定・入る時刻を、指令リポジトリの PC の状況（state/pcs/<agentId>.json の sleepState）に書いて push する。
.DESCRIPTION
  auto-resume-global の sleep-prompt.ps1 が、確認の画面を出したとき（-State pending）・スリープに入る直前（-State sleeping）・
  キャンセルしたとき（-State cancel）に呼ぶ（このスクリプトがあるときだけ）。ダッシュボードが「スリープ中」「スリープの予定」を出す。
  あわせて、PC を起こすタスクのうち次に動くもの（nextWake。Get-NextWakeInfo）も書く。
  起きたあとの見回り（kick-poll.ps1）が、古くなった sleepState を消す（Test-SleepStateStale）。
  Windows のアイドルのスリープ（System Idle）は前もって分からないので、書かない（起きたあとに lastSleep として記録される）。
  利用枠（トークン）を使わない。失敗してもスリープは妨げない（終了コード 0。ログに書く）。
.PARAMETER State
  pending = 確認の画面を出した（PlannedAt にスリープする予定）/ sleeping = これからスリープする / cancel = キャンセルした（sleepState を消す）
.PARAMETER PlannedAt
  pending のとき、応答が無ければスリープする時刻（ISO）。空なら書かない
.PARAMETER Via
  何がスリープさせるか（例 sleep-prompt）
.PARAMETER Reason
  スリープの理由（例 上限 five_hour。解除 12/12 05:10）
.EXAMPLE
  pwsh -NoProfile -File pc-sleep-note.ps1 -State sleeping -Via sleep-prompt -Reason '上限（five_hour）'
#>
param(
    [Parameter(Mandatory)][ValidateSet('pending', 'sleeping', 'cancel')][string]$State,
    [string]$PlannedAt = '',
    [string]$Via = '',
    [string]$Reason = '',
    [switch]$DryRun
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib/AutoLoop.psm1') -Force
try { $cfg = Get-LoopConfig } catch { Write-Output "NG $($_.Exception.Message)"; exit 0 }
$set = @{ nextWake = (Get-NextWakeInfo) }
if ($State -eq 'cancel') { $set.sleepState = $null }
else {
    $st = [ordered]@{ state = $State }
    if ($State -eq 'sleeping') { $st.since = Get-NowIso }
    if ($PlannedAt) { $st.plannedAt = ConvertTo-IsoText $PlannedAt }
    if ($Via) { $st.via = $Via }
    # 手元のパス（利用者名を含む）は書かない
    if ($Reason) { $st.reason = $Reason -replace '[A-Za-z]:[\\/][^\s、）)]*', '<パス>' }
    if ($set.nextWake) { $st.nextWakeAt = $set.nextWake.at }
    $set.sleepState = $st
}
$r = Update-PcPower $cfg -Set $set -KeepSleeping:($State -eq 'pending') -NoWrite:$DryRun
Write-LoopLog 'sleep' "スリープの印（$State$(if ($PlannedAt) { "、予定 $PlannedAt" })$(if ($Via) { "、$Via" })）を PC の状況に書いた: $r"
Write-Output "OK $State $r"
exit 0
