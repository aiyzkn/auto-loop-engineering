#requires -Version 7.0
<#
.SYNOPSIS
  ダッシュボードの即時実行の印（指令リポジトリの state/kick/<agentId>.json）を見に行き、あれば kick.ps1 -Trigger now を呼ぶ。
.DESCRIPTION
  タスク AutoLoopKickPoll（install.ps1 -EnableKick で登録。kick.pollMinutes 分ごと。既定 3 分）が起動する。利用枠（トークン）を使わない。
    1. kick.enabled が true で、kick.pollMinutes が 0 より大きい（-DryRun では見ない）
    1a. 作業中のセッションがあれば、hold-awake.ps1 を（見回りの間隔 × 2 + 2）分ぶん起動し直し、PC のスリープを止める（kick.holdAwake）
    1a2. 直近のスリープ（入った時刻・理由・復帰）をイベント ログから読み、新しければ PC の状況の lastSleep とログ（[sleep]）に書く（kick.recordSleep）
    1a3. 確認の復帰のタスク AutoLoopKickCheck を次の時刻に合わせ（Sync-CheckWakeTask）、PC を起こすタスクのうち次に動くもの（nextWake）を PC の状況に書く。
       スリープの予定・入った印（sleepState。sleep-prompt.ps1 が pc-sleep-note.ps1 で書く）が古ければ消す（見回りが動いている = 起きている）
    1b. 利用率（ステータスラインが書いた state/usage.json）の % か解除時刻が、PC の状況（state/pcs/<agentId>.json の usage）と違えば、
       usage だけを書き換えて push する（Update-PcUsage。kick.ps1 の判断を待たずに、ダッシュボードに今の値を届ける）
    1d. エージェントの一時停止（指令リポジトリの state/pause.json）の間は、auto-resume-global に disabled を置き、週の起動 AutoLoopKickWeekly を無効にする。
       解除・期限切れで、この PC が止めたものだけを戻す（state/pause-local.json）。確認の復帰（1a3）は期限の後に回す
    1c. この PC で手を動かしているセッションが担当しているタスク（進行中の印。Get-RunningTasks）が、PC の状況の running と違えば、
       running だけを書き換えて push する（Update-PcRunning。ダッシュボードの「Claude 実行中」）
    2. git ls-remote で指令リポジトリの先頭のコミットを見る（軽い）。前に見たものと同じで、手元に印も無ければ、何もせずに終わる（ログも書かない）
    3. 変わっていれば取り込む（作業ツリーに書きかけがあっても autostash で保つ。Update-ControlRepo）
    3b. 自動処理（Invoke-TaskAutomation。Claude を使わない）: 完了から kick.archiveAfterDays 日経ったタスクを archived に、
       依存（depends）の「完了」の条件を満たしたタスクを done に、自分が担当のマージ待ち（review）で PR / MR がすべてマージ済み・閉じたものを doing にする。
       先頭が変わったときと、前に行ってから 10 分経ったとき（GitHub・GitLab の画面でのマージでは、指令リポジトリの先頭が変わらない）
    3b2. 開いている PR / MR を gh・glab で集め、変わっていれば state/prs/<agentId>.json に書いて push する（kick.collectPrs。前に集めてから 10 分経ったとき。時刻は state/open-prs.json。Update-OpenPrs）
    4. 自分宛ての印があれば、kick.ps1 -Trigger now を別のプロセスで呼ぶ。印を消すか残すかは kick.ps1 が決める
       （起こした・起こせない理由が続くものは消す。ほかのセッションが動いている・上限の解除待ちは残して、次の見回りでやり直す）
  遅れは、最大で kick.pollMinutes 分 + セッションの起動の数十秒。
  終了コード: 0 = 何もしなかった・呼んだ / 1 = 設定が読めない
.PARAMETER DryRun
  判断だけを表示する（取り込みはする。kick.ps1 も -DryRun で呼ぶ。見た先頭のコミットは記録しない）
.PARAMETER SkipSystemChecks
  kick.ps1 に渡す（試験用）。1a・1a2（実機のプロセス・イベント ログを見る）と 3b2（GitHub・GitLab を読む）も飛ばす
.EXAMPLE
  pwsh -NoProfile -File kick-poll.ps1 -DryRun
#>
param(
    [switch]$DryRun,
    [switch]$SkipSystemChecks
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib/AutoLoop.psm1') -Force

try { $cfg = Get-LoopConfig } catch { Write-Output "NG $($_.Exception.Message)"; exit 1 }
$kick = Get-KickConfig $cfg
if (-not $DryRun -and (-not $kick.enabled -or [double]$kick.pollMinutes -le 0)) { exit 0 }

$utf8 = [Text.UTF8Encoding]::new($false)
$stateFile = Join-Path (Get-LoopHome) 'state/kick-poll.json'
$repo = [string]$cfg.controlRepoPath
$reqFile = Join-Path $repo "state/kick/$([string]$cfg.agentId).json"

# 1a. 作業中のセッションがあれば、次の見回りまで PC のスリープを止める（kick.holdAwake。20261205-loopkit-check-sleep-timing）。
#     Claude Code は作業中でもスリープを止めないので、タイマーで起こされた PC は、ほかの仕組みの抑止が解けた直後に眠る（無人のスリープ）。
#     抑止の長さは見回りの間隔の 2 倍 + 2 分（見回りが 1 回飛んでも切れない）。作業中のセッションが無くなれば、そこで延ばさず、切れたあとは Windows の設定どおり
if ($kick.holdAwake -and $IsWindows -and -not $SkipSystemChecks -and (Get-Process -Name 'claude' -ErrorAction SilentlyContinue | Select-Object -First 1)) {
    $busy = Get-BusySessions -ProjectsDir (Get-ClaudeProjectsDir) -BusyMinutes ([double]$kick.busyMinutes) -LongToolMinutes ([double]$kick.longToolMinutes)
    if ($busy.Working.Count -gt 0) {
        $holdMinutes = [int][math]::Min(240, [math]::Ceiling([double]$kick.pollMinutes * 2 + 2))
        $w = $busy.Working[0]
        $what = "$($w.Project) の $($w.SessionId.Substring(0, [math]::Min(8, $w.SessionId.Length)))$(if ($busy.Working.Count -gt 1) { " ほか $($busy.Working.Count - 1) 件" })"
        if ($DryRun) { Write-Output "INFO 作業中のセッションがある（$what）。$holdMinutes 分スリープを止める（DryRun なので止めない）" }
        else {
            $already = [bool](Get-CimInstance Win32_Process -Filter "Name like 'p%sh%.exe'" -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -like '*hold-awake.ps1*' } | Select-Object -First 1)
            $shell = (Get-Process -Id $PID).Path
            Start-Process -FilePath $shell -WindowStyle Hidden -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', "`"$(Join-Path $PSScriptRoot 'hold-awake.ps1')`"", '-Minutes', $holdMinutes)
            if (-not $already) { Write-LoopLog 'kick-poll' "作業中のセッションがある（$what）。スリープを止める（$holdMinutes 分。見回りのたびに延ばす）" }
        }
    }
}

# 1a2. 直近のスリープを記録する（kick.recordSleep。入った時刻が前と同じなら何もしない。usage を書き換える 1b より先に）
if ($kick.recordSleep -and -not $SkipSystemChecks) {
    $sr = try { Update-PcSleep $cfg -NoWrite:$DryRun } catch { [pscustomobject]@{ Result = "failed: $($_.Exception.Message)"; Record = $null } }
    if ($sr.Record -and $sr.Result -ne 'unchanged') {
        $line = Format-SleepRecord $sr.Record
        if ($DryRun) { Write-Output "INFO スリープ: $line（$($sr.Result)）" }
        else { Write-LoopLog 'sleep' "$line（PC の状況: $($sr.Result)）" }
    }
    elseif ($sr.Result -like 'failed*') { Write-LoopLog 'kick-poll' "スリープの記録に失敗: $($sr.Result)" }
}

# 1a3. 確認の復帰のタスク（AutoLoopKickCheck）を次の時刻に合わせ（kick.ps1 と同じ。登録済みの時刻と同じなら何もしない）、
#      PC を起こすタスクのうち次に動くもの（nextWake）と、古くなったスリープの予定・入った印（sleepState。起きているので消す）を PC の状況に反映する
$pause = try { Get-LoopPause $cfg } catch { $null }
if (-not $SkipSystemChecks) {
    $cw = try { Sync-CheckWakeTask -Kick $kick -KickScript (Join-Path $PSScriptRoot 'kick.ps1') -Pause $pause -NoWrite:$DryRun } catch { [pscustomobject]@{ At = $null; Blocked = $null; Result = "failed: $($_.Exception.Message)" } }
    if ($DryRun) { Write-Output "INFO 確認の復帰: $(if ($cw.At) { "次 $($cw.At.ToString('MM/dd HH:mm'))" } else { 'なし' })（$($cw.Result)）" }
    elseif ($cw.Result -in @('registered', 'removed') -or $cw.Result -like 'failed*') { Write-LoopLog 'kick-poll' "確認の復帰のタスク AutoLoopKickCheck: $($cw.Result)$(if ($cw.At) { "（次 $($cw.At.ToString('MM/dd HH:mm'))）" })" }
    $pw = try { Update-PcPower $cfg -Set @{ nextWake = (Get-NextWakeInfo) } -ClearStale -NoWrite:$DryRun } catch { "failed: $($_.Exception.Message)" }
    if ($DryRun) { Write-Output "INFO 次の復帰・スリープの印: $pw" }
    elseif ($pw -like 'written-local*' -or $pw -like 'failed*') { Write-LoopLog 'kick-poll' "次の復帰・スリープの印を PC の状況に反映: $pw" }
}

# 2. 先頭のコミットが変わったか
$last = ''
if (Test-Path -LiteralPath $stateFile) { try { $last = [string]([IO.File]::ReadAllText($stateFile, $utf8) | ConvertFrom-Json).head } catch { } }
$head = ''
$remote = Get-ControlRemote $cfg
if ($remote) {
    $branch = Get-ControlBranch $cfg
    $ls = Invoke-Git $repo @('ls-remote', $remote, "refs/heads/$branch")
    if ($ls.Code -eq 0 -and $ls.Text.Trim()) { $head = ($ls.Text.Trim() -split '\s+')[0] }
    elseif ($ls.Code -ne 0) { Write-LoopLog 'kick-poll' "指令リポジトリの先頭を見られなかった: $($ls.Text.Trim())" }
}
$changed = [bool]($head -and $head -ne $last)
# 3b の自動処理を前に行った時刻（アーカイブは日数、マージは GitHub・GitLab の側で決まるので、先頭が変わらなくても 10 分ごとに見る）
$autoAt = $null
if (Test-Path -LiteralPath $stateFile) { try { $autoAt = [datetimeoffset]::Parse([string]([IO.File]::ReadAllText($stateFile, $utf8) | ConvertFrom-Json).autoAt, [Globalization.CultureInfo]::InvariantCulture) } catch { } }
$autoDue = (-not $autoAt) -or (([datetimeoffset]::Now - $autoAt).TotalMinutes -ge 10)

# 3b2 の収集を前に行った時刻。autoAt とは別に持つ（autoAt は先頭が変わるたびに進むので、push が続く間は 10 分に届かない）
$prsFile = Join-Path (Get-LoopHome) 'state/open-prs.json'
$prsAt = $null
if (Test-Path -LiteralPath $prsFile) { try { $prsAt = [datetimeoffset]::Parse([string]([IO.File]::ReadAllText($prsFile, $utf8) | ConvertFrom-Json).at, [Globalization.CultureInfo]::InvariantCulture) } catch { } }
$prsDue = $kick.collectPrs -and ((-not $prsAt) -or (([datetimeoffset]::Now - $prsAt).TotalMinutes -ge 10))

# 1b. 利用率を PC の状況に反映する（先頭が変わっていなくても。変わったときだけ書く）
$ur = Update-PcUsage $cfg -NoWrite:$DryRun
if ($DryRun) { Write-Output "INFO 利用率: $ur" }
elseif ($ur -like 'written-local*' -or $ur -like 'failed*') { Write-LoopLog 'kick-poll' "利用率を PC の状況に反映: $ur" }

# 1c. 実行中のタスク（この PC で手を動かしているセッションの担当）を PC の状況の running に反映する（変わったときだけ書く。20261128-status-labels）
$rr = try { Update-PcRunning $cfg -Running @(Get-RunningTasks -BusyMinutes ([double]$kick.busyMinutes)) -NoWrite:$DryRun } catch { "failed: $($_.Exception.Message)" }
if ($DryRun) { Write-Output "INFO 実行中のタスク: $rr" }
elseif ($rr -like 'written-local*' -or $rr -like 'failed*') { Write-LoopLog 'kick-poll' "実行中のタスクを PC の状況に反映: $rr" }

# 1d. エージェントの一時停止（state/pause.json。20261218-claude-usage-pause）: 止めている間は auto-resume-global（上限からの自動再開・復帰）と
#     週の解除時刻の起動（AutoLoopKickWeekly）を止め、解除・期限切れで、この PC が止めたものだけを戻す。期限切れは先頭が変わらなくても来るので、毎回見る
$arHome = if ($env:AUTO_LOOP_AUTO_RESUME_HOME) { $env:AUTO_LOOP_AUTO_RESUME_HOME } else { Join-Path $HOME '.claude/auto-resume-global' }
$syncPause = {
    $script:pause = try { Get-LoopPause $cfg } catch { $null }
    $pa = Sync-PauseAutoResume -Pause $script:pause -ArHome $arHome -NoWrite:$DryRun
    $pw2 = Sync-PauseWeeklyTask -Pause $script:pause -NoWrite:$DryRun -SkipSystemChecks:$SkipSystemChecks
    if ($DryRun) { Write-Output "INFO 一時停止: $(if ($script:pause -and $script:pause.Active) { Format-LoopPause $script:pause } else { 'なし' })。auto-resume-global: $pa、週の起動: $pw2" }
    else {
        foreach ($x in @(@('auto-resume-global', $pa), @('週の起動 AutoLoopKickWeekly', $pw2))) {
            if ($x[1] -in @('disabled', 'enabled') -or $x[1] -like 'failed*') { Write-LoopLog 'kick-poll' "一時停止: $($x[0]) を $(switch ($x[1]) { 'disabled' { '止めた' } 'enabled' { '戻した' } default { $x[1] } })" }
        }
    }
}
& $syncPause

# 1e. 並列数を上げる期間（state/boost.json）: およそ 10 分ごとに kick.ps1 を呼び、空きがあれば 1 本ずつ増やす（数・上限・緊急などの判断は kick.ps1）
$boostFile = Join-Path (Get-LoopHome) 'state/boost-poll.json'
$testBoost = {
    $b = try { Get-LoopBoost $cfg } catch { $null }
    if (-not $b -or -not $b.Active -or ($pause -and $pause.Active)) { return $false }
    $at = $null
    if (Test-Path -LiteralPath $boostFile) { try { $at = [datetimeoffset]::Parse([string]([IO.File]::ReadAllText($boostFile, $utf8) | ConvertFrom-Json).at, [Globalization.CultureInfo]::InvariantCulture) } catch { } }
    return ((-not $at) -or (([datetimeoffset]::Now - $at).TotalMinutes -ge 10))
}
$boostDue = & $testBoost

if (-not $changed -and -not $autoDue -and -not $prsDue -and -not $boostDue -and -not (Test-Path -LiteralPath $reqFile)) {
    if ($DryRun) { Write-Output "SKIP 指令リポジトリの先頭は前と同じ（$(if ($head) { $head.Substring(0, 7) } else { '不明' })）で、即時実行の印も無い" }
    exit 0
}

# 3. 取り込む
if ($changed) {
    $u = Update-ControlRepo $cfg
    if (-not $u.Ok) { Write-LoopLog 'kick-poll' "取り込めなかった（$($u.Reason)）。手元の版で判断する" }
    elseif (-not $DryRun) {
        New-Item -ItemType Directory -Force (Split-Path -Parent $stateFile) | Out-Null
        [IO.File]::WriteAllText($stateFile, ([ordered]@{ head = $head; checkedAt = (Get-NowIso); autoAt = $(if ($autoAt) { $autoAt.ToString('yyyy-MM-ddTHH:mm:sszzz') } else { '' }) } | ConvertTo-Json), $utf8)
    }
}

# 3b. 自動処理（マージ済みの review を doing に・アーカイブ・依存の完了。20261205-loop-control-archive-dependence）
if ($changed -or $autoDue) {
    $auto = try { @(Invoke-TaskAutomation $cfg -ArchiveAfterDays ([double]$kick.archiveAfterDays) -NoWrite:$DryRun) } catch { @("failed: $($_.Exception.Message)") }
    if ($DryRun) { foreach ($a in $auto) { Write-Output "INFO 自動処理: $a" } }
    else {
        foreach ($a in $auto) { Write-LoopLog 'auto' $a }
        New-Item -ItemType Directory -Force (Split-Path -Parent $stateFile) | Out-Null
        $st = [ordered]@{ head = $last; checkedAt = ''; autoAt = (Get-NowIso) }
        if (Test-Path -LiteralPath $stateFile) { try { $o = [IO.File]::ReadAllText($stateFile, $utf8) | ConvertFrom-Json; $st.head = [string]$o.head; $st.checkedAt = [string]$o.checkedAt } catch { } }
        [IO.File]::WriteAllText($stateFile, ($st | ConvertTo-Json), $utf8)
    }
}

# 3b2. 開いている PR / MR を集める（ダッシュボードの「未マージの PR / MR」。20261223-loopkit-unmerged-pr-display）
if ($prsDue -and $SkipSystemChecks) { if ($DryRun) { Write-Output 'INFO 開いている PR / MR: 集める時刻（-SkipSystemChecks なので読まない）' } }
elseif ($prsDue) {
    if (-not $DryRun) { [IO.File]::WriteAllText($prsFile, ([ordered]@{ at = (Get-NowIso) } | ConvertTo-Json), $utf8) }
    $pl = try { Update-OpenPrs $cfg -NoWrite:$DryRun } catch { "failed: $($_.Exception.Message)" }
    if ($DryRun) { Write-Output "INFO 開いている PR / MR: $pl" }
    elseif ($pl -like 'written-local*' -or $pl -like 'failed*') { Write-LoopLog 'kick-poll' "開いている PR / MR の記録: $pl" }
}

# 3c. 取り込んだ版で、一時停止を見直す（ダッシュボードで止めた・解除した直後）
if ($changed) { & $syncPause; $boostDue = & $testBoost }

# 4. 自分宛ての印。無ければ、並列数を上げる期間の空きを見る（1e）
$byBoost = $false
if (-not (Test-Path -LiteralPath $reqFile) -and $boostDue) {
    $byBoost = $true
    if (-not $DryRun) { [IO.File]::WriteAllText($boostFile, ([ordered]@{ at = (Get-NowIso) } | ConvertTo-Json), $utf8) }
}
elseif (-not (Test-Path -LiteralPath $reqFile)) {
    if ($DryRun) { Write-Output 'SKIP 即時実行の印が無い（取り込み済み）' }
    exit 0
}
$kickArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $PSScriptRoot 'kick.ps1'))
if (-not $byBoost) { $kickArgs += @('-Trigger', 'now') }
if ($DryRun) { $kickArgs += '-DryRun' }
if ($SkipSystemChecks) { $kickArgs += '-SkipSystemChecks' }
$shell = (Get-Process -Id $PID).Path
$out = & $shell @kickArgs 2>&1 | ForEach-Object { "$_" }
$text = ($out -join "`n").Trim()
Write-LoopLog 'kick-poll' "$(if ($byBoost) { '並列数を上げている期間なので kick.ps1 を呼んだ' } else { '即時実行の印を見つけて kick.ps1 -Trigger now を呼んだ' }): $(($text -split "`n")[-1])"
Write-Output $text
exit 0
