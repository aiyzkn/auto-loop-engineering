<#
.SYNOPSIS
  利用上限で止まったセッションの記録を確かめ、解除時刻にスリープから起こすタスクを用意してから、
  確認 (既定 120 秒) のうえ Windows をスリープする。sleep-on-limit.ps1 (StopFailure フック) が起動する。
.DESCRIPTION
  1. セッション記録の最後の会話が利用上限の記録 (Test-LimitRecord。auto-resume.ps1 と同じ判定) になるのを待つ (一時的な 429 ならスリープしない)
  2. 解除まで sleepMinMinutes (既定 15 分) 未満ならスリープしない
  3. auto-resume.ps1 を実行して、解除時刻 + 余裕 に復帰するタスク ClaudeAutoResumeGlobal-Wake を登録する
  4. 確認の画面を出す。「今すぐスリープ」か、応答が無いまま時間が過ぎたらスリープする。「キャンセル」で何もしない
     (復帰タスクが無い・スリープ解除タイマーが無効・バッテリ駆動中・gh / glab の認証が切れているなら、画面にその旨を出す)
     解除まで sleepMaxHours (既定 12 時間) より長ければ、時間が過ぎてもスリープしない (「今すぐスリープ」ならスリープする)。
     ただし週の上限 (seven_day で始まる種類) で、復帰タスクがあるときは sleepMaxHoursWeekly (既定 192 時間) を使う
  同時に 1 つだけ (複数のセッションが同時に上限に当たっても、確認は 1 つ)。
.PARAMETER TranscriptPath
  セッション記録 (~/.claude/projects/<プロジェクト>/<セッション ID>.jsonl)
.PARAMETER Seconds
  確認の秒数。0 なら config.json の sleepPromptSeconds (既定 120)
.PARAMETER DryRun
  タスクの登録もスリープもせず、判断をログに書くだけ
.PARAMETER SimulateClick
  試験用: 確認の画面を出してすぐに、そのボタン (sleep / cancel) を押す
.PARAMETER WrapUpOnly
  Stop フック (sleep-on-limit.ps1) から: 猶予の知らせのあと止まったとき (Get-WrapUpStop) だけ確認を出す。
  そうでなければ、ログも書かずに終わる (ターンが終わるたびに呼ばれるため)
.PARAMETER CheckAuthOnly
  gh / glab の認証だけを確かめて表示し、終わる (確認の画面は出さない。-TranscriptPath は要らない)
#>
param(
    [string]$TranscriptPath,
    [int]$Seconds = 0,
    [int]$WaitRecordSeconds = 20,
    [switch]$DryRun,
    [ValidateSet('', 'sleep', 'cancel')][string]$SimulateClick = '',
    [switch]$WrapUpOnly,
    [switch]$CheckAuthOnly
)
$ErrorActionPreference = 'Stop'
$Root = $PSScriptRoot
$LogDir = Join-Path $Root 'logs'
if (-not (Test-Path $LogDir)) { New-Item -ItemType Directory -Path $LogDir | Out-Null }
$LogFile = Join-Path $LogDir 'auto-resume.log'
function Write-Log([string]$Message) {
    $line = '{0} [sleep] {1}{2}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Message, $(if ($DryRun) { ' (DryRun)' } else { '' })
    [IO.File]::AppendAllText($LogFile, $line + "`r`n", (New-Object Text.UTF8Encoding $false))
    if ($DryRun) { Write-Host $line }
}

# スリープの予定・入る時刻を、auto-loop の PC の状況 (指令リポジトリの state/pcs/<ID>.json の sleepState) に書く (ダッシュボードの「スリープ中」)。
# auto-loop の pc-sleep-note.ps1 (config.json の sleepNoteScript、無ければ ~/.claude/skills/auto-loop/scripts/pc-sleep-note.ps1) があるときだけ。
# -WaitSeconds が 0 なら待たない。待つときも、その秒数で打ち切ってスリープを妨げない (push が遅いとき)
function Invoke-SleepNote([string]$State, [string]$PlannedAt = '', [string]$Reason = '', [int]$WaitSeconds = 0) {
    if ($DryRun) { return }
    try {
        $noteScript = if ($cfg -and $cfg.PSObject.Properties['sleepNoteScript'] -and $cfg.sleepNoteScript) { [string]$cfg.sleepNoteScript } else { Join-Path $env:USERPROFILE '.claude\skills\auto-loop\scripts\pc-sleep-note.ps1' }
        if (-not (Test-Path -LiteralPath $noteScript)) { return }
        $pwsh = (Get-Command pwsh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1).Source
        if (-not $pwsh) { return }   # pc-sleep-note.ps1 は PowerShell 7 が要る
        $q = { param($s) '"' + ($s -replace '"', '\"') + '"' }
        $argText = "-NoProfile -ExecutionPolicy Bypass -File $(& $q $noteScript) -State $State -Via sleep-prompt"
        if ($PlannedAt) { $argText += " -PlannedAt $(& $q $PlannedAt)" }
        if ($Reason) { $argText += " -Reason $(& $q $Reason)" }
        $p = Start-Process -FilePath $pwsh -ArgumentList $argText -WindowStyle Hidden -PassThru
        if ($WaitSeconds -gt 0 -and -not $p.WaitForExit($WaitSeconds * 1000)) { Write-Log "スリープの印 ($State) の書き込みが $WaitSeconds 秒で終わらない。待たずに進む" }
    } catch { Write-Log "スリープの印 ($State) を書けなかった: $($_.Exception.Message)" }
}

# 無人で再開したセッションが使いそうなコマンドラインのログインを確かめ、切れているものの注意の文を返す。
# gh / glab が PATH にあるときだけ。それぞれ 10 秒で打ち切る (打ち切りは注意にしない)。判定は終了コードだけで、出力は読み捨てる (トークンを表示しない)
function Get-AuthWarnings {
    $checks = @(
        @{ Name = 'gh'; Arguments = 'auth status'; Text = 'GitHub (gh) の認証が切れています。再開後の push / PR が止まります (gh auth login)' },
        @{ Name = 'glab'; Arguments = 'auth status'; Text = 'GitLab (glab) の認証が切れています。再開後の push / MR が止まります (glab auth login --hostname gitlab.com --web)' }
    )
    $result = @()
    foreach ($c in $checks) {
        $cmd = Get-Command $c.Name -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $cmd) { continue }
        $psi = New-Object Diagnostics.ProcessStartInfo
        $psi.FileName = $cmd.Source
        $psi.Arguments = $c.Arguments
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardInput = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        try { $p = [Diagnostics.Process]::Start($psi) } catch { continue }
        try {
            $p.StandardInput.Close()
            $null = $p.StandardOutput.ReadToEndAsync()   # 詰まらないように読み捨てる
            $null = $p.StandardError.ReadToEndAsync()
            if (-not $p.WaitForExit(10000)) {
                # 時間切れ: 注意にしない。子プロセスごと止める (Kill(true) の無い .NET Framework (PowerShell 5.1) では本体だけ)
                try { $p.Kill($true) } catch { try { $p.Kill() } catch { } }
                continue
            }
            $p.WaitForExit()
            if ($p.ExitCode -ne 0) { $result += $c.Text }
        } finally { $p.Dispose() }
    }
    return $result
}

if ($CheckAuthOnly) {
    $auth = @(Get-AuthWarnings)
    if ($auth.Count -gt 0) { $auth | ForEach-Object { Write-Output "※ $_" } } else { Write-Output '認証は有効です' }
    exit 0
}
if (-not $TranscriptPath) { throw '-TranscriptPath を指定してください' }

$mutex = New-Object Threading.Mutex($false, 'Local\ClaudeAutoResumeGlobal-Sleep')
if (-not $mutex.WaitOne(0)) { exit 0 }   # 別のセッションの確認がもう出ている
try {
    $cfg = Get-Content (Join-Path $Root 'config.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($Seconds -le 0) { $Seconds = if ($cfg.PSObject.Properties['sleepPromptSeconds']) { [int]$cfg.sleepPromptSeconds } else { 120 } }
    $minMinutes = if ($cfg.PSObject.Properties['sleepMinMinutes']) { [double]$cfg.sleepMinMinutes } else { 15 }
    $maxHours = if ($cfg.PSObject.Properties['sleepMaxHours']) { [double]$cfg.sleepMaxHours } else { 12 }
    # 週の上限は解除まで数日あるのが普通。復帰タスクが解除時刻 (絶対時刻) に起こすので、こちらの上限で判断する
    $maxHoursWeekly = if ($cfg.PSObject.Properties['sleepMaxHoursWeekly']) { [double]$cfg.sleepMaxHoursWeekly } else { 192 }

    # 1. 利用上限の記録 (最後の会話の記録。auto-resume.ps1 と同じ判定)
    # 利用者の入力ではない user の記録か (サブエージェントの通知 <task-notification>、isMeta の記録など)。
    # サブエージェントを動かしている間に上限に当たると、上限の記録の「あと」にこれらが付く。auto-resume.ps1 の Test-SyntheticUser と同じ判定
    $isSynthetic = {
        param($r)
        if ($r.type -ne 'user') { return $false }
        if ($r.PSObject.Properties['isMeta'] -and $r.isMeta) { return $true }
        if ($r.PSObject.Properties['origin'] -and $r.origin -and $r.origin.PSObject.Properties['kind']) { return ($r.origin.kind -ne 'human') }
        if ($r.PSObject.Properties['promptSource'] -and $r.promptSource -eq 'system') { return $true }
        $content = if ($r.message) { $r.message.content } else { $null }
        return ($content -is [string] -and $content -match '^\s*<(task-notification|system-reminder)>')
    }

    # 利用上限の記録か (auto-resume.ps1 と sleep-prompt.ps1 で同じ判定)。
    # - apiError が usage_limit_reached (5 時間・週の上限) か model_requires_usage_credits (モデルごとの上限。2026-11-14 に実物で確認)
    # - または error が rate_limit で、解除時刻 (resetsAt) が apiErrorParams.rate_limit_info か quotaLimits にある
    #   (解除時刻の無い rate_limit は、一時的な 429 とみなす)
    function Test-LimitRecord($Record) {
        if (-not $Record -or $Record.type -ne 'assistant') { return $false }
        if ($Record.PSObject.Properties['apiError'] -and $Record.apiError -in @('usage_limit_reached', 'model_requires_usage_credits')) { return $true }
        if (-not ($Record.PSObject.Properties['error'] -and $Record.error -eq 'rate_limit')) { return $false }
        $infos = @()
        if ($Record.PSObject.Properties['apiErrorParams'] -and $Record.apiErrorParams -and $Record.apiErrorParams.PSObject.Properties['rate_limit_info']) { $infos += $Record.apiErrorParams.rate_limit_info }
        if ($Record.PSObject.Properties['quotaLimits'] -and $Record.quotaLimits) { $infos += $Record.quotaLimits }
        foreach ($info in $infos) { if ($info -and $info.PSObject.Properties['resetsAt'] -and $info.resetsAt) { return $true } }
        return $false
    }

    # セッション記録の末尾 MaxBytes バイトを読み、行に分けて返す (auto-resume.ps1 と sleep-prompt.ps1 で同じもの)。
    # Get-Content -Tail は、末尾に巨大な行 (30 万文字を超えるもの) があると 30 秒以上かかる (2026-11-14 に実測) ため、バイト単位で直接読む。
    # 読み始めがファイルの途中なら、最初の行は切れているので捨てる。FromStart: ファイルの先頭から読んだ (これ以上さかのぼれない)
    function Read-SessionTail([string]$Path, [long]$MaxBytes = 4MB) {
        $fs = [IO.FileStream]::new($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
        try {
            $start = [math]::Max([long]0, $fs.Length - $MaxBytes)
            [void]$fs.Seek($start, [IO.SeekOrigin]::Begin)
            $buf = [byte[]]::new([int]($fs.Length - $start))
            $n = 0
            while ($n -lt $buf.Length) {
                $k = $fs.Read($buf, $n, $buf.Length - $n)
                if ($k -le 0) { break }
                $n += $k
            }
        } finally { $fs.Dispose() }
        $text = [Text.Encoding]::UTF8.GetString($buf, 0, $n)
        [string[]]$lines = $text.Split([char]"`n")
        for ($i = 0; $i -lt $lines.Length; $i++) { if ($lines[$i].EndsWith("`r")) { $lines[$i] = $lines[$i].Substring(0, $lines[$i].Length - 1) } }
        if ($start -gt 0) { if ($lines.Length -gt 1) { $lines = $lines[1..($lines.Length - 1)] } else { $lines = @() } }
        return [pscustomobject]@{ Lines = $lines; Text = $text; FromStart = ($start -eq 0) }
    }

    # 上限の手前で Claude が自分で止めたか (猶予の知らせ。auto-resume.ps1 と sleep-prompt.ps1 で同じ判定)。
    # Claude Code は上限に近づくと、usageLimitNote が wrap_up の meta 記録 ([Usage limit reached; a short grace allowance remains …]) を差し込み、
    # Claude はそれを読んでターンを終える (end_turn)。このとき上限のエラー (usage_limit_reached) も StopFailure も出ないので、
    # Test-LimitRecord では見つからず、スリープも復帰タスクも動かない (2026-12-10 に実物で確認。Claude Code 2.1.317)。
    # 最後の会話が end_turn の応答で、その後に利用者の入力が無く、それより前 (最後の利用者の入力より後) に wrap_up の記録があれば、
    # 上限で止まったとみなし、上限の記録の形 (apiError・apiErrorParams.rate_limit_info) に直して返す (wrapUp = $true)。
    # 解除時刻は記録に無いので、使用率の控え (Get-UsageReset) から取る。取れなければ解除時刻を付けない (呼び出し側が fallbackWaitMinutes で試す。
    # まだ上限なら、再開したセッションが本物の上限の記録を書き、次からはその解除時刻を使う)
    function ConvertTo-WrapUpOffset($Value) {
        if ($null -eq $Value -or $Value -eq '') { return $null }
        # PowerShell 7 の ConvertFrom-Json は ISO の時刻を [datetime] に変える。5.1 は文字列のまま
        if ($Value -is [datetime]) { return [DateTimeOffset]$Value }
        try { return [DateTimeOffset]::Parse([string]$Value, [Globalization.CultureInfo]::InvariantCulture) } catch { return $null }
    }

    # 使用率の控え (config.json の usageSnapshotPath。既定は auto-loop の statusline-usage.ps1 が書く ~/.claude/auto-loop/state/usage.json) から、
    # 止まった時刻に上限に近かった窓 (使用率が wrapUpUsagePercent 以上。既定 90) の解除時刻を返す。両方なら遅いほう。
    # 控えが無い・止まった時刻より 30 分以上古い・どの窓も近くない なら $null
    function Get-UsageReset($Config, [DateTimeOffset]$StopAt) {
        $path = if ($Config -and $Config.PSObject.Properties['usageSnapshotPath'] -and $Config.usageSnapshotPath) { [Environment]::ExpandEnvironmentVariables([string]$Config.usageSnapshotPath) }
        else { Join-Path $env:USERPROFILE '.claude\auto-loop\state\usage.json' }
        $min = if ($Config -and $Config.PSObject.Properties['wrapUpUsagePercent'] -and $Config.wrapUpUsagePercent) { [double]$Config.wrapUpUsagePercent } else { 90 }
        if (-not (Test-Path -LiteralPath $path)) { return $null }
        try { $u = [IO.File]::ReadAllText($path, [Text.Encoding]::UTF8) | ConvertFrom-Json } catch { return $null }
        $cap = if ($u.PSObject.Properties['capturedAt']) { ConvertTo-WrapUpOffset $u.capturedAt } else { $null }
        if (-not $cap -or $cap -lt $StopAt.AddMinutes(-30)) { return $null }
        $best = $null
        foreach ($w in @(@{ Name = 'fiveHour'; Type = 'five_hour' }, @{ Name = 'sevenDay'; Type = 'seven_day' })) {
            if (-not $u.PSObject.Properties[$w.Name]) { continue }
            $x = $u.($w.Name)
            if (-not $x -or -not $x.PSObject.Properties['usedPercentage'] -or [double]$x.usedPercentage -lt $min) { continue }
            $at = if ($x.PSObject.Properties['resetsAt']) { ConvertTo-WrapUpOffset $x.resetsAt } else { $null }
            if (-not $at -or $at -le $StopAt) { continue }
            if (-not $best -or $at -gt $best.At) { $best = @{ At = $at; Type = $w.Type } }
        }
        if (-not $best) { return $null }
        return @{ resetsAt = $best.At.ToUnixTimeSeconds(); type = $best.Type }
    }

    function Get-WrapUpStop([string]$Path, $Config) {
        if (-not (Test-Path -LiteralPath $Path)) { return $null }
        $lines = (Read-SessionTail $Path 4MB).Lines
        $lastAsst = $null
        for ($i = $lines.Count - 1; $i -ge 0; $i--) {
            $line = $lines[$i]
            if (-not $line.StartsWith('{"parentUuid"')) { continue }   # 会話の記録だけ
            try { $r = $line | ConvertFrom-Json } catch { continue }
            if ($r.type -ne 'user' -and $r.type -ne 'assistant') { continue }
            if ($r.PSObject.Properties['isSidechain'] -and $r.isSidechain) { continue }
            if ($r.type -eq 'assistant') {
                if (-not $lastAsst) {
                    $stop = if ($r.message -and $r.message.PSObject.Properties['stop_reason']) { $r.message.stop_reason } else { $null }
                    if ($stop -ne 'end_turn') { return $null }   # ターンの途中・上限のエラーなど: 対象外 (上限のエラーは Test-LimitRecord が見る)
                    $lastAsst = $r
                }
                continue
            }
            if ($r.PSObject.Properties['usageLimitNote'] -and $r.usageLimitNote -eq 'wrap_up') {
                if (-not $lastAsst) { return $null }   # 知らせのあと、まだ応答を終えていない
                $stopAt = ConvertTo-WrapUpOffset $lastAsst.timestamp
                if (-not $stopAt) { return $null }
                # 古い止まり方 (導入より前・利用者が放っておいたもの) は対象にしない。既定 12 時間 (5 時間の窓は必ずこの間に解除される)
                $maxAge = if ($Config -and $Config.PSObject.Properties['wrapUpMaxAgeHours'] -and $Config.wrapUpMaxAgeHours) { [double]$Config.wrapUpMaxAgeHours } else { 12 }
                if ($stopAt -lt [DateTimeOffset]::Now.AddHours(-$maxAge)) { return $null }
                $reset = Get-UsageReset $Config $stopAt
                $info = [ordered]@{ rateLimitType = 'wrap_up' }
                if ($reset) { $info = [ordered]@{ resetsAt = $reset.resetsAt; rateLimitType = ('{0} (wrap_up)' -f $reset.type) } }
                $rec = [ordered]@{
                    type = 'assistant'; sessionId = $r.sessionId; uuid = $r.uuid; timestamp = $lastAsst.timestamp
                    apiError = 'usage_limit_reached'; wrapUp = $true
                    apiErrorParams = [pscustomobject]@{ rate_limit_info = [pscustomobject]$info }
                }
                if ($r.PSObject.Properties['entrypoint']) { $rec.entrypoint = $r.entrypoint }
                if ($lastAsst.PSObject.Properties['slug']) { $rec.slug = $lastAsst.slug }
                return [pscustomobject]$rec
            }
            # ツールの結果は利用者の入力ではない (知らせのあとに作業を少し続けたとき)
            $content = if ($r.message) { $r.message.content } else { $null }
            $toolResult = $false
            if ($content -is [array]) { foreach ($c in $content) { if ($c -and $c.PSObject.Properties['type'] -and $c.type -eq 'tool_result') { $toolResult = $true } } }
            if ($toolResult) { continue }
            # Claude Code が差し込む記録 (isMeta・通知など。Test-SyntheticUser と同じ判定) も飛ばす
            if ($r.PSObject.Properties['isMeta'] -and $r.isMeta) { continue }
            if ($r.PSObject.Properties['origin'] -and $r.origin -and $r.origin.PSObject.Properties['kind'] -and $r.origin.kind -ne 'human') { continue }
            if ($r.PSObject.Properties['promptSource'] -and $r.promptSource -eq 'system') { continue }
            if ($content -is [string] -and $content -match '^\s*<(task-notification|system-reminder)>') { continue }
            return $null   # 利用者の入力がある (知らせが無い、または知らせのあとに利用者が続けた)
        }
        return $null
    }

    $getLimit = {
        if (-not (Test-Path -LiteralPath $TranscriptPath)) { return $null }
        # まず末尾 4 MB。その中に会話の記録が無く、記録がもっと大きければ 32 MB で読み直す (auto-resume.ps1 の Get-LastTurn と同じ)
        foreach ($max in 4MB, 32MB) {
            $tail = Read-SessionTail $TranscriptPath $max
            $lines = $tail.Lines
            for ($i = $lines.Count - 1; $i -ge 0; $i--) {
                if (-not $lines[$i].StartsWith('{"parentUuid"')) { continue }
                try { $r = $lines[$i] | ConvertFrom-Json } catch { continue }
                if (($r.type -ne 'user' -and $r.type -ne 'assistant') -or $r.isSidechain) { continue }
                if (& $isSynthetic $r) { continue }
                if (Test-LimitRecord $r) { return $r }
                # 上限の手前で Claude が自分で止めた (猶予の知らせ)。auto-resume.ps1 の巡回が見つけて、この確認を出す
                if ($r.type -eq 'assistant') { return (Get-WrapUpStop $TranscriptPath $cfg) }
                return $null
            }
            if ($tail.FromStart) { break }
        }
        return $null
    }
    $deadline = (Get-Date).AddSeconds($WaitRecordSeconds)
    $rec = & $getLimit
    while (-not $rec -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 500; $rec = & $getLimit }
    if (-not $rec) { if (-not $WrapUpOnly) { Write-Log "スリープしない: 利用上限の記録が無い (一時的な 429 など) $TranscriptPath" }; exit 0 }
    # 猶予の知らせで止まったもの: 1 つの止まり方に 1 回だけ確認を出す (Stop フックと auto-resume.ps1 の巡回の両方から来るため。state/wrapup-sleep.json)
    $isWrapUp = [bool]($rec.PSObject.Properties['wrapUp'] -and $rec.wrapUp)
    if ($WrapUpOnly -and -not $isWrapUp) { exit 0 }
    if ($isWrapUp) {
        $offerFile = Join-Path $Root 'state\wrapup-sleep.json'
        $offerKey = '{0}/{1}' -f $rec.sessionId, $rec.uuid
        $offered = [ordered]@{}
        if (Test-Path -LiteralPath $offerFile) {
            try { ([IO.File]::ReadAllText($offerFile) | ConvertFrom-Json).PSObject.Properties | ForEach-Object { $offered[$_.Name] = [string]$_.Value } } catch { }
        }
        if ($offered.Contains($offerKey)) { exit 0 }
        Write-Log ("猶予の知らせのあと止まった: {0} ({1})" -f $rec.sessionId, $(if ($WrapUpOnly) { 'Stop フック' } else { '巡回' }))
        if (-not $DryRun) {
            $offered[$offerKey] = (Get-Date).ToString('o')
            try {
                $sd = Split-Path $offerFile
                if (-not (Test-Path $sd)) { New-Item -ItemType Directory -Path $sd | Out-Null }
                [IO.File]::WriteAllText($offerFile, ($offered | ConvertTo-Json), (New-Object Text.UTF8Encoding $false))
            } catch { }
        }
    }

    $resetsAt = $null
    $kind = 'unknown'
    if ($rec.PSObject.Properties['apiErrorParams'] -and $rec.apiErrorParams.PSObject.Properties['rate_limit_info']) {
        $info = $rec.apiErrorParams.rate_limit_info
        if ($info.PSObject.Properties['resetsAt'] -and $info.resetsAt) { $resetsAt = [DateTimeOffset]::FromUnixTimeSeconds([long]$info.resetsAt).LocalDateTime }
        if ($info.PSObject.Properties['rateLimitType']) { $kind = $info.rateLimitType }
    }
    # 2. 解除が近ければスリープしない
    if ($resetsAt -and ($resetsAt - (Get-Date)).TotalMinutes -lt $minMinutes) {
        Write-Log ("スリープしない: 解除 ({0}) まで {1} 分未満" -f $resetsAt.ToString('MM/dd HH:mm'), $minMinutes)
        exit 0
    }
    # 3. 解除時刻に復帰するタスク (auto-resume.ps1 が登録する)
    if (-not $DryRun) {
        & $cfg.shellPath -NoProfile -ExecutionPolicy Bypass -File (Join-Path $Root 'auto-resume.ps1') | Out-Null
    }
    $warnings = @()
    $wakeTask = Get-ScheduledTask -TaskName 'ClaudeAutoResumeGlobal-Wake' -ErrorAction SilentlyContinue
    $wakeAt = if ($wakeTask) { (Get-ScheduledTaskInfo -TaskName 'ClaudeAutoResumeGlobal-Wake').NextRunTime } else { $null }
    if (-not $wakeAt) { $warnings += '解除時刻に復帰するタスクがありません。自動では復帰しません。' }
    # 解除まで上限の時間より長ければ、応答が無くてもスリープしない (何日も眠らせたままにしない)。
    # 週の上限 (seven_day / seven_day_opus / seven_day_overage_included など) で復帰タスクがあれば sleepMaxHoursWeekly、ほかは sleepMaxHours
    $weekly = ($kind -like 'seven_day*') -and $wakeAt
    $maxName = if ($weekly) { 'sleepMaxHoursWeekly' } else { 'sleepMaxHours' }
    $effMaxHours = if ($weekly) { $maxHoursWeekly } else { $maxHours }
    $hoursLeft = if ($resetsAt) { ($resetsAt - (Get-Date)).TotalHours } else { $null }
    $noAutoSleep = ($null -ne $hoursLeft) -and $hoursLeft -gt $effMaxHours
    $hoursText = if ($null -ne $hoursLeft) { [math]::Round($hoursLeft, 1) } else { '' }
    $rtc = @(powercfg /query SCHEME_CURRENT SUB_SLEEP RTCWAKE | Select-String -Pattern '0x[0-9a-fA-F]{8}\s*$' | ForEach-Object { [Convert]::ToInt32($_.Matches[0].Value.Trim(), 16) })
    if ($rtc.Count -ge 2 -and $rtc[-2] -ne 1) { $warnings += 'スリープ解除タイマー (電源接続時) が「有効」ではありません (install.ps1 -EnableWakeTimers)。' }
    if ($cfg.action -eq 'wake') { $warnings += 'action が wake のため、復帰しても再開しません (install.ps1 -Action resume)。' }
    $battery = Get-CimInstance -ClassName Win32_Battery -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($battery -and $battery.BatteryStatus -eq 1) { $warnings += 'バッテリ駆動中です。バッテリ駆動時のスリープ解除タイマーの設定によっては復帰しません。' }
    # 再開したセッションが push などで止まらないよう、gh / glab の認証を確かめる
    $warnings += @(Get-AuthWarnings)
    $note = if ($warnings) { ' 注意: ' + ($warnings -join ' ') } else { '' }

    # 4. 確認
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
    $resetText = if ($resetsAt) { $resetsAt.ToString('MM/dd HH:mm') } else { '不明' }
    $wakeText = if ($wakeAt) { $wakeAt.ToString('MM/dd HH:mm') } else { 'なし' }
    $form = New-Object System.Windows.Forms.Form
    $form.Text = 'Claude Code: 利用上限に達しました'
    $form.Width = 520; $form.Height = 360
    $form.StartPosition = 'CenterScreen'
    $form.TopMost = $true
    $form.FormBorderStyle = 'FixedDialog'; $form.MaximizeBox = $false; $form.MinimizeBox = $false
    $label = New-Object System.Windows.Forms.Label
    $label.Left = 16; $label.Top = 14; $label.Width = 480; $label.Height = 230
    $label.Font = New-Object System.Drawing.Font('Yu Gothic UI', 10)
    $form.Controls.Add($label)
    $btnSleep = New-Object System.Windows.Forms.Button
    $btnSleep.Text = '今すぐスリープ'; $btnSleep.Left = 210; $btnSleep.Top = 260; $btnSleep.Width = 130; $btnSleep.Height = 34
    $btnCancel = New-Object System.Windows.Forms.Button
    $btnCancel.Text = 'キャンセル'; $btnCancel.Left = 350; $btnCancel.Top = 260; $btnCancel.Width = 130; $btnCancel.Height = 34
    $form.Controls.Add($btnSleep); $form.Controls.Add($btnCancel)
    $form.AcceptButton = $btnSleep; $form.CancelButton = $btnCancel
    $script:result = 'cancel'   # 閉じるボタン (×) もキャンセル
    $script:left = $Seconds
    $render = {
        $lines = @("$kind の利用上限に達しました (解除 $resetText)。", "解除時刻に復帰するタスク: $wakeText", '')
        $lines += $warnings | ForEach-Object { "※ $_" }
        if ($noAutoSleep) {
            $lines += @('', "解除まで $hoursText 時間あるため ($maxName $effMaxHours 時間を超える)、$($script:left) 秒たってもスリープしません。スリープするなら「今すぐスリープ」を押してください。")
        } else {
            $lines += @('', "$($script:left) 秒後に Windows をスリープします。キャンセルするとスリープしません。")
        }
        $label.Text = $lines -join "`r`n"
    }
    & $render
    $btnSleep.Add_Click({ $script:result = 'sleep'; $form.Close() })
    $btnCancel.Add_Click({ $script:result = 'cancel'; $form.Close() })
    $timer = New-Object System.Windows.Forms.Timer
    $timer.Interval = 1000
    $timer.Add_Tick({
        $script:left--
        if ($script:left -le 0) { $script:result = 'timeout'; $timer.Stop(); $form.Close() } else { & $render }
    })
    $form.Add_Shown({
        $form.Activate()
        $timer.Start()
        if ($SimulateClick -eq 'sleep') { $btnSleep.PerformClick() } elseif ($SimulateClick -eq 'cancel') { $btnCancel.PerformClick() }
    })
    $plannedText = if ($noAutoSleep) { '' } else { (Get-Date).AddSeconds($Seconds).ToString('yyyy-MM-ddTHH:mm:sszzz') }
    Invoke-SleepNote 'pending' $plannedText "上限 $kind (解除 $resetText)"
    [void]$form.ShowDialog()
    $timer.Dispose(); $form.Dispose()

    if ($script:result -eq 'cancel' -or ($script:result -eq 'timeout' -and $noAutoSleep)) { Invoke-SleepNote 'cancel' }
    if ($script:result -eq 'cancel') { Write-Log "キャンセル: スリープしない ($kind、解除 $resetText)$note"; exit 0 }
    if ($script:result -eq 'timeout' -and $noAutoSleep) {
        Write-Log ("スリープしない: 解除まで {0} 時間 ({1} {2} 時間を超える) ({3}、解除 {4}、復帰タスク {5}){6}" -f $hoursText, $maxName, $effMaxHours, $kind, $resetText, $wakeText, $note)
        exit 0
    }
    Write-Log ("スリープする ({0}: {1}、解除 {2}、復帰タスク {3}){4}" -f $script:result, $kind, $resetText, $wakeText, $note)
    if (-not $DryRun) {
        # Suspend (スリープ)。第 3 引数 false でスリープ解除のイベント (復帰タスク) を有効のままにする
        # 戻り値が false なら、Windows がスリープを断った (ドライバー・電源の要求など)。理由が分かるよう記録する
        Invoke-SleepNote 'sleeping' '' "上限 $kind (解除 $resetText)" 25
        $ok = [System.Windows.Forms.Application]::SetSuspendState([System.Windows.Forms.PowerState]::Suspend, $false, $false)
        if (-not $ok) {
            $req = (powercfg /requests 2>&1 | Out-String).Trim() -replace '\s*\r?\n\s*', ' / '
            Invoke-SleepNote 'cancel'
            Write-Log ("スリープできなかった (SetSuspendState が false。Win32 エラー {0})。powercfg /requests: {1}" -f [Runtime.InteropServices.Marshal]::GetLastWin32Error(), $req)
        }
    }
}
catch {
    Write-Log "エラー: $($_.Exception.Message) @ $($_.InvocationInfo.ScriptLineNumber)"
}
finally {
    $mutex.ReleaseMutex()
}
