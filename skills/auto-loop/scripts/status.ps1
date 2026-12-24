#requires -Version 7.0
<#
.SYNOPSIS
  指令リポジトリの全案件の状態を短くまとめる（タスクファイルの全文は読まない）。
.EXAMPLE
  pwsh -NoProfile -File status.ps1                 # 全案件（先に取り込む）
  pwsh -NoProfile -File status.ps1 -Mine -NoPull   # 自分が担当中のものだけ
  pwsh -NoProfile -File status.ps1 -Project my-app -All -Json
#>
param(
    [string]$Project = '',
    [switch]$Mine,
    [switch]$All,      # done / dropped / 保管済みも出す
    [switch]$NoPull,
    [switch]$Json
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib/AutoLoop.psm1') -Force

try { $cfg = Get-LoopConfig } catch { Write-Output "NG $($_.Exception.Message)"; exit 1 }
$me = [string]$cfg.agentId

$pull = $null
if (-not $NoPull) { $pull = Update-ControlRepo $cfg }

$tasks = @(Get-LoopTasks $cfg -Project $Project -IncludeArchive:$All)
# 同じアカウントで着手中の緊急・単独（AGENTS.md 7.3）。-Mine・-Project で絞る前の全体から見る
$exclusive = @(Get-ExclusiveTasks $cfg @(Get-LoopTasks $cfg) $me | ForEach-Object { [pscustomobject]@{ project = $_.project; id = $_.id; priority = $_.priority; claimedBy = $_.claimedBy; title = $_.title } })
# 依存の判定と循環は、絞る前の全件（保管済みを含む）から見る
$allForDeps = @(Get-LoopTasks $cfg -IncludeArchive)
$cycles = @(Find-DependencyCycles $allForDeps)
if (-not $All) { $tasks = @($tasks | Where-Object { $_.status -notin @('done', 'dropped', 'archived') }) }
if ($Mine) { $tasks = @($tasks | Where-Object { $_.claimedBy -eq $me }) }

$order = @{ waiting = 0; review = 1; blocked = 2; doing = 3; ready = 4; draft = 5; done = 6; dropped = 7; archived = 8 }
$rows = foreach ($t in $tasks) {
    $age = Get-AgeHours $t.heartbeat
    $flag = ''
    if ($t.claimedBy -and $t.status -eq 'doing' -and $null -ne $age -and $age -gt $cfg.leaseHours) { $flag = 'stale' }
    if ($t.claimedBy -eq $me) { $flag = (@($flag, 'mine') | Where-Object { $_ }) -join ',' }
    if ($t.paused) { $flag = (@($flag, 'paused') | Where-Object { $_ }) -join ',' }
    if ($t.keepSession) { $flag = (@($flag, 'keep') | Where-Object { $_ }) -join ',' }
    if ($t.chrome) { $flag = (@($flag, 'chrome') | Where-Object { $_ }) -join ',' }
    if ($t.computerUse) { $flag = (@($flag, 'computer') | Where-Object { $_ }) -join ',' }
    $ds = Get-DependencyState $t $allForDeps
    if ($ds.StartBlocked -and $t.status -in @('ready', 'draft')) { $flag = (@($flag, 'deps') | Where-Object { $_ }) -join ',' }
    # 転記漏れ・読めない回答の行（未完了のタスクだけ本文を読む。20261210-answer-lint）
    $qw = @()
    if ($t.status -notin @('done', 'dropped', 'archived') -and $t.path) {
        $body = Read-LoopText $t.path
        $fmq = Get-FrontMatter $body
        $qw = @(Get-QuestionWarnings $t.status $(if ($fmq.Contains('wait')) { [string]$fmq['wait'] } else { '' }) (Get-TaskQuestions ($body -split '\r?\n')))
    }
    if ($qw.Count) { $flag = (@($flag, 'question') | Where-Object { $_ }) -join ',' }
    [pscustomobject]@{
        project = $t.project; id = $t.id; status = $t.status; stage = $t.stage; priority = $t.priority; order = $t.order
        assignee = $t.assignee; claimedBy = $t.claimedBy; ageHours = $age; flag = $flag; title = $t.title
        created = $t.created; paused = $t.paused; keepSession = $t.keepSession; chrome = $t.chrome; computerUse = $t.computerUse
        questionWarnings = $qw
        depends = $t.depends; dependsBlocked = [bool]($ds.StartBlocked -and $t.status -in @('ready', 'draft')); dependsNote = (@($ds.Notes) + @($ds.Warnings)) -join ' / '
        sort = $(if ($order.ContainsKey($t.status)) { $order[$t.status] } else { 9 })
        prio = Get-PriorityRank $t.priority
        ord = Get-OrderKey $t.order
    }
}
# 状態ごとに、優先度の高い順 → order（利用者が並べた順。無いものは後ろ）→ 古い順（着手の順の目安。AGENTS.md「7. 着手の順」）
$rows = @($rows | Sort-Object sort, prio, ord, created, project, id)

# 受付（inbox.md）の未整理の件数: 「## 」見出し（書き方の例と「手が空いた時に実行するタスク」の節を除く。Get-InboxSummary）
$inboxSummary = Get-InboxSummary $cfg
$inbox = $inboxSummary.Count
$idle = @(Get-IdleDefinitions $cfg)

# 進行中の印（新旧の名前。同じ案件・同じタスクは 1 つにまとめる。20261121-task-id-collision）
$active = @(Get-ActiveMarks)
# 印のセッションの状態（20261120-no-parallel-sessions）。otherSessionLive が true のタスクは、同じ PC の別のセッションが手を動かしているので、再開の候補にしない
# keptBySession が true のタスク（keep_session）は、印のセッションが入力待ちでも、まだそのセッションが続けるとみなす間のもの（kick.keepIdleMinutes 分まで）。これも再開の候補にしない
$session = Get-CurrentSession
$kickCfg = Get-KickConfig $cfg
foreach ($m in $active) {
    $sid = if ($m.PSObject.Properties['sessionId']) { [string]$m.sessionId } else { '' }
    $isThis = [bool]($session -and $sid -and $sid -eq $session.SessionId)
    $live = if ($sid -and -not $isThis) { Test-SessionLive $m -LongToolMinutes ([double]$kickCfg.longToolMinutes) } else { $null }
    $m | Add-Member -NotePropertyName thisSession -NotePropertyValue $isThis -Force
    $m | Add-Member -NotePropertyName otherSessionLive -NotePropertyValue ([bool]($live -and $live.Live)) -Force
    $keepRow = @($allForDeps | Where-Object { $_.project -eq [string]$m.project -and $_.id -eq [string]$m.task -and $_.keepSession })
    $kept = [bool]($sid -and -not $isThis -and $keepRow.Count -and (Test-SessionLive $m -KeepSession -KeepIdleMinutes ([double]$kickCfg.keepIdleMinutes) -LongToolMinutes ([double]$kickCfg.longToolMinutes)).Live)
    $m | Add-Member -NotePropertyName keptBySession -NotePropertyValue $kept -Force
    $m | Add-Member -NotePropertyName sessionState -NotePropertyValue $(if ($isThis) { 'this' } elseif ($live) { $live.Reason } else { 'no-session' }) -Force
}

# エージェントの一時停止（state/pause.json。pause.ps1）
$pause = Get-LoopPause $cfg
# 並列数を上げる期間（state/boost.json。boost.ps1）と、いま手を動かしているほかのセッションの数。parallel.canStart が true なら、この PC で新しいタスクに着手してよい
$boost = Get-LoopBoost $cfg
$workingOthers = @($active | Where-Object { $_.otherSessionLive } | ForEach-Object { [string]$_.sessionId } | Sort-Object -Unique).Count
$parallel = [ordered]@{ limit = $(if ($boost.Active) { $boost.Sessions } else { 1 }); workingOthers = $workingOthers; canStart = ($workingOthers -lt $(if ($boost.Active) { $boost.Sessions } else { 1 })) }
if ($Json) {
    [pscustomobject]@{
        agentId = $me; controlRepo = $cfg.controlRepoPath; pulled = $(if ($pull) { $pull.Reason } else { 'skipped' })
        pause = [ordered]@{ active = $pause.Active; until = $pause.UntilText; by = $pause.By; reason = $pause.Reason; expired = $pause.Expired }; boost = [ordered]@{ active = $boost.Active; until = $boost.UntilText; sessions = $boost.Sessions; by = $boost.By; reason = $boost.Reason; expired = $boost.Expired }; parallel = $parallel; inbox = $inbox; inboxUrgent = $inboxSummary.Urgent; tasks = @($rows | Select-Object * -ExcludeProperty sort, prio); idle = $idle; active = $active; exclusive = $exclusive; dependencyCycles = $cycles
    } | ConvertTo-Json -Depth 5
    exit 0
}

Write-Output "エージェント: $me   指令リポジトリ: $($cfg.controlRepoPath)"
if ($pull -and -not $pull.Ok) { Write-Output "WARN 取り込めなかった（$($pull.Reason)）。手元の版で表示する: $($pull.Detail)" }
if ($pause.Active) { Write-Output "$(Format-LoopPause $pause)。自動起動・上限からの再開・クラウドの起票は動かない（解除: pause.ps1 -Off）" }
if ($boost.Active) { Write-Output "$(Format-LoopBoost $boost)。いま手を動かしているほかのセッション: $workingOthers 本（戻す: boost.ps1 -Off）" }
Write-Output "受付（inbox.md）の未整理: $inbox 件$(if ($inboxSummary.Urgent) { "（うち 緊急 $($inboxSummary.Urgent) 件）" })"
if ($rows.Count -eq 0) { Write-Output '該当するタスクは無い' }
else {
    $rows | Format-Table -AutoSize -Wrap @{ n = '案件'; e = { $_.project } }, @{ n = 'ID'; e = { $_.id } }, @{ n = '状態'; e = { $_.status } },
    @{ n = '段階'; e = { $_.stage } }, @{ n = '優先'; e = { $_.priority } }, @{ n = '担当'; e = { $_.claimedBy } }, @{ n = '印から(h)'; e = { $_.ageHours } },
    @{ n = '印'; e = { $_.flag } }, @{ n = '件名'; e = { $_.title } } | Out-String -Width 200 | ForEach-Object { $_.TrimEnd() }
    $urgent = @($rows | Where-Object { $_.priority -eq 'urgent' -and $_.status -in @('ready', 'doing', 'waiting', 'review', 'blocked') })
    if ($urgent.Count) { Write-Output "緊急（priority: urgent）: $($urgent.Count) 件。担当中のタスクを区切りで中断して、先に行う" }
}
if ($exclusive.Count) { Write-Output ("緊急・単独の着手中（同じアカウント）: " + (($exclusive | ForEach-Object { "$($_.id)（$($_.priority)、$($_.claimedBy)）" }) -join '、') + "。このタスクの手が止まるまで、ほかの high 以下に着手・再開しない") }
if ($rows.Count -gt 0) {
    $need = @($rows | Where-Object { $_.status -in @('waiting', 'review', 'blocked') })
    if ($need.Count) { Write-Output "人の対応が要る: $($need.Count) 件（waiting = 判断・承認待ち / review = マージ待ち / blocked = 外部の要因）" }
    $pausedRows = @($rows | Where-Object { $_.paused })
    $depRows = @($rows | Where-Object { $_.dependsBlocked })
    foreach ($r in $depRows) { Write-Output "依存待ち: $($r.id) — $($r.dependsNote)" }
    foreach ($r in @($rows | Where-Object { -not $_.dependsBlocked -and $_.dependsNote })) { Write-Output "依存の注意: $($r.id) — $($r.dependsNote)" }
    foreach ($c in $cycles) { Write-Output "依存の循環: $c（どれも着手できない。depends を直す）" }
    foreach ($r in @($rows | Where-Object { @($_.questionWarnings).Count })) { foreach ($w in $r.questionWarnings) { Write-Output "質問の注意: $($r.id) — $w" } }
    if ($pausedRows.Count) { Write-Output "一時停止（paused）: $($pausedRows.Count) 件。着手・再開しない（利用者が paused を外すまで）" }
    $stale = @($rows | Where-Object { $_.flag -match 'stale' })
    if ($stale.Count) { Write-Output "stale: $($stale.Count) 件（印が $($cfg.leaseHours) 時間より古い。引き継ぎは利用者の指示を得てから）" }
}
if ($idle.Count) {
    $due = @($idle | Where-Object { $_.due })
    Write-Output "手が空いた時に実行するタスク（inbox.md）: 定義 $($idle.Count) 件、うち実施できる $($due.Count) 件"
}
if ($active.Count) {
    Write-Output 'この PC で進行中の印（state/active）:'
    foreach ($a in $active) {
        $who = if ($a.thisSession) { '  ← このセッション' } elseif ($a.otherSessionLive) { "  ← 別のセッションが作業中（$($a.sessionState)）" } else { '' }
        Write-Output "  $($a.project)/$($a.task)  cwd=$($a.cwd)$who"
    }
}
Write-LoopLog 'status' "tasks=$($rows.Count) inbox=$inbox"
