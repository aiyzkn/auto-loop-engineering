#requires -Version 7.0
<#
.SYNOPSIS
  タスクの担当の主張（claim）・生存の印（heartbeat）・解放（release）・引き継ぎ（takeover）。
.DESCRIPTION
  指令リポジトリのタスクファイルのフロントマター（claimed_by など）を書き換え、push で確定する。
  先に push できたエージェントが担当になる。push が拒否されたら自分の変更を取り消して取り込み直し、判定し直す。
  同じ PC・同じエージェント ID でも、進行中の印（state/active）に書いたセッションが生きて手を動かしている間は、別のセッションからは通さない（終了コード 2）。
  印のセッションが終わっている・上限の解除待ち・入力待ちなら、印をいまのセッションに書き換えて続ける。セッションは Claude Code の環境変数（CLAUDE_CODE_SESSION_ID・CLAUDE_PID）で見分ける
  指令リポジトリの git の操作は、PC の中で排他にする（同じ clone を 2 つのセッションが同時に触らない）
  一時停止（フロントマターの paused）のタスクは、claim・takeover できない（終了コード 2）。heartbeat・release はできる（区切りの記録と解放のため）
  終了コード: 0 = 成功 / 1 = 実行できなかった（通信・競合・未コミットの変更）/ 2 = 担当できない（他のエージェント・同じ PC の別のセッションが担当中・一時停止中など）
.EXAMPLE
  pwsh -NoProfile -File claim.ps1 claim 20261115-ui-unify
  pwsh -NoProfile -File claim.ps1 heartbeat 20261115-ui-unify -Note 'A〜B を実装。次は C'
  pwsh -NoProfile -File claim.ps1 heartbeat 20261115-ui-unify -Status waiting -Note 'E-2 の判断待ち'
  pwsh -NoProfile -File claim.ps1 heartbeat 20261115-ui-unify -Status waiting -Wait command -Note 'gh auth login の実行を依頼'
  pwsh -NoProfile -File claim.ps1 heartbeat 20261115-ui-unify -Status review -Note 'MR 4 本を作成。マージ待ち'
  pwsh -NoProfile -File claim.ps1 release 20261115-ui-unify -Status done -Note 'MR 4 本をマージ'
#>
param(
    [Parameter(Mandatory, Position = 0)][ValidateSet('claim', 'heartbeat', 'release', 'takeover')][string]$Action,
    [Parameter(Mandatory, Position = 1)][string]$Task,
    [string]$Project = '',
    [ValidateSet('', 'ready', 'doing', 'waiting', 'review', 'blocked', 'done', 'dropped')][string]$Status = '',
    [string]$Note = '',
    # 利用者の番（waiting）の種類。先頭のキー wait に書く（ダッシュボードが分けて出す）: spec 仕様の確認 / approval 承認 / command コマンドの実行の依頼 / answer 質問への回答
    [ValidateSet('', 'spec', 'approval', 'command', 'answer')][string]$Wait = '',
    [string]$Cwd = (Get-Location).Path,
    [switch]$IgnoreAssignee,
    [switch]$NoArchive
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib/AutoLoop.psm1') -Force

function Stop-With([int]$Code, [string]$Message) {
    Write-LoopLog 'claim' "$Action $Task -> exit $Code : $Message"
    Write-Output $Message
    exit $Code
}

try { $cfg = Get-LoopConfig } catch { Write-Output "NG $($_.Exception.Message)"; exit 1 }
$me = [string]$cfg.agentId
$repo = [string]$cfg.controlRepoPath
try { $file = Find-TaskFile $cfg $Task $Project } catch { Stop-With 1 "NG $($_.Exception.Message)" }
$rel = Get-RelPath $repo $file.FullName
$taskProject = $file.Directory.Parent.Name
$activeDir = Join-Path (Get-LoopHome) 'state/active'
# 印の名前に案件を入れる（別の案件の同じ ID と取り合わない。20261121-task-id-collision）。古い版の名前は、中身の案件が合うときだけ読み、書くときに移す
$activeFile = Get-ActiveMarkPath $taskProject $Task
$legacyFile = Get-ActiveMarkPath $taskProject $Task -Legacy
$session = Get-CurrentSession
# 取り込みから push までを、同じ PC の別のセッションと重ねない（プロセスが終われば放される）
try { $lock = Enter-ControlLock $cfg } catch { Stop-With 1 "NG $($_.Exception.Message)" }

function Read-MarkFile([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    try { return (Read-LoopText $Path | ConvertFrom-Json) } catch { return $null }
}

# 古い名前の印のうち、このタスク（同じ案件）のものか
function Test-LegacyMarkMine {
    $m = Read-MarkFile $legacyFile
    return [bool]($m -and $m.PSObject.Properties['project'] -and [string]$m.project -eq $taskProject)
}

function Read-ActiveMark {
    $m = Read-MarkFile $activeFile
    if ($m) { return $m }
    if (Test-LegacyMarkMine) { return (Read-MarkFile $legacyFile) }
    return $null
}

function Remove-ActiveMark {
    if (Test-Path -LiteralPath $activeFile) { Remove-Item -LiteralPath $activeFile -Force }
    if (Test-LegacyMarkMine) { Remove-Item -LiteralPath $legacyFile -Force }
}

# 印のセッションが、いまのセッションと違い、まだ生きて手を動かしていれば止める（20261120-no-parallel-sessions）
function Assert-SessionOwner {
    if (-not $session) { return }
    $mark = Read-ActiveMark
    if (-not $mark -or -not $mark.PSObject.Properties['sessionId'] -or -not $mark.sessionId -or [string]$mark.sessionId -eq $session.SessionId) { return }
    $keepTask = Test-FrontMatterFlag ([string](Get-FrontMatter (Read-LoopText $file.FullName))['keep_session'])
    $kickCfg = Get-KickConfig $cfg
    $live = Test-SessionLive $mark -KeepSession:$keepTask -BusyMinutes $(if ([double]$kickCfg.busyMinutes -gt 0) { [double]$kickCfg.busyMinutes } else { 15 }) -KeepIdleMinutes ([double]$kickCfg.keepIdleMinutes) -LongToolMinutes ([double]$kickCfg.longToolMinutes)
    $sid8 = ([string]$mark.sessionId).Substring(0, [math]::Min(8, ([string]$mark.sessionId).Length))
    if ($live.Live) {
        $until = if ($keepTask) { "keep_session のタスクなので、そのセッションのプロセスが終わる$(if ([double]$kickCfg.keepIdleMinutes -gt 0) { "・手を止めて $($kickCfg.keepIdleMinutes) 分たつ" })まで待つ" } else { 'そのセッションが終わる・入力待ちになる・手が止まったまま一定の時間がたつまで待つ' }
        Stop-With 2 "NG $Task は同じ PC の別のセッション（$sid8、pid $($mark.pid)、状態 $($live.Reason)）が担当中。このセッションでは進めない（$until）"
    }
    Write-LoopLog 'claim' "$Action ${Task}: 印のセッション $sid8 は手放している（$($live.Reason)）。いまのセッションに書き換える"
}

# 進行中の印を書く（いまのセッションの情報つき）。既にあれば cwd・担当の時刻は保つ
function Write-ActiveMark([string]$ClaimedAt, [switch]$KeepCwd) {
    $old = Read-ActiveMark
    $cwd = if ($KeepCwd -and $old -and $old.PSObject.Properties['cwd'] -and $old.cwd) { [string]$old.cwd } else { $Cwd }
    $at = if (-not $ClaimedAt -and $old -and $old.PSObject.Properties['claimedAt']) { [string]$old.claimedAt } else { $ClaimedAt }
    $active = [ordered]@{ task = $Task; project = $taskProject; file = $rel; agentId = $me; cwd = $cwd; claimedAt = $at }
    if ($session) { $active.sessionId = $session.SessionId; $active.pid = $session.Pid; $active.processStart = $session.ProcessStart }
    New-Item -ItemType Directory -Force $activeDir | Out-Null
    Write-LoopText $activeFile ($active | ConvertTo-Json)
    # 古い名前の印（同じ案件のもの）は、新しい名前に移したので消す
    if (Test-LegacyMarkMine) { Remove-Item -LiteralPath $legacyFile -Force }
}

function Test-Assignee([string]$Assignee) {
    if ($IgnoreAssignee -or -not $Assignee -or $Assignee -eq 'any') { return $true }
    # エージェント ID そのもの、または ID の一部（道具の名前 claude / copilot、PC の名前）
    return ($me -eq $Assignee) -or (($me -split '-') -contains $Assignee)
}

if ($Action -in @('claim', 'takeover')) {
    if ($rel -like '*/archive/*' -or $rel -like '*/archived/*') { Stop-With 2 "NG $Task は保管済み（$(if ($rel -like '*/archived/*') { 'archived' } else { 'archive' })）" }
    $last = ''
    for ($try = 1; $try -le 3; $try++) {
        if ((Invoke-Git $repo @('status', '--porcelain', '--', $rel)).Text.Trim()) {
            Stop-With 1 "NG $rel に未コミットの変更がある。先に sync.ps1 で送ってから claim する"
        }
        $u = Update-ControlRepo $cfg
        if (-not $u.Ok) { Stop-With 1 "NG 指令リポジトリを取り込めない（$($u.Reason)）: $($u.Detail)" }
        if (-not (Test-Path -LiteralPath $file.FullName)) { Stop-With 2 "NG $Task は取り込み後に無くなった（移動・保管された）" }

        $text = Read-LoopText $file.FullName
        $fm = Get-FrontMatter $text
        $st = [string]$fm['status']; $owner = [string]$fm['claimed_by']
        if ($st -in @('done', 'dropped', 'archived')) { Stop-With 2 "NG $Task は $st" }
        if ($st -eq 'draft') { Stop-With 2 "NG $Task は draft（人が書きかけ）。status を ready にしてもらう" }
        if (Test-FrontMatterFlag ([string]$fm['paused'])) { Stop-With 2 "NG $Task は一時停止中（paused: $($fm['paused'])）。利用者が paused を外すまで着手・再開しない" }
        if (-not (Test-Assignee ([string]$fm['assignee']))) { Stop-With 2 "NG $Task の assignee は $($fm['assignee'])（自分は $me）" }
        if ($owner -and $owner -ne $me -and $Action -ne 'takeover') {
            $age = Get-AgeHours ([string]$fm['heartbeat_at'])
            $stale = if ($null -ne $age -and $age -gt $cfg.leaseHours) { "（最後の印から $age 時間。lease $($cfg.leaseHours) 時間を超過。引き継ぐには利用者の指示を得て takeover）" } else { "（最後の印から $age 時間）" }
            Stop-With 2 "NG $Task は $owner が担当中 $stale"
        }
        if ($owner -eq $me -and $Action -eq 'claim') { Assert-SessionOwner }
        # 依存（depends）の「開始」の条件を満たしていなければ着手しない（自分が担当を続けるときは見ない。20261205-loop-control-archive-dependence）
        if ($fm['depends'] -and $owner -ne $me) {
            $self = @(Get-LoopTasks $cfg -IncludeArchive | Where-Object { $_.id -eq $Task }) | Select-Object -First 1
            if ($self) {
                $ds = Get-DependencyState $self @(Get-LoopTasks $cfg -IncludeArchive)
                if ($ds.StartBlocked) { Stop-With 2 "NG $Task は $($ds.Notes -join ' / ')" }
            }
        }

        $now = Get-NowIso
        $msg = if ($owner -and $owner -ne $me) { "takeover（$owner から引き継ぎ）" } elseif ($owner -eq $me) { 'claim（継続）' } else { 'claim' }
        if ($Note) { $msg = "${msg}: $Note" }
        if ($owner -ne $me) { $text = Set-FrontMatterValue $text 'claimed_at' $now }
        $text = Set-FrontMatterValue $text 'claimed_by' $me
        $text = Set-FrontMatterValue $text 'heartbeat_at' $now
        $text = Set-FrontMatterValue $text 'status' 'doing'
        if ([string](Get-FrontMatter $text)['wait']) { $text = Set-FrontMatterValue $text 'wait' '' }   # 待ちの種類は waiting の間だけ
        $text = Set-FrontMatterValue $text 'updated' $now
        $text = Add-TaskLogLine $text $me $msg
        Write-LoopText $file.FullName $text

        Invoke-Git $repo @('add', '--', $rel) | Out-Null
        $c = Invoke-Git $repo @('commit', '-m', "[$me] $Action $Task", '--', $rel)
        if ($c.Code -ne 0) { Stop-With 1 "NG コミットできない: $($c.Text)" }

        $remote = Get-ControlRemote $cfg
        $pushed = $true
        if ($remote) {
            $p = Invoke-Git $repo @('push', $remote, "HEAD:$(Get-ControlBranch $cfg)")
            if ($p.Code -ne 0) {
                # 先を越された（または通信の失敗）。自分の主張だけを取り消して、取り込みから判定し直す
                $last = $p.Text; $pushed = $false
                Invoke-Git $repo @('reset', '--soft', 'HEAD~1') | Out-Null
                Invoke-Git $repo @('restore', '--staged', '--worktree', '--', $rel) | Out-Null
                Write-LoopLog 'claim' "$Action ${Task}: push が拒否されたのでやり直す ($try/3)"
            }
        }
        if ($pushed) {
            Write-ActiveMark $now
            if ($session -and (Test-FrontMatterFlag ([string](Get-FrontMatter $text)['keep_session']))) { $null = Set-SessionHold $session $taskProject $Task }
            $where = if ($remote) { 'push 済み' } else { 'リモート無し（ローカルだけ）' }
            Stop-With 0 "OK $Task を $me が担当（$where）: $($file.FullName)"
        }
    }
    Stop-With 1 "NG 3 回試したが push できない: $last"
}

# heartbeat / release: 同じ PC の別のセッションが担当していないか。自分の主張が生きていることを、リモートの版でも確かめる
Assert-SessionOwner
$remote = Get-ControlRemote $cfg
if ($remote) {
    $branch = Get-ControlBranch $cfg
    $f = Invoke-Git $repo @('fetch', $remote, $branch)
    if ($f.Code -ne 0) { Stop-With 1 "NG 指令リポジトリを取得できない: $($f.Text)" }
    $show = Invoke-Git $repo @('show', "$remote/${branch}:$rel")
    if ($show.Code -eq 0) {
        $rfm = Get-FrontMatter $show.Text
        if ([string]$rfm['claimed_by'] -ne $me) {
            # この PC の「進行中の印」も外す（再開のときに、失った担当を続けないように）
            Remove-ActiveMark
            Stop-With 2 "NG $Task の担当はリモートでは「$($rfm['claimed_by'])」（自分は $me）。主張が失われている。作業を止めて利用者に報告する"
        }
    }
}
$text = Read-LoopText $file.FullName
$fm = Get-FrontMatter $text
if ([string]$fm['claimed_by'] -ne $me) { Stop-With 2 "NG $Task の担当は「$($fm['claimed_by'])」（自分は $me）" }
$now = Get-NowIso

if ($Action -eq 'heartbeat') {
    if ($Status -and $Status -notin @('doing', 'waiting', 'review', 'blocked')) { Stop-With 1 'NG heartbeat の -Status は doing / waiting / review / blocked' }
    if ($Wait -and $Status -ne 'waiting') { Stop-With 1 'NG -Wait は -Status waiting と一緒に使う' }
    $text = Set-FrontMatterValue $text 'heartbeat_at' $now
    $text = Set-FrontMatterValue $text 'updated' $now
    if ($Status) { $text = Set-FrontMatterValue $text 'status' $Status }
    # 待ちの種類: waiting にするときは -Wait の値に書き直す（無ければ空 = 種類を決めない）。ほかの状態にするときは前の値を消す。どちらも、要らなければキーを足さない
    $hadWait = [bool][string](Get-FrontMatter $text)['wait']
    if ($Status -eq 'waiting' -and ($Wait -or $hadWait)) { $text = Set-FrontMatterValue $text 'wait' $Wait }
    elseif ($Status -and $Status -ne 'waiting' -and $hadWait) { $text = Set-FrontMatterValue $text 'wait' '' }
    $what = if ($Status) { "（$Status$(if ($Wait) { "・$Wait" })）" } else { '' }
    if ($Note -or $Status) { $text = Add-TaskLogLine $text $me ("checkpoint" + $what + $(if ($Note) { ": $Note" })) }
    Write-LoopText $file.FullName $text
    if ($session) {
        Write-ActiveMark '' -KeepCwd
        if (Test-FrontMatterFlag ([string](Get-FrontMatter $text)['keep_session'])) { $null = Set-SessionHold $session $taskProject $Task } else { Remove-SessionHold $session.SessionId }
    }
    $s = Sync-ControlRepo $cfg "[$me] checkpoint $Task$(if ($Note) { ": $Note" })"
    if (-not $s.Ok) { Stop-With 1 "NG 状態は手元に書いたが送れていない（$($s.Reason)）: $($s.Detail)" }
    Stop-With 0 "OK $Task の状態を記録（$($s.Reason)）"
}

if ($Action -eq 'release') {
    $to = if ($Status) { $Status } else { 'ready' }
    if ($to -notin @('ready', 'done', 'dropped')) { Stop-With 1 'NG release の -Status は ready / done / dropped（判断待ちは heartbeat -Status waiting、マージ待ちは heartbeat -Status review で担当を保つ）' }
    $text = Set-FrontMatterValue $text 'claimed_by' ''
    $text = Set-FrontMatterValue $text 'claimed_at' ''
    $text = Set-FrontMatterValue $text 'heartbeat_at' ''
    $text = Set-FrontMatterValue $text 'status' $to
    if ([string](Get-FrontMatter $text)['wait']) { $text = Set-FrontMatterValue $text 'wait' '' }
    $text = Set-FrontMatterValue $text 'updated' $now
    $text = Add-TaskLogLine $text $me ("release（$to）" + $(if ($Note) { ": $Note" }))
    Write-LoopText $file.FullName $text
    if ($to -in @('done', 'dropped') -and -not $NoArchive) {
        $archive = Join-Path $file.Directory.Parent.FullName 'archive'
        New-Item -ItemType Directory -Force $archive | Out-Null
        $dest = Get-RelPath $repo (Join-Path $archive $file.Name)
        $mv = Invoke-Git $repo @('mv', '--', $rel, $dest)
        if ($mv.Code -ne 0) { Write-LoopLog 'claim' "保管へ移せない: $($mv.Text)" }
    }
    $s = Sync-ControlRepo $cfg "[$me] release $Task ($to)$(if ($Note) { ": $Note" })"
    Remove-ActiveMark
    if ($session) { Remove-SessionHold $session.SessionId }
    if (-not $s.Ok) { Stop-With 1 "NG 解放を手元に書いたが送れていない（$($s.Reason)）: $($s.Detail)" }
    Stop-With 0 "OK $Task を解放（$to、$($s.Reason)）"
}
