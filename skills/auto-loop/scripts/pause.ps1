#requires -Version 7.0
<#
.SYNOPSIS
  エージェントの一時停止を、設定・解除・表示する（指令リポジトリの state/pause.json）。
.DESCRIPTION
  キットの外で Claude を使いたい期間、キットが Claude を起こす動きを止める。全 PC・クラウドで 1 つ。期限を過ぎたら、自動で止めなくなる。
  止めている間:
    - 自動起動（kick.ps1）は、どのきっかけ（ログオン・スリープ解除・一定間隔・週の解除時刻・確認の復帰・ダッシュボードの即時実行）でも起こさない
    - 見回り（kick-poll.ps1）が、auto-resume-global に disabled を置き（上限からの自動再開と、解除時刻の復帰を止める）、
      週の起動 AutoLoopKickWeekly を無効にし、確認の復帰 AutoLoopKickCheck を期限の後に回す。解除・期限切れで、この PC が止めたものだけを戻す
    - クラウドの起票・確認（templates/cloud-intake.md の指示）は、何もせずに終わる
  止めないもの: 利用者が手で開いたセッション（このスクリプトは、動いているセッションを止めない）、Claude を使わない見回り（アーカイブ・依存の完了・PC の状況）
  書いたら、state/pause.json だけをコミットして push する（作業ツリーにほかの変更があれば push しない。sync.ps1 で送る）。
  この PC の auto-resume-global は、見回りを待たずにすぐ合わせる。
  終了コード: 0 = 成功・表示 / 1 = 引数・設定の誤り、書けなかった
.PARAMETER Days
  いまから何日止めるか（小数可。例 3 / 0.5）
.PARAMETER Until
  いつまで止めるか。日付だけ（yyyy-MM-dd）ならその日の終わり（翌日 0:00）まで。時刻つき（yyyy-MM-ddTHH:mm、yyyy-MM-dd HH:mm）ならその時刻まで
.PARAMETER Off
  一時停止を解除する
.PARAMETER Reason
  理由（任意。ダッシュボード・一覧に出る）
.PARAMETER Json
  いまの状態を JSON で出す（ほかの引数が無いとき）
.EXAMPLE
  pwsh -NoProfile -File pause.ps1 -Days 3 -Reason 'ほかの作業に枠を使う'
  pwsh -NoProfile -File pause.ps1 -Until 2026-12-25
  pwsh -NoProfile -File pause.ps1 -Off
  pwsh -NoProfile -File pause.ps1
#>
param(
    [double]$Days = 0,
    [string]$Until = '',
    [switch]$Off,
    [string]$Reason = '',
    [switch]$Json
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib/AutoLoop.psm1') -Force
try { $cfg = Get-LoopConfig } catch { Write-Output "NG $($_.Exception.Message)"; exit 1 }

$modes = [Collections.Generic.List[string]]::new()
if ($Days -gt 0) { $modes.Add('days') }
if ($Until) { $modes.Add('until') }
if ($Off) { $modes.Add('off') }
if ($modes.Count -gt 1) { Write-Output 'NG -Days・-Until・-Off は、どれか 1 つだけを指定する'; exit 1 }
if ($Days -lt 0) { Write-Output 'NG -Days は 0 より大きい数'; exit 1 }

$arHome = if ($env:AUTO_LOOP_AUTO_RESUME_HOME) { $env:AUTO_LOOP_AUTO_RESUME_HOME } else { Join-Path $HOME '.claude/auto-resume-global' }

# 表示だけ
if ($modes.Count -eq 0) {
    $u = Update-ControlRepo $cfg
    $p = Get-LoopPause $cfg
    if ($Json) {
        [ordered]@{ active = $p.Active; until = $p.UntilText; by = $p.By; reason = $p.Reason; setAt = $p.SetAt; expired = $p.Expired; pulled = $u.Reason } | ConvertTo-Json
        exit 0
    }
    if (-not $u.Ok) { Write-Output "WARN 取り込めなかった（$($u.Reason)）。手元の版で表示する" }
    if ($p.Active) { Write-Output "PAUSED $(Format-LoopPause $p)" }
    elseif ($p.Expired) { Write-Output "OFF 一時停止していない（$($p.UntilText) までの一時停止は期限切れ）" }
    else { Write-Output 'OFF 一時停止していない' }
    exit 0
}

# 期限を決める
$untilAt = $null
if ($Days -gt 0) { $untilAt = [datetimeoffset]::Now.AddDays($Days) }
elseif ($Until) {
    $s = $Until.Trim()
    $inv = [Globalization.CultureInfo]::InvariantCulture
    $d = [datetime]::MinValue
    if ([datetime]::TryParseExact($s, 'yyyy-MM-dd', $inv, [Globalization.DateTimeStyles]::None, [ref]$d)) { $untilAt = [datetimeoffset]$d.AddDays(1) }
    elseif ([datetime]::TryParseExact($s, @('yyyy-MM-ddTHH:mm', 'yyyy-MM-dd HH:mm', 'yyyy-MM-ddTHH:mm:ss', 'yyyy-MM-dd HH:mm:ss'), $inv, [Globalization.DateTimeStyles]::None, [ref]$d)) { $untilAt = [datetimeoffset]$d }
    else {
        $o = [datetimeoffset]::MinValue
        if ([datetimeoffset]::TryParse($s, $inv, [Globalization.DateTimeStyles]::None, [ref]$o)) { $untilAt = $o }
        else { Write-Output "NG -Until の形が読めない（$s）。例 2026-12-25 / 2026-12-25T09:00"; exit 1 }
    }
    if ($untilAt -le [datetimeoffset]::Now) { Write-Output "NG -Until が過去（$($untilAt.ToString('yyyy-MM-dd HH:mm'))）"; exit 1 }
}

# 先に取り込む（ダッシュボードが書いた版と重ねない）
$u = Update-ControlRepo $cfg
if (-not $u.Ok) { Write-Output "WARN 取り込めなかった（$($u.Reason)）。手元の版に書く" }

$r = if ($Off) { Set-LoopPause $cfg -Clear } else { Set-LoopPause $cfg -Until $untilAt -Reason $Reason }
if ($r -like 'failed*') { Write-Output "NG 書けなかった: $r"; exit 1 }
$p = Get-LoopPause $cfg
$pa = Sync-PauseAutoResume -Pause $p -ArHome $arHome
Write-LoopLog 'pause' "$(if ($Off) { '一時停止を解除' } else { "一時停止を設定（$($untilAt.ToString('yyyy-MM-dd HH:mm')) まで$(if ($Reason) { "。$Reason" })）" })。$r。auto-resume-global: $pa"
if ($Off) { Write-Output "OK 一時停止を解除した（$r）。auto-resume-global: $pa" }
else { Write-Output "OK $(Format-LoopPause $p)（$r）。auto-resume-global: $pa" }
if ($r -like '*-local*') { Write-Output 'WARN まだ push していない。ほかの PC・クラウド・ダッシュボードに届けるには sync.ps1 で送る' }
exit 0
