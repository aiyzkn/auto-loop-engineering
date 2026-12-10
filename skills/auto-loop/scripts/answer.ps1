#requires -Version 7.0
<#
.SYNOPSIS
  会話などで受けた利用者の回答を、タスクファイルの「利用者への質問と回答」に決まった形で転記する。
.DESCRIPTION
  ダッシュボードで答えたときと同じ結果にする（20261210-answer-format）。
    1. 指令リポジトリを取り込む
    2. 質問 Q<n> の下の回答の行（`  - 回答: …`。空・括弧付きの形も含む）を
       `  - 回答: <回答>（<日付>、利用者・<経路>、<自分の ID> が転記）` に置き換える。行が無ければ、質問の字下げの行の後ろに足す
       すでに回答がある（空でない）ときは、-Force が無ければ書き換えない（終了コード 1）
    3. 未回答の質問が残らず、status が waiting なら doing に戻し、wait を消す
    4. ログに 1 行足して、送る（-NoSync なら送らない）
  手でタスクファイルに転記しない（形が揺れると、ダッシュボードが未回答と表示する）。
.EXAMPLE
  pwsh -NoProfile -File answer.ps1 20261128-sample-apps-serial Q24 '承認する（推奨）'
#>
param(
    [Parameter(Mandatory, Position = 0)][string]$Task,
    [Parameter(Mandatory, Position = 1)][string]$Question,
    [Parameter(Mandatory, Position = 2)][string]$Answer,
    [string]$Via = '会話',
    [string]$Project = '',
    [switch]$Force,
    [switch]$NoSync
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib/AutoLoop.psm1') -Force

function Stop-With([int]$Code, [string]$Message) {
    Write-LoopLog 'answer' "$Task $Question -> exit $Code : $Message"
    Write-Output $Message
    exit $Code
}

try { $cfg = Get-LoopConfig } catch { Write-Output "NG $($_.Exception.Message)"; exit 1 }
$me = [string]$cfg.agentId
$q = $Question.Trim().ToUpperInvariant()
if ($q -match '^\d+$') { $q = "Q$q" }
if ($q -notmatch '^Q\d+$') { Stop-With 1 "NG 質問の番号は Q<数字> で指定する: $Question" }
$text = ($Answer -replace '\r?\n', ' ').Trim()
if (-not $text) { Stop-With 1 'NG 回答が空' }

if (-not $NoSync) {
    $u = Update-ControlRepo $cfg
    if (-not $u.Ok) { Stop-With 1 "NG 取り込みに失敗（$($u.Reason)）: $($u.Detail)" }
}
try { $file = Find-TaskFile $cfg $Task $Project } catch { Stop-With 1 "NG $($_.Exception.Message)" }
$raw = [IO.File]::ReadAllText($file.FullName, [Text.UTF8Encoding]::new($false))
$nl = if ($raw.Contains("`r`n")) { "`r`n" } else { "`n" }
$lines = [Collections.Generic.List[string]]::new([string[]]($raw -split '\r?\n'))

# 「利用者への質問と回答」の節の中で、質問と回答の行を探す（ダッシュボードの parseQuestions と同じ読み方）
$answerRx = '^\s+-\s*回答(?:\s*[（(][^）)]*[）)])?\s*[:：]\s*(.*)$'
$inSec = $false; $fence = $false; $qLine = -1; $aLine = -1; $lastDetail = -1
$questions = @()   # @{ Id; Answered }
$cur = $null
for ($i = 0; $i -lt $lines.Count; $i++) {
    $l = $lines[$i]
    if ($l -match '^## ') { $inSec = ($l.Substring(3).Trim() -eq '利用者への質問と回答'); $cur = $null; continue }
    if (-not $inSec) { continue }
    if ($l -match '^\s*```') { $fence = -not $fence; continue }
    if ($fence -or $l -match '^\s*<!--') { continue }
    if ($l -match '^-\s*(Q\d+)(?![\w])') {
        $cur = @{ Id = $Matches[1].ToUpperInvariant(); Answered = $false; AnswerSeen = $false }
        $questions += $cur
        if ($cur.Id -eq $q) { $qLine = $i; $lastDetail = $i }
        continue
    }
    if ($cur -and -not $cur.AnswerSeen -and $l -match $answerRx) {
        $cur.AnswerSeen = $true
        $cur.Answered = [bool]$Matches[1].Trim()
        if ($cur.Id -eq $q) { $aLine = $i; $lastDetail = $i }
        continue
    }
    if ($cur -and $l -match '^\s+\S') { if ($cur.Id -eq $q) { $lastDetail = $i }; continue }
    if ($l -match '^\S') { $cur = $null }
}
if ($qLine -lt 0) { Stop-With 1 "NG $q が「利用者への質問と回答」に無い: $($file.FullName)" }
$target = $questions | Where-Object { $_.Id -eq $q } | Select-Object -First 1
if ($target.Answered -and -not $Force) { Stop-With 1 "NG $q にはもう回答がある（書き換えるなら -Force）" }

$date = (Get-Date).ToString('yyyy-MM-dd')
$newLine = '  - 回答: {0}（{1}、利用者・{2}、{3} が転記）' -f $text, $date, $Via, $me
if ($aLine -ge 0) { $lines[$aLine] = $newLine } else { $lines.Insert($lastDetail + 1, $newLine) }
$target.Answered = $true
$out = ($lines -join $nl)

$fm = Get-FrontMatter $out
$open = @($questions | Where-Object { -not $_.Answered } | ForEach-Object { $_.Id })
$note = "$q に回答を転記（$Via）"
if ($open.Count -eq 0 -and $fm['status'] -eq 'waiting') {
    $out = Set-FrontMatterValue $out 'status' 'doing'
    if ($fm.Contains('wait')) { $out = Set-FrontMatterValue $out 'wait' '' }
    $note += '。未回答が無くなったので doing に戻す'
}
elseif ($open.Count -gt 0) { $note += "。未回答: $($open -join ', ')" }
$out = Set-FrontMatterValue $out 'updated' (Get-NowIso)
$out = Add-TaskLogLine $out $me $note
[IO.File]::WriteAllText($file.FullName, $out, [Text.UTF8Encoding]::new($false))

if ($NoSync) { Stop-With 0 "OK $note（送っていない）: $($file.FullName)" }
$s = Sync-ControlRepo $cfg "[$me] answer $Task ${q}"
if (-not $s.Ok) { Stop-With 1 "NG 送れなかった（$($s.Reason)）: $($s.Detail)" }
Stop-With 0 "OK $note（pushed）"
