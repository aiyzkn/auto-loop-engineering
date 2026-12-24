#requires -Version 7.0
<#
.SYNOPSIS
  並列数を上げる期間を、設定・解除・表示する（指令リポジトリの state/boost.json）。
.DESCRIPTION
  使用上限に余裕がある期間（上限が 2 倍のときなど）だけ、同じ PC で同時に手を動かすセッションの数を、ふだんの 1 から 2〜4 に上げる。全 PC で 1 つ。
  期限を過ぎたら、自動でふだんの 1 に戻る（動いているセッションは止めない。新しく起こさないだけ）。
  上げている間:
    - 自動起動（kick.ps1）は、手を動かしているセッションが設定の数より少なければ起こす
    - 見回り（kick-poll.ps1）が、およそ 10 分ごとに空きを見て、1 本ずつ増やす
  変わらないもの: エージェントの一時停止（こちらが優先）・上限の解除待ち・緊急と単独の着手中・承認の境界・1 つのセッションの中の委任の数（maxParallel）
  終了コード: 0 = 成功・表示 / 1 = 引数・設定の誤り、書けなかった
.PARAMETER Sessions
  同じ PC で同時に手を動かすセッションの数（2〜4。既定 2）
.PARAMETER Days
  いまから何日上げるか（小数可。例 3 / 0.5）
.PARAMETER Until
  いつまで上げるか。日付だけ（yyyy-MM-dd）ならその日の終わりまで。時刻つき（yyyy-MM-ddTHH:mm）ならその時刻まで
.PARAMETER Off
  ふだんの数に戻す
.PARAMETER Reason
  理由（任意。ダッシュボード・一覧に出る）
.PARAMETER Json
  いまの状態を JSON で出す（ほかの引数が無いとき）
.EXAMPLE
  pwsh -NoProfile -File boost.ps1 -Days 3 -Sessions 3 -Reason '使用上限 2 倍の期間'
  pwsh -NoProfile -File boost.ps1 -Until 2026-12-31
  pwsh -NoProfile -File boost.ps1 -Off
  pwsh -NoProfile -File boost.ps1
#>
param(
    [int]$Sessions = 2,
    [double]$Days = 0,
    [string]$Until = '',
    [switch]$Off,
    [string]$Reason = '',
    [switch]$Json
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib/AutoLoop.psm1') -Force
try { $cfg = Get-LoopConfig } catch { Write-Output "NG $($_.Exception.Message)"; exit 1 }
if ($Days -lt 0) { Write-Output 'NG -Days は 0 より大きい数'; exit 1 }
$modes = @(@($Days -gt 0), [bool]$Until, [bool]$Off | Where-Object { $_ }).Count
if ($modes -gt 1) { Write-Output 'NG -Days・-Until・-Off は、どれか 1 つだけを指定する'; exit 1 }

if ($modes -eq 0) {
    if ($PSBoundParameters.ContainsKey('Sessions')) { Write-Output 'NG 期限（-Days か -Until）が要る'; exit 1 }
    $u = Update-ControlRepo $cfg
    $b = Get-LoopBoost $cfg
    if ($Json) { [ordered]@{ active = $b.Active; until = $b.UntilText; sessions = $b.Sessions; by = $b.By; reason = $b.Reason; setAt = $b.SetAt; expired = $b.Expired; pulled = $u.Reason } | ConvertTo-Json; exit 0 }
    if (-not $u.Ok) { Write-Output "WARN 取り込めなかった（$($u.Reason)）。手元の版で表示する" }
    if ($b.Active) { Write-Output "BOOST $(Format-LoopBoost $b)" } else { Write-Output "OFF ふだんの数（同じ PC で 1 セッション）$(if ($b.Expired) { "。$($b.UntilText) までの設定は期限切れ" })" }
    exit 0
}

$untilAt = $null
if (-not $Off) { try { $untilAt = ConvertTo-PeriodEnd -Days $Days -Until $Until } catch { Write-Output "NG $($_.Exception.Message)"; exit 1 } }
$u = Update-ControlRepo $cfg
if (-not $u.Ok) { Write-Output "WARN 取り込めなかった（$($u.Reason)）。手元の版に書く" }
$r = if ($Off) { Set-LoopBoost $cfg -Clear } else { Set-LoopBoost $cfg -Until $untilAt -Sessions $Sessions -Reason $Reason }
if ($r -like 'failed*') { Write-Output "NG 書けなかった: $r"; exit 1 }
$b = Get-LoopBoost $cfg
$text = if ($Off) { '並列数をふだんの数（1 セッション）に戻した' } else { Format-LoopBoost $b }
Write-LoopLog 'boost' "$text。$r"
Write-Output "OK $text（$r）"
if (-not $Off) { $p = Get-LoopPause $cfg; if ($p.Active) { Write-Output "WARN $(Format-LoopPause $p)。一時停止が優先なので、解除するまで起こさない" } }
if ($r -like '*-local*') { Write-Output 'WARN まだ push していない。ほかの PC・ダッシュボードに届けるには sync.ps1 で送る' }
exit 0
