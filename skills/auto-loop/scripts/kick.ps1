#requires -Version 7.0
<#
.SYNOPSIS
  起動時（ログオン時）・スリープ解除時に、やることがあれば新しいウィンドウで Claude Code のセッションを起こす。
.DESCRIPTION
  タスク AutoLoopKick（install.ps1 -EnableKick で登録）が起動する。判断は git とファイルだけで行い、利用枠（トークン）を使わない。
  起こすのは、次のすべてを満たすときだけ。見送ったときは、理由を logs/auto-loop.log に残す。
    1. config.json の kick.enabled が true
    2. auto-resume-global が導入済みで、停止中（disabled）でない
    3. 前に起こしたセッションが、手を動かしていない（プロセスが無いか、入力待ちなど。auto-resume-global が再開したセッションは 5 で見る）
    4. 上限の解除待ちでない（復帰タスク ClaudeAutoResumeGlobal-Wake が先の時刻に登録されていない。復帰タスクが無くても、
       セッションの記録に解除時刻が先の上限があり、そのあとに普通の応答が無ければ見送る。Find-PendingLimit。-Force では見ない）
    5. この PC で、手を動かしているセッションが無い。手が止まっているもの（claude が起動していない / 起動したが指示が無い /
       利用者の入力待ち / 上限の解除待ち / kick.busyMinutes 分より長く書かれていない）は数えない（Get-BusySessions）
    6. 前に起こしてから kick.minIntervalHours 時間が過ぎている（週の解除時刻の起動 -Trigger weekly では見ない）
    7. やることがある: 自分が担当の doing（ダッシュボードで回答がそろうと waiting から doing に戻る）/ 回答の届いた waiting・review・blocked / 自分に合う ready / 受付の未整理（work）。
       review は、最後に書いたのが自分でも、成果物の PR / MR がすべてマージ済み・閉じていれば数える（gh pr view / glab mr view。GitHub の画面でマージしたとき。Test-ReviewSettled）。
       同じアカウントのほかのエージェントが緊急・単独のタスクを doing なら、緊急の ready が無い限り起こさない（AGENTS.md 7.3。Get-ExclusiveTasks）。
       どれも無ければ、手が空いたときの作業（idle。kick.idle が true で、前の idle から kick.idleMinIntervalHours 時間が過ぎているとき）
  起こしたセッションは /auto-loop next を実行する（指令リポジトリの AGENTS.md「7. 着手の順」）。
  Claude in Chrome（kick.chrome = task。既定）: 即時実行の指定のタスク、または起こすきっかけのタスク（自分の doing・回答の届いたもの・着手できる ready）に
  chrome: true があれば --chrome で、無ければ --no-chrome で起こす（手が空いたときの作業も --no-chrome）。kick.chrome = inherit なら、どちらも付けない。Get-KickChromeMode
  あわせて、kick.weeklyAtReset が true なら、週の上限の解除時刻（記録の resetsAt か kick.weeklyResetAt）を調べ、
  タスク AutoLoopKickWeekly の時刻が違っていれば登録し直す（1 の前に行う。DryRun では表示だけ）。
  2 のあと、auto-resume-global が再開して動いているセッション（state/running/<ID>.json）に、判断待ち・完了で終わらせる見張り（close-watch.ps1）を付ける
  （kick.settledCloseResumed。付いていないものだけ。DryRun では表示だけ）。
  判断のたびに、PC の状況を指令リポジトリの state/pcs/<agentId>.json に書く（kick.enabled のときだけ。中身が変わったときか
  kick.statusEveryMinutes 分ごと。このファイルだけをコミットし、ほかの変更が無いときだけ push する。ダッシュボードが読む）。
  PC の状況には、直近 7 日の上限の窓（limits: 種類 five_hour / seven_day・推定の開始・解除時刻・当たったか）も載せる（セッションの記録と、ステータスラインが見た窓 state/usage-windows.json から。state/kick-limits.json に前回の結果を残し、記録は差分だけ読む）。
  利用率（usage: fiveHour / sevenDay の usedPercentage・resetsAt と capturedAt。statusline-usage.ps1 が書いた state/usage.json。install.ps1 -CaptureUsage）と、
  次の復帰（nextWakeAt: 復帰タスクの次の実行 / limitResetAt: セッションの記録の上限の解除）も、見送りの判断より前に調べて載せる。
  確認の復帰（kick.checkWakeTimes。既定 1 日 4 回）: タスク AutoLoopKickCheck（PC を起こす。1 回だけのトリガー）を、次の時刻に登録し直す（2b のあと。
  上限の解除待ち〈記録の上限・利用率 100% の窓〉なら、その解除より後の時刻にする。Sync-CheckWakeTask）。Windows のアイドルのスリープなど、
  復帰のタスクが無いまま眠ったときの取りこぼしを拾う。やることが無ければ起こさないので、PC は Windows の無人のスリープでまた眠る。
  PC の状況の nextWake には、PC を起こすタスクのうち次に動くもの（Get-NextWakeInfo）を載せる。
  即時実行（-Trigger now）: ダッシュボードの「いま実行」「このタスクを実行」が指令リポジトリに書いた印（state/kick/<agentId>.json。
  requestedAt・by・task（任意））を読んで起こす。kick-poll.ps1 が kick.pollMinutes 分ごとに見に行き、印があれば -Trigger now で呼ぶ。
  6 の間隔は見ない。task があれば、そのタスクを再開・着手するよう指示して起こす（7 の「やること」が無くても起こす）。
  指定のタスクをほかのエージェントが担当している（担当が無く、assignee がほかのエージェントの ID）ときは、見送らずに、そのエージェントの印に回す
  （エスカレーション。Move-KickRequest。回された依頼は回し直さない。回し先にすでに印があれば上書きしない）。
  起こした・やることが無い・印が古い（24 時間超）など、続けても起こせないときは印を消して push する（結果は PC の状況の lastRequest）。
  ほかのセッションが動いている・上限の解除待ちのときは印を残し、次の見回りでやり直す
  エージェントの一時停止（指令リポジトリの state/pause.json。pause.ps1・ダッシュボードが書く）の期限までは、どのきっかけでも起こさない
  （即時実行の印も消す。確認の復帰は期限の後に回す。-Force では見ない。Get-LoopPause）
  終了コード: 0 = 起こした・見送った / 1 = 設定が読めない
.PARAMETER Trigger
  起動のきっかけ（ログに書く）。weekly（週の解除時刻）・now（即時実行の印）・check（確認の復帰。タスク AutoLoopKickCheck）のときは 6 の間隔を見ない。
  省いたとき（タスク AutoLoopKick のログオン・スリープ解除・一定間隔、または手で実行）は、直近の復帰・ログオンの時刻から
  wake / logon / interval / unknown を推定してログに書く（Get-KickTriggerGuess。PC の状況の triggerGuess にも載せる）
.PARAMETER DryRun
  判断だけを表示する（起こさない・記録を書かない・kick.enabled を見ない）
.PARAMETER Force
  kick.enabled・4 のセッションの記録の上限・6 の間隔を見ない（手で試すとき）
.PARAMETER SkipSystemChecks
  3〜4 のうち、プロセスとタスクスケジューラを見る部分を飛ばす（試験用。セッションの記録の上限は見る）
.EXAMPLE
  pwsh -NoProfile -File kick.ps1 -DryRun
#>
param(
    [switch]$DryRun,
    [switch]$Force,
    [switch]$SkipSystemChecks,
    [ValidateSet('', 'weekly', 'now', 'check')][string]$Trigger = ''
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib/AutoLoop.psm1') -Force

try { $cfg = Get-LoopConfig } catch { Write-Output "NG $($_.Exception.Message)"; exit 1 }
$me = [string]$cfg.agentId
$kick = Get-KickConfig $cfg
$utf8 = [Text.UTF8Encoding]::new($false)
$stateDir = Join-Path (Get-LoopHome) 'state'
$histFile = Join-Path $stateDir 'kick.json'
$runFile = Join-Path $stateDir 'kick-running.json'
$arHome = if ($env:AUTO_LOOP_AUTO_RESUME_HOME) { $env:AUTO_LOOP_AUTO_RESUME_HOME } else { Join-Path $HOME '.claude/auto-resume-global' }
$projects = if ($env:AUTO_LOOP_CLAUDE_PROJECTS) { $env:AUTO_LOOP_CLAUDE_PROJECTS } else { Join-Path $HOME '.claude/projects' }

# PC の状況（指令リポジトリの state/pcs/<ID>.json）。kick.enabled のときだけ、DryRun では書かない
$script:pcStatus = @{ trigger = $(if ($Trigger) { $Trigger } else { 'logon-wake-interval' }); intervalMinutes = [int]$kick.intervalMinutes }
function Save-PcStatus([string]$Decision, [string]$Reason) {
    if ($DryRun -or -not $kick.enabled) { return }
    # 手元のパス・フォルダ名（利用者名を含む）は書かない
    $public = $Reason -replace '[A-Za-z]:[\\/][^\s、）)]*', '<パス>' -replace '\b[A-Za-z]--[^\s、）)]+', '<プロジェクト>'
    $script:pcStatus.decision = $Decision
    $script:pcStatus.reason = $public
    $script:pcStatus.kickEnabled = [bool]$kick.enabled
    # この PC で手を動かしているセッションが担当しているタスク（ダッシュボードの「Claude 実行中」。20261128-status-labels）
    try { $script:pcStatus.running = @(Get-RunningTasks -BusyMinutes ([double]$kick.busyMinutes) -ProjectsDir $projects) } catch { Write-LoopLog 'kick' "実行中のタスクを調べられない: $($_.Exception.Message)" }
    $r = Write-PcStatus -Config $cfg -Status $script:pcStatus -EveryMinutes ([double]$kick.statusEveryMinutes)
    if ($r -like 'failed*' -or $r -like 'written-local*') { Write-LoopLog 'kick' "PC の状況: $r" }
}
# 即時実行の印（-Trigger now）。$script:request が $null でなければ、処理したあとに消す
$script:request = $null
function Complete-Request([string]$Result, [switch]$Keep) {
    if (-not $script:request) { return }
    $script:pcStatus.lastRequest = [ordered]@{ requestedAt = [string]$script:request.requestedAt; by = [string]$script:request.by; task = [string]$script:request.task; handledAt = (Get-NowIso); result = $Result; kept = [bool]$Keep }
    if ($Keep -or $DryRun) { return }
    $r = Remove-KickRequest -Config $cfg -Note $Result
    if ($r -notlike 'removed-pushed*') { Write-LoopLog 'kick' "即時実行の印: $r" }
}
# -Retry: ほかのセッションが動いている・上限の解除待ちなど、あとで起こせる見送り（即時実行の印を残す）
function Skip([string]$Reason, [switch]$Retry) {
    Write-LoopLog 'kick' "見送り$(if ($DryRun) { '（DryRun）' }): $Reason"
    Write-Output "SKIP $Reason"
    Complete-Request "見送り: $Reason" -Keep:$Retry
    Save-PcStatus 'skip' $Reason
    exit 0
}
# 印の pid のプロセスが、印を書いた時刻より前から動いているか（pid の使い回しを、動いていると取り違えない）
# 見送りの理由のセッションが、この kick.ps1 を呼んだセッション自身か（Claude Code の中から -DryRun などで呼んだとき）。
# 自身ならツールの実行中なので、必ず「動いている」になる。別のセッションと読み違えないよう、その旨を添える
function Get-SelfSessionNote([string]$SessionId) {
    $self = [string]$env:CLAUDE_CODE_SESSION_ID
    if ($self -and $SessionId -and $SessionId -eq $self) { return '。これはこの kick.ps1 を呼んだセッション自身（ツールの実行中なので動いている扱い。手を止めれば数えない）' }
    return ''
}

function Test-Pid($Id, [string]$StartedAt) {
    if (-not $Id) { return $false }
    $p = Get-Process -Id ([int]$Id) -ErrorAction SilentlyContinue
    if (-not $p) { return $false }
    try { return ($p.StartTime -le [datetimeoffset]::Parse($StartedAt).LocalDateTime.AddMinutes(1)) } catch { return $true }
}
function Get-HoursSince([string]$Iso) {
    if (-not $Iso) { return $null }
    try { return ([datetimeoffset]::Now - [datetimeoffset]::Parse($Iso)).TotalHours } catch { return $null }
}

# 0p. エージェントの一時停止（指令リポジトリの state/pause.json。20261218-claude-usage-pause）。止めている間は、どのきっかけでも起こさない。
#     週の解除時刻のタスクの登録（0）も行わない。即時実行の印は、続けても起こせないので消す。確認の復帰は期限の後に回す（期限なしなら消す）
if (-not $Force) {
    $pause = try { Get-LoopPause $cfg } catch { $null }
    if ($pause -and $pause.Active) {
        if ($Trigger -eq 'now') { $req = Read-KickRequest $cfg; if ($req) { $script:request = $req } }
        if ($kick.enabled -or $DryRun) {
            try {
                $cw = Sync-CheckWakeTask -Kick $kick -KickScript $PSCommandPath -Pause $pause -NoWrite:$DryRun -SkipSystemChecks:$SkipSystemChecks
                if ($DryRun) { Write-Output "INFO 確認の復帰: $(if ($cw.At) { "次 $($cw.At.ToString('MM/dd HH:mm'))（一時停止の期限の後）" } else { 'なし（一時停止中）' })" }
                elseif ($cw.Result -eq 'registered' -or $cw.Result -eq 'removed') { Write-LoopLog 'kick' "確認の復帰のタスク AutoLoopKickCheck: $($cw.Result)（一時停止中$(if ($cw.At) { "。次 $($cw.At.ToString('MM/dd HH:mm'))" })）" }
            }
            catch { Write-LoopLog 'kick' "確認の復帰のタスクを合わせられなかった: $($_.Exception.Message)" }
        }
        $script:pcStatus.pausedUntil = $pause.UntilText
        Skip (Format-LoopPause $pause)
    }
    # 期限切れ・解除のあと、見回り（kick-poll.ps1）より先に起きたとき: この PC が一時停止で置いた auto-resume-global の disabled を消す（2 で見送らないように）
    if (-not $DryRun) {
        $pa = Sync-PauseAutoResume -Pause $pause -ArHome $arHome
        if ($pa -eq 'enabled' -or $pa -like 'failed*') { Write-LoopLog 'kick' "一時停止の解除: auto-resume-global を戻した（$pa）" }
    }
}

# 0. 週の解除時刻のタスクを合わせる（有効なときだけ。失敗しても判断は続ける）
if ($kick.weeklyAtReset -and ($kick.enabled -or $DryRun)) {
    try {
        $wr = Resolve-WeeklyReset -Kick $kick -ProjectsDir $projects -NoSave:$DryRun
        if ($wr.ResetAt) {
            $at = Get-NextWeeklySlot -ResetAt $wr.ResetAt
            $atIso = $at.ToString('yyyy-MM-ddTHH:mm:sszzz')
            $script:pcStatus.weeklyResetAt = $wr.ResetAt.ToString('yyyy-MM-ddTHH:mm:sszzz')
            $script:pcStatus.weeklyNextAt = $atIso
            $registered = $false
            if ($IsWindows -and -not $SkipSystemChecks) { $registered = [bool](Get-ScheduledTask -TaskName 'AutoLoopKickWeekly' -ErrorAction SilentlyContinue) }
            # 曜日・時刻（7 日刻み）が同じなら登録し直さない
            $same = $false
            if ($wr.TaskAt) { try { $same = (([math]::Round(([datetimeoffset]::Parse($wr.TaskAt).LocalDateTime - $at).TotalMinutes) % 10080) -eq 0) } catch { } }
            if ($DryRun) { Write-Output "INFO 週の解除時刻: $($wr.ResetAt.ToString('ddd MM/dd HH:mm'))（$($wr.Source)）→ 次の起動 $($at.ToString('ddd MM/dd HH:mm'))$(if ($registered -and $same) { '（登録済み）' } else { '（登録し直す対象）' })" }
            elseif ($IsWindows -and -not $SkipSystemChecks -and -not ($registered -and $same)) {
                $shellPath = (Get-Process -Id $PID).Path
                $xml = New-KickTaskXml -Kind weekly -KickScript $PSCommandPath -Shell $shellPath -User "$env:USERDOMAIN\$env:USERNAME" -WeeklyAt $at
                Register-ScheduledTask -TaskName 'AutoLoopKickWeekly' -Xml $xml -Force | Out-Null
                Set-WeeklyTaskAt $atIso
                Write-LoopLog 'kick' "週の解除時刻のタスク AutoLoopKickWeekly を登録した（毎週 $($at.DayOfWeek) $($at.ToString('HH:mm'))、次 $($at.ToString('MM/dd HH:mm'))。$($wr.Source)）"
            }
        }
        elseif ($DryRun) { Write-Output 'INFO 週の解除時刻: 分からない（週の上限の記録が無い。kick.weeklyResetAt で手で決められる）' }
    }
    catch { Write-LoopLog 'kick' "週の解除時刻のタスクを合わせられなかった: $($_.Exception.Message)" }
}

# 0b. 直近 7 日の上限の窓（5 時間・週）を、PC の状況に載せる（ダッシュボードの帯。失敗しても判断は続ける）
if ($kick.enabled -or $DryRun) {
    try {
        $script:pcStatus.limits = @(Update-LimitWindows -ProjectsDir $projects -Days 7 -NoSave:$DryRun)
        if ($DryRun) { Write-Output "INFO 上限の窓（直近 7 日）: $($script:pcStatus.limits.Count) 件" }
    }
    catch { Write-LoopLog 'kick' "上限の窓を集められなかった: $($_.Exception.Message)" }
}

# 0d. 利用率（5 時間・週）を PC の状況に載せる（statusline-usage.ps1 が書いた state/usage.json。install.ps1 -CaptureUsage で有効。無ければ載せない）
try {
    $usage = Read-UsageSnapshot
    if ($usage) {
        $script:pcStatus.usage = $usage
        if ($DryRun) {
            $fmtU = { param($w) if (-not $w) { return '—' }; "$(if ($null -ne $w.usedPercentage) { "$($w.usedPercentage)%" } else { '?%' })$(if ($w.resetsAt) { "（解除 $($w.resetsAt)）" })" }
            Write-Output "INFO 利用率: 5 時間 $(& $fmtU $usage.fiveHour)・週 $(& $fmtU $usage.sevenDay)（$($usage.capturedAt) の値）"
        }
    }
    elseif ($DryRun) { Write-Output 'INFO 利用率: 記録なし（install.ps1 -CaptureUsage でステータスラインから書き出す）' }
}
catch { Write-LoopLog 'kick' "利用率を読めなかった: $($_.Exception.Message)" }

# 0c. 即時実行の印を読む（-Trigger now）
if ($Trigger -eq 'now') {
    $req = Read-KickRequest $cfg
    if (-not $req) { Write-Output 'SKIP 即時実行の印が無い'; exit 0 }
    $script:request = $req
    if ($req.task -and $req.task -notmatch '^\d{8}-[A-Za-z0-9][A-Za-z0-9-]*$') { Skip "即時実行の印のタスク ID の形が違う（$($req.task)）" }
    $reqAge = Get-HoursSince ([string]$req.requestedAt)
    if ($null -eq $reqAge -or $reqAge -gt 24) { Skip "即時実行の印が古い・時刻が読めない（$($req.requestedAt)）" }
    # 0d. 指定のタスクを、ほかのエージェントが担当している（または assignee がほかのエージェントの ID）なら、そのエージェントに回す
    #     （エスカレーション。見送らない）。この PC が忙しい・無効のときも回す。回された依頼（escalatedFrom あり）は、もう回さない
    if ($req.task) {
        $null = Update-ControlRepo $cfg
        $rt0 = @(Get-LoopTasks $cfg | Where-Object { $_.id -eq [string]$req.task -and $_.status -notin @('done', 'dropped', 'archived', 'draft') }) | Select-Object -First 1
        $to = if ($rt0) { Get-KickEscalationTarget -Me $me -Task $rt0 } else { '' }
        $already = $false
        try { $already = [bool]([IO.File]::ReadAllText($req.path, $utf8) | ConvertFrom-Json).escalatedFrom } catch { }
        if ($to -and -not $already) {
            $what = "即時実行の指定のタスク $($req.task) は $to の担当なので、依頼を $to に回す（エスカレーション）"
            if ($DryRun) { Write-Output "ESCALATE $to（DryRun。回さない）: $what"; exit 0 }
            $mr = Move-KickRequest -Config $cfg -Request $req -To $to
            Write-LoopLog 'kick' "$what。結果: $mr"
            Write-Output "ESCALATE ${to}: $mr"
            $script:pcStatus.lastRequest = [ordered]@{ requestedAt = [string]$req.requestedAt; by = [string]$req.by; task = [string]$req.task; handledAt = (Get-NowIso); result = "エスカレーション: $to に回した（$mr）"; kept = $false }
            $script:request = $null
            Save-PcStatus 'skip' $what
            exit 0
        }
    }
}

# 1. 有効か
if ($Trigger) { Write-LoopLog 'kick' "起動のきっかけ: $Trigger$(if ($script:request) { "（$($script:request.by) が $($script:request.requestedAt) に依頼$(if ($script:request.task) { "、タスク $($script:request.task)" })）" })" }
else {
    # -Trigger なし = タスク AutoLoopKick（ログオン・スリープ解除・一定間隔）か手で実行。どれかは渡されないので、復帰・ログオンの時刻から推定して書く
    $facts = if ($SkipSystemChecks) { [pscustomobject]@{ WokeAt = $null; LogonAt = $null } } else { Get-KickTriggerFacts }
    $guess = Get-KickTriggerGuess -WokeAt $facts.WokeAt -LogonAt $facts.LogonAt -IntervalMinutes ([int]$kick.intervalMinutes)
    $script:pcStatus.triggerGuess = $guess.Trigger
    Write-LoopLog 'kick' "起動のきっかけ: $($guess.Trigger)（$($guess.Note)）"
    if ($DryRun) { Write-Output "INFO 起動のきっかけ: $($guess.Trigger)（$($guess.Note)）" }
}
if (-not $kick.enabled -and -not $DryRun -and -not $Force) { Skip 'kick.enabled が false（install.ps1 -EnableKick で有効にする）' }

# 2. auto-resume-global
$arCfgFile = Join-Path $arHome 'config.json'
if (-not (Test-Path -LiteralPath $arCfgFile)) { Skip "auto-resume-global が導入されていない（$arCfgFile が無い）" }
if (Test-Path -LiteralPath (Join-Path $arHome 'disabled')) { Skip 'auto-resume-global が停止中（disabled がある）' }
$arCfg = [IO.File]::ReadAllText($arCfgFile, $utf8) | ConvertFrom-Json

# 2b. 上限の解除待ち（4・4b で使う）を先に調べ、PC の状況に載せる（3 の「セッションが動いている」で見送るときも、次の復帰を出すため）
#     復帰タスク ClaudeAutoResumeGlobal-Wake の次の実行（nextWakeAt。先の時刻のときだけ）と、セッションの記録の上限の解除（limitResetAt）
$wakeAt = $null
if ($IsWindows -and -not $SkipSystemChecks) {
    try {
        $info = Get-ScheduledTaskInfo -TaskName 'ClaudeAutoResumeGlobal-Wake' -ErrorAction Stop
        if ($info.NextRunTime -and $info.NextRunTime -gt (Get-Date)) { $wakeAt = $info.NextRunTime; $script:pcStatus.nextWakeAt = $wakeAt.ToString('yyyy-MM-ddTHH:mm:sszzz') }
    }
    catch { }
}
$limit = $null
if (-not $Force) {
    try {
        $margin = if ($arCfg.PSObject.Properties['marginMinutes'] -and $null -ne $arCfg.marginMinutes) { [double]$arCfg.marginMinutes } else { 3 }
        $limit = Find-PendingLimit -ProjectsDir $projects -MarginMinutes $margin
    }
    catch { Write-LoopLog 'kick' "セッションの記録の上限を調べられなかった: $($_.Exception.Message)" }
    if ($limit) { $script:pcStatus.limitResetAt = $limit.ResetAt.ToString('yyyy-MM-ddTHH:mm:sszzz') }
}
if ($DryRun) { Write-Output "INFO 次の復帰: $(if ($wakeAt) { "復帰タスク $($wakeAt.ToString('MM/dd HH:mm'))" } elseif ($limit) { "記録の上限の解除 $($limit.ResetAt.ToString('MM/dd HH:mm'))" } else { 'なし（上限の解除待ちは無い）' })" }

# 2c. 確認の復帰のタスク（AutoLoopKickCheck）を次の時刻に合わせ、PC を起こすタスクのうち次に動くものを PC の状況に載せる（失敗しても判断は続ける）
try {
    $blockedBy = if ($limit) { $limit.ResetAt } else { $null }
    $cw = Sync-CheckWakeTask -Kick $kick -KickScript $PSCommandPath -BlockedUntil $blockedBy -NoWrite:$DryRun -SkipSystemChecks:$SkipSystemChecks
    if ($DryRun) { Write-Output "INFO 確認の復帰: $(if ($cw.At) { "次 $($cw.At.ToString('MM/dd HH:mm'))$(if ($cw.Blocked) { "（上限の解除 $(([datetime]$cw.Blocked).ToString('MM/dd HH:mm')) までは飛ばす）" })" } else { 'なし（kick.checkWakeTimes が空）' })" }
    elseif ($cw.Result -eq 'registered' -or $cw.Result -eq 'removed') { Write-LoopLog 'kick' "確認の復帰のタスク AutoLoopKickCheck: $($cw.Result)$(if ($cw.At) { "（次 $($cw.At.ToString('MM/dd HH:mm'))$(if ($cw.Blocked) { "。上限の解除 $(([datetime]$cw.Blocked).ToString('MM/dd HH:mm')) までは飛ばす" })）" })" }
    elseif ($cw.Result -like 'failed*') { Write-LoopLog 'kick' "確認の復帰のタスクを合わせられなかった: $($cw.Result)" }
    if (-not $SkipSystemChecks) { $nw = Get-NextWakeInfo; $script:pcStatus.nextWake = $nw }
}
catch { Write-LoopLog 'kick' "確認の復帰のタスクを合わせられなかった: $($_.Exception.Message)" }

# 2a. auto-resume-global が再開したセッション（state/running/<ID>.json の印）に、判断待ち・完了で終わらせる見張りを付ける。
#     自動起動のセッションには kick-session.ps1 が付ける。auto-loop のタスクに触れていない再開のセッションは、見張りが終わらせない
if ($kick.settledCloseMinutes -gt 0 -and $kick.settledCloseResumed -and ($IsWindows -or $DryRun)) {
    foreach ($rs in @(Get-ResumedSessions $arHome)) {
        $rs8 = $rs.SessionId.Substring(0, [math]::Min(8, $rs.SessionId.Length))
        if (Test-CloseWatchRunning $rs.SessionId) { continue }
        if ($DryRun) { Write-Output "INFO 再開したセッション $rs8（pid $($rs.Pid)）に見張りを付ける対象"; continue }
        try {
            Start-CloseWatch -SessionId $rs.SessionId -HostPid $rs.Pid -Source resume -ParentSessionId $rs.ParentSessionId -HostStartedAt $rs.StartedAt | Out-Null
            Write-LoopLog 'kick' "再開したセッション $rs8（pid $($rs.Pid)）に、判断待ち・完了で終わらせる見張りを付けた"
        }
        catch { Write-LoopLog 'kick' "再開したセッション $rs8 に見張りを付けられなかった: $($_.Exception.Message)" }
    }
}

# 3. 動いているセッション。同時に動かしてよい数は、ふだん 1、並列数を上げる期間（state/boost.json）だけ 2〜4（Get-SessionLimit。20261224-boost-parallel-period）
$maxSessions = Get-SessionLimit $cfg
$startingId = ''   # 前に起こしたセッションのうち、動いているもの（記録がまだ無くても 1 本と数える）
if (-not $SkipSystemChecks) {
    if (Test-Path -LiteralPath $runFile) {
        $run = $null
        try { $run = [IO.File]::ReadAllText($runFile, $utf8) | ConvertFrom-Json } catch { }
        if ($run -and (Test-Pid $run.pid ([string]$run.startedAt))) {
            # 動いていても、手が止まっている（入力待ちなど）なら数えない。そのウィンドウは見張り（close-watch.ps1）が終わらせる
            $runState = 'working'
            $runLog = @()
            if ($run.sessionId -and (Test-Path -LiteralPath $projects)) { $runLog = @(Get-ChildItem -LiteralPath $projects -Recurse -File -Filter "$($run.sessionId).jsonl" -ErrorAction SilentlyContinue | Select-Object -First 1) }
            if ($runLog.Count -gt 0) { $runState = (Get-SessionActivity -Path $runLog[0].FullName -BusyMinutes ([double]$kick.busyMinutes) -LongToolMinutes ([double]$kick.longToolMinutes)).State }
            if ($runState -eq 'working' -and $maxSessions -gt 1) { $startingId = [string]$run.sessionId }
            elseif ($runState -eq 'working') { Skip "前に起こしたセッションが動いている（pid $($run.pid)、$($run.startedAt) から$(Get-SelfSessionNote ([string]$run.sessionId))）" -Retry }
            else { Write-LoopLog 'kick' "前に起こしたセッションは手が止まっている（$runState、pid $($run.pid)）。数えない" }
        }
        elseif (-not $DryRun) { Remove-Item -LiteralPath $runFile -Force -ErrorAction SilentlyContinue }   # 印だけが残っている（再起動など）
    }

    # 4. 上限の解除待ち（いま起こしても、すぐ上限で止まる。復帰タスクの時刻は 2b で読んだ）
    if ($wakeAt) { Skip "上限の解除待ち（復帰タスクが $($wakeAt.ToString('MM/dd HH:mm')) に登録されている）" -Retry }
}
# 4b. 復帰タスクが無くても、セッションの記録に解除されていない上限があれば見送る（手でスリープ解除したとき・auto-resume-global の対象外のセッションなど）。
#     ファイルだけで判断するので -SkipSystemChecks でも見る。-Force では見ない
#     解除時刻は 2b で調べた
if (-not $Force) {
    if ($limit) {
        Skip "上限の解除待ち（セッションの記録: $($limit.Kind)、解除 $($limit.ResetAt.ToString('MM/dd HH:mm'))。$($limit.Project) の $($limit.SessionId.Substring(0, [math]::Min(8, $limit.SessionId.Length)))）" -Retry
    }
}

# 5. ほかのセッションが手を動かしている（共倒れを防ぐ。AGENTS.md 7.3）。手が止まっているものは数えない
$idleNote = ''
$workingCount = 0
if ($kick.busyMinutes -gt 0) {
    # claude のプロセスが 1 つも無ければ、記録を読むまでもなく動いていない（試験では飛ばす）
    $anyClaude = $true
    if (-not $SkipSystemChecks) { $anyClaude = [bool](Get-Process -Name 'claude' -ErrorAction SilentlyContinue | Select-Object -First 1) }
    if ($anyClaude) {
        $busy = Get-BusySessions -ProjectsDir $projects -BusyMinutes ([double]$kick.busyMinutes) -LongToolMinutes ([double]$kick.longToolMinutes)
        $counts = [ordered]@{ working = $busy.Working.Count; 'waiting-input' = 0; limit = 0; empty = 0; stale = 0 }
        foreach ($g in @($busy.Idle | Group-Object State)) { $counts[$g.Name] = $g.Count }
        $script:pcStatus.sessions = $counts
        $workingCount = $busy.Working.Count + $(if ($startingId -and $startingId -notin @($busy.Working.SessionId)) { 1 } else { 0 })
        if ($maxSessions -gt 1 -and $workingCount -ge $maxSessions) { Skip "同時に動かすセッションの数に達している（$workingCount / $maxSessions。$(Format-LoopBoost (Get-LoopBoost $cfg))）" -Retry }
        if ($maxSessions -le 1 -and $busy.Working.Count -gt 0) {
            $w = $busy.Working[0]
            Skip "ほかのセッションが動いている（$($w.Project) の $($w.SessionId.Substring(0, [math]::Min(8, $w.SessionId.Length)))、$($kick.busyMinutes) 分の内に作業の記録がある。ほか $($busy.Working.Count - 1) 件$(Get-SelfSessionNote ([string]$w.SessionId))）" -Retry
        }
        if ($busy.Idle.Count -gt 0) {
            $idleNote = "。手が止まっているセッション $($busy.Idle.Count) 件は数えない（" + (($busy.Idle | Group-Object State | ForEach-Object { "$($_.Name)=$($_.Count)" }) -join ' ') + '）'
        }
    }
}

# 6. 間隔
$hist = [pscustomobject]@{ lastLaunchedAt = ''; lastKind = ''; lastIdleAt = '' }
if (Test-Path -LiteralPath $histFile) {
    try {
        $h = [IO.File]::ReadAllText($histFile, $utf8) | ConvertFrom-Json
        foreach ($k in @('lastLaunchedAt', 'lastKind', 'lastIdleAt')) { if ($h.PSObject.Properties.Name -contains $k) { $hist.$k = [string]$h.$k } }
    }
    catch { }
}
$script:pcStatus.lastLaunchedAt = $hist.lastLaunchedAt; $script:pcStatus.lastKind = $hist.lastKind
$since = Get-HoursSince $hist.lastLaunchedAt
if (-not $Force -and $Trigger -notin @('weekly', 'now', 'check') -and $null -ne $since -and $since -lt [double]$kick.minIntervalHours) {
    Skip ("前に起こしてから {0:0.0} 時間（kick.minIntervalHours = {1}）" -f $since, $kick.minIntervalHours)
}

# 7. やることがあるか
$pull = Update-ControlRepo $cfg
$pullNote = if ($pull.Ok) { '' } else { "。指令リポジトリを取り込めなかった（$($pull.Reason)）ので手元の版で判断" }
$pullNote += $idleNote
# 取り込んだ版で、エージェントの一時停止を見直す（0p は手元の版。ダッシュボードで止めた直後など）
if (-not $Force) {
    $pause = try { Get-LoopPause $cfg } catch { $null }
    if ($pause -and $pause.Active) { $script:pcStatus.pausedUntil = $pause.UntilText; Skip (Format-LoopPause $pause) }
}
# 並列数も、取り込んだ版で見直す（期限の前に戻された直後など）
if ($workingCount -gt 0) {
    $maxSessions = Get-SessionLimit $cfg
    if ($workingCount -ge $maxSessions) { Skip "ほかのセッションが動いている（$workingCount 本。同時に動かす数は $maxSessions）" -Retry }
    $pullNote += "。並列 $($workingCount + 1) / $maxSessions 本目"
}
$allTasks = @(Get-LoopTasks $cfg)
# 一時停止（paused）のタスクは、やることに数えない（着手・再開・即時実行のどれでも起こさない）
$tasks = @($allTasks | Where-Object { -not $_.paused })
$pausedCount = @($allTasks | Where-Object { $_.paused -and $_.status -notin @('done', 'dropped', 'archived') }).Count
# Claude Desktop の Computer use が要るタスク（computer_use）は、自動起動の CLI のセッションでは進められないので、やることに数えない
# （利用者が Claude Desktop で Computer use を有効にしたセッションを開き、/auto-loop resume で続ける。AGENTS.md「Computer use が要るタスク」）
$computerUseCount = @($tasks | Where-Object { $_.computerUse -and $_.status -notin @('done', 'dropped', 'archived') }).Count
$tasks = @($tasks | Where-Object { -not $_.computerUse })
# その代わり、自分の担当で Desktop を待っているもの（doing、または waiting かつ wait: command）があれば、Claude Desktop の Code の下書き
# （/auto-loop resume <ID>）を開いて、利用者が送信を押すだけで続けられるようにする（kick.desktopHandover。同じタスクは kick.desktopHandoverHours に 1 回。一度に 1 件）
$desktopNote = ''
if ($kick.desktopHandover) {
    $dh = @(Get-DesktopHandoverTargets $allTasks $me | Where-Object { Test-DesktopHandoverDue $_.id ([double]$kick.desktopHandoverHours) } | Select-Object -First 1)
    if ($dh.Count) {
        $dhState = Open-DesktopHandover $dh[0].id (Get-DesktopHandoverUrl ([string]$cfg.controlRepoPath) $dh[0].id) -DryRun:$DryRun
        $desktopNote = " Desktop=$($dh[0].id)($dhState)"
    }
}
$repo = [string]$cfg.controlRepoPath
# keep_session のタスクで、印のセッションがまだ続けているものは、そのセッションに任せる（新しいセッションを起こして取り合わない）。
# 手を止めたまま kick.keepIdleMinutes 分を過ぎたものは手放したとみなし、ふつうの担当中のタスクとして数える（誰も進めない時間を作らない）
# keep_session でないタスクも、claim.ps1 がまだ「別のセッションが担当中」とみなすもの（書かれなくなって間もない stale など）は数えない。
# 数えて起こすと、起こしたセッションが claim で止まり、何も進まない（20261223-loopkit-stale-kick-claim）
$heldByKept = @(); $keptIdle = @(); $heldByOther = @()
$liveBusy = if ([double]$kick.busyMinutes -gt 0) { [double]$kick.busyMinutes } else { 15 }
foreach ($kt in @($tasks | Where-Object { $_.claimedBy -eq $me })) {
    $km = @(Get-ActiveMarks | Where-Object { [string]$_.project -eq $kt.project -and [string]$_.task -eq $kt.id }) | Select-Object -First 1
    if (-not $km) { continue }
    $kl = Test-SessionLive $km -KeepSession:([bool]$kt.keepSession) -BusyMinutes $liveBusy -KeepIdleMinutes ([double]$kick.keepIdleMinutes) -LongToolMinutes ([double]$kick.longToolMinutes)
    if ($kl.Live) { if ($kt.keepSession) { $heldByKept += $kt.id } else { $heldByOther += $kt.id } } elseif ($kl.Reason -eq 'keep-idle') { $keptIdle += $kt.id }
}
$tasks = @($tasks | Where-Object { $_.id -notin $heldByKept -and $_.id -notin $heldByOther })
$doing = @($tasks | Where-Object { $_.claimedBy -eq $me -and $_.status -eq 'doing' })
$answered = @()
$mergedIds = @()
foreach ($t in @($tasks | Where-Object { $_.claimedBy -eq $me -and $_.status -in @('waiting', 'review', 'blocked') })) {
    # 最後にこのファイルを書いたのが自分でなければ、利用者（か別の書き手）が回答・決定を書いた見込み
    $subject = (Invoke-Git $repo @('log', '-1', '--format=%s', '--', (Get-RelPath $repo $t.path))).Text.Trim()
    if ($subject -and -not $subject.StartsWith("[$me]")) { $answered += $t; continue }
    # マージ待ち（review）は、成果物の PR / MR がすべてマージ済み・閉じていれば、エージェントの番（GitHub の画面でマージしたときなど。
    # 指令リポジトリには何も書かれないので、PR の実物を見る）。起こしたセッションが next の手順 3 で確かめて解放する
    if ($t.status -eq 'review') {
        $rs = Test-ReviewSettled $t.path
        if ($rs.Settled) { $answered += $t; $mergedIds += $t.id }
    }
}
# 依存（depends）の「開始」の条件を満たしていない ready は、着手できるものに数えない
$depAll = @(Get-LoopTasks $cfg -IncludeArchive)
$ready = @($tasks | Where-Object { $_.status -eq 'ready' -and -not $_.claimedBy -and (Test-LoopAssignee $me $_.assignee) -and -not (Get-DependencyState $_ $depAll).StartBlocked })
$inbox = Get-InboxSummary $cfg
$urgent = @($ready | Where-Object { $_.priority -eq 'urgent' }).Count + $inbox.Urgent
$summary = "doing=$($doing.Count) 回答あり=$($answered.Count)$(if ($mergedIds.Count) { "（うちマージ済み=$($mergedIds -join ',')）" }) ready=$($ready.Count) 受付=$($inbox.Count) 緊急=$urgent$(if ($pausedCount) { " 一時停止=$pausedCount" })$(if ($computerUseCount) { " ComputerUse=$computerUseCount" })$desktopNote$(if ($heldByKept.Count) { " 保つセッションが担当=$($heldByKept -join ',')" })$(if ($heldByOther.Count) { " 別のセッションが担当=$($heldByOther -join ',')" })$(if ($keptIdle.Count) { " 保つセッションの手が止まった=$($keptIdle -join ',')" })"

# 即時実行でタスクの指定があれば、そのタスクが着手・再開できるものかを見る（できなければ印を消して見送る）
$reqTask = ''
if ($script:request -and $script:request.task) {
    if (@($allTasks | Where-Object { $_.id -eq [string]$script:request.task -and $_.paused }).Count) { Skip "即時実行の指定のタスク $($script:request.task) は一時停止中（paused）" }
    if (@($allTasks | Where-Object { $_.id -eq [string]$script:request.task -and $_.computerUse }).Count) { Skip "即時実行の指定のタスク $($script:request.task) は Computer use が要る（computer_use。Claude Desktop のセッションで /auto-loop resume する）" }
    if ([string]$script:request.task -in $heldByOther) { Skip "即時実行の指定のタスク $($script:request.task) は、別のセッションがまだ担当中（手を止めたままなら、しばらくして引き継げる）" -Retry }
    $rt = @($tasks | Where-Object { $_.id -eq [string]$script:request.task -and $_.status -notin @('done', 'dropped', 'archived', 'draft') })
    $rt = @($rt | Where-Object { $_.claimedBy -eq $me -or (-not $_.claimedBy -and (Test-LoopAssignee $me $_.assignee)) })
    if ($rt.Count -eq 0) { Skip "即時実行の指定のタスク $($script:request.task) は、自分が着手・再開できるものでない（無い・完了・ほかの担当・assignee が違う）" }
    $reqTask = [string]$script:request.task
    $summary += " 指定=$reqTask"
}

# 同じアカウントで緊急・単独のタスクが着手中（doing）なら、そのタスクの続きと緊急のほかは起こさない（AGENTS.md 7.3）。
# 自分の担当なら、起こしたセッションが next でそのタスクを再開する。ほかのエージェントの担当なら、手が止まるまで待つ（印は残す）
$excl = @(Get-ExclusiveTasks $cfg $allTasks $me)   # 一時停止は Get-ExclusiveTasks が除く。保つセッションが担当中の緊急・単独も数える
if ($excl.Count) {
    $summary += " 緊急・単独の着手中=" + (($excl | ForEach-Object { "$($_.id)($($_.claimedBy))" }) -join ',')
    $exclMine = @($excl | Where-Object { $_.claimedBy -eq $me })
    if ($reqTask) {
        $rp = @($tasks | Where-Object { $_.id -eq $reqTask } | Select-Object -First 1)
        if (-not (@($excl.id) -contains $reqTask) -and -not ($rp.Count -and $rp[0].priority -eq 'urgent')) {
            Skip "同じアカウントで緊急・単独のタスクが着手中のため、指定のタスク $reqTask は起こさない（$summary）" -Retry
        }
    }
    elseif ($exclMine.Count -and $urgent -eq 0 -and @($exclMine | Where-Object { $_.id -notin $heldByOther -and $_.id -notin $heldByKept }).Count -eq 0) {
        Skip "この PC の別のセッションが緊急・単独のタスクを着手中（$summary）" -Retry   # 並列数を上げていても、緊急・単独の間は増やさない
    }
    elseif ($exclMine.Count -eq 0 -and $urgent -eq 0) {
        Skip "同じアカウントのほかのエージェントが緊急・単独のタスクを着手中（$summary）" -Retry
    }
}

$kind = ''
if ($reqTask -or $doing.Count + $answered.Count + $ready.Count + $inbox.Count -gt 0) { $kind = 'work' }
elseif ($kick.idle) {
    $defs = @(Get-IdleDefinitions $cfg)
    $due = @($defs | Where-Object { $_.due })
    $idleSince = Get-HoursSince $hist.lastIdleAt
    $summary += " 手が空いた時の定義=$($defs.Count)（実施できる $($due.Count)）"
    if ($defs.Count -gt 0 -and $due.Count -eq 0) { Skip "やることが無い（$summary）$pullNote" }
    if (-not $Force -and $null -ne $idleSince -and $idleSince -lt [double]$kick.idleMinIntervalHours) {
        Skip ("通常のタスクは無く、手が空いたときの作業は {0:0.0} 時間前に行った（kick.idleMinIntervalHours = {1}）（{2}）" -f $idleSince, $kick.idleMinIntervalHours, $summary)
    }
    $kind = 'idle'
}
if (-not $kind) { Skip "やることが無い（$summary）$pullNote" }

# Claude in Chrome は、chrome: true のタスクのために起こすときだけ有効にする（kick.chrome。Get-KickChromeMode）
$chromeSel = Get-KickChromeMode $kick $kind (@($doing) + @($answered) + @($ready)) $reqTask $allTasks
if ($chromeSel.Mode) { $summary += " chrome=$($chromeSel.Mode)$(if ($chromeSel.Tasks.Count) { "（$($chromeSel.Tasks -join ',')）" })" }

if ($DryRun) {
    Write-LoopLog 'kick' "DryRun: $kind を起こす判断（$summary）$pullNote"
    Write-Output "KICK $kind（DryRun。起こさない）: $summary$pullNote"
    exit 0
}

# 起こす: 新しいウィンドウで kick-session.ps1（その中で claude を起動する）
$sessionId = [guid]::NewGuid().ToString()
$launcher = Join-Path $PSScriptRoot 'kick-session.ps1'
$shell = if ($arCfg.PSObject.Properties['shellPath'] -and $arCfg.shellPath -and (Test-Path -LiteralPath $arCfg.shellPath)) { [string]$arCfg.shellPath } else { (Get-Process -Id $PID).Path }
$psArgs = "-NoProfile -ExecutionPolicy Bypass -File `"$launcher`" -SessionId $sessionId -Kind $kind$(if ($reqTask) { " -Task $reqTask" })$(if ($chromeSel.Mode) { " -Chrome $($chromeSel.Mode)" })$(if ($chromeSel.Tasks.Count) { " -ChromeTasks $($chromeSel.Tasks -join ',')" })"
$wt = if ($arCfg.PSObject.Properties['terminalPath']) { [string]$arCfg.terminalPath } else { '' }
if (-not ($wt -and (Test-Path -LiteralPath $wt))) {
    $wtCmd = Get-Command wt.exe -ErrorAction SilentlyContinue
    $wt = if ($wtCmd) { $wtCmd.Source } else { '' }
}
try {
    if ($wt) { Start-Process -FilePath $wt -ArgumentList "-w new new-tab --title `"auto-loop $kind`" -d `"$repo`" `"$shell`" $psArgs" }   # ; は wt の区切りなので使わない
    else { Start-Process -FilePath $shell -ArgumentList $psArgs -WorkingDirectory $repo }
}
catch {
    Write-LoopLog 'kick' "起こせなかった: $($_.Exception.Message)"
    Write-Output "NG 起こせなかった: $($_.Exception.Message)"
    Complete-Request "起こせなかった: $($_.Exception.Message)" -Keep
    Save-PcStatus 'error' "起こせなかった: $($_.Exception.Message)"
    exit 0
}
$now = Get-NowIso
$hist.lastLaunchedAt = $now; $hist.lastKind = $kind
if ($kind -eq 'idle') { $hist.lastIdleAt = $now }
if (-not (Test-Path -LiteralPath $stateDir)) { New-Item -ItemType Directory -Force $stateDir | Out-Null }
[IO.File]::WriteAllText($histFile, ($hist | ConvertTo-Json), $utf8)
Write-LoopLog 'kick' "起こした: $kind session=$sessionId（$summary）$pullNote"
Write-Output "KICK ${kind}: session=$sessionId（$summary）$pullNote"
$script:pcStatus.lastLaunchedAt = $now; $script:pcStatus.lastKind = $kind
Complete-Request "起こした: $kind session=$sessionId"
Save-PcStatus "kick-$kind" "起こした（$summary）"
exit 0
