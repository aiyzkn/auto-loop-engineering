#requires -Version 7.0
# auto-loop の共通関数。指令リポジトリ（Markdown + git）を読み書きする
# 方針: 認証の入力待ちで止まらない / 何もしなかった理由もログに残す / 破壊的な git 操作をしない
Set-StrictMode -Version 3

$script:Utf8NoBom = [Text.UTF8Encoding]::new($false)
$script:LogAgent = ''
try { [Console]::OutputEncoding = $script:Utf8NoBom } catch { }

function Get-LoopHome {
    if ($env:AUTO_LOOP_HOME) { return $env:AUTO_LOOP_HOME }
    return (Join-Path $HOME '.claude/auto-loop')
}

function Get-LoopConfig {
    $path = Join-Path (Get-LoopHome) 'config.json'
    if (-not (Test-Path -LiteralPath $path)) {
        throw "設定がありません: $path （/auto-loop setup、または scripts/install.ps1 を実行する）"
    }
    $c = [IO.File]::ReadAllText($path, $script:Utf8NoBom) | ConvertFrom-Json
    # 同じ PC の別エージェント（Copilot など）は、環境変数で ID を差し替える
    if ($env:AUTO_LOOP_AGENT_ID) { $c.agentId = $env:AUTO_LOOP_AGENT_ID }
    if (-not $c.agentId) { throw "config.json に agentId がありません: $path" }
    $script:LogAgent = [string]$c.agentId
    if (-not $c.controlRepoPath) { throw "config.json に controlRepoPath がありません: $path" }
    if (-not (Test-Path -LiteralPath (Join-Path $c.controlRepoPath 'projects'))) {
        throw "指令リポジトリが見つかりません（projects/ が無い）: $($c.controlRepoPath)"
    }
    foreach ($d in @(@('controlRemote', 'origin'), @('leaseHours', 24), @('maxParallel', 3))) {
        if (-not ($c.PSObject.Properties.Name -contains $d[0])) { $c | Add-Member -NotePropertyName $d[0] -NotePropertyValue $d[1] }
    }
    if (-not ($c.PSObject.Properties.Name -contains 'repoPaths') -or $null -eq $c.repoPaths) {
        $c | Add-Member -NotePropertyName repoPaths -NotePropertyValue ([pscustomobject]@{}) -Force
    }
    return $c
}

function Get-NowIso { return (Get-Date).ToString('yyyy-MM-ddTHH:mm:sszzz') }

# 時刻を ISO の文字列（yyyy-MM-ddTHH:mm:sszzz）にそろえる。ConvertFrom-Json（PowerShell 7.1。-DateKind が無い）は ISO の文字列を
# [datetime] に変えてしまい、[string] で戻すと '11/26/2026 23:00:00' になる（ダッシュボードが読めない）。前の版が書いたその形の文字列も直す
function ConvertTo-IsoText {
    param($Value)
    $fmt = 'yyyy-MM-ddTHH:mm:sszzz'
    if ($null -eq $Value) { return '' }
    if ($Value -is [datetimeoffset]) { return $Value.ToString($fmt) }
    if ($Value -is [datetime]) { return ([datetimeoffset]$Value).ToString($fmt) }
    $s = [string]$Value
    if (-not $s -or $s -match '^\d{4}-\d{2}-\d{2}T') { return $s }
    try { return ([datetimeoffset]([datetime]::Parse($s, [Globalization.CultureInfo]::InvariantCulture))).ToString($fmt) } catch { return $s }
}

function Write-LoopLog {
    param([Parameter(Mandatory)][string]$Source, [Parameter(Mandatory)][string]$Message)
    try {
        $dir = Join-Path (Get-LoopHome) 'logs'
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force $dir | Out-Null }
        $agent = if ($script:LogAgent) { $script:LogAgent } else { '-' }
        $line = "{0} [{1}] [{2}] {3}`n" -f (Get-NowIso), $agent, $Source, ($Message -replace '\r?\n', ' / ')
        [IO.File]::AppendAllText((Join-Path $dir 'auto-loop.log'), $line, $script:Utf8NoBom)
    }
    catch { }
}

function Read-LoopText { param([string]$Path) return [IO.File]::ReadAllText($Path, $script:Utf8NoBom) }
function Write-LoopText { param([string]$Path, [string]$Text) [IO.File]::WriteAllText($Path, $Text, $script:Utf8NoBom) }

$script:FrontMatterRx = [regex]::new('\A(﻿?---\r?\n)(.*?)(\r?\n---[ \t]*(?:\r?\n|\z))', 'Singleline')

# フロントマターの値の囲み（YAML の "…" と '…'）を外す。囲みの形になっていない値は、そのまま返す（囲みの無い古いファイルも読む）
function ConvertFrom-FrontMatterScalar {
    param([AllowEmptyString()][string]$Value)
    $v = $Value.Trim()
    if ($v -match '^"((?:[^"\\]|\\.)*)"$') { return ($Matches[1] -replace '\\(["\\])', '$1') }
    if ($v -match "^'((?:[^']|'')*)'$") { return $Matches[1].Replace("''", "'") }
    return $v
}

# フロントマターに書く値にする。そのまま書くと YAML として読めない値（「: 」を含む件名・依存など）だけを "…" で囲む
# （GitHub の画面が「Error in user YAML」を出す。20261223-frontmatter-yaml）。ダッシュボードの quoteValue（parse.js）と同じ
function ConvertTo-FrontMatterScalar {
    param([AllowEmptyString()][string]$Value)
    if ($Value -notmatch ':(?:\s|$)|\s#|^[\[\]{}&*!|>''"%@`,#]|^[-?](?:\s|$)') { return $Value }
    return '"' + ($Value -replace '([\\"])', '\$1') + '"'
}

# フロントマターは「キー: 値」の 1 行だけを扱う（入れ子・複数行は使わない）
function Get-FrontMatter {
    param([string]$Text)
    $h = [ordered]@{}
    $m = $script:FrontMatterRx.Match($Text)
    if (-not $m.Success) { return $h }
    foreach ($line in ($m.Groups[2].Value -split '\r?\n')) {
        if ($line -match '^([A-Za-z_][\w-]*):[ \t]*(.*)$') { $k = $Matches[1]; $h[$k] = ConvertFrom-FrontMatterScalar $Matches[2] }
    }
    return $h
}

function Set-FrontMatterValue {
    param([string]$Text, [Parameter(Mandatory)][string]$Key, [AllowEmptyString()][string]$Value = '')
    $m = $script:FrontMatterRx.Match($Text)
    if (-not $m.Success) { throw 'フロントマター（先頭の --- で囲んだ部分）がありません' }
    $body = $m.Groups[2].Value
    $nl = if ($m.Groups[1].Value.EndsWith("`r`n")) { "`r`n" } else { "`n" }
    $line = if ($Value -eq '') { "${Key}:" } else { "${Key}: $(ConvertTo-FrontMatterScalar $Value)" }
    $rx = [regex]::new('(?m)^' + [regex]::Escape($Key) + ':.*?(?=\r?$)')
    if ($rx.IsMatch($body)) { $body = $rx.Replace($body, $line.Replace('$', '$$'), 1) }
    else { $body = $body + $nl + $line }
    $g = $m.Groups[2]
    return $Text.Substring(0, $g.Index) + $body + $Text.Substring($g.Index + $g.Length)
}

# 末尾の「## ログ」に 1 行足す（ログは追記だけ。ひな形ではログが最後の節）
function Add-TaskLogLine {
    param([string]$Text, [string]$Agent, [string]$Message)
    $nl = if ($Text.Contains("`r`n")) { "`r`n" } else { "`n" }
    $t = $Text.TrimEnd("`r", "`n")
    if ($t -notmatch '(?m)^## ログ') { $t = $t + $nl + $nl + '## ログ' + $nl }
    return $t + $nl + ('- {0} [{1}] {2}' -f (Get-NowIso), $Agent, ($Message -replace '\r?\n', ' / ')) + $nl
}

function Invoke-Git {
    param([Parameter(Mandatory)][string]$Repo, [Parameter(Mandatory)][string[]]$GitArgs)
    $oldPrompt = $env:GIT_TERMINAL_PROMPT; $oldGcm = $env:GCM_INTERACTIVE
    # 認証の入力待ちで止めない（失敗として返す）
    $env:GIT_TERMINAL_PROMPT = '0'; $env:GCM_INTERACTIVE = 'never'
    # pwsh 7.1 以前は、Stop のままだと標準エラーの 1 行目で例外になる（git は進み具合を標準エラーに出す）
    $ErrorActionPreference = 'Continue'
    try {
        $out = @(& git -C $Repo -c core.quotepath=false @GitArgs 2>&1 | ForEach-Object { "$_" })
        $code = $LASTEXITCODE
    }
    finally { $env:GIT_TERMINAL_PROMPT = $oldPrompt; $env:GCM_INTERACTIVE = $oldGcm }
    return [pscustomobject]@{ Code = $code; Out = $out; Text = ($out -join "`n") }
}

# パスの並びをファイルで渡して git を呼ぶ。引数に並べると、件数が多いとき Windows のコマンド長の上限（約 32,000 文字）で失敗する
function Invoke-GitWithPaths {
    param([Parameter(Mandatory)][string]$Repo, [Parameter(Mandatory)][string[]]$GitArgs, [Parameter(Mandatory)][string[]]$Paths)
    $f = [IO.Path]::GetTempFileName()
    try {
        # NUL 区切り（引用の解釈をさせない）・BOM なし
        [IO.File]::WriteAllText($f, (($Paths -join "`0") + "`0"), [Text.UTF8Encoding]::new($false))
        return Invoke-Git $Repo ($GitArgs + @("--pathspec-from-file=$f", '--pathspec-file-nul'))
    }
    finally { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue }
}

# git の失敗の文面から、直し方を 1 行で返す（分からなければ空）
function Get-GitFailureHint {
    param([string]$Repo, [string]$Remote, [string]$Text)
    if ($Text -notmatch 'Cannot prompt because user interactivity has been disabled|terminal prompts disabled|could not read Username') { return '' }
    $url = (Invoke-Git $Repo @('remote', 'get-url', $Remote)).Text.Trim()
    $origin = if ($url -match '^(https?://[^/]+)') { $Matches[1] } else { 'https://<ホスト>' }
    # Git Credential Manager に同じホストのアカウントが複数あると、選ぶ画面を出そうとして止まる
    return "資格情報の入力が要る状態（同じホストのアカウントが複数保存されている、または未保存）。この clone で使うアカウントを固定する: git -C `"$Repo`" config credential.$origin.username <アカウント>（未保存なら、一度対話で git fetch してログインする）"
}

function Get-ControlRemote {
    param($Config)
    $r = Invoke-Git $Config.controlRepoPath @('remote')
    if ($r.Out -contains $Config.controlRemote) { return [string]$Config.controlRemote }
    return ''   # リモート無し（1 台だけで試すとき）
}

function Get-ControlBranch {
    param($Config)
    return (Invoke-Git $Config.controlRepoPath @('rev-parse', '--abbrev-ref', 'HEAD')).Text.Trim()
}

function Test-RemoteBranch {
    param($Config, [string]$Remote, [string]$Branch)
    $r = Invoke-Git $Config.controlRepoPath @('ls-remote', '--heads', $Remote, $Branch)
    return [pscustomobject]@{ Ok = ($r.Code -eq 0); Exists = [bool]$r.Text.Trim(); Detail = $r.Text }
}

# 取り込みだけ（未コミットの変更は autostash で保つ）
function Update-ControlRepo {
    param($Config)
    # 同じ PC の別のセッションと、指令リポジトリの git の操作が重ならないようにする（20261120-no-parallel-sessions）
    $lock = Enter-ControlLock $Config
    try {
        $repo = $Config.controlRepoPath
        $remote = Get-ControlRemote $Config
        if (-not $remote) { return [pscustomobject]@{ Ok = $true; Reason = 'local-only'; Detail = '' } }
        $branch = Get-ControlBranch $Config
        $rb = Test-RemoteBranch $Config $remote $branch
        if (-not $rb.Ok) { return [pscustomobject]@{ Ok = $false; Reason = 'remote'; Detail = $rb.Detail } }
        if (-not $rb.Exists) { return [pscustomobject]@{ Ok = $true; Reason = 'remote-empty'; Detail = '' } }
        $r = Invoke-Git $repo @('pull', '--rebase', '--autostash', $remote, $branch)
        if ($r.Code -ne 0) {
            $conflict = $r.Text -match 'CONFLICT|could not apply'
            Invoke-Git $repo @('rebase', '--abort') | Out-Null
            return [pscustomobject]@{ Ok = $false; Reason = $(if ($conflict) { 'conflict' } else { 'pull' }); Detail = $r.Text }
        }
        return [pscustomobject]@{ Ok = $true; Reason = 'updated'; Detail = '' }
    }
    finally { Exit-ControlLock $lock }
}

# コミット（変更があれば）→ 取り込み → 送信。競合したら rebase を取り消して報告する（強制はしない）
function Sync-ControlRepo {
    param($Config, [Parameter(Mandatory)][string]$Message)
    # 同じ PC の別のセッションと、指令リポジトリの git の操作が重ならないようにする（20261120-no-parallel-sessions）
    $lock = Enter-ControlLock $Config
    try {
        $repo = $Config.controlRepoPath
        $committed = $false
        if ((Invoke-Git $repo @('status', '--porcelain')).Text.Trim()) {
            Invoke-Git $repo @('add', '-A') | Out-Null
            $r = Invoke-Git $repo @('commit', '-m', $Message)
            if ($r.Code -ne 0) { return [pscustomobject]@{ Ok = $false; Reason = 'commit'; Detail = $r.Text; Committed = $false; Pushed = $false } }
            $committed = $true
        }
        $remote = Get-ControlRemote $Config
        if (-not $remote) { return [pscustomobject]@{ Ok = $true; Reason = 'local-only'; Detail = ''; Committed = $committed; Pushed = $false } }
        $branch = Get-ControlBranch $Config
        $last = ''
        for ($i = 1; $i -le 3; $i++) {
            $rb = Test-RemoteBranch $Config $remote $branch
            if (-not $rb.Ok) { return [pscustomobject]@{ Ok = $false; Reason = 'remote'; Detail = $rb.Detail; Committed = $committed; Pushed = $false } }
            if ($rb.Exists) {
                $r = Invoke-Git $repo @('pull', '--rebase', $remote, $branch)
                if ($r.Code -ne 0) {
                    $conflict = $r.Text -match 'CONFLICT|could not apply'
                    Invoke-Git $repo @('rebase', '--abort') | Out-Null
                    return [pscustomobject]@{ Ok = $false; Reason = $(if ($conflict) { 'conflict' } else { 'pull' }); Detail = $r.Text; Committed = $committed; Pushed = $false }
                }
                $ahead = (Invoke-Git $repo @('rev-list', '--count', "$remote/$branch..HEAD")).Text.Trim()
                if ($ahead -eq '0') { return [pscustomobject]@{ Ok = $true; Reason = 'up-to-date'; Detail = ''; Committed = $committed; Pushed = $false } }
            }
            $r = Invoke-Git $repo @('push', $remote, "HEAD:$branch")
            if ($r.Code -eq 0) { return [pscustomobject]@{ Ok = $true; Reason = 'pushed'; Detail = ''; Committed = $committed; Pushed = $true } }
            $last = $r.Text
        }
        return [pscustomobject]@{ Ok = $false; Reason = 'push'; Detail = $last; Committed = $committed; Pushed = $false }
    }
    finally { Exit-ControlLock $lock }
}

function Find-TaskFile {
    param($Config, [Parameter(Mandatory)][string]$Task, [string]$Project = '')
    $root = Join-Path $Config.controlRepoPath 'projects'
    $dirs = @(Get-ChildItem -LiteralPath $root -Directory | Where-Object { -not $Project -or $_.Name -eq $Project })
    $hits = @()
    foreach ($d in $dirs) {
        foreach ($sub in @('tasks', 'archive', 'archived')) {
            $p = Join-Path $d.FullName "$sub/$Task.md"
            if (Test-Path -LiteralPath $p) { $hits += (Get-Item -LiteralPath $p) }
        }
    }
    if ($hits.Count -eq 0) { throw "タスクが見つかりません: $Task" }
    if ($hits.Count -gt 1) { throw "同じ ID のタスクが複数あります（-Project を指定する）: $(($hits | ForEach-Object FullName) -join ', ')" }
    return $hits[0]
}

function Get-RelPath {
    param([string]$Root, [string]$Path)
    return [IO.Path]::GetRelativePath($Root, $Path).Replace('\', '/')
}

# フロントマターの真偽の値（paused・keep_session）。空・false・no・off・0 は偽、それ以外（true、理由の文など）は真
function Test-FrontMatterFlag {
    param([AllowEmptyString()][string]$Value)
    $v = ([string]$Value).Trim().ToLowerInvariant()
    return [bool]($v -and $v -notin @('false', 'no', 'off', '0'))
}

function Get-LoopTasks {
    param($Config, [string]$Project = '', [switch]$IncludeArchive)
    $root = Join-Path $Config.controlRepoPath 'projects'
    $list = @()
    foreach ($d in @(Get-ChildItem -LiteralPath $root -Directory | Where-Object { -not $Project -or $_.Name -eq $Project })) {
        $subs = @('tasks'); if ($IncludeArchive) { $subs += @('archive', 'archived') }   # archived/ = アーカイブ（完了から日が経ったもの）
        foreach ($sub in $subs) {
            $dir = Join-Path $d.FullName $sub
            if (-not (Test-Path -LiteralPath $dir)) { continue }
            foreach ($f in @(Get-ChildItem -LiteralPath $dir -Filter '*.md' -File | Where-Object { $_.Name -notmatch '^(_|README)' })) {
                $fm = Get-FrontMatter (Read-LoopText $f.FullName)
                $get = { param($k) if ($fm.Contains($k)) { [string]$fm[$k] } else { '' } }
                $list += [pscustomobject]@{
                    project   = $d.Name
                    id        = $f.BaseName
                    status    = $(if ($sub -eq 'archived' -and -not (& $get 'status')) { 'archived' } elseif ($sub -eq 'archive' -and -not (& $get 'status')) { 'done' } elseif (& $get 'status') { & $get 'status' } else { '?' })
                    stage     = & $get 'stage'
                    priority  = & $get 'priority'
                    order     = & $get 'order'
                    created   = & $get 'created'
                    assignee  = & $get 'assignee'
                    claimedBy = & $get 'claimed_by'
                    heartbeat = & $get 'heartbeat_at'
                    updated   = & $get 'updated'
                    wait      = & $get 'wait'        # waiting のときの待ちの種類（spec / approval / command / answer）
                    title     = & $get 'title'
                    depends   = & $get 'depends'     # 依存（ConvertFrom-DependsText）
                    claimedAt = & $get 'claimed_at'
                    # 一時停止（利用者が付ける。着手・再開・自動起動の対象にしない）と、セッションを終わらせない印（見張りが閉じない）
                    paused      = Test-FrontMatterFlag (& $get 'paused')
                    keepSession = Test-FrontMatterFlag (& $get 'keep_session')
                    # Claude in Chrome が要るタスク（自動起動は、このタスクのためのセッションだけ --chrome で起こす）
                    chrome      = Test-FrontMatterFlag (& $get 'chrome')
                    # Claude Desktop の Computer use が要るタスク（CLI のセッションでは進められない。自動起動は、このタスクのためにセッションを起こさない）
                    computerUse = Test-FrontMatterFlag (& $get 'computer_use')
                    archived  = ($sub -in @('archive', 'archived'))   # 保管済み（tasks/ の外）
                    path      = $f.FullName
                }
            }
        }
    }
    return $list
}

# ---- 利用者への質問と回答。20261210-answer-lint ----
# ダッシュボードの parseQuestions（parse.js）と同じ読み方。answer.ps1（転記）と status.ps1（転記漏れの警告）が使う
# 質問: `- Q<n>（…）: …`。回答: その下の字下げした `  - 回答: …`（「回答」とコロンの間の括弧書きも許す）
$script:AnswerLineRx = '^\s+-\s*回答(?:\s*[（(][^）)]*[）)])?\s*[:：]\s*(.*)$'

# 戻り値: [pscustomobject]@{ Questions = @(@{ Id; Line; AnswerLine; LastDetail; Answered }); BadAnswerLines = @(@{ Line; Text }) }
# 行番号は 0 始まり。BadAnswerLines は、節の中で「回答」で始まるのに上の形で読めない行（字下げが無い・コロンが無いなど）
function Get-TaskQuestions {
    param([string[]]$Lines)
    $qs = [Collections.Generic.List[object]]::new()
    $bad = [Collections.Generic.List[object]]::new()
    $inSec = $false; $fence = $false; $cur = $null
    for ($i = 0; $i -lt $Lines.Count; $i++) {
        $l = $Lines[$i]
        if ($l -match '^## ') { $inSec = ($l.Substring(3).Trim() -eq '利用者への質問と回答'); $cur = $null; continue }
        if (-not $inSec) { continue }
        if ($l -match '^\s*```') { $fence = -not $fence; continue }
        if ($fence -or $l -match '^\s*<!--') { continue }
        if ($l -match '^-\s*(Q\d+)(?![\w])') {
            $cur = [pscustomobject]@{ Id = $Matches[1].ToUpperInvariant(); Line = $i; AnswerLine = -1; LastDetail = $i; Answered = $false }
            $qs.Add($cur)
            continue
        }
        $isAnswer = $l -match $script:AnswerLineRx
        if ($isAnswer -and $cur -and $cur.AnswerLine -lt 0) {
            $cur.AnswerLine = $i; $cur.LastDetail = $i; $cur.Answered = [bool]$Matches[1].Trim()
            continue
        }
        if (-not $isAnswer -and $l -match '^\s*(?:-\s*)?回答\s*(?:[（(:：]|$)') { $bad.Add([pscustomobject]@{ Line = $i; Text = $l.Trim() }) }
        if ($cur -and $l -match '^\s+\S') { $cur.LastDetail = $i; continue }
        if ($l -match '^\S') { $cur = $null }
    }
    return [pscustomobject]@{ Questions = @($qs); BadAnswerLines = @($bad) }
}

# 転記漏れ・読めない回答の行の警告（status.ps1 が未完了のタスクに出す）
#   未回答なのに waiting でない / waiting なのに未回答が無い（wait: command は除く）/ 読めない回答の行
function Get-QuestionWarnings {
    param([string]$Status, [string]$Wait, $Parsed)
    $w = @()
    if (-not $Parsed) { return $w }
    $qs = @($Parsed.Questions)
    $open = @($qs | Where-Object { -not $_.Answered } | ForEach-Object { $_.Id })
    if ($open.Count -and $Status -notin @('waiting', 'done', 'dropped', 'archived')) {
        $w += ('{0} が未回答なのに status: {1}（会話の回答の転記漏れか、waiting にし忘れ。転記は answer.ps1）' -f ($open -join ', '), $Status)
    }
    if ($Status -eq 'waiting' -and $qs.Count -and -not $open.Count -and $Wait -ne 'command') {
        $w += '未回答の質問が無いのに status: waiting（回答が済んだら doing に戻す）'
    }
    foreach ($b in @($Parsed.BadAnswerLines)) {
        $w += ('{0} 行の回答の行が読めない形: {1}（字下げした「  - 回答: …」にする。answer.ps1 <ID> <Q> <回答> -Force で書き直せる）' -f ($b.Line + 1), $b.Text)
    }
    return $w
}

# ---- 依存（depends）とアーカイブ（archived）。20261205-loop-control-archive-dependence ----
# 先頭の 1 行: depends: <先行|後続> <全て|1つでも> <着手|完了> → <開始|完了>: <ID>, <ID> ; <次の規則>
# 英語の形（pred|succ all|any start|done -> start|done）も読む。読めない規則は Errors に入れる
function ConvertFrom-DependsText {
    param([string]$Text)
    $rules = [System.Collections.Generic.List[object]]::new(); $errors = [System.Collections.Generic.List[string]]::new()
    $map = @{
        '先行' = 'pred'; 'pred' = 'pred'; '後続' = 'succ'; 'succ' = 'succ'
        '全て' = 'all'; 'すべて' = 'all'; 'all' = 'all'; '1つでも' = 'any'; 'ひとつでも' = 'any'; 'any' = 'any'
        '着手' = 'start'; '開始' = 'start'; 'start' = 'start'; '完了' = 'done'; 'done' = 'done'
    }
    foreach ($part in @(([string]$Text) -split '\s*;\s*' | Where-Object { $_.Trim() })) {
        $p = $part.Trim() -replace '1 つでも', '1つでも'
        if ($p -notmatch '^(?<rel>\S+)\s+(?<mode>\S+)\s+(?<on>\S+)\s*(?:→|->)\s*(?<do>[^:：\s]+)\s*[:：]\s*(?<ids>.+)$') { $errors.Add("読めない規則: $p"); continue }
        $rel = $map[$Matches.rel]; $mode = $map[$Matches.mode]; $on = $map[$Matches.on]; $do = $map[$Matches.do]
        $ids = @($Matches.ids -split '[,、\s]+' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        if ($rel -notin @('pred', 'succ') -or $mode -notin @('all', 'any') -or $on -notin @('start', 'done') -or $do -notin @('start', 'done') -or -not $ids) { $errors.Add("読めない規則: $p"); continue }
        $rules.Add([pscustomobject]@{ Rel = $rel; Mode = $mode; On = $on; Do = $do; Ids = $ids })
    }
    return [pscustomobject]@{ Rules = @($rules); Errors = @($errors) }
}

# 規則を 1 行の日本語に戻す（ダッシュボード・ログと同じ書き方）
function ConvertTo-DependsText {
    param($Rules)
    $j = @{ pred = '先行'; succ = '後続'; all = '全て'; any = '1つでも'; start = '着手'; done = '完了' }
    $d = @{ start = '開始'; done = '完了' }
    return (@($Rules | ForEach-Object { "$($j[$_.Rel]) $($j[$_.Mode]) $($j[$_.On]) → $($d[$_.Do]): $(@($_.Ids) -join ', ')" }) -join ' ; ')
}

# タスクが出来事（start = 着手した / done = 完了した）に達したか
function Test-TaskReached {
    param($Task, [string]$On)
    if (-not $Task) { return $false }
    if ($On -eq 'done') { return ($Task.status -in @('done', 'archived')) }
    return ($Task.status -in @('doing', 'waiting', 'review', 'blocked', 'done', 'archived') -or [bool]$Task.claimedAt)
}

# タスクの依存の状態。$All は Get-LoopTasks -IncludeArchive の全件
#   StartBlocked: 「開始」の規則を満たしていない（着手できない）/ DoneReady: 「完了」の規則をすべて満たした / Notes: 理由 / Warnings: 取りやめ・見つからない ID・読めない規則
function Get-DependencyState {
    param($Task, $All)
    $res = [pscustomobject]@{ HasRules = $false; StartBlocked = $false; DoneReady = $false; Notes = @(); Warnings = @() }
    if (-not $Task -or -not $Task.depends) { return $res }
    $parsed = ConvertFrom-DependsText $Task.depends
    $res.Warnings += $parsed.Errors
    if (-not $parsed.Rules.Count) { return $res }
    $res.HasRules = $true
    $byId = @{}; foreach ($t in @($All)) { $byId[$t.id] = $t }
    $doneCount = 0; $doneOk = $true
    foreach ($r in $parsed.Rules) {
        $hits = 0; $missing = @()
        foreach ($tid in $r.Ids) {
            $o = $byId[$tid]
            if (-not $o) { $res.Warnings += "依存のタスク $tid が見つからない"; $missing += $tid; continue }
            if ($o.status -eq 'dropped') { $res.Warnings += "依存のタスク $tid は取りやめ（dropped）" }
            if (Test-TaskReached $o $r.On) { $hits++ } else { $missing += $tid }
        }
        $ok = if ($r.Mode -eq 'all') { $hits -eq @($r.Ids).Count } else { $hits -ge 1 }
        if ($r.Do -eq 'start' -and -not $ok) { $res.StartBlocked = $true; $res.Notes += "依存待ち（$(ConvertTo-DependsText @($r))。未: $($missing -join ', ')）" }
        if ($r.Do -eq 'done') { $doneCount++; if (-not $ok) { $doneOk = $false } }
    }
    $res.DoneReady = ($doneCount -gt 0 -and $doneOk)
    return $res
}

# 「開始」の依存の循環（A が B を待ち、B が A を待つ）。見つけた輪を 'A → B → A' の形で返す
function Find-DependencyCycles {
    param($All)
    $edges = @{}
    foreach ($t in @($All)) {
        if (-not $t.depends) { continue }
        $edges[$t.id] = @((ConvertFrom-DependsText $t.depends).Rules | Where-Object { $_.Do -eq 'start' } | ForEach-Object { $_.Ids })
    }
    $cycles = [System.Collections.Generic.List[string]]::new()
    $state = @{}
    $stack = [System.Collections.Generic.List[string]]::new()
    $visit = {
        param([string]$n)
        $state[$n] = 1; $stack.Add($n)
        foreach ($m in @($edges[$n])) {
            if (-not $m) { continue }
            if ($state[$m] -eq 1) { $i = $stack.IndexOf($m); $cycles.Add(((@($stack)[$i..($stack.Count - 1)]) + $m) -join ' → ') }
            elseif (-not $state[$m]) { & $visit $m }
        }
        $stack.RemoveAt($stack.Count - 1); $state[$n] = 2
    }
    foreach ($n in @($edges.Keys)) { if (-not $state[$n]) { & $visit $n } }
    return @($cycles)
}

# 見回り（kick-poll.ps1）の自動処理。Claude を使わない
#   1. archive/ の done で、updated から ArchiveAfterDays 日経ったものを archived にして archived/ に移す
#      （ダッシュボードは完了をファイルの数で数えるので、フォルダで分ける。古いダッシュボードでも母数から外れる）
#   0. 自分が担当の review で、成果物の PR / MR がすべてマージ済み・閉じたものを doing に戻す（Test-ReviewSettled。GitHub・GitLab の画面でマージしたとき）。
#      kick.ps1 はほかのセッションが動いている間は見送るので、それを待たずに状態だけを先に直す（ダッシュボードが「マージ待ち」のままにならないように）
#   2. 依存の「完了」の規則を満たしたタスク（tasks/ の、doing でないもの）を done にして archive/ に移す（doing は次の見回りで見直す）
# まとめて 1 コミットにし、作業ツリーにほかの変更が無ければ push する。戻り値: 行った（-NoWrite なら行うはずの）処理の説明の配列
function Invoke-TaskAutomation {
    param($Config, [double]$ArchiveAfterDays = 7, [switch]$NoWrite, [datetimeoffset]$Now = [datetimeoffset]::Now)
    $repo = [string]$Config.controlRepoPath
    $me = [string]$Config.agentId
    $all = @(Get-LoopTasks $Config -IncludeArchive)
    $plan = [System.Collections.Generic.List[object]]::new()
    foreach ($t in @($all | Where-Object { -not $_.archived -and $_.status -eq 'review' -and $_.claimedBy -eq $me -and -not $_.paused })) {
        $rs = Test-ReviewSettled $t.path
        if ($rs.Settled) { $plan.Add([pscustomobject]@{ Kind = 'merged'; Task = $t; Note = "マージ済みを確認（見回り。$(@($rs.Urls).Count) 件: $(@($rs.Urls) -join '、')）。status: review → doing" }) }
    }
    if ($ArchiveAfterDays -gt 0) {
        foreach ($t in @($all | Where-Object { $_.archived -and $_.status -eq 'done' -and (Split-Path -Leaf (Split-Path -Parent $_.path)) -eq 'archive' })) {
            $u = $null; try { $u = [datetimeoffset]::Parse([string]$t.updated, [Globalization.CultureInfo]::InvariantCulture) } catch { }
            if ($u -and ($Now - $u).TotalDays -ge $ArchiveAfterDays) { $plan.Add([pscustomobject]@{ Kind = 'archive'; Task = $t; Note = "完了から $([math]::Floor(($Now - $u).TotalDays)) 日経ったのでアーカイブ（archived）" }) }
        }
    }
    foreach ($t in @($all | Where-Object { -not $_.archived -and $_.depends -and $_.status -notin @('doing', 'done', 'dropped', 'archived') -and $_.id -notin @($plan | ForEach-Object { $_.Task.id }) })) {
        $ds = Get-DependencyState $t $all
        if ($ds.DoneReady) {
            $rulesText = ConvertTo-DependsText @((ConvertFrom-DependsText $t.depends).Rules | Where-Object { $_.Do -eq 'done' })
            $plan.Add([pscustomobject]@{ Kind = 'done'; Task = $t; Note = "依存の条件を満たしたので完了（$rulesText）" })
        }
    }
    $out = @($plan | ForEach-Object { "$($_.Task.id): $($_.Note)" })
    if ($NoWrite -or -not $plan.Count) { return $out }
    $nowText = $Now.ToString('yyyy-MM-ddTHH:mm:sszzz')
    # 件数が多いときは、ID を並べずに種類ごとの件数にする（メッセージも引数なので、長いと失敗する）
    $msg = "[$me] auto: " + $(if ($plan.Count -le 10) { @($plan | ForEach-Object { "$($_.Kind) $($_.Task.id)" }) -join ', ' }
        else { @($plan | Group-Object Kind | ForEach-Object { "$($_.Name) $($_.Count) 件" }) -join ', ' })
    $lock = Enter-ControlLock $Config
    try {
        $paths = [System.Collections.Generic.List[string]]::new()
        foreach ($p in $plan) {
            $text = Read-LoopText $p.Task.path
            if ($p.Kind -eq 'archive') { $text = Set-FrontMatterValue $text 'status' 'archived' }
            elseif ($p.Kind -eq 'merged') { $text = Set-FrontMatterValue $text 'status' 'doing' }
            else {
                $text = Set-FrontMatterValue $text 'status' 'done'
                $text = Set-FrontMatterValue $text 'claimed_by' ''
            }
            $text = Set-FrontMatterValue $text 'updated' $nowText
            $text = Add-TaskLogLine $text $me $p.Note
            Write-LoopText $p.Task.path $text
            $rel = Get-RelPath $repo $p.Task.path
            $paths.Add($rel)
            $ad = Invoke-Git $repo @('add', '--', $rel)
            if ($ad.Code -ne 0) { throw "git add: $($ad.Text.Trim())" }
            if ($p.Kind -in @('done', 'archive')) {
                $destDir = if ($p.Kind -eq 'done') { 'archive' } else { 'archived' }
                $dest = Join-Path (Split-Path -Parent (Split-Path -Parent $p.Task.path)) "$destDir/$($p.Task.id).md"
                New-Item -ItemType Directory -Force (Split-Path -Parent $dest) | Out-Null
                $mv = Invoke-Git $repo @('mv', '--', $rel, (Get-RelPath $repo $dest))
                if ($mv.Code -ne 0) { throw "git mv: $($mv.Text.Trim())" }
                $paths.Add((Get-RelPath $repo $dest))
            }
        }
        $c = Invoke-GitWithPaths $repo @('commit', '-m', $msg) @($paths)
        if ($c.Code -ne 0) { throw "commit: $($c.Text.Trim())" }
    }
    finally { Exit-ControlLock $lock }
    if (-not (Invoke-Git $repo @('status', '--porcelain')).Text.Trim()) { Sync-ControlRepo $Config -Message $msg | Out-Null }
    return $out
}

function Get-AgeHours {
    param([string]$Iso)
    if (-not $Iso) { return $null }
    try { return [math]::Round(([datetimeoffset]::Now - [datetimeoffset]::Parse($Iso)).TotalHours, 1) } catch { return $null }
}

# project.md の「## リポジトリ」の表を読む（列の順: キー | ホスト | リポジトリ | アカウント | 本流リモート | 基準ブランチ）
function Get-ProjectRepos {
    param([Parameter(Mandatory)][string]$ProjectFile)
    $rows = @(); $in = $false; $seenTable = $false
    foreach ($line in (Read-LoopText $ProjectFile) -split '\r?\n') {
        if ($line -match '^##\s+リポジトリ') { $in = $true; continue }
        if (-not $in) { continue }
        if ($line -match '^##\s') { break }
        if ($line -notmatch '^\s*\|') { if ($seenTable) { break } else { continue } }
        $seenTable = $true
        $cells = @($line.Trim().Trim('|').Split('|') | ForEach-Object { $_.Trim().Trim('`') })
        if ($cells.Count -lt 3) { continue }
        if ($cells[0] -match '^:?-{2,}' -or $cells[0] -in @('キー', 'key') -or -not $cells[0] -or $cells[0].StartsWith('<')) { continue }
        $cell = { param($i, $default) if ($cells.Count -gt $i -and $cells[$i] -and $cells[$i] -ne '-') { $cells[$i] } else { $default } }
        $rows += [pscustomobject]@{
            key     = $cells[0]
            host    = & $cell 1 ''
            repo    = & $cell 2 ''
            account = & $cell 3 ''
            remote  = & $cell 4 'origin'
            base    = & $cell 5 'main'
        }
    }
    return $rows
}

# 起動時・スリープ解除時の自動起動（kick.ps1）の設定。config.json の kick に無い項目は既定で補う
function Get-KickConfig {
    param($Config)
    $k = [ordered]@{
        enabled              = $false   # install.ps1 -EnableKick で true
        minIntervalHours     = 0.5      # 前に起こしてから、次に起こすまでの最短の時間
        idle                 = $true    # 通常のタスクが無いとき、手が空いたときの作業のために起こすか
        idleMinIntervalHours = 24       # 手が空いたときの作業のために起こす間隔
        busyMinutes          = 15       # 作業中のセッション（入力待ちでないもの）の記録がこの分の内に書かれていれば、起こさない（0 なら見ない）
        idleCloseMinutes     = 60       # 起こしたセッションの記録がこの分のあいだ書かれなければ、終わらせる（0 なら終わらせない）
        longToolMinutes      = 240      # ツールを呼び出し中（結果がまだ無い。試験・ビルドなどの長い実行）のセッションは、この分までは動いているとみなす（busyMinutes・idleCloseMinutes を超えても。0 なら busyMinutes だけで見る）
        keepOpenSkills       = @('long-run')   # このスキルを使ったセッションは、見張り（close-watch.ps1）が終わらせない
        keepOpenPhrases      = @('終了しないで', '終了させないで', '終わらせないで', '閉じないで', 'keep open', 'keep-open', 'do not close', "don't close")   # 利用者がこう書いたセッションは、見張りが終わらせない
        settledCloseMinutes  = 5        # 入力待ちがこの分続き、担当したタスクが判断待ち・完了などになったら、セッションとウィンドウを終わらせる（0 なら終わらせない。close-watch.ps1）
        keepIdleMinutes      = 15       # keep_session のタスクを持つセッションが、入力待ちなどで手を止めたままこの分を過ぎたら、手放したとみなす（kick.ps1 が新しいセッションを起こし、claim.ps1 が担当の印を移す。0 ならプロセスが動いている間は手放さない）
        settledCloseResumed  = $true    # auto-resume-global が再開したセッションも、上と同じ条件で終わらせる（auto-loop のタスクに触れたものだけ）
        intervalMinutes      = 0        # この分ごとにも kick.ps1 を起動する（0 なら使わない。15・30 など）。起こすかどうかは同じ判断
        archiveAfterDays     = 7        # 見回りが、完了（archive/ の done）から この日数 経ったタスクを archived にして archived/ に移す（完了の割合の母数から外す。0 なら行わない）
        pollMinutes          = 3        # この分ごとに、ダッシュボードの即時実行の印（state/kick/<ID>.json）を見に行く（kick-poll.ps1。タスク AutoLoopKickPoll。0 なら見ない）
        holdAwake            = $true    # 見回りのとき、作業中のセッション（busyMinutes の内に作業の記録がある）があれば、次の見回りまで PC のスリープを止める（hold-awake.ps1）
        collectPrs           = $true    # 見回りのとき（10 分ごと）、開いている PR / MR を gh・glab で集め、指令リポジトリの state/prs/<ID>.json に書く（ダッシュボードの「未マージの PR / MR」）
        recordSleep          = $true    # 見回りのとき、直近のスリープ（入った時刻・理由・復帰）を Windows のイベント ログから読み、PC の状況の lastSleep とログに書く
        weeklyAtReset        = $true    # 週の上限の解除時刻（の 6 分後）に、毎週 PC を起こして kick.ps1 を起動する（タスク AutoLoopKickWeekly）
        weeklyResetAt        = ''       # 週の解除の曜日・時刻を手で決める（例 'Thu 08:00'）。空なら、セッションの記録の週の上限の resetsAt から取る
        checkWakeTimes       = '03:00,09:00,15:00,21:00'   # 確認の復帰: この時刻に PC を起こして kick.ps1 を動かす（タスク AutoLoopKickCheck。空なら使わない）。使い切った上限（利用率 100%）の解除までの時刻は飛ばす
        statusEveryMinutes   = 60       # PC の状況（指令リポジトリの state/pcs/<ID>.json）を、中身が変わらなくてもこの分ごとに書き直す（0 なら書かない）
        permissionMode       = 'auto'   # 起こすセッションの権限モード
        remoteControl        = $true    # --remote-control つきで起こす
        chrome               = 'task'   # Claude in Chrome: task = chrome: true のタスクのために起こすときだけ --chrome、ほかは --no-chrome / inherit = どちらも付けない（Claude Code の既定に従う）
        startChrome          = $true    # chrome: true のタスクのためのセッションの前に、Chrome が動いていなければ起動する（chrome-check.ps1。Windows だけ）
        chromePath           = ''       # chrome.exe の場所。空なら既定の場所・レジストリの App Paths から探す
        chromeArgs           = @()      # Chrome に渡す引数。拡張機能を入れたプロファイルが既定でないときに使う（例 '--profile-directory=Profile 1'）
        prompt               = ''       # 最初に送る指示。空なら既定（/auto-loop next）
        desktopHandover      = $true    # computer_use のタスク（自分の担当の doing、または waiting かつ wait: command）があれば、Claude Desktop の Code の下書き（/auto-loop resume <ID>）を開く（desktop-handover.ps1。Windows だけ）
        desktopHandoverHours = 12       # 同じタスクのために Desktop の下書きを開き直すまでの時間
    }
    if ($Config.PSObject.Properties.Name -contains 'kick' -and $Config.kick) {
        foreach ($p in $Config.kick.PSObject.Properties) { if ($k.Contains($p.Name) -and $null -ne $p.Value) { $k[$p.Name] = $p.Value } }
    }
    return [pscustomobject]$k
}

# 自動起動のセッションで Claude in Chrome を有効にするか（kick.chrome）。Mode: on = --chrome / off = --no-chrome / 空 = どちらも付けない。
# task（既定）: 即時実行の指定のタスクがあれば、その chrome で決める。無ければ、起こすきっかけのタスク（Candidates: 自分の doing・回答の届いたもの・着手できる ready）の
# どれかに chrome: true があれば on。手が空いたときの作業（idle）は off。無人のセッションがログイン済みのブラウザを使える範囲と、拡張機能の取り合いを減らすため
function Get-KickChromeMode {
    param($Kick, [string]$Kind, $Candidates = @(), [string]$RequestTask = '', $AllTasks = @())
    $r = { param($m, $ids) [pscustomobject]@{ Mode = $m; Tasks = @($ids) } }
    if ([string]$Kick.chrome -eq 'inherit') { return (& $r '' @()) }
    if ($Kind -eq 'idle') { return (& $r 'off' @()) }
    if ($RequestTask) {
        $t = @($AllTasks | Where-Object { $_.id -eq $RequestTask } | Select-Object -First 1)
        if ($t.Count -and $t[0].chrome) { return (& $r 'on' @($RequestTask)) }
        return (& $r 'off' @())
    }
    $ids = @($Candidates | Where-Object { $_.chrome } | ForEach-Object { $_.id } | Select-Object -Unique)
    if ($ids.Count) { return (& $r 'on' $ids) }
    return (& $r 'off' @())
}

# chrome.exe のコマンド ラインが、利用者のふだんの Chrome の本体か。子プロセス（--type=）と、試験の道具が起こした別のプロファイル・ヘッドレスは数えない
# （これらがあっても、拡張機能はつながらない）
function Test-ChromeMainCommand {
    param([string]$CommandLine)
    return -not ($CommandLine -match '--type=|--headless|--user-data-dir')
}

function Test-ChromeRunning {
    if (-not $IsWindows) { return $false }
    $sid = (Get-Process -Id $PID).SessionId   # 別の利用者の Chrome は数えない
    return @(Get-CimInstance Win32_Process -Filter "Name='chrome.exe' AND SessionId=$sid" -ErrorAction SilentlyContinue |
            Where-Object { $_.CommandLine -and (Test-ChromeMainCommand $_.CommandLine) }).Count -gt 0
}

function Find-ChromePath {
    param([string]$Configured = '')
    if ($Configured) { return $(if (Test-Path -LiteralPath $Configured) { $Configured } else { '' }) }
    $cands = @()
    foreach ($h in 'HKCU:', 'HKLM:') {
        try { $cands += [string](Get-Item -LiteralPath "$h\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\chrome.exe" -ErrorAction Stop).GetValue('') } catch { }
    }
    foreach ($r in $env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:LOCALAPPDATA) { if ($r) { $cands += (Join-Path $r 'Google\Chrome\Application\chrome.exe') } }
    foreach ($c in $cands) { if ($c -and (Test-Path -LiteralPath $c)) { return $c } }
    return ''
}

# Chrome をどうするか。running = もう動いている / disabled = kick.startChrome が false / missing = chrome.exe が無い / start = 起動する
function Get-ChromeStartPlan {
    param($Kick, [bool]$Running, [string]$Path)
    if ($Running) { return 'running' }
    if (-not $Kick.startChrome) { return 'disabled' }
    if (-not $Path) { return 'missing' }
    return 'start'
}

# Chrome が動いていなければ起動し、結果（running / disabled / missing / started / failed / unsupported。DryRun なら start）を返す。失敗しても投げない
function Start-ChromeIfNeeded {
    param($Kick, [switch]$DryRun, [int]$WaitSeconds = 30)
    if (-not $IsWindows) { return 'unsupported' }
    $path = Find-ChromePath ([string]$Kick.chromePath)
    $plan = Get-ChromeStartPlan $Kick (Test-ChromeRunning) $path
    if ($plan -ne 'start' -or $DryRun) { return $plan }
    try {
        $p = @{ FilePath = $path }
        $extra = @($Kick.chromeArgs | Where-Object { $_ } | ForEach-Object { if ("$_" -match '\s') { "`"$_`"" } else { "$_" } })
        if ($extra.Count) { $p.ArgumentList = $extra }
        Start-Process @p
        $until = (Get-Date).AddSeconds($WaitSeconds)
        while (-not (Test-ChromeRunning)) { if ((Get-Date) -ge $until) { throw "$WaitSeconds 秒待っても動き出さない" }; Start-Sleep -Milliseconds 500 }
        Start-Sleep -Seconds 5   # 拡張機能が読み込まれるのを待つ（目安。つながったかは、セッションが Chrome のツールで確かめる）
        Write-LoopLog 'chrome' "Chrome を起動した（$path $($extra -join ' ')）"
        return 'started'
    }
    catch { Write-LoopLog 'chrome' "Chrome を起動できなかった: $($_.Exception.Message)"; return 'failed' }
}

# ---- Claude Desktop への引き継ぎ（computer_use のタスク）。20261219-computer-use-handover ----
# Computer use は Claude Desktop のセッションでしか使えない。Desktop の URI スキーム claude:// で、Code の新しい下書きを開く
# （code/new: folder = 作業フォルダー、q = 最初の指示。Desktop 19.39161 の app.asar で確かめた。指示は下書きに入り、送信は利用者が押す〈推測〉）。
# Session を渡すと、CLI のセッションを Desktop に取り込む resume の URL にする（会話の文脈ごと続けるとき）
function Get-DesktopHandoverUrl {
    param([string]$Folder, [string]$Task, [string]$Session = '')
    if ($Session) { return 'claude://resume?session=' + [uri]::EscapeDataString($Session) }
    $q = [uri]::EscapeDataString("/auto-loop resume $Task")
    if (-not $Folder) { return "claude://code/new?q=$q" }
    return 'claude://code/new?folder=' + [uri]::EscapeDataString($Folder) + "&q=$q"
}

# Desktop で続けてほしい computer_use のタスク: 自分の担当で、doing（エージェントの番）か、waiting かつ wait: command（Desktop のセッションを頼んで待っている）。
# 一時停止・終わったものは除く。着手前の ready は含めない（Desktop のセッションの /auto-loop next が選ぶ）
function Get-DesktopHandoverTargets {
    param($Tasks, [string]$Me)
    return @($Tasks | Where-Object {
            $_.computerUse -and -not $_.paused -and $_.claimedBy -eq $Me -and
            ($_.status -eq 'doing' -or ($_.status -eq 'waiting' -and [string]$_.wait -eq 'command'))
        })
}

function Get-DesktopHandoverStatePath {
    param([string]$Task)
    return (Join-Path (Join-Path (Get-LoopHome) 'state/desktop-handover') "$Task.json")
}

# 前に Desktop の下書きを開いてから Hours 時間が経ったか（記録が無ければ真）。Now は試験用
function Test-DesktopHandoverDue {
    param([string]$Task, [double]$Hours = 12, [datetime]$Now = (Get-Date))
    $p = Get-DesktopHandoverStatePath $Task
    if (-not (Test-Path -LiteralPath $p)) { return $true }
    try {
        $j = Get-Content -LiteralPath $p -Raw -Encoding utf8 | ConvertFrom-Json
        $at = [datetime]::Parse([string]$j.openedAt, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind)
        return (($Now - $at).TotalHours -ge $Hours)
    }
    catch { return $true }
}

# Desktop の下書きを開き、開いた記録を書く。結果: opened / failed / unsupported（Windows 以外）。DryRun なら開かずに would を返す。失敗しても投げない
function Open-DesktopHandover {
    param([string]$Task, [string]$Url, [switch]$DryRun)
    if (-not $IsWindows) { return 'unsupported' }
    if ($DryRun) { return 'would' }
    try {
        Start-Process $Url
        $p = Get-DesktopHandoverStatePath $Task
        $dir = Split-Path -Parent $p
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        $body = [ordered]@{ task = $Task; openedAt = (Get-Date).ToString('o'); url = $Url } | ConvertTo-Json
        [IO.File]::WriteAllText($p, $body + "`n", [Text.UTF8Encoding]::new($false))
        Write-LoopLog 'desktop' "Claude Desktop の下書きを開いた（$Task）: $Url"
        return 'opened'
    }
    catch { Write-LoopLog 'desktop' "Claude Desktop を開けなかった（$Task）: $($_.Exception.Message)"; return 'failed' }
}

# セッションが担当している（この PC の進行中の印がある）タスクのうち、chrome: true のものの ID。一時停止・終わったものは除く
function Get-SessionChromeTasks {
    param($Marks, $Tasks, [string]$SessionId)
    if (-not $SessionId) { return @() }
    # 印が 0 件のときは、呼び出し側から $null が 1 つ渡る（StrictMode では $null の参照が失敗する）
    $ids = @($Marks | Where-Object { $_ -and $_.PSObject.Properties['sessionId'] -and [string]$_.sessionId -eq $SessionId } | ForEach-Object { [string]$_.task })
    return @($Tasks | Where-Object { $ids -contains $_.id -and $_.chrome -and -not $_.paused -and $_.status -notin @('done', 'dropped', 'archived') } | ForEach-Object { $_.id })
}

# Claude Code のセッションの記録（~/.claude/projects/<プロジェクト>/<ID>.jsonl）の末尾 MaxBytes バイトを行に分けて返す。
# 末尾に巨大な行があっても速いよう、バイト単位で読む（auto-resume-global の Read-SessionTail と同じ考え方）。途中から読んだときは最初の行を捨てる
function Read-SessionTailLines {
    param([string]$Path, [long]$MaxBytes = 4MB)
    $fs = [IO.FileStream]::new($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
    try {
        $start = [math]::Max([long]0, $fs.Length - $MaxBytes)
        [void]$fs.Seek($start, [IO.SeekOrigin]::Begin)
        $buf = [byte[]]::new([int]($fs.Length - $start))
        $n = 0
        while ($n -lt $buf.Length) { $k = $fs.Read($buf, $n, $buf.Length - $n); if ($k -le 0) { break }; $n += $k }
    }
    finally { $fs.Dispose() }
    [string[]]$lines = [Text.Encoding]::UTF8.GetString($buf, 0, $n).Split([char]"`n")
    if ($start -gt 0 -and $lines.Length -gt 0) { $lines = @($lines | Select-Object -Skip 1) }
    return , $lines
}

# 記録の時刻（ConvertFrom-Json が DateTime に変えたもの・ISO 8601 の文字列）を、この PC の時刻にする。読めなければ $null
function ConvertTo-LocalTime {
    param($Value)
    try {
        if ($Value -is [datetime]) { return $(if ($Value.Kind -eq [DateTimeKind]::Utc) { $Value.ToLocalTime() } else { $Value }) }
        if ($Value -is [datetimeoffset]) { return $Value.LocalDateTime }
        return [datetimeoffset]::Parse([string]$Value, [Globalization.CultureInfo]::InvariantCulture).LocalDateTime
    }
    catch { return $null }
}

# セッションが「手を動かしているか」を、最後の会話の記録から判定する（kick.ps1 の 1 台 1 セッションの数え方。依頼 20261119-autoresume-fix-idle-dashboard）。
#   empty         会話の記録が無い（起動したが何も指示されていない）
#   limit         最後が利用上限の記録（解除待ち。kick.ps1 は復帰タスクで別に見る）
#   waiting-input 最後が assistant の応答で、ツールの呼び出しが無い（利用者の入力待ち）。
#                 ただし、終わりの通知がまだ届いていないバックグラウンドのタスク（Bash の run_in_background・自動でバックグラウンドに
#                 回ったコマンド・バックグラウンドのサブエージェント）があれば、その終わりを待っている（通知で自動で続く）ので working
#                 （BackgroundTasks にその数。PendingTool も true にして、longToolMinutes まで待つ。依頼 20261205-loopkit-busy-bg-task）
#   working       最後が user の入力・ツールの結果、またはツールを呼び出し中で、BusyMinutes 分の内に記録（サブエージェントの記録を含む）が書かれた
#   stale         working の形だが、BusyMinutes 分より長く書かれていない（権限の確認待ち・異常終了など）。
#                 始まったツールの結果を待っている間（並列の一部だけ結果が返った形も含む）は、LongToolMinutes 分まで working のまま
# ツールが始まったかは、Claude Code が書く call-started の行（toolUseId つき）で見分ける。結果の無い呼び出しに call-started が 1 つも無ければ、
# まだ始まっていない（権限の確認待ちなど。NotStarted）とみなし、LongToolMinutes は使わない。すぐ終わる読み取りには call-started が付かないことが
# あるが、付かないまま終わった呼び出しは最長 10 分だった（2.1.353〜2.1.357 の 74 セッションの実測。20261223-loopkit-stale-kick-claim）。
# call-started の行が 1 つも無い記録（古い版・試験）では見分けられないので、始まっているとみなす
# 自動圧縮（compact）の要約（isCompactSummary）は user の記録の形をしているが、利用者の入力ではないので飛ばす（入力待ちの間にも圧縮は起きる）
# 利用者の入力ではない user の記録（サブエージェントの通知・isMeta など）と、サブエージェント側の記録（isSidechain）は飛ばす。
# 記録の形は Claude Code の内部形式（2026-11 時点）。版が変わったら実物に合わせて直す
# LastWrite は、本体の記録の最後の時刻つきの行（timestamp）の時刻と、サブエージェントの記録の更新時刻の遅いほう。
# 本体のファイルの更新時刻は使わない。開いているセッションは、同じ PC で別のセッションが起動するたびに、時刻の無いメタデータの行
# （last-prompt・ai-title・bridge-session など）を書き足すので、手が止まっていても更新時刻が新しくなる（2026-11-21 に実物で確かめた）。
# 時刻つきの行が無い記録（古い形・試験）は、ファイルの更新時刻を使う
function Get-SessionActivity {
    param([string]$Path, [double]$BusyMinutes = 15, [double]$LongToolMinutes = 0)
    $item = Get-Item -LiteralPath $Path -ErrorAction SilentlyContinue
    if (-not $item) { return [pscustomobject]@{ State = 'empty'; LastWrite = $null; Path = $Path; PendingTool = $false } }
    $subWrite = $null
    $sub = Join-Path $item.DirectoryName ([IO.Path]::GetFileNameWithoutExtension($item.Name))
    if (Test-Path -LiteralPath $sub) {
        $s = Get-ChildItem -LiteralPath $sub -Recurse -File -Filter '*.jsonl' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if ($s) { $subWrite = $s.LastWriteTime }
    }
    $state = 'empty'
    $stamp = $null
    $compacted = $false # 圧縮の要約を飛ばしたか
    $limitReset = $null # 最後が上限の記録のときの解除時刻（記録に無ければ $null）
    $pending = $false   # 最後が assistant のツールの呼び出しで、結果がまだ無い（ツールの実行中・権限の確認待ち）
    $lines = Read-SessionTailLines $Path
    for ($i = $lines.Count - 1; $i -ge 0; $i--) {
        $l = $lines[$i].TrimEnd("`r")
        if (-not $l.StartsWith('{')) { continue }
        try { $r = $l | ConvertFrom-Json } catch { continue }
        if (-not $stamp -and $r.PSObject.Properties['timestamp'] -and $r.timestamp) { $stamp = ConvertTo-LocalTime $r.timestamp }
        if ($r.type -notin @('user', 'assistant')) { continue }
        if ($r.PSObject.Properties['isSidechain'] -and $r.isSidechain) { continue }
        if ($r.type -eq 'user') {
            if ($r.PSObject.Properties['isMeta'] -and $r.isMeta) { continue }
            if ($r.PSObject.Properties['isCompactSummary'] -and $r.isCompactSummary) { $compacted = $true; continue }
            if ($r.PSObject.Properties['origin'] -and $r.origin -and $r.origin.PSObject.Properties['kind'] -and $r.origin.kind -ne 'human') { continue }
            $c = if ($r.message) { $r.message.content } else { $null }
            if ($c -is [string] -and $c -match '^\s*<(task-notification|system-reminder)>') { continue }
            $state = 'working'; break
        }
        # assistant
        if (($r.PSObject.Properties['apiError'] -and $r.apiError -in @('usage_limit_reached', 'model_requires_usage_credits')) -or
            ($r.PSObject.Properties['error'] -and $r.error -eq 'rate_limit')) {
            $state = 'limit'
            $li = Get-LimitRecordInfo $r; if ($li) { $limitReset = $li.ResetAt }
            break
        }
        $content = @(if ($r.message -and $r.message.PSObject.Properties['content']) { $r.message.content })
        $tool = @($content | Where-Object { $_ -and $_.PSObject.Properties['type'] -and $_.type -eq 'tool_use' })
        $state = if ($tool.Count -gt 0) { 'working' } else { 'waiting-input' }
        $pending = $tool.Count -gt 0
        break
    }
    if ($state -eq 'empty' -and $compacted) { $state = 'working' }   # 要約より前の会話が読めない。止まっているとは言えない
    $bgCount = 0
    if ($state -eq 'waiting-input') {
        $bg = @(Get-PendingBackgroundTasks $lines)
        # セッションのプロセスが終わっていれば、バックグラウンドのタスクも一緒に終わっている（通知は次に開いたときに stopped で届く）
        if ($bg.Count -gt 0 -and (Test-ClaudeSessionRunning -SessionId $item.BaseName -SessionsDir (Join-Path (Split-Path (Split-Path $item.DirectoryName)) 'sessions'))) {
            $state = 'working'; $pending = $true; $bgCount = $bg.Count
        }
    }
    $lastWrite = if ($stamp) { $stamp } else { $item.LastWriteTime }
    if ($subWrite -and $subWrite -gt $lastWrite) { $lastWrite = $subWrite }
    $quietMin = ((Get-Date) - $lastWrite).TotalMinutes
    $openTool = $pending; $notStarted = $false
    if ($state -eq 'working' -and $quietMin -gt $BusyMinutes) {
        # 結果の無いツールの呼び出しが残っていなければ、ツールの実行中ではなく、Claude の応答が返らないまま止まっている（API のリクエストで固まったなど）
        if ($bgCount -eq 0) {
            $ot = Get-OpenToolState $lines
            if ($ot -ne 'none') { $openTool = $true; $pending = $true }
            $notStarted = $ot -eq 'not-started'
        }
        # ツールの実行中は LongToolMinutes まで待つ（試験などの長い実行を、止まっているとみなさない）
        $limitMin = if ($openTool -and -not $notStarted -and $LongToolMinutes -gt $BusyMinutes) { $LongToolMinutes } else { $BusyMinutes }
        if ($quietMin -gt $limitMin) { $state = 'stale' }
    }
    return [pscustomobject]@{ State = $state; LastWrite = $lastWrite; Path = $Path; PendingTool = $pending; OpenTool = $openTool; NotStarted = $notStarted; BackgroundTasks = $bgCount; LimitResetAt = $limitReset }
}

# セッションの記録（行の配列）に、結果（tool_result）がまだ無いツールの呼び出し（tool_use）が残っているか。サブエージェント側の記録は見ない。
# 戻り値: none（残っていない）/ running（始まったものがある。見分けられないときも）/ not-started（どれも call-started が無い。権限の確認待ちなど）
function Get-OpenToolState {
    param([string[]]$Lines)
    $open = @{}; $started = @{}
    foreach ($l in $Lines) {
        $isStart = $l.Contains('"call-started"')
        if (-not ($isStart -or $l.Contains('"tool_use"') -or $l.Contains('"tool_result"'))) { continue }
        try { $r = $l.TrimEnd("`r") | ConvertFrom-Json } catch { continue }
        if ($isStart -and $r.type -eq 'call-started') { if ($r.PSObject.Properties['toolUseId']) { $started[[string]$r.toolUseId] = $true }; continue }
        if ($r.type -notin @('user', 'assistant')) { continue }
        if ($r.PSObject.Properties['isSidechain'] -and $r.isSidechain) { continue }
        if (-not ($r.PSObject.Properties['message'] -and $r.message -and $r.message.PSObject.Properties['content'])) { continue }
        foreach ($b in @($r.message.content)) {
            if (-not $b -or $b -is [string] -or -not $b.PSObject.Properties['type']) { continue }
            if ($b.type -eq 'tool_use' -and $b.PSObject.Properties['id']) { $open[[string]$b.id] = $true }
            elseif ($b.type -eq 'tool_result' -and $b.PSObject.Properties['tool_use_id']) { $open.Remove([string]$b.tool_use_id) }
        }
    }
    if ($open.Count -eq 0) { return 'none' }
    if ($started.Count -gt 0 -and @($open.Keys | Where-Object { $started.ContainsKey($_) }).Count -eq 0) { return 'not-started' }
    return 'running'
}

# セッションの Claude Code のプロセスが動いているか。Claude Code は動いている間 ~/.claude/sessions/<pid>.json（pid・sessionId）を置く
# （2.1.x。2026-12-10 に実物で確かめた）。その置き場所が無い（古い版・試験）ときは、確かめられないので動いているとみなす
function Test-ClaudeSessionRunning {
    param([string]$SessionId, [string]$SessionsDir)
    if (-not $SessionsDir -or -not (Test-Path -LiteralPath $SessionsDir)) { return $true }
    foreach ($f in @(Get-ChildItem -LiteralPath $SessionsDir -Filter '*.json' -File -ErrorAction SilentlyContinue)) {
        try { $j = [IO.File]::ReadAllText($f.FullName) | ConvertFrom-Json } catch { continue }
        if (-not ($j.PSObject.Properties['sessionId'] -and [string]$j.sessionId -eq $SessionId)) { continue }
        $procId = if ($j.PSObject.Properties['pid']) { [int]$j.pid } else { 0 }
        $p = if ($procId -gt 0) { Get-Process -Id $procId -ErrorAction SilentlyContinue } else { $null }
        $exited = $false; if ($p) { try { $exited = $p.HasExited } catch { } }
        if ($p -and -not $exited) { return $true }
    }
    return $false
}

# セッションの記録（行の配列）から、起動したが終わりの通知がまだ届いていないバックグラウンドのタスクの ID を返す。
#   起動: ツールの結果（user の記録）の toolUseResult.backgroundTaskId（Bash の run_in_background・自動でバックグラウンドに回ったコマンド）、
#         または toolUseResult.isAsync と agentId（バックグラウンドのサブエージェント）
#   終わり: <task-notification> の <task-id>（user の記録・queued_command の添付・queue-operation のどれでもよい。状態 completed・failed・stopped など）
# 記録の形は Claude Code の内部形式（2.1.x。2026-12-10 に実物で確かめた）。読んだ末尾より前に起動したものは見ない
function Get-PendingBackgroundTasks {
    param([string[]]$Lines)
    $launched = [ordered]@{}
    $done = @{}
    foreach ($l in $Lines) {
        if ($l.Contains('<task-id>')) {
            foreach ($m in [regex]::Matches($l, '<task-id>([^<\\]+)</task-id>')) { $done[$m.Groups[1].Value] = $true }
        }
        if (-not $l.Contains('"toolUseResult"')) { continue }
        if (-not ($l.Contains('"backgroundTaskId"') -or $l.Contains('"isAsync":true'))) { continue }
        try { $r = $l.TrimEnd("`r") | ConvertFrom-Json } catch { continue }
        if ($r.PSObject.Properties['isSidechain'] -and $r.isSidechain) { continue }
        $t = if ($r.PSObject.Properties['toolUseResult']) { $r.toolUseResult } else { $null }
        if (-not $t -or $t -is [string]) { continue }
        if ($t.PSObject.Properties['backgroundTaskId'] -and $t.backgroundTaskId) { $launched[[string]$t.backgroundTaskId] = $true }
        elseif ($t.PSObject.Properties['isAsync'] -and $t.isAsync -and $t.PSObject.Properties['agentId'] -and $t.agentId) { $launched[[string]$t.agentId] = $true }
    }
    return @($launched.Keys | Where-Object { -not $done.ContainsKey($_) })
}

# この PC で「手を動かしている」セッションを数える。BusyMinutes 分の内に書かれた記録（本体かサブエージェント）だけを読む。
# 戻り値の Working が 1 件以上なら、ほかのセッションが動いている。Idle は数えなかったもの（入力待ちなど）の内訳
function Get-BusySessions {
    param([string]$ProjectsDir, [double]$BusyMinutes = 15, [string[]]$ExcludeSessionIds = @(), [double]$LongToolMinutes = 0)
    $working = @(); $idle = @()
    if (-not (Test-Path -LiteralPath $ProjectsDir)) { return [pscustomobject]@{ Working = $working; Idle = $idle } }
    $cutoff = (Get-Date).AddMinutes(-[math]::Max($BusyMinutes, $LongToolMinutes))
    $seen = @{}
    foreach ($d in @(Get-ChildItem -LiteralPath $ProjectsDir -Directory -ErrorAction SilentlyContinue)) {
        foreach ($f in @(Get-ChildItem -LiteralPath $d.FullName -Recurse -File -Filter '*.jsonl' -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -gt $cutoff })) {
            # サブエージェントの記録（<ID>/subagents/....jsonl）なら、本体の <ID>.jsonl を見る
            $main = $f.FullName
            $rel = $f.FullName.Substring($d.FullName.Length).TrimStart('\', '/')
            $first = ($rel -split '[\\/]')[0]
            if ($rel -ne $f.Name) { $main = Join-Path $d.FullName "$first.jsonl" }
            $sid = [IO.Path]::GetFileNameWithoutExtension($main)
            if ($seen.ContainsKey($main) -or $sid -in $ExcludeSessionIds) { continue }
            $seen[$main] = $true
            $a = Get-SessionActivity -Path $main -BusyMinutes $BusyMinutes -LongToolMinutes $LongToolMinutes
            $row = [pscustomobject]@{ SessionId = $sid; Project = $d.Name; State = $a.State; LastWrite = $a.LastWrite }
            if ($a.State -eq 'working') { $working += $row } else { $idle += $row }
        }
    }
    return [pscustomobject]@{ Working = $working; Idle = $idle }
}

# 記録の timestamp（ローカル時刻）。無い・読めなければ $null
function Get-RecordTime {
    param($Record)
    if (-not ($Record.PSObject.Properties['timestamp'] -and $Record.timestamp)) { return $null }
    # ConvertFrom-Json が DateTime（UTC）に変えた値を [string] にすると、タイムゾーンが落ちてローカル時刻と読み違える
    return ConvertTo-LocalTime $Record.timestamp
}

# セッションの記録の 1 行が利用上限の記録か（auto-resume-global の Test-LimitRecord と同じ判定）。上限なら次を、違えば $null を返す。
#   apiError が usage_limit_reached / model_requires_usage_credits、または error が rate_limit で解除時刻のあるもの（無いものは一時的な 429）
#   ResetAt: 解除時刻（ローカル。記録に無ければ $null）/ Kind: rateLimitType（無ければ apiError）/ At: 記録の timestamp（無ければ $null）
function Get-LimitRecordInfo {
    param($Record)
    if (-not $Record -or $Record.type -ne 'assistant') { return $null }
    $byApi = [bool]($Record.PSObject.Properties['apiError'] -and $Record.apiError -in @('usage_limit_reached', 'model_requires_usage_credits'))
    $byRate = [bool]($Record.PSObject.Properties['error'] -and $Record.error -eq 'rate_limit')
    if (-not ($byApi -or $byRate)) { return $null }
    $infos = @()
    if ($Record.PSObject.Properties['apiErrorParams'] -and $Record.apiErrorParams -and $Record.apiErrorParams.PSObject.Properties['rate_limit_info']) { $infos += $Record.apiErrorParams.rate_limit_info }
    if ($Record.PSObject.Properties['quotaLimits'] -and $Record.quotaLimits) { $infos += $Record.quotaLimits }
    $info = @($infos | Where-Object { $_ -and $_.PSObject.Properties['resetsAt'] -and $_.resetsAt } | Select-Object -First 1)
    if (-not $byApi -and $info.Count -eq 0) { return $null }
    $reset = $null; $kind = ''
    if ($info.Count -gt 0) {
        try { $reset = [DateTimeOffset]::FromUnixTimeSeconds([long]$info[0].resetsAt).LocalDateTime } catch { }
        if ($info[0].PSObject.Properties['rateLimitType']) { $kind = [string]$info[0].rateLimitType }
    }
    if (-not $kind) { $kind = if ($byApi) { [string]$Record.apiError } else { 'rate_limit' } }
    return [pscustomobject]@{ ResetAt = $reset; Kind = $kind; At = (Get-RecordTime $Record) }
}

# セッションの記録から「まだ解除されていない利用上限」を探す（kick.ps1 の 4.。依頼 20261119-kick-limit-from-records）。
# 復帰タスク（auto-resume-global）が無くても、上限で止まっているときに起こさないために使う。
#   1. LookbackHours 時間の内に書かれた記録（本体・サブエージェント）のうち、resetsAt を含むものだけを読み、上限の記録を探す
#   2. resetsAt + MarginMinutes が Now より先のものを候補にする（resetsAt の無い上限は、解除時刻が分からないので使わない）
#   3. 上限はアカウント単位なので、どの記録でも、上限の記録より後に普通の assistant の応答があれば、解除済みとみなして捨てる
#      （上限のあとに利用者が入力しただけ・また上限、なら解除されていない）
#   4. 残ったうち、解除時刻が最も遅いものを返す（ResetAt・Kind・At・SessionId・Project）。無ければ $null
# 記録の形は Claude Code の内部形式（2026-11 時点）。版が変わったら実物に合わせて直す
function Find-PendingLimit {
    param([string]$ProjectsDir, [double]$LookbackHours = 170, [double]$MarginMinutes = 3, [datetime]$Now = (Get-Date))
    if (-not (Test-Path -LiteralPath $ProjectsDir)) { return $null }
    $rootDir = (Get-Item -LiteralPath $ProjectsDir).FullName
    $files = @(Get-ChildItem -LiteralPath $rootDir -Recurse -File -Filter '*.jsonl' -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -gt $Now.AddHours(-$LookbackHours) })
    if ($files.Count -eq 0) { return $null }
    # 末尾（Read-SessionTailLines の 4MB）だけを読み、行は -like / -match でまとめて絞る
    # （ファイル全体の Select-String・1 行ずつの比較は、この PC の 1 週間分 440MB で 5〜7 秒かかった）
    $cands = @()
    foreach ($f in $files) {
        $hits = @(@((Read-SessionTailLines $f.FullName) -like '*"resetsAt"*') -match '"(apiError|error)"\s*:\s*"(usage_limit_reached|model_requires_usage_credits|rate_limit)"')
        if ($hits.Count -eq 0) { continue }
        $path = $f.FullName
        $parts = @($path.Substring($rootDir.Length).TrimStart('\', '/') -split '[\\/]')
        $sid = if ($parts.Count -ge 3) { $parts[1] } else { [IO.Path]::GetFileNameWithoutExtension($path) }   # サブエージェントの記録なら本体の ID
        foreach ($l in $hits) {
            $l = $l.TrimEnd("`r")
            if (-not $l.StartsWith('{')) { continue }
            try { $r = $l | ConvertFrom-Json } catch { continue }
            $li = Get-LimitRecordInfo $r
            if (-not $li -or -not $li.ResetAt -or $li.ResetAt.AddMinutes($MarginMinutes) -le $Now) { continue }
            $cands += [pscustomobject]@{ ResetAt = $li.ResetAt; Kind = $li.Kind; At = $li.At; SessionId = $sid; Project = $parts[0] }
        }
    }
    if ($cands.Count -eq 0) { return $null }
    # 3. 上限の記録より後の普通の応答。最も早い上限の記録より後に書かれたファイルだけを、末尾から読む
    $known = @($cands | Where-Object { $_.At } | ForEach-Object { $_.At })
    $lastOk = $null
    if ($known.Count -gt 0) {
        $earliest = ($known | Measure-Object -Minimum).Minimum
        foreach ($f in @($files | Where-Object { $_.LastWriteTime -gt $earliest })) {
            $lines = @((Read-SessionTailLines $f.FullName) -like '*"assistant"*')
            for ($i = $lines.Count - 1; $i -ge 0; $i--) {
                $l = $lines[$i].TrimEnd("`r")
                if (-not $l.StartsWith('{')) { continue }
                try { $r = $l | ConvertFrom-Json } catch { continue }
                if ($r.type -ne 'assistant') { continue }
                if (($r.PSObject.Properties['apiError'] -and $r.apiError) -or ($r.PSObject.Properties['error'] -and $r.error) -or ($r.PSObject.Properties['isApiErrorMessage'] -and $r.isApiErrorMessage)) { continue }
                $t = Get-RecordTime $r
                if ($t) { if (-not $lastOk -or $t -gt $lastOk) { $lastOk = $t }; break }   # このファイルの最後の普通の応答だけを見ればよい
            }
        }
    }
    $pending = @($cands | Where-Object { -not ($lastOk -and $_.At -and $lastOk -gt $_.At) })
    if ($pending.Count -eq 0) { return $null }
    return ($pending | Sort-Object ResetAt -Descending | Select-Object -First 1)
}

# セッションの記録から、週の上限（rateLimitType が seven_day で始まる）の解除時刻を探す。Since より後に書かれた記録だけを読む。
# 見つかった中で最も遅い解除時刻（ローカル時刻）を返す。無ければ $null。記録の形は Claude Code の内部形式（2026-11 時点）
function Find-WeeklyResetFromTranscripts {
    param([string]$ProjectsDir, [datetime]$Since)
    if (-not (Test-Path -LiteralPath $ProjectsDir)) { return $null }
    $files = @(Get-ChildItem -LiteralPath $ProjectsDir -Recurse -File -Filter '*.jsonl' -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -gt $Since })
    if ($files.Count -eq 0) { return $null }
    $latest = $null
    foreach ($m in @($files | Select-String -Pattern '\{[^{}]*"rateLimitType"\s*:\s*"seven_day[^"]*"[^{}]*\}' -AllMatches -ErrorAction SilentlyContinue)) {
        foreach ($x in $m.Matches) {
            $r = [regex]::Match($x.Value, '"resetsAt"\s*:\s*(\d+)')
            if (-not $r.Success) { continue }
            $t = [DateTimeOffset]::FromUnixTimeSeconds([long]$r.Groups[1].Value).LocalDateTime
            if (-not $latest -or $t -gt $latest) { $latest = $t }
        }
    }
    return $latest
}

# セッションの記録から、直近の上限の窓（5 時間・週）を集める（ダッシュボードの帯。20261121-dashboard-improve）。
# rateLimitType が five_hour → 'five_hour'、seven_day で始まる（seven_day_overage_included など）→ 'seven_day'。種類と解除時刻ごとに 1 件にまとめ、
# 解除時刻が Since より後のものを、解除時刻の古い順に最大 Max 件返す。startsAt は解除時刻から窓の長さを引いた推定（窓の始まりは記録に無い）。
# hit は、その窓で上限に当たった（status が rejected の）記録があったか。Since（FilesSince があればそれ）より後に書かれた記録だけを読む
function Find-LimitWindows {
    param([string]$ProjectsDir, [datetime]$Since, [int]$Max = 30, [Nullable[datetime]]$FilesSince = $null)
    if (-not $ProjectsDir -or -not (Test-Path -LiteralPath $ProjectsDir)) { return @() }
    $fs = if ($null -ne $FilesSince -and $FilesSince -gt $Since) { $FilesSince } else { $Since }
    $files = @(Get-ChildItem -LiteralPath $ProjectsDir -Recurse -File -Filter '*.jsonl' -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -gt $fs })
    if ($files.Count -eq 0) { return @() }
    $sinceUnix = ([DateTimeOffset]$Since).ToUnixTimeSeconds()
    $byKey = @{}
    foreach ($m in @($files | Select-String -Pattern '\{[^{}]*"rateLimitType"\s*:\s*"(five_hour|seven_day)[^"]*"[^{}]*\}' -AllMatches -ErrorAction SilentlyContinue)) {
        foreach ($x in $m.Matches) {
            $r = [regex]::Match($x.Value, '"resetsAt"\s*:\s*(\d+)')
            if (-not $r.Success) { continue }
            $reset = [long]$r.Groups[1].Value
            if ($reset -le $sinceUnix) { continue }
            $kind = if ($x.Groups[1].Value -eq 'five_hour') { 'five_hour' } else { 'seven_day' }
            $hit = $x.Value -match '"status"\s*:\s*"rejected"'
            $key = "$kind/$reset"
            if ($byKey.ContainsKey($key)) { if ($hit) { $byKey[$key].Hit = $true } }
            else { $byKey[$key] = @{ Kind = $kind; Reset = $reset; Hit = $hit } }
        }
    }
    $fmt = 'yyyy-MM-ddTHH:mm:sszzz'
    return @($byKey.Values | Sort-Object { $_.Reset }, { $_.Kind } | Select-Object -Last $Max | ForEach-Object {
            $resetAt = [DateTimeOffset]::FromUnixTimeSeconds($_.Reset).ToLocalTime()
            $len = if ($_.Kind -eq 'five_hour') { [TimeSpan]::FromHours(5) } else { [TimeSpan]::FromDays(7) }
            [ordered]@{ kind = $_.Kind; startsAt = $resetAt.Subtract($len).ToString($fmt); resetsAt = $resetAt.ToString($fmt); hit = [bool]$_.Hit }
        })
}

# 上限の窓を、前回の結果（state/kick-limits.json）に、前回から書かれた記録の分だけを足して返す（記録の全部を毎回読むと数十秒かかるため）。
# セッションの記録（Find-LimitWindows）は上限に近づいた窓しか出ないので、ステータスラインが見た窓（Read-UsageWindows と、いまの
# usage.json）も足す。5 時間・週とも同じ経路で、PC の表の利用率（usage）と同じ窓になる（20261128-limit-band-fix）。
# 1 件 = kind・startsAt（解除時刻 − 窓の長さの推定）・resetsAt・hit（上限に当たった。記録の rejected か、peak が 100 以上）・peak（ステータスラインが見た最大の %。無ければ載せない）。
# 解除時刻が Days 日より前のものは捨てる。NoSave なら結果を保存しない（DryRun）。UsageWindows を渡せば、ステータスラインの窓はそれだけを使う（試験用）
function Update-LimitWindows {
    param([string]$ProjectsDir, [int]$Days = 7, [switch]$NoSave, $UsageWindows = $null)
    $file = Join-Path (Get-LoopHome) 'state/kick-limits.json'
    $now = [datetime]::Now
    $since = $now.AddDays(-$Days)
    $fmt = 'yyyy-MM-ddTHH:mm:sszzz'
    $norm = {
        param($w)
        $o = [ordered]@{ kind = [string]$w.kind; startsAt = (ConvertTo-IsoText $w.startsAt); resetsAt = (ConvertTo-IsoText $w.resetsAt); hit = [bool]$w.hit }
        if ($w.PSObject.Properties['peak'] -and $null -ne $w.peak) { $o.peak = [double]$w.peak }
        return $o
    }
    $prev = @(); $filesSince = $null
    if (Test-Path -LiteralPath $file) {
        try {
            $c = Read-LoopText $file | ConvertFrom-Json
            $filesSince = [datetimeoffset]::Parse([string]$c.scannedAt).LocalDateTime.AddMinutes(-5)   # 書き込みの途中だった記録を取りこぼさないよう、少し重ねる
            $prev = @($c.windows | Where-Object { $_ } | ForEach-Object { & $norm $_ })
        }
        catch { $prev = @(); $filesSince = $null }
    }
    $new = @(Find-LimitWindows -ProjectsDir $ProjectsDir -Since $since -FilesSince $filesSince)
    if ($null -eq $UsageWindows) { $UsageWindows = @(Read-UsageWindows) + @(ConvertTo-UsageWindowList (Read-UsageSnapshot)) }
    $fromUsage = @(foreach ($u in @($UsageWindows | Where-Object { $_ })) {
            try { $r = [datetimeoffset]::Parse([string](ConvertTo-IsoText $u.resetsAt)) } catch { continue }
            $len = if ($u.kind -eq 'five_hour') { [TimeSpan]::FromHours(5) } else { [TimeSpan]::FromDays(7) }
            $o = [ordered]@{ kind = [string]$u.kind; startsAt = $r.Subtract($len).ToString($fmt); resetsAt = $r.ToString($fmt); hit = ($null -ne $u.peak -and [double]$u.peak -ge 100) }
            if ($null -ne $u.peak) { $o.peak = [double]$u.peak }
            $o
        })
    $byKey = [ordered]@{}
    foreach ($w in @($prev + $new + $fromUsage)) {
        if ($w.kind -notin @('five_hour', 'seven_day')) { continue }
        try { if ([datetimeoffset]::Parse($w.resetsAt).LocalDateTime -le $since) { continue } } catch { continue }
        $key = "$($w.kind)/$([datetimeoffset]::Parse($w.resetsAt).ToUnixTimeSeconds())"
        if (-not $byKey.Contains($key)) { $byKey[$key] = $w; continue }
        $e = $byKey[$key]
        if ($w.hit) { $e.hit = $true }
        if ($w.Contains('peak') -and (-not $e.Contains('peak') -or [double]$w.peak -gt [double]$e.peak)) { $e.peak = [double]$w.peak }
    }
    # 5 時間の窓は 7 日で最大 34 本ほど。週の窓と合わせて収まる数にする
    $list = @($byKey.Values | Sort-Object { [datetimeoffset]::Parse($_.resetsAt) }, { $_.kind } | Select-Object -Last 60)
    if (-not $NoSave) {
        New-Item -ItemType Directory -Force (Split-Path -Parent $file) | Out-Null
        Write-LoopText $file ((@{ scannedAt = $now.ToString($fmt); windows = $list } | ConvertTo-Json -Depth 4) + "`n")
    }
    return $list
}
# 'Thu 08:00' のような書き方を、直近の過去のその曜日・時刻（DateTime）にする。読めなければ $null
function ConvertFrom-WeeklyText {
    param([string]$Text, [datetime]$Now = (Get-Date))
    $days = @{ sun = 0; mon = 1; tue = 2; wed = 3; thu = 4; fri = 5; sat = 6; '日' = 0; '月' = 1; '火' = 2; '水' = 3; '木' = 4; '金' = 5; '土' = 6 }
    $m = [regex]::Match($Text.Trim().ToLowerInvariant(), '^(sun|mon|tue|wed|thu|fri|sat|日|月|火|水|木|金|土)\S*\s+(\d{1,2}):(\d{2})$')
    if (-not $m.Success) { return $null }
    $dow = $days[$m.Groups[1].Value]
    $t = $Now.Date.AddHours([int]$m.Groups[2].Value).AddMinutes([int]$m.Groups[3].Value)
    $diff = ([int]$t.DayOfWeek - $dow + 7) % 7
    $t = $t.AddDays(-$diff)
    if ($t -gt $Now) { $t = $t.AddDays(-7) }
    return $t
}

# 解除時刻（過去でも未来でもよい）から、Now 以降で最初の「解除時刻 + OffsetMinutes」を、7 日刻みで求める
function Get-NextWeeklySlot {
    param([datetime]$ResetAt, [int]$OffsetMinutes = 6, [datetime]$Now = (Get-Date))
    $t = $ResetAt.AddMinutes($OffsetMinutes)
    while ($t -le $Now) { $t = $t.AddDays(7) }
    while ($t.AddDays(-7) -gt $Now) { $t = $t.AddDays(-7) }
    return $t
}

# 自動起動のタスク（タスク スケジューラ）の XML。
#   Kind 'main'  : AutoLoopKick。ログオン時・スリープ復帰時の 3 分後。IntervalMinutes > 0 なら、その分ごとにも
#   Kind 'weekly': AutoLoopKickWeekly。WeeklyAt の曜日・時刻に毎週。PC を起こす（WakeToRun）
#   Kind 'poll'  : AutoLoopKickPoll。IntervalMinutes 分ごとに kick-poll.ps1（KickScript に渡す）。PC は起こさない
#   Kind 'check' : AutoLoopKickCheck。At に 1 回だけ。PC を起こす（WakeToRun）。-Trigger check。次の時刻は Sync-CheckWakeTask が登録し直す
function New-KickTaskXml {
    param([ValidateSet('main', 'weekly', 'poll', 'check')][string]$Kind, [string]$KickScript, [string]$Shell, [string]$User, [int]$IntervalMinutes = 0, [datetime]$WeeklyAt, [datetime]$At)
    $esc = { param($s) [Security.SecurityElement]::Escape([string]$s) }
    $trigger = if ($Kind -in @('weekly', 'check')) { $Kind } else { '' }
    $argsText = "--headless `"$Shell`" -NoProfile -ExecutionPolicy Bypass -File `"$KickScript`"$(if ($trigger) { " -Trigger $trigger" })"
    $u = & $esc $User
    $triggers = ''
    $desc = ''
    $wake = 'false'
    if ($Kind -eq 'main') {
        $desc = "auto-loop: 起動時・スリープ解除時$(if ($IntervalMinutes -gt 0) { "と $IntervalMinutes 分ごと" })に、やることがあれば Claude Code のセッションを起こす ($KickScript)"
        $triggers = @"
    <LogonTrigger>
      <Enabled>true</Enabled>
      <UserId>$u</UserId>
      <Delay>PT3M</Delay>
    </LogonTrigger>
    <EventTrigger>
      <Enabled>true</Enabled>
      <Subscription>&lt;QueryList&gt;&lt;Query Id="0" Path="System"&gt;&lt;Select Path="System"&gt;*[System[Provider[@Name='Microsoft-Windows-Power-Troubleshooter'] and EventID=1]]&lt;/Select&gt;&lt;/Query&gt;&lt;/QueryList&gt;</Subscription>
      <Delay>PT3M</Delay>
    </EventTrigger>
"@
        if ($IntervalMinutes -gt 0) {
            $start = (Get-Date).AddMinutes($IntervalMinutes).ToString('yyyy-MM-ddTHH:mm:00')
            $triggers += @"
    <TimeTrigger>
      <Repetition>
        <Interval>PT$($IntervalMinutes)M</Interval>
        <StopAtDurationEnd>false</StopAtDurationEnd>
      </Repetition>
      <StartBoundary>$start</StartBoundary>
      <Enabled>true</Enabled>
    </TimeTrigger>
"@
        }
    }
    elseif ($Kind -eq 'poll') {
        $desc = "auto-loop: $IntervalMinutes 分ごとに、ダッシュボードの即時実行の印を見に行く ($KickScript)"
        $start = (Get-Date).AddMinutes(1).ToString('yyyy-MM-ddTHH:mm:00')
        $triggers = @"
    <TimeTrigger>
      <Repetition>
        <Interval>PT$([math]::Max(1, $IntervalMinutes))M</Interval>
        <StopAtDurationEnd>false</StopAtDurationEnd>
      </Repetition>
      <StartBoundary>$start</StartBoundary>
      <Enabled>true</Enabled>
    </TimeTrigger>
"@
    }
    elseif ($Kind -eq 'check') {
        $desc = "auto-loop: 確認の復帰。この時刻に PC を起こし、やることがあれば Claude Code のセッションを起こす（無ければ何もせず、PC は Windows の設定どおりまた眠る）。次の時刻は kick.ps1・kick-poll.ps1 が登録し直す ($KickScript)"
        $wake = 'true'
        $triggers = @"
    <TimeTrigger>
      <StartBoundary>$($At.ToString('yyyy-MM-ddTHH:mm:00'))</StartBoundary>
      <Enabled>true</Enabled>
    </TimeTrigger>
"@
    }
    else {
        $desc = "auto-loop: 週の上限の解除時刻（の 6 分後）に毎週 PC を起こし、やることがあれば Claude Code のセッションを起こす ($KickScript)"
        $wake = 'true'
        $triggers = @"
    <CalendarTrigger>
      <StartBoundary>$($WeeklyAt.ToString('yyyy-MM-ddTHH:mm:00'))</StartBoundary>
      <Enabled>true</Enabled>
      <ScheduleByWeek>
        <DaysOfWeek><$($WeeklyAt.DayOfWeek) /></DaysOfWeek>
        <WeeksInterval>1</WeeksInterval>
      </ScheduleByWeek>
    </CalendarTrigger>
"@
    }
    return @"
<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.4" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <RegistrationInfo>
    <Description>$(& $esc $desc)</Description>
  </RegistrationInfo>
  <Triggers>
$triggers  </Triggers>
  <Principals>
    <Principal id="Author">
      <UserId>$u</UserId>
      <LogonType>InteractiveToken</LogonType>
      <RunLevel>LeastPrivilege</RunLevel>
    </Principal>
  </Principals>
  <Settings>
    <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>
    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>
    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
    <StartWhenAvailable>true</StartWhenAvailable>
    <RunOnlyIfNetworkAvailable>false</RunOnlyIfNetworkAvailable>
    <WakeToRun>$wake</WakeToRun>
    <ExecutionTimeLimit>PT10M</ExecutionTimeLimit>
    <Enabled>true</Enabled>
  </Settings>
  <Actions Context="Author">
    <Exec>
      <Command>conhost.exe</Command>
      <Arguments>$(& $esc $argsText)</Arguments>
    </Exec>
  </Actions>
</Task>
"@
}

# 週の解除時刻を決める（kick.weeklyResetAt があればそれ、無ければ記録から）。結果は state/kick-weekly.json に残し、
# 次からは前に調べた時刻より後に書かれた記録だけを読む（初回は 14 日分）。戻り値: ResetAt（$null なら不明）・Source
function Resolve-WeeklyReset {
    param($Kick, [string]$ProjectsDir, [switch]$NoSave)
    $file = Join-Path (Get-LoopHome) 'state/kick-weekly.json'
    $st = [ordered]@{ resetAt = ''; source = ''; scannedAt = ''; taskAt = '' }
    if (Test-Path -LiteralPath $file) {
        try { $o = [IO.File]::ReadAllText($file, $script:Utf8NoBom) | ConvertFrom-Json; foreach ($p in $o.PSObject.Properties) { if ($st.Contains($p.Name)) { $st[$p.Name] = [string]$p.Value } } } catch { }
    }
    $now = Get-Date
    $reset = $null; $source = ''
    if ([string]$Kick.weeklyResetAt) {
        $reset = ConvertFrom-WeeklyText ([string]$Kick.weeklyResetAt) $now
        $source = "設定 kick.weeklyResetAt = $($Kick.weeklyResetAt)"
    }
    else {
        $since = $now.AddDays(-14)
        if ($st.scannedAt) { try { $since = [datetimeoffset]::Parse($st.scannedAt).LocalDateTime.AddMinutes(-1) } catch { } }
        $found = Find-WeeklyResetFromTranscripts -ProjectsDir $ProjectsDir -Since $since
        $prev = $null
        if ($st.resetAt) { try { $prev = [datetimeoffset]::Parse($st.resetAt).LocalDateTime } catch { } }
        $reset = if ($found -and (-not $prev -or $found -gt $prev)) { $found } else { $prev }
        $source = 'セッションの記録の週の上限（resetsAt）'
        $st.scannedAt = Get-NowIso
    }
    if ($reset) { $st.resetAt = $reset.ToString('yyyy-MM-ddTHH:mm:sszzz'); $st.source = $source }
    if (-not $NoSave) {
        New-Item -ItemType Directory -Force (Split-Path -Parent $file) | Out-Null
        Write-LoopText $file (([pscustomobject]$st) | ConvertTo-Json)
    }
    return [pscustomobject]@{ ResetAt = $reset; Source = $source; TaskAt = $st.taskAt; StateFile = $file }
}

# PC の状況を、指令リポジトリの state/pcs/<agentId>.json に書く（ダッシュボードが読む）。
# 中身（updatedAt を除く）が前と同じで、前に書いてから EveryMinutes 分たっていなければ、何もしない。
# ほかの書き手（kick-poll.ps1 の Update-PcSleep・Update-PcRunning、前回の kick.ps1 の即時実行の結果）のキーは、$Status に無ければ既存のファイルから引き継ぐ（$script:PcStatusCarryKeys）。
#   引き継がないと、書き直すたびに lastSleep が消え、次の見回りが同じスリープを書き直して、そのときの usage を usageBefore に写してしまう（20261210-sleep-usage-before）
# このファイルだけをコミットし（ほかのセッションの書きかけを巻き込まない）、作業ツリーにほかの変更が無いときだけ push する。
# 認証情報・パス・セッションの中身は書かない。戻り値: 'written-pushed' / 'written-local' / 'unchanged' / 'off' / 'failed: …'
$script:PcStatusCarryKeys = @('lastSleep', 'running', 'lastRequest', 'sleepState', 'nextWake')

function Write-PcStatus {
    param($Config, [hashtable]$Status, [double]$EveryMinutes = 60)
    if ($EveryMinutes -le 0) { return 'off' }
    $repo = [string]$Config.controlRepoPath
    if (-not $repo -or -not (Test-Path -LiteralPath $repo)) { return 'failed: 指令リポジトリが無い' }
    $id = [string]$Config.agentId
    $rel = "state/pcs/$id.json"
    $file = Join-Path $repo $rel
    $now = Get-NowIso
    $body = [ordered]@{ agentId = $id; pc = [Environment]::MachineName; updatedAt = $now }
    foreach ($k in ($Status.Keys | Sort-Object)) { $body[$k] = $Status[$k] }
    # 書く中身は JObject で組む（引き継ぐ値の時刻の文字列を、PowerShell の日付に変えずにそのまま写すため）
    $doc = Read-JsonKeepText (([pscustomobject]$body) | ConvertTo-Json -Depth 5)
    if (Test-Path -LiteralPath $file) {
        try {
            $prev = Read-JsonKeepText ([IO.File]::ReadAllText($file, $script:Utf8NoBom))
            if ($prev -is [Newtonsoft.Json.Linq.JObject]) {
                foreach ($k in $script:PcStatusCarryKeys) {
                    if (-not $Status.ContainsKey($k) -and $null -ne $prev[$k]) { $doc[$k] = $prev[$k].DeepClone() }
                }
            }
        }
        catch { }
    }
    $text = $doc.ToString([Newtonsoft.Json.Formatting]::Indented) -replace "`r`n", "`n"
    # 比べるときはキーを並べ替える（PowerShell 7.1 の ConvertFrom-Json -AsHashtable は順序を保たない）
    $canon = $null
    $canon = {
        param($v)
        if ($v -is [System.Collections.IDictionary]) {
            $o = [ordered]@{}
            foreach ($k in (@($v.Keys) | Sort-Object)) { if ($k -ne 'updatedAt') { $o[$k] = & $canon $v[$k] } }
            return $o
        }
        if ($v -is [System.Collections.IEnumerable] -and $v -isnot [string]) { return , @($v | ForEach-Object { & $canon $_ }) }
        return $v
    }
    $prevAt = $null; $same = $false
    if (Test-Path -LiteralPath $file) {
        try {
            $old = [IO.File]::ReadAllText($file, $script:Utf8NoBom) | ConvertFrom-Json -AsHashtable
            $prevAt = [datetimeoffset]::Parse([string]$old['updatedAt'])
            $newH = $text | ConvertFrom-Json -AsHashtable   # 型をそろえる（JSON を往復）
            $same = (((& $canon $old) | ConvertTo-Json -Depth 6 -Compress) -eq ((& $canon $newH) | ConvertTo-Json -Depth 6 -Compress))
        }
        catch { }
    }
    if ($same -and $prevAt -and ([datetimeoffset]::Now - $prevAt).TotalMinutes -lt $EveryMinutes) { return 'unchanged' }
    try {
        New-Item -ItemType Directory -Force (Split-Path -Parent $file) | Out-Null
        Write-LoopText $file ($text + "`n")
        Invoke-Git $repo @('add', '--', $rel) | Out-Null
        $c = Invoke-Git $repo @('commit', '-m', "[$id] pc-status", '--', $rel)
        if ($c.Code -ne 0) { return "failed: commit $($c.Text.Trim())" }
        # ほかの変更（別のセッションの書きかけ）があれば push しない。次の同期（sync.ps1・claim.ps1）で一緒に送られる
        if ((Invoke-Git $repo @('status', '--porcelain')).Text.Trim()) { return 'written-local' }
        $r = Sync-ControlRepo $Config -Message "[$id] pc-status"
        if ($r.Ok) { return 'written-pushed' } else { return "written-local（push できなかった: $($r.Reason)）" }
    }
    catch { return "failed: $($_.Exception.Message)" }
}

# 即時実行の印（ダッシュボードが指令リポジトリの state/kick/<agentId>.json に書く）。無い・読めなければ $null
function Read-KickRequest {
    param($Config)
    $file = Join-Path ([string]$Config.controlRepoPath) "state/kick/$([string]$Config.agentId).json"
    if (-not (Test-Path -LiteralPath $file)) { return $null }
    try { $j = [IO.File]::ReadAllText($file, $script:Utf8NoBom) | ConvertFrom-Json } catch { $j = $null }
    $get = { param($n) if ($j -and $j.PSObject.Properties[$n]) { [string]$j.$n } else { '' } }
    # ConvertFrom-Json は日時の形の文字列を日時に変える。ISO の形に戻す
    $at = if ($j -and $j.PSObject.Properties['requestedAt'] -and $j.requestedAt -is [datetime]) { ([datetimeoffset]$j.requestedAt).ToString('yyyy-MM-ddTHH:mm:sszzz') } else { & $get 'requestedAt' }
    return [pscustomobject]@{ requestedAt = $at; by = (& $get 'by'); task = (& $get 'task'); path = $file }
}

# 即時実行の印を消す（このファイルだけをコミットし、作業ツリーにほかの変更が無いときだけ push する。Write-PcStatus と同じ考え方）。
# 戻り値: 'removed-pushed' / 'removed-local…' / 'absent' / 'failed: …'
function Remove-KickRequest {
    param($Config, [string]$Note = '')
    $repo = [string]$Config.controlRepoPath
    $id = [string]$Config.agentId
    $rel = "state/kick/$id.json"
    if (-not (Test-Path -LiteralPath (Join-Path $repo $rel))) { return 'absent' }
    $lock = Enter-ControlLock $Config
    try {
        $tracked = (Invoke-Git $repo @('ls-files', '--', $rel)).Text.Trim()
        if (-not $tracked) { Remove-Item -LiteralPath (Join-Path $repo $rel) -Force; return 'removed-local（コミットされていない印）' }
        $rm = Invoke-Git $repo @('rm', '-q', '--', $rel)
        if ($rm.Code -ne 0) { return "failed: rm $($rm.Text.Trim())" }
        $msg = "[$id] kick-request$(if ($Note) { ": $Note" })"
        $c = Invoke-Git $repo @('commit', '-m', $msg, '--', $rel)
        if ($c.Code -ne 0) { return "failed: commit $($c.Text.Trim())" }
    }
    finally { Exit-ControlLock $lock }
    if ((Invoke-Git $repo @('status', '--porcelain')).Text.Trim()) { return 'removed-local' }
    $r = Sync-ControlRepo $Config -Message "[$id] kick-request"
    if ($r.Ok) { return 'removed-pushed' } else { return "removed-local（push できなかった: $($r.Reason)）" }
}

# 即時実行の依頼を、担当すべきエージェントに回す（エスカレーション）。自分の印（state/kick/<自分>.json）を消し、
# 回し先の印（state/kick/<To>.json）を書く。1 コミットで、作業ツリーにほかの変更が無いときだけ push する。
# 回し先にすでに印があれば、そちらを残して自分の印だけを消す（上書きしない）。escalatedFrom に回した元を残す（回し直さないため）
# 戻り値: 'escalated-pushed' / 'escalated-local…' / 'exists-removed…' / 'failed: …'
function Move-KickRequest {
    param($Config, $Request, [string]$To)
    $repo = [string]$Config.controlRepoPath
    $id = [string]$Config.agentId
    if ($To -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*$' -or $To -eq $id) { return "failed: 回し先の ID が使えない（$To）" }
    $rel = "state/kick/$id.json"
    $toRel = "state/kick/$To.json"
    $toPath = Join-Path $repo $toRel
    if (Test-Path -LiteralPath $toPath) {
        $r = Remove-KickRequest -Config $Config -Note "$To にすでに依頼があるので、回さずに消した"
        return "exists-$r"
    }
    $lock = Enter-ControlLock $Config
    try {
        $body = [ordered]@{ requestedAt = [string]$Request.requestedAt; by = [string]$Request.by; task = [string]$Request.task; escalatedFrom = $id; escalatedAt = (Get-NowIso) }
        New-Item -ItemType Directory -Force (Split-Path -Parent $toPath) | Out-Null
        Write-LoopText $toPath (([pscustomobject]$body | ConvertTo-Json) + "`n")
        $add = Invoke-Git $repo @('add', '--', $toRel)
        if ($add.Code -ne 0) { return "failed: add $($add.Text.Trim())" }
        $paths = @($toRel)
        if ((Invoke-Git $repo @('ls-files', '--', $rel)).Text.Trim()) {
            $rm = Invoke-Git $repo @('rm', '-q', '--', $rel)
            if ($rm.Code -ne 0) { return "failed: rm $($rm.Text.Trim())" }
            $paths += $rel
        }
        elseif (Test-Path -LiteralPath (Join-Path $repo $rel)) { Remove-Item -LiteralPath (Join-Path $repo $rel) -Force }
        $c = Invoke-Git $repo (@('commit', '-m', "[$id] kick-request: $($Request.task) を $To に回した（エスカレーション）", '--') + $paths)
        if ($c.Code -ne 0) { return "failed: commit $($c.Text.Trim())" }
    }
    finally { Exit-ControlLock $lock }
    if ((Invoke-Git $repo @('status', '--porcelain')).Text.Trim()) { return 'escalated-local' }
    $r = Sync-ControlRepo $Config -Message "[$id] kick-request"
    if ($r.Ok) { return 'escalated-pushed' } else { return "escalated-local（push できなかった: $($r.Reason)）" }
}

# 即時実行で指定されたタスクを、自分が担当できないとき、回し先のエージェントの ID を返す（回せなければ ''）。
#   担当（claimed_by）がほかのエージェント → その ID
#   担当が無く、assignee が自分に合わず、エージェントの ID の形（<PC>-<道具>…。ハイフンを含む）→ assignee
#   道具の名前（claude など）・any・自分に合う・完了などは回さない
function Get-KickEscalationTarget {
    param([string]$Me, $Task)
    if (-not $Task -or $Task.status -in @('done', 'dropped', 'archived', 'draft')) { return '' }
    if ($Task.claimedBy) { return $(if ($Task.claimedBy -ne $Me) { [string]$Task.claimedBy } else { '' }) }
    $a = [string]$Task.assignee
    if (-not $a -or (Test-LoopAssignee $Me $a)) { return '' }
    if ($a -match '^[A-Za-z0-9][A-Za-z0-9._]*-[A-Za-z0-9._-]+$') { return $a }
    return ''
}

# 週次のタスクの登録時刻を state/kick-weekly.json に書く
function Set-WeeklyTaskAt {
    param([string]$Iso)
    $file = Join-Path (Get-LoopHome) 'state/kick-weekly.json'
    $o = [ordered]@{ resetAt = ''; source = ''; scannedAt = ''; taskAt = '' }
    if (Test-Path -LiteralPath $file) { try { $j = [IO.File]::ReadAllText($file, $script:Utf8NoBom) | ConvertFrom-Json; foreach ($p in $j.PSObject.Properties) { if ($o.Contains($p.Name)) { $o[$p.Name] = [string]$p.Value } } } catch { } }
    $o.taskAt = $Iso
    Write-LoopText $file (([pscustomobject]$o) | ConvertTo-Json)
}

# 優先度の順（小さいほど先）。urgent（緊急）・solo（単独）は利用者が指定したときだけ使う。書いていない・知らない値は normal と同じ
function Get-PriorityRank {
    param([string]$Priority)
    switch ($Priority) { 'urgent' { return 0 } 'solo' { return 1 } 'high' { return 2 } 'low' { return 4 } default { return 3 } }
}

# 名簿（roster.md）の「AI のアカウント」: エージェントの ID → アカウントの呼び名。
# 空・例（<...>）のままの行は、道具が Claude（道具の列か ID の区切りに claude）なら既定の Claude のアカウント（'claude'）とみなす
# （利用枠は Claude のアカウント単位で共通なので、別の PC でも区別しない。使い分けるときだけ列に書く）。それ以外は載せない
function Get-RosterAccounts {
    param($Cfg)
    $map = @{}
    $path = Join-Path ([string]$Cfg.controlRepoPath) 'roster.md'
    if (-not (Test-Path -LiteralPath $path)) { return $map }
    $cols = $null
    foreach ($l in [IO.File]::ReadAllLines($path, $script:Utf8NoBom)) {
        if ($l -notmatch '^\s*\|') { $cols = $null; continue }
        $cells = @(($l.Trim().Trim('|')) -split '\|' | ForEach-Object { $_.Trim() })
        if (-not $cols) {
            if ($cells -contains 'ID') { $cols = @{ id = [array]::IndexOf($cells, 'ID'); acct = [array]::IndexOf($cells, 'AI のアカウント'); tool = [array]::IndexOf($cells, '道具') } }
            continue
        }
        if ($cells[0] -match '^-+$' -or $cols.id -ge $cells.Count) { continue }
        $id = $cells[$cols.id].Trim('`')
        if (-not $id -or $id -match '^<.*>$') { continue }
        $acct = if ($cols.acct -ge 0 -and $cols.acct -lt $cells.Count) { $cells[$cols.acct].Trim('`') } else { '' }
        $tool = if ($cols.tool -ge 0 -and $cols.tool -lt $cells.Count) { $cells[$cols.tool] } else { '' }
        if ($acct -and $acct -notmatch '^<.*>$') { $map[$id] = $acct }
        elseif (Test-ClaudeAgent $id $tool) { $map[$id] = 'claude' }
    }
    return $map
}

# Claude のエージェントか（道具の列に Claude、または ID の区切りに claude）
function Test-ClaudeAgent {
    param([string]$Id, [string]$Tool = '')
    return ($Tool -match '(?i)claude') -or ((($Id -split '-') | ForEach-Object { $_.ToLowerInvariant() }) -contains 'claude')
}

# エージェントのアカウント: 名簿に書いてあればそれ。名簿に無い Claude のエージェントは既定の 'claude'。分からなければ空
function Get-AgentAccount {
    param([hashtable]$Map, [string]$Id)
    if (-not $Id) { return '' }
    if ($Map.ContainsKey($Id)) { return $Map[$Id] }
    if (Test-ClaudeAgent $Id) { return 'claude' }
    return ''
}

# 同じ Claude アカウントで着手中の緊急・単独のタスク（AGENTS.md 7.3）: priority が urgent / solo で status が doing、
# 担当が自分か、アカウント（Get-AgentAccount）が自分と同じエージェント。アカウントが分からなければ自分の担当だけ
function Get-ExclusiveTasks {
    param($Cfg, $Tasks, [string]$Me)
    $acct = Get-RosterAccounts $Cfg
    $mine = Get-AgentAccount $acct $Me
    return @($Tasks | Where-Object {
            $_.priority -in @('urgent', 'solo') -and $_.status -eq 'doing' -and $_.claimedBy -and -not $_.paused -and
            ($_.claimedBy -eq $Me -or ($mine -and (Get-AgentAccount $acct $_.claimedBy) -eq $mine))
        })
}

# 同じ優先度の中の順（order。小さいほど先）。書いていない・数でない値は、いちばん後ろ（そのあとは古い順）
function Get-OrderKey {
    param([string]$Order)
    $v = 0.0
    if ($Order -and $Order.Trim() -match '^-?\d+(\.\d+)?$' -and [double]::TryParse($Order.Trim(), [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$v)) { return $v }
    return [double]::MaxValue
}

# タスクファイルの「## 成果物」の節にある PR / MR の URL（GitHub の pull・GitLab の merge_requests）を返す。重複は除く
function Get-TaskPrUrls {
    param([string]$Text)
    $m = [regex]::Match($Text, '(?ms)^## 成果物[ \t]*\r?\n(.*?)(?=^## |\z)')
    if (-not $m.Success) { return @() }
    $urls = foreach ($u in [regex]::Matches($m.Groups[1].Value, 'https://[A-Za-z0-9.\-]+/[^\s)\]>`"]+?/(?:pull|-/merge_requests)/\d+')) { $u.Value }
    return @($urls | Select-Object -Unique)
}

# PR / MR の状態を MERGED / CLOSED / OPEN で返す。読めなければ ''（認証切れ・道具が無い・ネットワーク）。
# 試験では環境変数 AUTO_LOOP_PR_STATES（URL → 状態の JSON のファイル）から読む（ネットワークに触れない）
function Get-PrState {
    param([string]$Url)
    $fake = $env:AUTO_LOOP_PR_STATES
    if ($fake) {
        try { $map = [IO.File]::ReadAllText($fake, [Text.UTF8Encoding]::new($false)) | ConvertFrom-Json -AsHashtable } catch { return '' }
        if ($map.ContainsKey($Url)) { return ([string]$map[$Url]).ToUpperInvariant() } else { return '' }
    }
    $ErrorActionPreference = 'Continue'
    try {
        if ($Url -match '/pull/\d+$') {
            if (-not (Get-Command gh -ErrorAction SilentlyContinue)) { return '' }
            $s = (& gh pr view $Url --json state -q .state 2>$null | Out-String).Trim()
            if ($LASTEXITCODE -ne 0) { return '' }
            return $s.ToUpperInvariant()
        }
        # glab mr view は、URL を渡しても git リポジトリの外では失敗する（タスクスケジューラの作業フォルダなど）。場所によらない glab api で読む
        if ($Url -match '^https://([^/]+)/(.+?)/-/merge_requests/(\d+)$') {
            $glHost = $Matches[1]; $api = "projects/$([uri]::EscapeDataString($Matches[2]))/merge_requests/$($Matches[3])"
            if (-not (Get-Command glab -ErrorAction SilentlyContinue)) { return '' }
            $j = (& glab api --hostname $glHost $api 2>$null | Out-String)
            if ($LASTEXITCODE -ne 0 -or -not $j.Trim()) { return '' }
            $st = [string]($j | ConvertFrom-Json).state
            switch ($st) { 'merged' { return 'MERGED' } 'closed' { return 'CLOSED' } 'opened' { return 'OPEN' } default { return '' } }
        }
    }
    catch { return '' }
    return ''
}

# マージ待ち（review）のタスクの PR / MR が、すべてマージ済み・閉じたか。1 本も無い・1 本でも開いている・読めないものがあれば $false
function Test-ReviewSettled {
    param([string]$Path)
    $urls = @(Get-TaskPrUrls (Read-LoopText $Path))
    if ($urls.Count -eq 0) { return [pscustomobject]@{ Settled = $false; Urls = @(); States = @() } }
    $states = @(foreach ($u in $urls) { Get-PrState $u })
    $ok = -not (@($states | Where-Object { $_ -notin @('MERGED', 'CLOSED') }).Count)
    return [pscustomobject]@{ Settled = $ok; Urls = $urls; States = $states }
}

# assignee が自分に合うか（any・自分の ID・自分の道具の名前）
function Test-LoopAssignee {
    param([string]$Me, [string]$Assignee)
    if (-not $Assignee -or $Assignee -eq 'any') { return $true }
    return ($Me -eq $Assignee) -or (($Me -split '-') -contains $Assignee)
}

# 受付（inbox.md）の未整理の件: 「## 」見出し 1 つが 1 件。書く場所は問わない（冒頭の案内の下でも、末尾の目印の下でもよい）。
# 数えないもの: コードの囲み（```）の中（書き方の例）、「## 手が空いた時に実行するタスク」の節（次の「## 」まで）。
# Urgent は、そのうち「優先: 緊急」と書かれた件数
function Get-InboxSummary {
    param($Config)
    $count = 0; $urgent = 0
    $file = Join-Path $Config.controlRepoPath 'inbox.md'
    if (Test-Path -LiteralPath $file) {
        $fence = $false; $inItem = $false
        foreach ($l in (Read-LoopText $file) -split '\r?\n') {
            if ($l -match '^\s*```') { $fence = -not $fence; continue }
            if ($fence) { continue }
            if ($l -match '^##\s+\S') {
                $inItem = -not ($l -match '^##\s+手が空いた時に実行するタスク')
                if ($inItem) { $count++ }
                continue
            }
            if ($inItem -and $l -match '^優先[:：]\s*(緊急|urgent)') { $urgent++ }
        }
    }
    return [pscustomobject]@{ Count = $count; Urgent = $urgent }
}

# 「間隔:」の書き方を日数にする（毎回 = 0、省略・読めないときは 1 = 毎日。2026-11 に週 1 回から変えた）
function ConvertTo-IntervalDays {
    param([string]$Text)
    $t = ($Text -replace '\s', '')
    if (-not $t) { return 1 }
    if ($t -match '毎回') { return 0 }
    if ($t -match '毎日') { return 1 }
    if ($t -match '毎週') { return 7 }
    if ($t -match '毎月') { return 30 }
    if ($t -match '^(\d+)日') { return [int]$Matches[1] }
    if ($t -match '日(\d+)回') { return 1 }
    if ($t -match '週(\d+)回') { return [math]::Max(1, [int][math]::Floor(7 / [math]::Max(1, [int]$Matches[1]))) }
    if ($t -match '月(\d+)回') { return [math]::Max(1, [int][math]::Floor(30 / [math]::Max(1, [int]$Matches[1]))) }
    return 1
}

# inbox.md の「## 手が空いた時に実行するタスク」の定義（### <案件>: <件名>）を読む。
# コードの囲み（```）の中と、見出しが「（停止）」で始まるものは読まない。due = 間隔の内に実施していない
function Get-IdleDefinitions {
    param($Config)
    $defs = @()
    $file = Join-Path $Config.controlRepoPath 'inbox.md'
    if (-not (Test-Path -LiteralPath $file)) { return $defs }
    $in = $false; $fence = $false; $cur = $null
    foreach ($l in (Read-LoopText $file) -split '\r?\n') {
        if ($l -match '^\s*```') { $fence = -not $fence; continue }
        if ($fence) { continue }
        if ($l -match '^##\s+手が空いた時に実行するタスク') { $in = $true; continue }
        if (-not $in) { continue }
        if ($l -match '^##\s' -or $l -match '<!--\s*ここから下に追記') { break }
        if ($l -match '^###\s+(.+?)\s*$') {
            if ($cur) { $defs += $cur }
            $cur = $null
            $head = $Matches[1]
            if ($head -match '^[（(]停止[）)]') { continue }
            $project = ''; $title = $head
            if ($head -match '^([^:：]+)[:：]\s*(.+)$') { $project = $Matches[1].Trim(); $title = $Matches[2].Trim() }
            $cur = [pscustomobject]@{ project = $project; title = $title; stage = 'propose'; interval = ''; intervalDays = 1; last = ''; due = $true }
            continue
        }
        if (-not $cur) { continue }
        if ($l -match '^段階[:：]\s*(.*)$') { $cur.stage = $(if ($Matches[1] -match '実装|implement') { 'implement' } else { 'propose' }) }
        elseif ($l -match '^間隔[:：]\s*(.*)$') { $cur.interval = $Matches[1].Trim(); $cur.intervalDays = ConvertTo-IntervalDays $Matches[1] }
        elseif ($l -match '^最終実施[:：]\s*(.*)$') { $cur.last = $Matches[1].Trim() }
    }
    if ($cur) { $defs += $cur }
    foreach ($d in $defs) {
        if ($d.last -match '(\d{4})-(\d{2})-(\d{2})') {
            try {
                $date = [datetime]::new([int]$Matches[1], [int]$Matches[2], [int]$Matches[3])
                $d.due = (((Get-Date).Date - $date).TotalDays -ge $d.intervalDays)
            }
            catch { $d.due = $true }
        }
    }
    return $defs
}

# --- 同じ PC の複数のセッション（20261120-no-parallel-sessions） ---
# 担当はエージェント ID 単位なので、同じ PC・同じ ID の 2 つのセッション（上限からの再開と自動起動など）は、どちらも「自分の担当」とみなしてしまう。
# 進行中の印（state/active/<案件>--<タスク ID>.json）に担当したセッションを書き、別のセッションが生きて手を動かしている間は、claim / heartbeat / release を通さない。

# 進行中の印のファイル。別の案件に同じタスク ID があっても取り合わないよう、名前に案件を入れる（20261121-task-id-collision）。
# Legacy は古い版の名前（state/active/<タスク ID>.json）。中身の project が同じときだけ、同じタスクの印として読む
function Get-ActiveMarkPath {
    param([Parameter(Mandatory)][string]$Project, [Parameter(Mandatory)][string]$Task, [switch]$Legacy)
    $dir = Join-Path (Get-LoopHome) 'state/active'
    if ($Legacy) { return (Join-Path $dir "$Task.json") }
    return (Join-Path $dir "$Project--$Task.json")
}

# この PC の進行中の印をすべて読む。新旧の名前で同じ案件・同じタスクの印が 2 つあれば、新しい名前の方を採る
function Get-ActiveMarks {
    $dir = Join-Path (Get-LoopHome) 'state/active'
    if (-not (Test-Path -LiteralPath $dir)) { return @() }
    $byKey = [ordered]@{}
    foreach ($f in @(Get-ChildItem -LiteralPath $dir -Filter '*.json' | Sort-Object { $_.BaseName -notlike '*--*' }, Name)) {
        try { $m = Read-LoopText $f.FullName | ConvertFrom-Json } catch { continue }
        if (-not $m) { continue }
        $key = "$([string]$m.project)/$([string]$m.task)"
        if (-not $byKey.Contains($key)) { $byKey[$key] = $m }
    }
    return @($byKey.Values)
}

# Claude Code のセッションの記録のフォルダ（試験では AUTO_LOOP_CLAUDE_PROJECTS で差し替える）
function Get-ClaudeProjectsDir {
    if ($env:AUTO_LOOP_CLAUDE_PROJECTS) { return $env:AUTO_LOOP_CLAUDE_PROJECTS }
    return (Join-Path $HOME '.claude/projects')
}

# いまのセッション。Claude Code は子のシェルに CLAUDE_CODE_SESSION_ID・CLAUDE_PID を渡す（2026-11 時点、Windows で確認）。
# 無い（Claude Code 以外の道具・手で実行）なら $null を返し、セッションの判定はしない（エージェント ID 単位のまま）
function Get-CurrentSession {
    $sid = [string]$env:CLAUDE_CODE_SESSION_ID
    if (-not $sid) { return $null }
    $procId = 0; $start = ''
    if ([int]::TryParse([string]$env:CLAUDE_PID, [ref]$procId) -and $procId -gt 0) {
        try { $start = (Get-Process -Id $procId -ErrorAction Stop).StartTime.ToString('o') } catch { $start = '' }
    }
    return [pscustomobject]@{ SessionId = $sid; Pid = $procId; ProcessStart = $start }
}

# 印のセッションが「生きて手を動かしている」か。戻り値の Live が true なら、ほかのセッションは担当を続けられない。
#   プロセスが終わっている（pid が無い・開始時刻が違う = 番号の使い回し）→ 手放した
#   記録の状態（Get-SessionActivity）が limit（上限の解除待ち）・waiting-input（入力待ち）・empty → 手放した
#   working（長いツールの実行・バックグラウンドのタスクの終わり待ちを含む）→ 生きている
#   stale → 最後の記録から、始まったツールの実行中なら LongToolMinutes 分、そうでなければ（権限の確認待ち・応答待ちで固まった）BusyMinutes × 2 分までは
#     生きているとみなし、過ぎたら手放した（Reason = stale-timeout）。期限が無いと、プロセスが終わるまで誰もそのタスクを進められない
#     （20261223-loopkit-stale-kick-claim）。前のセッションがあとで動き出しても、印が移っているので claim・heartbeat が終了コード 2 で止まる。
#     kick.ps1 も同じ関数で見て、まだ生きているとみなすものは、やることに数えない
#   記録が見つからない（プロセスは生きている）→ 確かめられないので、生きているとみなす（二重に進めるより安全）
#   KeepSession（タスクに keep_session）: 上限の解除待ち・入力待ちになっても、すぐには手放したとみなさない（Reason = keep-session）。
#     手を止めたまま KeepIdleMinutes 分を過ぎたら手放した（Reason = keep-idle）。報告だけして応答を終えたセッションを待ち続けて、
#     誰も進めない時間ができるのを防ぐ（20261212-keep-session-stall）。数え始めは、上限なら解除時刻、ほかは最後の記録。
#     stale は上と同じ期限（KeepIdleMinutes のほうが長ければ、そちら）。KeepIdleMinutes = 0 なら、プロセスが動いている間は手放さない
function Test-SessionLive {
    param($Mark, [double]$BusyMinutes = 15, [string]$ProjectsDir = (Get-ClaudeProjectsDir), [switch]$KeepSession,
        [double]$KeepIdleMinutes = 15, [double]$LongToolMinutes = 240, [datetime]$Now = (Get-Date))
    $sid = if ($Mark -and $Mark.PSObject.Properties['sessionId']) { [string]$Mark.sessionId } else { '' }
    if (-not $sid) { return [pscustomobject]@{ Live = $false; Reason = 'no-session'; SessionId = '' } }
    $procId = if ($Mark.PSObject.Properties['pid']) { [int]$Mark.pid } else { 0 }
    if ($procId -gt 0) {
        $p = Get-Process -Id $procId -ErrorAction SilentlyContinue
        # 終わったプロセスでも、ほかのプロセスがハンドルを持っている間は番号で見つかる（HasExited で見分ける）
        $exited = $false; if ($p) { try { $exited = $p.HasExited } catch { } }
        if (-not $p -or $exited) { return [pscustomobject]@{ Live = $false; Reason = 'process-ended'; SessionId = $sid } }
        $want = if ($Mark.PSObject.Properties['processStart']) { [string]$Mark.processStart } else { '' }
        if ($want) {
            try {
                if ([math]::Abs(($p.StartTime - [datetime]::Parse($want, $null, 'RoundtripKind')).TotalSeconds) -gt 2) { return [pscustomobject]@{ Live = $false; Reason = 'process-ended'; SessionId = $sid } }
            }
            catch { }
        }
        if ($KeepSession -and $KeepIdleMinutes -le 0) { return [pscustomobject]@{ Live = $true; Reason = 'keep-session'; SessionId = $sid } }
    }
    $log = $null
    if (Test-Path -LiteralPath $ProjectsDir) {
        foreach ($d in @(Get-ChildItem -LiteralPath $ProjectsDir -Directory -ErrorAction SilentlyContinue)) {
            $f = Join-Path $d.FullName "$sid.jsonl"
            if (Test-Path -LiteralPath $f) { $log = $f; break }
        }
    }
    if (-not $log) {
        if ($procId -gt 0) { return [pscustomobject]@{ Live = $true; Reason = 'no-transcript'; SessionId = $sid } }
        return [pscustomobject]@{ Live = $false; Reason = 'no-transcript'; SessionId = $sid }
    }
    $a = Get-SessionActivity -Path $log -BusyMinutes $BusyMinutes -LongToolMinutes $LongToolMinutes
    $staleWait = if ($a.OpenTool -and -not $a.NotStarted) { [math]::Max($LongToolMinutes, $BusyMinutes * 2) } else { $BusyMinutes * 2 }
    if ($KeepSession -and $procId -gt 0) {
        $live = $true
        if ($a.State -ne 'working' -and $a.LastWrite) {
            $from = $a.LastWrite; $wait = $KeepIdleMinutes
            if ($a.State -eq 'stale') { $wait = [math]::Max($KeepIdleMinutes, $staleWait) }
            elseif ($a.State -eq 'limit') {
                if ($a.LimitResetAt) { if ($a.LimitResetAt -gt $from) { $from = $a.LimitResetAt } }
                else { $wait = [math]::Max($KeepIdleMinutes, 300) }   # 解除時刻が記録に無い。5 時間の窓が過ぎるまで待つ
            }
            $live = ($Now - $from).TotalMinutes -lt $wait
        }
        return [pscustomobject]@{ Live = $live; Reason = $(if ($live) { 'keep-session' } else { 'keep-idle' }); SessionId = $sid }
    }
    if ($a.State -eq 'stale' -and $a.LastWrite -and ($Now - $a.LastWrite).TotalMinutes -ge $staleWait) { return [pscustomobject]@{ Live = $false; Reason = 'stale-timeout'; SessionId = $sid } }
    return [pscustomobject]@{ Live = ($a.State -in @('working', 'stale')); Reason = $a.State; SessionId = $sid }
}

# ---- 判断待ち・完了になったセッションを終わらせる見張り（close-watch.ps1。2026-11-21） ----

# JSON から読んだ時刻を ISO 8601 の文字列にする。PowerShell 7 の ConvertFrom-Json は ISO 8601 の文字列を DateTime に変えるので、
# そのまま [string] にすると「11/21/2026 07:33:41」（空白を含み、カルチャによっては読めない）になる
function ConvertTo-IsoTime {
    param($Value)
    if ($Value -is [datetime]) { return $Value.ToString('o') }
    if ($Value -is [datetimeoffset]) { return $Value.ToString('o') }
    return [string]$Value
}

# 指定の pid のプロセスが動いていて、StartedAt（ISO 8601 か DateTime。空なら見ない）より前から動いているか（pid の使い回しを取り違えない）
function Test-HostProcess {
    param([int]$ProcessId, $StartedAt = '')
    if ($ProcessId -le 0) { return $false }
    $p = Get-Process -Id $ProcessId -ErrorAction SilentlyContinue
    if (-not $p) { return $false }
    try { if ($p.HasExited) { return $false } } catch { }
    $at = ConvertTo-IsoTime $StartedAt
    if (-not $at) { return $true }
    try { return ($p.StartTime -le [datetimeoffset]::Parse($at, [Globalization.CultureInfo]::InvariantCulture).LocalDateTime.AddMinutes(1)) } catch { return $true }
}

# セッションの記録（本体の .jsonl）の場所。無ければ空
function Find-SessionTranscript {
    param([string]$SessionId, [string]$ProjectsDir = (Get-ClaudeProjectsDir))
    if (-not $SessionId -or -not (Test-Path -LiteralPath $ProjectsDir)) { return '' }
    foreach ($d in @(Get-ChildItem -LiteralPath $ProjectsDir -Directory -ErrorAction SilentlyContinue)) {
        $f = Join-Path $d.FullName "$SessionId.jsonl"
        if (Test-Path -LiteralPath $f) { return $f }
    }
    return ''
}

# セッションが claim.ps1 で触れたタスクの ID（担当の主張・印・解放・引き継ぎ）。ツールの呼び出し（tool_use）の行だけを見る
# （読み込んだ手順書の例や、応答の文中に書いた ID は拾わない）
function Get-SessionTaskRefs {
    param([string[]]$Paths)
    $ids = [Collections.Generic.List[string]]::new()
    $re = 'claim\.ps1(?:\\"|"|'')?\s+(?:claim|heartbeat|release|takeover)\s+(?:\\"|"|'')?(\d{8}-[A-Za-z0-9][A-Za-z0-9._-]*)'
    foreach ($p in @($Paths)) {
        if (-not $p -or -not (Test-Path -LiteralPath $p)) { continue }
        foreach ($l in (Read-SessionTailLines $p -MaxBytes 256MB)) {
            if ($l.IndexOf('claim.ps1') -lt 0 -or $l.IndexOf('"tool_use"') -lt 0) { continue }
            foreach ($m in [regex]::Matches($l, $re)) { $id = $m.Groups[1].Value; if (-not $ids.Contains($id)) { $ids.Add($id) } }
        }
    }
    return $ids.ToArray()
}

# TaskIds のうち、このセッション（SessionIds のどれか）がまだ手に持っているもの（自分が担当で、状態が判断待ち・完了などでない）。
# 進行中の印が別のセッションのものなら、そのセッションのものとして数えない。読めなければ $null（終わらせない側に倒す）
function Get-HeldTasks {
    param($Config, [string[]]$TaskIds, [string[]]$SessionIds)
    $me = [string]$Config.agentId
    $settled = @('waiting', 'review', 'blocked', 'done', 'dropped', 'archived', 'ready')
    try { $all = @(Get-LoopTasks $Config); $marks = @(Get-ActiveMarks) } catch { return $null }
    $held = @(); $seen = @()
    foreach ($id in @($TaskIds)) {
        # 別の案件に同じ ID があれば、どれも見る（記録の claim.ps1 の呼び出しからは、案件まで分からないことがある）
        $ts = @($all | Where-Object { $_.id -eq $id })
        if ($ts.Count -eq 0) { $seen += "$id=保管済み"; continue }
        foreach ($t in $ts) {
            $seen += $(if ($ts.Count -gt 1) { "$($t.project)/$id=$($t.status)" } else { "$id=$($t.status)" })
            if ($t.claimedBy -ne $me -or $t.status -in $settled) { continue }
            $owner = ''
            $m = @($marks | Where-Object { [string]$_.project -eq $t.project -and [string]$_.task -eq $id }) | Select-Object -First 1
            if ($m -and $m.PSObject.Properties['sessionId'] -and $m.sessionId) { $owner = [string]$m.sessionId }
            if ($owner -and $owner -notin @($SessionIds)) { continue }   # 同じ PC の別のセッションが持っている
            $held += $t
        }
    }
    return [pscustomobject]@{ Held = $held; Summary = ($seen -join ' ') }
}

# auto-resume-global の置き場所（試験では AUTO_LOOP_AUTO_RESUME_HOME で差し替える）
function Get-AutoResumeHome {
    if ($env:AUTO_LOOP_AUTO_RESUME_HOME) { return $env:AUTO_LOOP_AUTO_RESUME_HOME }
    return (Join-Path $HOME '.claude/auto-resume-global')
}

# keep_session のタスクを持つセッションの「保留」の印（auto-resume-global の state/hold/<セッション ID>.json）。
# auto-resume-global は、印の pid が動いている間、上限の解除後にそのセッションを分岐（--fork-session）して再開しない
# （元のセッションを保ったまま、別のセッションが同じタスクを進めないように）。auto-resume-global が無ければ書かない
function Set-SessionHold {
    param([Parameter(Mandatory)]$Session, [string]$Project = '', [string]$Task = '')
    $ar = Get-AutoResumeHome
    if (-not (Test-Path -LiteralPath $ar)) { return $false }
    $dir = Join-Path $ar 'state/hold'
    New-Item -ItemType Directory -Force $dir | Out-Null
    $h = [ordered]@{ sessionId = $Session.SessionId; pid = $Session.Pid; processStart = $Session.ProcessStart; project = $Project; task = $Task; at = (Get-NowIso); by = 'auto-loop keep_session' }
    Write-LoopText (Join-Path $dir "$($Session.SessionId).json") ($h | ConvertTo-Json)
    return $true
}

function Remove-SessionHold {
    param([Parameter(Mandatory)][string]$SessionId)
    $f = Join-Path (Get-AutoResumeHome) "state/hold/$SessionId.json"
    if (Test-Path -LiteralPath $f) { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue }
}

# TaskIds のうち、keep_session が付いた（done・dropped・保管済みでない）タスク。読めなければ $null
# 進行中の印が別のセッションに移ったもの（手が止まって引き継がれた）は、このセッション（SessionIds）が保つ理由にならないので除く
function Get-KeepSessionTasks {
    param($Config, [string[]]$TaskIds, [string[]]$SessionIds = @())
    # 空の配列は、関数の戻り値にすると $null になる（「読めない」と区別できない）ので、カンマで包んで返す
    if (-not @($TaskIds).Count) { return , @() }
    try { $all = @(Get-LoopTasks $Config); $marks = @(Get-ActiveMarks) } catch { return $null }
    $keep = @()
    foreach ($t in @($all | Where-Object { $_.id -in @($TaskIds) -and $_.keepSession -and $_.status -notin @('done', 'dropped', 'archived') })) {
        $m = @($marks | Where-Object { [string]$_.project -eq $t.project -and [string]$_.task -eq $t.id }) | Select-Object -First 1
        $owner = if ($m -and $m.PSObject.Properties['sessionId']) { [string]$m.sessionId } else { '' }
        if ($owner -and @($SessionIds).Count -and $owner -notin @($SessionIds)) { continue }
        $keep += $t
    }
    return , @($keep)
}

# セッションを終わらせてはいけない理由（無ければ ''）。セッションの記録（本体。再開元も）から探す:
#   Skills のスキルを使った（Skill の呼び出しの input.skill。「プラグイン:名前」の名前の部分でも合わせる。/<スキル> と打った記録も）
#   利用者が Phrases のどれかを書いた（利用者の入力だけ。ツールの結果・自動の通知・サブエージェントは見ない。大文字・小文字は区別しない）
# 記録の形は Claude Code の内部形式（2026-11 時点）
function Get-KeepOpenReason {
    param([string[]]$Paths, [string[]]$Skills = @('long-run'), [string[]]$Phrases = @())
    $skillSet = @($Skills | Where-Object { $_ } | ForEach-Object { ([string]$_).ToLowerInvariant() })
    $phraseSet = @($Phrases | Where-Object { $_ } | ForEach-Object { ([string]$_).ToLowerInvariant() })
    if (-not $skillSet.Count -and -not $phraseSet.Count) { return '' }
    $nameOf = { param($n) $x = ([string]$n).ToLowerInvariant().TrimStart('/'); if ($x.Contains(':')) { $x = $x.Substring($x.LastIndexOf(':') + 1) }; $x }
    foreach ($p in @($Paths)) {
        if (-not $p -or -not (Test-Path -LiteralPath $p)) { continue }
        foreach ($l in (Read-SessionTailLines $p -MaxBytes 64MB)) {
            if (-not $l.StartsWith('{')) { continue }
            $isTool = $l.IndexOf('"tool_use"') -ge 0 -and $l.IndexOf('"Skill"') -ge 0
            $isUser = $l.IndexOf('"type":"user"') -ge 0
            if (-not $isTool -and -not $isUser) { continue }
            try { $r = $l | ConvertFrom-Json } catch { continue }
            if ($r.PSObject.Properties['isSidechain'] -and $r.isSidechain) { continue }
            $content = if ($r.message -and $r.message.PSObject.Properties['content']) { $r.message.content } else { $null }
            if ($r.type -eq 'assistant' -and $skillSet.Count) {
                foreach ($c in @($content)) {
                    if ($c -and $c.PSObject.Properties['type'] -and $c.type -eq 'tool_use' -and $c.name -eq 'Skill' -and $c.input -and $c.input.PSObject.Properties['skill']) {
                        $n = & $nameOf $c.input.skill
                        if ($n -in $skillSet) { return "スキル $($c.input.skill) を使った" }
                    }
                }
            }
            elseif ($r.type -eq 'user') {
                if ($r.PSObject.Properties['isMeta'] -and $r.isMeta) { continue }
                if ($r.PSObject.Properties['origin'] -and $r.origin -and $r.origin.PSObject.Properties['kind'] -and $r.origin.kind -ne 'human') { continue }
                $text = if ($content -is [string]) { $content } else { (@($content) | Where-Object { $_ -and $_.PSObject.Properties['type'] -and $_.type -eq 'text' } | ForEach-Object { [string]$_.text }) -join "`n" }
                if (-not $text -or $text -match '^\s*<(task-notification|system-reminder|local-command-stdout)>') { continue }
                $low = $text.ToLowerInvariant()
                foreach ($m in [regex]::Matches($low, '<command-name>/?([^<\s]+)</command-name>')) {
                    if ((& $nameOf $m.Groups[1].Value) -in $skillSet) { return "スキル $($m.Groups[1].Value) を使った" }
                }
                foreach ($ph in $phraseSet) { if ($low.Contains($ph)) { return "利用者が「$ph」と書いた" } }
            }
        }
    }
    return ''
}

# 見張りの 1 回分の判断。戻り値の Close が true なら終わらせる。Note は見送りの理由・状態（ログ用）
#   kick（自動起動のセッション）: 記録が idleCloseMinutes 分のあいだ書かれない、
#                                 または入力待ちが settledCloseMinutes 分続き、手に持っているタスクが無い（何も担当しなかったときも含む）
#   resume（auto-resume-global が再開したセッション）: 入力待ちが settledCloseMinutes 分続き、claim.ps1 で触れたタスクがあって、
#                                 そのどれも手に持っていない（auto-loop のタスクに触れていないセッションは終わらせない）
function Get-CloseDecision {
    param($Config, [ValidateSet('kick', 'resume')][string]$Source, [string[]]$SessionIds, [string[]]$TranscriptPaths,
        [datetime]$WatchStartedAt, [datetime]$Now = (Get-Date))
    $kick = Get-KickConfig $Config
    $main = if (@($TranscriptPaths).Count) { [string]@($TranscriptPaths)[0] } else { '' }
    $state = 'empty'; $lastWrite = $WatchStartedAt; $pending = $false; $a = $null
    if ($main -and (Test-Path -LiteralPath $main)) {
        $a = Get-SessionActivity -Path $main -BusyMinutes ([double]$kick.busyMinutes) -LongToolMinutes ([double]$kick.longToolMinutes)
        $state = $a.State; if ($a.LastWrite) { $lastWrite = $a.LastWrite }
        $pending = [bool]$a.PendingTool
    }
    $quiet = ($Now - $lastWrite).TotalMinutes
    $idle = ($Now - $(if ($lastWrite -gt $WatchStartedAt) { $lastWrite } else { $WatchStartedAt })).TotalMinutes
    $r = { param($Close, $Reason) [pscustomobject]@{ Close = [bool]$Close; Reason = $Reason; State = $state } }
    # long-run などのスキルを使った・利用者が「終了しないで」と書いたセッションは、終わらせない
    $keep = Get-KeepOpenReason -Paths $TranscriptPaths -Skills @($kick.keepOpenSkills) -Phrases @($kick.keepOpenPhrases)
    if ($keep) { return (& $r $false "keep-open（$keep。状態 $state）") }
    # claim.ps1 で触れたタスクに keep_session が付いていれば、上限の解除待ち・入力の無い時間が続いても終わらせない
    # （Chrome の拡張機能などをつないだセッションを保つため。タスクが done・dropped になる・別のセッションに引き継がれれば、ふつうの判断に戻る）
    $refs = @(Get-SessionTaskRefs $TranscriptPaths)
    $ks = Get-KeepSessionTasks -Config $Config -TaskIds $refs -SessionIds $SessionIds
    if ($null -eq $ks) { return (& $r $false "keep-session（タスクの状態を読めない。状態 $state）") }
    if (@($ks).Count) { return (& $r $false "keep-session（keep_session のタスク: $((@($ks) | ForEach-Object { "$($_.id)=$($_.status)" }) -join ' ')。状態 $state）") }
    # ツールの実行中（試験などの長い実行）は、longToolMinutes までは「書かれない」で終わらせない
    if ($pending -and [double]$kick.longToolMinutes -gt 0 -and $quiet -lt [double]$kick.longToolMinutes) {
        if ($a -and $a.BackgroundTasks -gt 0) { return (& $r $false ('background-running（バックグラウンドのタスク {0} 件の終わりを待っている {1:0} 分。longToolMinutes = {2}）' -f $a.BackgroundTasks, $quiet, $kick.longToolMinutes)) }
        return (& $r $false ('tool-running（ツールの実行中 {0:0} 分。longToolMinutes = {1}）' -f $quiet, $kick.longToolMinutes))
    }
    if ($Source -eq 'kick' -and [double]$kick.idleCloseMinutes -gt 0 -and $idle -ge [double]$kick.idleCloseMinutes) {
        return (& $r $true "idle-close（記録が $($kick.idleCloseMinutes) 分のあいだ書かれなかった。状態 $state）")
    }
    if ([double]$kick.settledCloseMinutes -le 0 -or ($Source -eq 'resume' -and -not $kick.settledCloseResumed)) { return (& $r $false "$state（判断待ち・完了で終わらせない設定）") }
    if ($state -ne 'waiting-input') { return (& $r $false $state) }
    if ($quiet -lt [double]$kick.settledCloseMinutes) { return (& $r $false ('waiting-input（{0:0.0} 分）' -f $quiet)) }
    if ($Source -eq 'resume' -and $refs.Count -eq 0) { return (& $r $false 'waiting-input（auto-loop のタスクに触れていない）') }
    $h = Get-HeldTasks -Config $Config -TaskIds $refs -SessionIds $SessionIds
    if ($null -eq $h) { return (& $r $false 'waiting-input（タスクの状態を読めない）') }
    if (@($h.Held).Count -gt 0) { return (& $r $false "waiting-input（担当中: $((@($h.Held) | ForEach-Object { "$($_.id)=$($_.status)" }) -join ' ')）") }
    $what = if ($refs.Count) { $h.Summary } else { '担当したタスクは無い' }
    return (& $r $true ("settled-close（入力待ち {0:0} 分、{1}）" -f $quiet, $what))
}

# HostPid（claude を起動したシェル）の子プロセスのうち、claude（とその子）を終わらせる。
# シェル・conhost（見張り自身や、裏で動かしているもの）は残す。シェルは claude が終わると後始末をして閉じ、ウィンドウも閉じる
function Stop-SessionHost {
    param([int]$HostPid)
    # taskkill は、子の一部を終わらせられないと（すでに終わりかけているものなど）標準エラーに書いて 0 以外で終わる。
    # ErrorActionPreference = Stop のままだと例外になり、終わらせたのに「閉じた」を記録できない（2026-11-21 に本番で 2 件）
    $ErrorActionPreference = 'Continue'
    $done = @()
    foreach ($k in @(Get-CimInstance Win32_Process -Filter "ParentProcessId=$HostPid" -ErrorAction SilentlyContinue | Where-Object { $_.Name -notin @('conhost.exe', 'pwsh.exe', 'powershell.exe') -and $_.ProcessId -ne $PID })) {
        $null = & taskkill.exe /PID $k.ProcessId /T /F 2>&1
        $left = Get-Process -Id $k.ProcessId -ErrorAction SilentlyContinue
        $done += "$($k.Name)/$($k.ProcessId)$(if ($left -and -not $left.HasExited) { '（終わらせられなかった）' })"
    }
    return $done
}

# 見張りの印（state/close-watch/<ID>.json）。見張りが動いていれば true
function Test-CloseWatchRunning {
    param([string]$SessionId)
    $f = Join-Path (Get-LoopHome) "state/close-watch/$SessionId.json"
    if (-not (Test-Path -LiteralPath $f)) { return $false }
    try { $m = Read-LoopText $f | ConvertFrom-Json } catch { return $false }
    return (Test-HostProcess ([int]$m.pid) $m.startedAt)
}

# 見張り（close-watch.ps1）を、ウィンドウを出さずに別のプロセスで起動する
function Start-CloseWatch {
    param([Parameter(Mandatory)][string]$SessionId, [Parameter(Mandatory)][int]$HostPid, [ValidateSet('kick', 'resume')][string]$Source = 'kick',
        [string]$ParentSessionId = '', [string]$HostStartedAt = '', [int]$IntervalSeconds = 60)
    $script = Join-Path (Split-Path -Parent $PSScriptRoot) 'close-watch.ps1'
    $shell = (Get-Process -Id $PID).Path
    $a = "-NoProfile -ExecutionPolicy Bypass -File `"$script`" -SessionId $SessionId -HostPid $HostPid -Source $Source -IntervalSeconds $IntervalSeconds"
    if ($ParentSessionId) { $a += " -ParentSessionId `"$ParentSessionId`"" }
    if ($HostStartedAt) { $a += " -HostStartedAt `"$(ConvertTo-IsoTime $HostStartedAt)`"" }
    $conhost = if ($IsWindows) { Join-Path $env:SystemRoot 'System32\conhost.exe' } else { '' }
    if ($conhost -and (Test-Path -LiteralPath $conhost)) { return (Start-Process -FilePath $conhost -ArgumentList "--headless `"$shell`" $a" -WindowStyle Hidden -PassThru) }
    return (Start-Process -FilePath $shell -ArgumentList $a -PassThru)
}

# auto-resume-global が再開して、いま動いているセッション（state/running/<ID>.json の印。pid は再開のシェル）
function Get-ResumedSessions {
    param([string]$AutoResumeHome)
    $dir = Join-Path $AutoResumeHome 'state/running'
    $list = @()
    if (-not (Test-Path -LiteralPath $dir)) { return $list }
    foreach ($f in @(Get-ChildItem -LiteralPath $dir -Filter '*.json' -File -ErrorAction SilentlyContinue)) {
        try { $m = [IO.File]::ReadAllText($f.FullName, $script:Utf8NoBom) | ConvertFrom-Json } catch { continue }
        $sid = if ($m.PSObject.Properties['sessionId']) { [string]$m.sessionId } else { '' }
        $procId = if ($m.PSObject.Properties['pid']) { [int]$m.pid } else { 0 }
        $at = if ($m.PSObject.Properties['startedAt']) { ConvertTo-IsoTime $m.startedAt } else { '' }
        if (-not $sid -or -not (Test-HostProcess $procId $at)) { continue }
        $list += [pscustomobject]@{
            SessionId = $sid; Pid = $procId; StartedAt = $at
            ParentSessionId = $(if ($m.PSObject.Properties['parentSessionId']) { [string]$m.parentSessionId } else { '' })
        }
    }
    return $list
}

# 指令リポジトリごとの、PC の中の排他（名前付きミューテックス）。同じスレッドなら入れ子にできる。
# 取れなければ（TimeoutSeconds 秒）例外。前の持ち主が異常終了していたら（AbandonedMutexException）、そのまま取ったものとして使う
function Enter-ControlLock {
    param($Config, [int]$TimeoutSeconds = 180)
    $path = [IO.Path]::GetFullPath([string]$Config.controlRepoPath).TrimEnd('\', '/').ToLowerInvariant()
    $hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($path))).Substring(0, 16)
    $m = [Threading.Mutex]::new($false, "Local\auto-loop-control-$hash")
    $got = $false
    try { $got = $m.WaitOne([TimeSpan]::FromSeconds($TimeoutSeconds)) }
    catch [Threading.AbandonedMutexException] { $got = $true }
    if (-not $got) { $m.Dispose(); throw "指令リポジトリの排他を $TimeoutSeconds 秒で取れない（同じ PC の別のセッションが git の操作中）" }
    return $m
}

function Exit-ControlLock {
    param($Lock)
    if (-not $Lock) { return }
    try { $Lock.ReleaseMutex() } catch { }
    $Lock.Dispose()
}

# ---- 利用率（5 時間・週）。Claude Code のステータスラインに渡る JSON の rate_limits（Pro・Max の契約で、最初の応答のあとだけ出る）から ----
# statusline-usage.ps1 が state/usage.json に書き、kick.ps1（判断のたび）と kick-poll.ps1（見回りのたび。Update-PcUsage）が PC の状況（usage）に載せる。ダッシュボードが PC の表に出す
function Get-UsageFile { return (Join-Path (Get-LoopHome) 'state/usage.json') }

# 届いた JSON に無い窓（5 時間の窓が切れたあと、次の窓が始まるまでは five_hour が出ない）は、前の値（-Previous。Read-UsageSnapshot の戻り）の
# その窓を残す。ダッシュボードは解除時刻を過ぎた窓を、読み込み時点の推定（0%）と前の窓の値で出す。届いた窓が 1 つも無ければ $null（前の値をそのまま残す）
function ConvertTo-UsageSnapshot {
    param($StatusJson, [datetime]$Now = (Get-Date), $Previous = $null)
    if (-not $StatusJson -or -not ($StatusJson.PSObject.Properties.Name -contains 'rate_limits') -or -not $StatusJson.rate_limits) { return $null }
    $rl = $StatusJson.rate_limits
    $snap = [ordered]@{ capturedAt = $Now.ToString('yyyy-MM-ddTHH:mm:sszzz') }
    foreach ($pair in @(@('five_hour', 'fiveHour'), @('seven_day', 'sevenDay'))) {
        $w = if ($rl.PSObject.Properties.Name -contains $pair[0]) { $rl.($pair[0]) } else { $null }
        if (-not $w) { continue }
        $o = [ordered]@{}
        if ($w.PSObject.Properties.Name -contains 'used_percentage' -and $null -ne $w.used_percentage) {
            try { $o.usedPercentage = [math]::Round([double]$w.used_percentage, 1) } catch { }
        }
        if ($w.PSObject.Properties.Name -contains 'resets_at' -and $w.resets_at) {
            try { $o.resetsAt = [DateTimeOffset]::FromUnixTimeSeconds([long][double]$w.resets_at).ToLocalTime().ToString('yyyy-MM-ddTHH:mm:sszzz') } catch { }
        }
        if ($o.Count -gt 0) { $snap[$pair[1]] = $o }
    }
    if ($snap.Count -le 1) { return $null }
    if ($Previous) {
        foreach ($k in @('fiveHour', 'sevenDay')) {
            if ($snap.Contains($k)) { continue }
            $pw = if ($Previous -is [System.Collections.IDictionary]) { $Previous[$k] } elseif ($Previous.PSObject.Properties.Name -contains $k) { $Previous.$k } else { $null }
            if ($pw) { $snap[$k] = $pw }
        }
    }
    return $snap
}

# 利用率の窓の一覧（ConvertTo-UsageSnapshot / Read-UsageSnapshot の戻り → [{ kind; resetsAt; peak }]）。解除時刻の無い窓は除く
function ConvertTo-UsageWindowList {
    param($Snapshot)
    if (-not $Snapshot) { return @() }
    $get = { param($o, [string]$k) if ($o -is [System.Collections.IDictionary]) { if ($o.Contains($k)) { $o[$k] } else { $null } } elseif ($o -and $o.PSObject.Properties[$k]) { $o.$k } else { $null } }
    return @(foreach ($pair in @(@('fiveHour', 'five_hour'), @('sevenDay', 'seven_day'))) {
            $w = & $get $Snapshot $pair[0]
            $r = & $get $w 'resetsAt'
            if (-not $r) { continue }
            $p = & $get $w 'usedPercentage'
            [ordered]@{ kind = $pair[1]; resetsAt = (ConvertTo-IsoText $r); peak = $(if ($null -ne $p) { [double]$p } else { $null }) }
        })
}

function Get-UsageWindowsFile { return (Join-Path (Get-LoopHome) 'state/usage-windows.json') }

# ステータスラインが見た窓の履歴（state/usage-windows.json の windows。[{ kind; resetsAt; peak }]）。無い・読めなければ空
function Read-UsageWindows {
    param([string]$Path = (Get-UsageWindowsFile))
    if (-not (Test-Path -LiteralPath $Path)) { return @() }
    try { $j = [IO.File]::ReadAllText($Path, $script:Utf8NoBom) | ConvertFrom-Json } catch { return @() }
    return @($j.windows | Where-Object { $_ -and $_.kind -and $_.resetsAt } | ForEach-Object {
            [ordered]@{ kind = [string]$_.kind; resetsAt = (ConvertTo-IsoText $_.resetsAt); peak = $(if ($null -ne $_.peak) { [double]$_.peak } else { $null }) } })
}

# ステータスラインが見た窓（種類・解除時刻）と、その窓で見た最大の %（peak）を履歴に足す（statusline-usage.ps1 が呼ぶ）。
# 上限の帯（Update-LimitWindows）が、上限に近づかなかった窓も描けるように残す。新しい窓か、peak が上がったときだけ書く。
# 解除時刻が KeepDays 日より前のものは捨てる。戻り値: 書いたら $true
function Add-UsageWindows {
    param($Snapshot, [string]$Path = (Get-UsageWindowsFile), [int]$KeepDays = 8, [datetime]$Now = (Get-Date))
    $add = @(ConvertTo-UsageWindowList $Snapshot)
    if ($add.Count -eq 0) { return $false }
    $list = [System.Collections.Generic.List[object]]::new()
    foreach ($w in @(Read-UsageWindows -Path $Path)) { $list.Add($w) }
    $changed = $false
    foreach ($a in $add) {
        $e = $list | Where-Object { $_.kind -eq $a.kind -and $_.resetsAt -eq $a.resetsAt } | Select-Object -First 1
        if (-not $e) { $list.Add($a); $changed = $true; continue }
        if ($null -ne $a.peak -and ($null -eq $e.peak -or [double]$a.peak -gt [double]$e.peak)) { $e.peak = [double]$a.peak; $changed = $true }
    }
    $limit = $Now.AddDays(-$KeepDays)
    $kept = @($list | Where-Object { try { [datetimeoffset]::Parse($_.resetsAt).LocalDateTime -gt $limit } catch { $false } })
    if ($kept.Count -ne $list.Count) { $changed = $true }
    if (-not $changed) { return $false }
    $kept = @($kept | Sort-Object { [datetimeoffset]::Parse($_.resetsAt) }, { $_.kind })
    Write-AtomicText $Path ((@{ windows = $kept } | ConvertTo-Json -Depth 4) + "`n")
    return $true
}

# 一時ファイルに書いてから置き換える（書きかけを読まれない。複数のセッションが同時に書いても壊れない）。置き換えに失敗したら一時ファイルを消す
function Write-AtomicText {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Text)
    New-Item -ItemType Directory -Force (Split-Path -Parent $Path) | Out-Null
    $tmp = "$Path.$PID.tmp"
    try {
        [IO.File]::WriteAllText($tmp, $Text, $script:Utf8NoBom)
        Move-Item -LiteralPath $tmp -Destination $Path -Force -ErrorAction Stop
    }
    finally { if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue } }
}

function Save-UsageSnapshot {
    param([Parameter(Mandatory)]$Snapshot, [string]$Path = (Get-UsageFile))
    # 書きかけを読まれないよう、一時ファイルに書いてから置き換える（置き換えに失敗した一時ファイルは残さない）
    Write-AtomicText $Path ((([pscustomobject]$Snapshot) | ConvertTo-Json -Depth 4) + "`n")
}

# 前回の値を読む。値は書いた時点のもの（capturedAt）。解除時刻を過ぎた窓も残す（ダッシュボードが前の窓の値として添える）
function Read-UsageSnapshot {
    param([string]$Path = (Get-UsageFile))
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    try { $j = [IO.File]::ReadAllText($Path, $script:Utf8NoBom) | ConvertFrom-Json } catch { return $null }
    if (-not $j -or -not $j.capturedAt) { return $null }
    $o = [ordered]@{ capturedAt = (ConvertTo-IsoText $j.capturedAt) }
    foreach ($k in @('fiveHour', 'sevenDay')) {
        if (-not ($j.PSObject.Properties.Name -contains $k) -or -not $j.$k) { continue }
        $w = [ordered]@{}
        if ($j.$k.PSObject.Properties.Name -contains 'usedPercentage' -and $null -ne $j.$k.usedPercentage) { $w.usedPercentage = [double]$j.$k.usedPercentage }
        if ($j.$k.PSObject.Properties.Name -contains 'resetsAt' -and $j.$k.resetsAt) { $w.resetsAt = (ConvertTo-IsoText $j.$k.resetsAt) }
        if ($w.Count -gt 0) { $o[$k] = $w }
    }
    if ($o.Count -le 1) { return $null }
    return $o
}

# JSON を読む（日時の形の文字列を日時に変えない。PowerShell 7.1 の ConvertFrom-Json は変えてしまい、書き戻すと形が崩れる）
function Read-JsonKeepText {
    param([Parameter(Mandatory)][string]$Text)
    $reader = [Newtonsoft.Json.JsonTextReader]::new([IO.StringReader]::new($Text))
    $reader.DateParseHandling = [Newtonsoft.Json.DateParseHandling]::None
    # JObject は列挙できるので、そのまま返すと PowerShell が中身（JProperty）に展開する。カンマで包んで 1 つのまま返す
    try { return , [Newtonsoft.Json.Linq.JToken]::ReadFrom($reader) } finally { $reader.Close() }
}

# 利用率の比べる値（窓ごとの % と解除時刻。capturedAt は含めない）。$U は Read-UsageSnapshot の戻りか、JSON の usage（JToken）
function Get-UsageSignature {
    param($U)
    if ($null -eq $U) { return '' }
    $get = {
        param($o, [string]$k)
        if ($null -eq $o) { return $null }
        if ($o -is [Newtonsoft.Json.Linq.JObject]) { $t = $o[$k]; if ($null -eq $t -or $t.Type -eq [Newtonsoft.Json.Linq.JTokenType]::Null) { return $null }; if ($t -is [Newtonsoft.Json.Linq.JValue]) { return $t.Value } else { return , $t } }
        if ($o -is [System.Collections.IDictionary]) { if ($o.Contains($k)) { return $o[$k] } else { return $null } }
        return $null
    }
    $parts = foreach ($k in @('fiveHour', 'sevenDay')) {
        $w = & $get $U $k
        $p = & $get $w 'usedPercentage'
        $r = & $get $w 'resetsAt'
        $pt = if ($null -ne $p) { ([double]$p).ToString('0.###', [Globalization.CultureInfo]::InvariantCulture) } else { '' }
        $rt = if ($null -ne $r) { [string](ConvertTo-IsoText $r) } else { '' }
        "$k=$pt@$rt"
    }
    return ($parts -join ';')
}

# 利用率（state/usage.json）だけを、PC の状況（指令リポジトリの state/pcs/<agentId>.json の usage）に反映する。
# kick-poll.ps1 が見回り（kick.pollMinutes 分ごと）のたびに呼ぶ。kick.ps1 の判断（30 分〜数時間ごと）を待たずに、
# ステータスラインが書いた今の値をダッシュボードに届けるため（20261128-dashboard-pc-usage-percent）。
# % か解除時刻が変わったときだけ書く（capturedAt だけの違いでは書かない。コミットを増やさない）。ほかのキー（updatedAt = 最後の判断の時刻を含む）は変えない。
# 状況のファイルが無いときは作らない（kick.ps1 が作る）。このファイルだけをコミットし、作業ツリーにほかの変更が無いときだけ push する（Write-PcStatus と同じ）。
# 戻り値: 'written-pushed' / 'written-local…' / 'unchanged' / 'no-usage' / 'no-status' / 'failed: …'
function Update-PcUsage {
    param($Config, $Usage = (Read-UsageSnapshot), [switch]$NoWrite)
    if (-not $Usage) { return 'no-usage' }
    $repo = [string]$Config.controlRepoPath
    if (-not $repo -or -not (Test-Path -LiteralPath $repo)) { return 'failed: 指令リポジトリが無い' }
    $id = [string]$Config.agentId
    $rel = "state/pcs/$id.json"
    $file = Join-Path $repo $rel
    if (-not (Test-Path -LiteralPath $file)) { return 'no-status' }
    try { $doc = Read-JsonKeepText ([IO.File]::ReadAllText($file, $script:Utf8NoBom)) } catch { return "failed: 状況のファイルが読めない（$($_.Exception.Message)）" }
    if ($doc -isnot [Newtonsoft.Json.Linq.JObject]) { return 'failed: 状況のファイルがオブジェクトでない' }
    if ((Get-UsageSignature $doc['usage']) -eq (Get-UsageSignature $Usage)) { return 'unchanged' }
    if ($NoWrite) { return 'changed（書かない）' }
    $lock = Enter-ControlLock $Config
    try {
        $doc['usage'] = Read-JsonKeepText (([pscustomobject]$Usage) | ConvertTo-Json -Depth 4)
        $text = $doc.ToString([Newtonsoft.Json.Formatting]::Indented) -replace "`r`n", "`n"
        Write-LoopText $file ($text + "`n")
        Invoke-Git $repo @('add', '--', $rel) | Out-Null
        $c = Invoke-Git $repo @('commit', '-m', "[$id] pc-usage", '--', $rel)
        if ($c.Code -ne 0) { return "failed: commit $($c.Text.Trim())" }
    }
    catch { return "failed: $($_.Exception.Message)" }
    finally { Exit-ControlLock $lock }
    if ((Invoke-Git $repo @('status', '--porcelain')).Text.Trim()) { return 'written-local' }
    $r = Sync-ControlRepo $Config -Message "[$id] pc-usage"
    if ($r.Ok) { return 'written-pushed' } else { return "written-local（push できなかった: $($r.Reason)）" }
}

# この PC で手を動かしているセッションが担当しているタスク（進行中の印のうち、Test-SessionLive が生きているとみなすもの）。
# PC の状況（state/pcs/<agentId>.json）の running に書き、ダッシュボードが「Claude 実行中」と出す（20261128-status-labels）。
# 書くのはタスクの ID と案件だけ（セッションの ID・パス・中身は書かない）。並びは案件 → タスクの ID の順
function Get-RunningTasks {
    param([double]$BusyMinutes = 15, [string]$ProjectsDir = (Get-ClaudeProjectsDir))
    $out = [System.Collections.Generic.List[object]]::new()
    foreach ($m in @(Get-ActiveMarks)) {
        if (-not $m -or -not $m.PSObject.Properties['task']) { continue }
        $live = Test-SessionLive $m -BusyMinutes $BusyMinutes -ProjectsDir $ProjectsDir
        if (-not $live.Live) { continue }
        $proj = if ($m.PSObject.Properties['project']) { [string]$m.project } else { '' }
        $out.Add([ordered]@{ project = $proj; task = [string]$m.task })
    }
    # カンマで包まない（呼び出し側が @() で受ける。包むと配列の中に配列ができる）
    return @($out | Sort-Object { $_.project }, { $_.task })
}

# 実行中のタスク（Get-RunningTasks）だけを、PC の状況の running に反映する。kick-poll.ps1 が見回りのたびに呼ぶ（Update-PcUsage と同じ考え方）。
# 並び（案件/タスク）が変わったときだけ書く。ほかのキーは変えない。状況のファイルが無いときは作らない（kick.ps1 が作る）。
# 戻り値: 'written-pushed' / 'written-local…' / 'unchanged' / 'no-status' / 'changed（書かない）' / 'failed: …'
function Update-PcRunning {
    param($Config, $Running = $null, [switch]$NoWrite)
    if ($null -eq $Running) { $Running = Get-RunningTasks }
    $repo = [string]$Config.controlRepoPath
    if (-not $repo -or -not (Test-Path -LiteralPath $repo)) { return 'failed: 指令リポジトリが無い' }
    $id = [string]$Config.agentId
    $rel = "state/pcs/$id.json"
    $file = Join-Path $repo $rel
    if (-not (Test-Path -LiteralPath $file)) { return 'no-status' }
    try { $doc = Read-JsonKeepText ([IO.File]::ReadAllText($file, $script:Utf8NoBom)) } catch { return "failed: 状況のファイルが読めない（$($_.Exception.Message)）" }
    if ($doc -isnot [Newtonsoft.Json.Linq.JObject]) { return 'failed: 状況のファイルがオブジェクトでない' }
    $sig = { param($list) (@($list) | ForEach-Object { "$($_['project'])/$($_['task'])" }) -join ';' }
    $old = @()
    if ($doc['running'] -is [Newtonsoft.Json.Linq.JArray]) { $old = @($doc['running'] | ForEach-Object { @{ project = [string]$_['project']; task = [string]$_['task'] } }) }
    if ((& $sig $old) -eq (& $sig @($Running))) { return 'unchanged' }
    if ($NoWrite) { return 'changed（書かない）' }
    $lock = Enter-ControlLock $Config
    try {
        $json = if (@($Running).Count) { ConvertTo-Json -InputObject @($Running) -Depth 3 } else { '[]' }
        $doc['running'] = Read-JsonKeepText $json
        $text = $doc.ToString([Newtonsoft.Json.Formatting]::Indented) -replace "`r`n", "`n"
        Write-LoopText $file ($text + "`n")
        Invoke-Git $repo @('add', '--', $rel) | Out-Null
        $c = Invoke-Git $repo @('commit', '-m', "[$id] pc-running", '--', $rel)
        if ($c.Code -ne 0) { return "failed: commit $($c.Text.Trim())" }
    }
    catch { return "failed: $($_.Exception.Message)" }
    finally { Exit-ControlLock $lock }
    if ((Invoke-Git $repo @('status', '--porcelain')).Text.Trim()) { return 'written-local' }
    $r = Sync-ControlRepo $Config -Message "[$id] pc-running"
    if ($r.Ok) { return 'written-pushed' } else { return "written-local（push できなかった: $($r.Reason)）" }
}

# 直近のスリープ（入った時刻・理由・戻った時刻・戻したもの）を、Windows のイベント ログから機械的に読む（Claude を使わない。20261205-loopkit-check-sleep-timing）。
#   Power-Troubleshooter の ID 1（復帰）: SleepTime・WakeTime（UTC）・WakeSourceType（1 = 電源ボタンなど利用者の操作、8 = スリープ解除タイマー）・WakeSourceText（タイマーならタスク名を含む）
#   Kernel-Power の ID 42（スリープに入る）: Reason（4 = Application API〈auto-resume-global の sleep-on-limit などスクリプト〉、7 = System Idle〈Windows のアイドル〉、0 = 電源ボタン・ふた）
# Windows 以外・読めないときは $null。時刻はローカルの ISO（+09:00 など）
function Get-LastSleepRecord {
    if (-not $IsWindows) { return $null }
    try {
        $w = Get-WinEvent -FilterHashtable @{ LogName = 'System'; Id = 1; ProviderName = 'Microsoft-Windows-Power-Troubleshooter' } -MaxEvents 1 -ErrorAction Stop
    }
    catch { return $null }
    $d = @{}
    foreach ($x in @(([xml]$w.ToXml()).Event.EventData.Data)) { $d[[string]$x.GetAttribute('Name')] = [string]$x.InnerText }   # 空の項目は #text が無い
    $parse = { param([string]$s) try { [datetimeoffset]::Parse($s, [Globalization.CultureInfo]::InvariantCulture).ToLocalTime() } catch { $null } }
    $slept = & $parse $d['SleepTime']; $woke = & $parse $d['WakeTime']
    if (-not $slept -or -not $woke) { return $null }
    $reasonCode = $null
    try {
        # 入った時刻の前後 3 分の ID 42。時計の合わせ直しで少しずれることがある
        $from = $slept.LocalDateTime.AddMinutes(-3); $to = $slept.LocalDateTime.AddMinutes(3)
        $s = Get-WinEvent -FilterHashtable @{ LogName = 'System'; Id = 42; ProviderName = 'Microsoft-Windows-Kernel-Power'; StartTime = $from; EndTime = $to } -MaxEvents 1 -ErrorAction Stop
        foreach ($x in @(([xml]$s.ToXml()).Event.EventData.Data)) { if ([string]$x.GetAttribute('Name') -eq 'Reason') { $reasonCode = [int]$x.InnerText } }
    }
    catch { }
    $reason = switch ($reasonCode) { 0 { 'button-or-lid' } 4 { 'application-api' } 7 { 'system-idle' } $null { 'unknown' } default { "code-$reasonCode" } }
    $wakeType = 0; [void][int]::TryParse([string]$d['WakeSourceType'], [ref]$wakeType)
    $wake = switch ($wakeType) { 1 { 'user' } 8 { 'timer' } default { "type-$wakeType" } }
    $wakeTask = ''
    if ($d['WakeSourceText'] -match "NT TASK\\([^']+)'") { $wakeTask = $Matches[1] }
    $fmt = 'yyyy-MM-ddTHH:mm:sszzz'
    return [ordered]@{
        sleptAt  = $slept.ToString($fmt)
        wokeAt   = $woke.ToString($fmt)
        hours    = [math]::Round(($woke - $slept).TotalHours, 2)
        reason   = $reason
        wake     = $wake
        wakeTask = $wakeTask
    }
}

# 自動起動のタスク AutoLoopKick は、ログオン・スリープ解除・一定間隔の 3 つのトリガーで同じ kick.ps1 を（-Trigger なしで）呼ぶ。
# タスクスケジューラはどのトリガーで動いたかを渡さないので、直近の復帰とログオンの時刻から推定する（20261211-kick-trigger-log）。
#   どちらのトリガーも 3 分の遅れ（PT3M）で動くので、WindowMinutes（既定 10 分）の内に復帰・ログオンがあれば、それと見る。復帰を先に見る
#   どちらでもなく、間隔（IntervalMinutes）が設定されていれば interval。それも無ければ unknown
# 戻り値: [pscustomobject]@{ Trigger = 'wake' / 'logon' / 'interval' / 'unknown'; Note = ログに書く根拠 }
function Get-KickTriggerGuess {
    param([datetime]$Now = (Get-Date), $WokeAt = $null, $LogonAt = $null, [int]$IntervalMinutes = 0, [int]$WindowMinutes = 10)
    $within = { param($t) $null -ne $t -and ([datetime]$t) -le $Now.AddMinutes(1) -and ($Now - [datetime]$t).TotalMinutes -le $WindowMinutes }
    $fmt = { param($t) if ($null -eq $t) { 'なし' } else { ([datetime]$t).ToString('MM/dd HH:mm') } }
    $facts = "直近の復帰 $(& $fmt $WokeAt)、ログオン $(& $fmt $LogonAt)、間隔 $(if ($IntervalMinutes -gt 0) { "$IntervalMinutes 分" } else { 'なし' })"
    $t = if (& $within $WokeAt) { 'wake' } elseif (& $within $LogonAt) { 'logon' } elseif ($IntervalMinutes -gt 0) { 'interval' } else { 'unknown' }
    return [pscustomobject]@{ Trigger = $t; Note = "推定。$facts" }
}

# Get-KickTriggerGuess に渡す時刻を、この PC から軽く読む。復帰 = Power-Troubleshooter の ID 1 の記録時刻、
# ログオン = このユーザーの explorer.exe のうち最も早い起動時刻（ログオンで始まる）。Windows 以外・読めないものは $null
function Get-KickTriggerFacts {
    $woke = $null; $logon = $null
    if (-not $IsWindows) { return [pscustomobject]@{ WokeAt = $null; LogonAt = $null } }
    try { $woke = (Get-WinEvent -FilterHashtable @{ LogName = 'System'; Id = 1; ProviderName = 'Microsoft-Windows-Power-Troubleshooter' } -MaxEvents 1 -ErrorAction Stop).TimeCreated } catch { }
    try {
        $sid = [Diagnostics.Process]::GetCurrentProcess().SessionId
        $logon = @(Get-Process -Name explorer -ErrorAction Stop | Where-Object { $_.SessionId -eq $sid } | ForEach-Object { try { $_.StartTime } catch { } } | Where-Object { $_ } | Sort-Object) | Select-Object -First 1
    }
    catch { }
    return [pscustomobject]@{ WokeAt = $woke; LogonAt = $logon }
}

# 利用率（usage。JToken かハッシュ）が、スリープに入った時刻（ISO）より前に取ったものか。capturedAt が無い・読めないときは $false
function Test-UsageBeforeSleep {
    param($Usage, [string]$SleptAt)
    if ($null -eq $Usage) { return $false }
    $cap = [string]$Usage['capturedAt']
    if (-not $cap -or -not $SleptAt) { return $false }
    try {
        $inv = [Globalization.CultureInfo]::InvariantCulture
        return ([datetimeoffset]::Parse($cap, $inv) -lt [datetimeoffset]::Parse($SleptAt, $inv))
    }
    catch { return $false }
}

# 直近のスリープ（Get-LastSleepRecord）を、PC の状況（state/pcs/<agentId>.json）の lastSleep に書く。kick-poll.ps1 が見回りのたびに呼ぶ。
# 入った時刻が前と同じなら書かない。usageBefore に、書く前の usage（スリープ前に見回りが載せた値）を写す。kick-poll.ps1 は Update-PcUsage より先に呼ぶ。
# usage の capturedAt が入った時刻より前のときだけ写す（後・無い・読めないときは写さない。起きた後の値を「直前の利用率」にしない。Test-UsageBeforeSleep）
# 戻り値: [pscustomobject]@{ Result = 'written-pushed' / 'written-local…' / 'unchanged' / 'no-record' / 'no-status' / 'changed（書かない）' / 'failed: …'; Record = 書いた lastSleep }
function Update-PcSleep {
    param($Config, $Record = (Get-LastSleepRecord), [switch]$NoWrite)
    $res = { param($r, $rec = $null) [pscustomobject]@{ Result = $r; Record = $rec } }
    if (-not $Record) { return (& $res 'no-record') }
    $repo = [string]$Config.controlRepoPath
    if (-not $repo -or -not (Test-Path -LiteralPath $repo)) { return (& $res 'failed: 指令リポジトリが無い') }
    $id = [string]$Config.agentId
    $rel = "state/pcs/$id.json"
    $file = Join-Path $repo $rel
    if (-not (Test-Path -LiteralPath $file)) { return (& $res 'no-status') }
    try { $doc = Read-JsonKeepText ([IO.File]::ReadAllText($file, $script:Utf8NoBom)) } catch { return (& $res "failed: 状況のファイルが読めない（$($_.Exception.Message)）") }
    if ($doc -isnot [Newtonsoft.Json.Linq.JObject]) { return (& $res 'failed: 状況のファイルがオブジェクトでない') }
    $old = $doc['lastSleep']
    if ($old -is [Newtonsoft.Json.Linq.JObject] -and [string]$old['sleptAt'] -eq [string]$Record.sleptAt) { return (& $res 'unchanged') }
    $rec = [ordered]@{}
    foreach ($k in $Record.Keys) { $rec[$k] = $Record[$k] }
    # 書く前の usage（スリープ前の見回りが載せた値）。ログ用の短い形も添える
    # if を式にすると JObject が中身に展開されるので、代入で受ける
    $before = $null
    if ($doc['usage'] -is [Newtonsoft.Json.Linq.JObject] -and (Test-UsageBeforeSleep $doc['usage'] ([string]$Record.sleptAt))) { $before = $doc['usage'].DeepClone() }
    if ($before) {
        $parts = foreach ($pair in @(@('fiveHour', '5 時間'), @('sevenDay', '週'))) {
            $win = $before[$pair[0]]
            if ($win -isnot [Newtonsoft.Json.Linq.JObject] -or $null -eq $win['usedPercentage']) { continue }
            $pct = ([double]$win['usedPercentage']).ToString('0.#', [Globalization.CultureInfo]::InvariantCulture)
            $rs = try { ([datetimeoffset]::Parse([string]$win['resetsAt'], [Globalization.CultureInfo]::InvariantCulture)).ToLocalTime().ToString('MM/dd HH:mm') } catch { '' }
            "$($pair[1]) $pct%$(if ($rs) { "（解除 $rs）" })"
        }
        $cap = try { ([datetimeoffset]::Parse([string]$before['capturedAt'], [Globalization.CultureInfo]::InvariantCulture)).ToLocalTime().ToString('MM/dd HH:mm') } catch { '' }
        if ($parts) { $rec.usageBeforeText = (@($parts) -join '・') + $(if ($cap) { "（$cap 時点）" } else { '' }) }
    }
    if ($NoWrite) { return (& $res 'changed（書かない）' $rec) }
    $lock = Enter-ControlLock $Config
    try {
        $plain = [ordered]@{}
        foreach ($k in $Record.Keys) { $plain[$k] = $Record[$k] }
        $tok = Read-JsonKeepText (([pscustomobject]$plain) | ConvertTo-Json -Depth 4)
        if ($before) { $tok['usageBefore'] = $before }
        $doc['lastSleep'] = $tok
        $text = $doc.ToString([Newtonsoft.Json.Formatting]::Indented) -replace "`r`n", "`n"
        Write-LoopText $file ($text + "`n")
        Invoke-Git $repo @('add', '--', $rel) | Out-Null
        $c = Invoke-Git $repo @('commit', '-m', "[$id] pc-sleep", '--', $rel)
        if ($c.Code -ne 0) { return (& $res "failed: commit $($c.Text.Trim())" $rec) }
    }
    catch { return (& $res "failed: $($_.Exception.Message)" $rec) }
    finally { Exit-ControlLock $lock }
    if ((Invoke-Git $repo @('status', '--porcelain')).Text.Trim()) { return (& $res 'written-local' $rec) }
    $r = Sync-ControlRepo $Config -Message "[$id] pc-sleep"
    if ($r.Ok) { return (& $res 'written-pushed' $rec) } else { return (& $res "written-local（push できなかった: $($r.Reason)）" $rec) }
}

# スリープの記録を 1 行にする（ログ用）。$Rec は Update-PcSleep の Record
function Format-SleepRecord {
    param($Rec)
    $reasonText = switch ([string]$Rec.reason) {
        'system-idle' { 'System Idle（Windows のアイドル。スリープを止める要求が無かった）' }
        'application-api' { 'Application API（スクリプト。上限のスリープなど）' }
        'button-or-lid' { '電源ボタン・ふた' }
        default { [string]$Rec.reason }
    }
    $wakeText = switch ([string]$Rec.wake) { 'user' { '利用者の操作' } 'timer' { "スリープ解除タイマー$(if ($Rec.wakeTask) { "（$($Rec.wakeTask)）" })" } default { [string]$Rec.wake } }
    $t = { param($s) try { ([datetimeoffset]::Parse([string]$s, [Globalization.CultureInfo]::InvariantCulture)).ToLocalTime().ToString('MM/dd HH:mm') } catch { [string]$s } }
    $line = "$(& $t $Rec.sleptAt) にスリープ → $(& $t $Rec.wokeAt) に復帰（$($Rec.hours) 時間）。理由: $reasonText。復帰: $wakeText"
    if ($Rec.Contains('usageBeforeText') -and $Rec.usageBeforeText) { $line += "。直前の利用率: $($Rec.usageBeforeText)" }
    return $line
}

# ---- 確認の復帰（1 日に数回 PC を起こして kick.ps1 を動かす。20261211-troubleshooting-waking） ----
# Windows のアイドルのスリープなど、復帰のタスクが登録されないまま眠ったときの取りこぼしを拾う。
# タスク AutoLoopKickCheck（WakeToRun。1 回だけのトリガー）を、次の時刻に登録し直し続ける（kick.ps1 と kick-poll.ps1 が呼ぶ）。
# やることが無ければ何もしないので、PC は Windows の無人のスリープ（復帰の後の約 2 分）でまた眠る

# 'HH:mm,HH:mm,…' を読んで、Now より後の最初の時刻を返す。BlockedUntil（上限の解除時刻）より前の時刻は飛ばす。時刻が 1 つも読めなければ $null
function Get-CheckWakeSlot {
    param([string]$Times, [datetime]$Now = (Get-Date), $BlockedUntil = $null)
    $slots = @(([string]$Times -split '[,\s、]+') | Where-Object { $_ -match '^\d{1,2}:\d{2}$' } | ForEach-Object {
            $h, $m = $_ -split ':'
            if ([int]$h -lt 24 -and [int]$m -lt 60) { [timespan]::new([int]$h, [int]$m, 0) }
        } | Sort-Object -Unique)
    if ($slots.Count -eq 0) { return $null }
    $from = $Now
    if ($null -ne $BlockedUntil -and ([datetime]$BlockedUntil) -gt $from) { $from = [datetime]$BlockedUntil }
    for ($d = 0; $d -le 8; $d++) {
        foreach ($s in $slots) {
            $t = $from.Date.AddDays($d).Add($s)
            if ($t -gt $from) { return $t }
        }
    }
    return $null
}

# 利用率（Read-UsageSnapshot の戻り）で、使い切った窓（usedPercentage が 100 以上）のうち、解除がまだ先のものの最も遅い解除時刻。無ければ $null。
# 週の上限に当たったまま途中で起こしても意味がないので、確認の復帰はこの時刻まで飛ばす
function Get-UsageBlockedUntil {
    param($Usage, [datetime]$Now = (Get-Date))
    if ($null -eq $Usage) { return $null }
    $until = $null
    foreach ($k in @('fiveHour', 'sevenDay')) {
        $w = $Usage[$k]
        if ($null -eq $w -or $null -eq $w['usedPercentage'] -or -not $w['resetsAt']) { continue }
        if ([double]$w['usedPercentage'] -lt 100) { continue }
        try { $r = ([datetimeoffset]::Parse([string]$w['resetsAt'], [Globalization.CultureInfo]::InvariantCulture)).LocalDateTime } catch { continue }
        if ($r -gt $Now -and (-not $until -or $r -gt $until)) { $until = $r }
    }
    return $until
}

# タスク AutoLoopKickCheck を、次の確認の時刻に合わせる。登録してある時刻（state/kick-check.json の taskAt）と同じなら何もしない。
# kick.checkWakeTimes が空ならタスクを消す。BlockedUntil は呼び手が渡す上限の解除時刻（kick.ps1 は記録の上限も渡す）。利用率の使い切りはここで見る。
# 戻り値: [pscustomobject]@{ At = 次の時刻（$null なら無し）; Blocked = 飛ばした先の時刻; Result = 'registered' / 'unchanged' / 'removed' / 'off' / 'dry' / 'failed: …' }
function Sync-CheckWakeTask {
    param($Kick, [string]$KickScript, $BlockedUntil = $null, $Pause = $null, [switch]$NoWrite, [switch]$SkipSystemChecks, [datetime]$Now = (Get-Date))
    $name = 'AutoLoopKickCheck'
    $file = Join-Path (Get-LoopHome) 'state/kick-check.json'
    $prev = ''; $prevBlocked = $null
    if (Test-Path -LiteralPath $file) {
        try {
            $st = [IO.File]::ReadAllText($file, $script:Utf8NoBom) | ConvertFrom-Json
            $prev = ConvertTo-IsoText $st.taskAt
            if ($st.blockedUntil) { $prevBlocked = ([datetimeoffset]::Parse((ConvertTo-IsoText $st.blockedUntil), [Globalization.CultureInfo]::InvariantCulture)).LocalDateTime }
        }
        catch { }
    }
    # 解除待ちの時刻: 呼び手が渡したもの（kick.ps1 は記録の上限）・利用率の使い切り・前に決めたもの（まだ先なら。見回りが記録を読まずに呼んでも、前の判断を崩さない）の最も遅いもの
    $blocked = $null
    foreach ($c in @($BlockedUntil, (Get-UsageBlockedUntil (Read-UsageSnapshot) -Now $Now), $prevBlocked)) {
        if ($null -ne $c -and ([datetime]$c) -gt $Now -and (-not $blocked -or ([datetime]$c) -gt $blocked)) { $blocked = [datetime]$c }
    }
    # エージェントの一時停止（Get-LoopPause）: 期限までは起こさない（期限なしなら復帰のタスクを消す）。前に決めた解除待ち（blockedUntil）には残さない
    #（期限の前に解除されたら、次の見回りでふつうの時刻に戻すため）
    $slotFrom = $blocked
    if ($Pause -and $Pause.Active -and $Pause.Until -and ($null -eq $slotFrom -or $Pause.Until.LocalDateTime -gt $slotFrom)) { $slotFrom = $Pause.Until.LocalDateTime }
    $at = if ($Pause -and $Pause.Active -and -not $Pause.Until) { $null } else { Get-CheckWakeSlot -Times ([string]$Kick.checkWakeTimes) -Now $Now -BlockedUntil $slotFrom }
    $res = { param($r) [pscustomobject]@{ At = $at; Blocked = $blocked; Result = $r } }
    $atIso = if ($at) { $at.ToString('yyyy-MM-ddTHH:mm:sszzz') } else { '' }
    if ($NoWrite) { return (& $res 'dry') }
    if (-not $IsWindows -or $SkipSystemChecks) { return (& $res 'off') }
    $exists = [bool](Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue)
    try {
        if (-not $at -or -not $Kick.enabled) {
            if ($exists) { Unregister-ScheduledTask -TaskName $name -Confirm:$false; Write-LoopText $file (([pscustomobject]@{ taskAt = '' }) | ConvertTo-Json); return (& $res 'removed') }
            return (& $res 'off')
        }
        if ($exists -and $prev -eq $atIso) { return (& $res 'unchanged') }
        $shell = (Get-Process -Id $PID).Path
        $xml = New-KickTaskXml -Kind check -KickScript $KickScript -Shell $shell -User "$env:USERDOMAIN\$env:USERNAME" -At $at
        Register-ScheduledTask -TaskName $name -Xml $xml -Force | Out-Null
        New-Item -ItemType Directory -Force (Split-Path -Parent $file) | Out-Null
        Write-LoopText $file (([pscustomobject]@{ taskAt = $atIso; blockedUntil = $(if ($blocked) { ([datetime]$blocked).ToString('yyyy-MM-ddTHH:mm:sszzz') } else { '' }) }) | ConvertTo-Json)
        return (& $res 'registered')
    }
    catch { return (& $res "failed: $($_.Exception.Message)") }
}

# PC を起こすタスク（ClaudeAutoResumeGlobal-Wake・AutoLoopKickWeekly・AutoLoopKickCheck）のうち、次に動くもの。
# 戻り値: [ordered]@{ at = ISO; task = タスク名 }。無い・Windows 以外なら $null
function Get-NextWakeInfo {
    param([datetime]$Now = (Get-Date))
    if (-not $IsWindows) { return $null }
    $best = $null
    foreach ($n in @('ClaudeAutoResumeGlobal-Wake', 'AutoLoopKickWeekly', 'AutoLoopKickCheck')) {
        try {
            $t = Get-ScheduledTask -TaskName $n -ErrorAction Stop
            if ($t.State -eq 'Disabled' -or -not $t.Settings.WakeToRun) { continue }
            $i = Get-ScheduledTaskInfo -TaskName $n -ErrorAction Stop
            if ($i.NextRunTime -and $i.NextRunTime -gt $Now -and (-not $best -or $i.NextRunTime -lt $best.At)) { $best = [pscustomobject]@{ At = $i.NextRunTime; Task = $n } }
        }
        catch { }
    }
    if (-not $best) { return $null }
    return [ordered]@{ at = $best.At.ToString('yyyy-MM-ddTHH:mm:sszzz'); task = $best.Task }
}

# PC の状況の sleepState（スリープに入る予定・入った時刻。sleep-prompt.ps1 が pc-sleep-note.ps1 で書く）が、もう古いか。
# 見回り（kick-poll.ps1）が動いている = PC は起きているので、入った（sleeping）・予定（pending）の時刻から Minutes 分より後なら古い
function Test-SleepStateStale {
    param($State, [datetime]$Now = (Get-Date), [double]$Minutes = 3)
    if ($null -eq $State) { return $false }
    $at = [string]$State['since']
    if (-not $at) { $at = [string]$State['plannedAt'] }
    if (-not $at) { return $true }
    try { return (([datetimeoffset]::Parse($at, [Globalization.CultureInfo]::InvariantCulture)).LocalDateTime.AddMinutes($Minutes) -lt $Now) } catch { return $true }
}

# PC の状況の電源の項目を書き換える。Set: 書き換えるキーと値（値が $null ならキーを消す）。ClearStale: 古い sleepState を消す。
# 変わったときだけ、このファイルだけをコミットし、ほかの変更が無ければ push する（-NoPush なら push しない。-PushTimeoutSeconds は使わない）。
# 戻り値: 'written-pushed' / 'written-local…' / 'unchanged' / 'no-status' / 'changed（書かない）' / 'failed: …'
function Update-PcPower {
    param($Config, [hashtable]$Set = @{}, [switch]$ClearStale, [switch]$KeepSleeping, [switch]$NoWrite, [switch]$NoPush, [datetime]$Now = (Get-Date))
    $repo = [string]$Config.controlRepoPath
    if (-not $repo -or -not (Test-Path -LiteralPath $repo)) { return 'failed: 指令リポジトリが無い' }
    $id = [string]$Config.agentId
    $rel = "state/pcs/$id.json"
    $file = Join-Path $repo $rel
    if (-not (Test-Path -LiteralPath $file)) { return 'no-status' }
    $lock = $null
    try {
        if (-not $NoWrite) { $lock = Enter-ControlLock $Config }
        try { $doc = Read-JsonKeepText ([IO.File]::ReadAllText($file, $script:Utf8NoBom)) } catch { return "failed: 状況のファイルが読めない（$($_.Exception.Message)）" }
        if ($doc -isnot [Newtonsoft.Json.Linq.JObject]) { return 'failed: 状況のファイルがオブジェクトでない' }
        $before = $doc.ToString([Newtonsoft.Json.Formatting]::None)
        foreach ($k in $Set.Keys) {
            # KeepSleeping: 入った印（sleeping。新しいもの）を、後から届いた予定（pending）で上書きしない（確認の画面の「今すぐスリープ」で、2 つの書き込みが前後したとき）
            if ($k -eq 'sleepState' -and $KeepSleeping -and $doc['sleepState'] -is [Newtonsoft.Json.Linq.JObject] -and [string]$doc['sleepState']['state'] -eq 'sleeping' -and -not (Test-SleepStateStale $doc['sleepState'] -Now $Now)) { continue }
            if ($null -eq $Set[$k]) { [void]$doc.Remove($k) }
            else { $doc[$k] = Read-JsonKeepText (([pscustomobject]$Set[$k]) | ConvertTo-Json -Depth 4) }
        }
        if ($ClearStale -and -not $Set.ContainsKey('sleepState') -and $doc['sleepState'] -is [Newtonsoft.Json.Linq.JObject] -and (Test-SleepStateStale $doc['sleepState'] -Now $Now)) { [void]$doc.Remove('sleepState') }
        if ($doc.ToString([Newtonsoft.Json.Formatting]::None) -eq $before) { return 'unchanged' }
        if ($NoWrite) { return 'changed（書かない）' }
        $text = $doc.ToString([Newtonsoft.Json.Formatting]::Indented) -replace "`r`n", "`n"
        Write-LoopText $file ($text + "`n")
        Invoke-Git $repo @('add', '--', $rel) | Out-Null
        $c = Invoke-Git $repo @('commit', '-m', "[$id] pc-power", '--', $rel)
        if ($c.Code -ne 0) { return "failed: commit $($c.Text.Trim())" }
    }
    catch { return "failed: $($_.Exception.Message)" }
    finally { if ($lock) { Exit-ControlLock $lock } }
    if ($NoPush) { return 'written-local' }
    if ((Invoke-Git $repo @('status', '--porcelain')).Text.Trim()) { return 'written-local' }
    $r = Sync-ControlRepo $Config -Message "[$id] pc-power"
    if ($r.Ok) { return 'written-pushed' } else { return "written-local（push できなかった: $($r.Reason)）" }
}


# ---- エージェントの一時停止（指令リポジトリの state/pause.json。20261218-claude-usage-pause） ----
# キットの外で Claude を使いたい期間、キットが Claude を起こす動き（自動起動・即時実行・上限からの自動再開・確認の復帰・クラウドの起票）を止める。
# 全 PC・クラウドで 1 つ。形: { "until": "<ISO。この時刻まで止める>", "by": "<誰が>", "reason": "<理由。任意>", "setAt": "<ISO>" }
# until が過ぎたら止めない（ファイルは残っていてよい）。until が空・読めないときは「解除するまで止める」とみなす（止める側に倒す）
function Get-LoopPausePath { param($Config) return (Join-Path ([string]$Config.controlRepoPath) 'state/pause.json') }

# 戻り値: Active（いま止めているか）・Until（[datetimeoffset]。期限なしなら $null）・UntilText・By・Reason・SetAt・Exists・Expired・Path
function Get-LoopPause {
    param($Config, [datetimeoffset]$Now = [datetimeoffset]::Now)
    $file = Get-LoopPausePath $Config
    $p = [pscustomobject]@{ Active = $false; Until = $null; UntilText = ''; By = ''; Reason = ''; SetAt = ''; Exists = $false; Expired = $false; Path = $file }
    if (-not (Test-Path -LiteralPath $file)) { return $p }
    $p.Exists = $true
    $j = $null
    try { $j = [IO.File]::ReadAllText($file, $script:Utf8NoBom) | ConvertFrom-Json } catch { }
    $get = { param($n) if ($j -and $j.PSObject.Properties[$n] -and $null -ne $j.$n) { $j.$n } else { $null } }
    $p.UntilText = ConvertTo-IsoText (& $get 'until')
    $p.By = [string](& $get 'by'); $p.Reason = [string](& $get 'reason'); $p.SetAt = ConvertTo-IsoText (& $get 'setAt')
    if ($p.UntilText) {
        try { $p.Until = [datetimeoffset]::Parse($p.UntilText, [Globalization.CultureInfo]::InvariantCulture) } catch { $p.Until = $null }
    }
    if ($p.Until) { $p.Expired = ($p.Until -le $Now); $p.Active = -not $p.Expired }
    else { $p.Active = $true }   # 期限が無い・読めない: 解除するまで止める
    return $p
}

# 一時停止を 1 行で表す（ログ・一覧・見送りの理由）
function Format-LoopPause {
    param($Pause)
    if (-not $Pause -or -not $Pause.Active) { return '' }
    $until = if ($Pause.Until) { "$($Pause.Until.LocalDateTime.ToString('yyyy-MM-dd HH:mm')) まで" } else { '期限なし（解除するまで）' }
    return "エージェントの一時停止中（$until$(if ($Pause.By) { "。$($Pause.By) が設定" })$(if ($Pause.Reason) { "。理由: $($Pause.Reason)" })）"
}

# 期限つきの設定（state/pause.json・state/boost.json）を書く・消す。そのファイルだけをコミットし、作業ツリーにほかの変更が無ければ push する（Remove-KickRequest と同じ考え方）。
# 戻り値: 'written-pushed' / 'written-local…' / 'removed-pushed' / 'removed-local…' / 'absent' / 'failed: …'
function Set-ControlPeriod {
    param($Config, [ValidateSet('pause', 'boost')][string]$Name, $Until = $null, [switch]$Clear, [string]$By = '', [string]$Reason = '', [System.Collections.IDictionary]$Extra = @{})
    $repo = [string]$Config.controlRepoPath
    $id = [string]$Config.agentId
    $rel = "state/$Name.json"
    $file = Join-Path $repo $rel
    $kind = 'written'
    $lock = Enter-ControlLock $Config
    try {
        if ($Clear) {
            if (-not (Test-Path -LiteralPath $file)) { return 'absent' }
            $kind = 'removed'
            if ((Invoke-Git $repo @('ls-files', '--', $rel)).Text.Trim()) {
                $rm = Invoke-Git $repo @('rm', '-q', '--', $rel)
                if ($rm.Code -ne 0) { return "failed: rm $($rm.Text.Trim())" }
            }
            else { Remove-Item -LiteralPath $file -Force; return 'removed-local（コミットされていない印）' }
            $msg = "[$id] ${Name}: 解除"
        }
        else {
            $u = if ($Until -is [datetimeoffset]) { $Until } elseif ($Until -is [datetime]) { [datetimeoffset]$Until } else { $null }
            if (-not $u) { return 'failed: 期限（Until）が要る' }
            New-Item -ItemType Directory -Force (Split-Path -Parent $file) | Out-Null
            $doc = [ordered]@{ until = $u.ToString('yyyy-MM-ddTHH:mm:sszzz') }
            foreach ($k in $Extra.Keys) { $doc[$k] = $Extra[$k] }
            $doc.by = $(if ($By) { $By } else { $id }); $doc.reason = $Reason; $doc.setAt = (Get-NowIso)
            Write-LoopText $file ((($doc | ConvertTo-Json) -replace "`r`n", "`n") + "`n")
            Invoke-Git $repo @('add', '--', $rel) | Out-Null
            $msg = "[$id] ${Name}: $($u.ToString('yyyy-MM-dd HH:mm')) まで"
        }
        $c = Invoke-Git $repo @('commit', '-m', $msg, '--', $rel)
        if ($c.Code -ne 0) { return "failed: commit $($c.Text.Trim())" }
    }
    finally { Exit-ControlLock $lock }
    if ((Invoke-Git $repo @('status', '--porcelain')).Text.Trim()) { return "$kind-local（ほかの変更があるので push していない。sync.ps1 で送る）" }
    $r = Sync-ControlRepo $Config -Message "[$id] $Name"
    if ($r.Ok) { return "$kind-pushed" } else { return "$kind-local（push できなかった: $($r.Reason)）" }
}

# 一時停止を書く・消す（Clear）。戻り値は Set-ControlPeriod
function Set-LoopPause {
    param($Config, $Until = $null, [switch]$Clear, [string]$By = '', [string]$Reason = '')
    return Set-ControlPeriod $Config -Name pause -Until $Until -Clear:$Clear -By $By -Reason $Reason
}

# ---- 並列数を上げる期間（指令リポジトリの state/boost.json。20261224-boost-parallel-period） ----
# 使用上限に余裕がある期間（上限が 2 倍のときなど）だけ、同じ PC で同時に手を動かすセッションの数を 1 から sessions に上げる。一時停止と対になる。
# 形: { "until": "<ISO。この時刻まで>", "sessions": 2〜4, "by": …, "reason": …, "setAt": … }
# until が過ぎた・空・読めないときは、上げない（一時停止とは逆に、枠を使わない側に倒す）。sessions は 2〜4 に収める
$script:BoostMinSessions = 2
$script:BoostMaxSessions = 4
function Get-LoopBoost {
    param($Config, [datetimeoffset]$Now = [datetimeoffset]::Now)
    $file = Join-Path ([string]$Config.controlRepoPath) 'state/boost.json'
    $b = [pscustomobject]@{ Active = $false; Until = $null; UntilText = ''; Sessions = 1; By = ''; Reason = ''; SetAt = ''; Exists = $false; Expired = $false; Path = $file }
    if (-not (Test-Path -LiteralPath $file)) { return $b }
    $b.Exists = $true
    $j = $null
    try { $j = [IO.File]::ReadAllText($file, $script:Utf8NoBom) | ConvertFrom-Json } catch { return $b }
    $get = { param($n) if ($j -and $j.PSObject.Properties[$n] -and $null -ne $j.$n) { $j.$n } else { $null } }
    $b.UntilText = ConvertTo-IsoText (& $get 'until')
    $b.By = [string](& $get 'by'); $b.Reason = [string](& $get 'reason'); $b.SetAt = ConvertTo-IsoText (& $get 'setAt')
    $n = 0
    if (-not [int]::TryParse([string](& $get 'sessions'), [ref]$n)) { return $b }
    try { $b.Until = [datetimeoffset]::Parse($b.UntilText, [Globalization.CultureInfo]::InvariantCulture) } catch { return $b }
    $b.Expired = ($b.Until -le $Now)
    if (-not $b.Expired -and $n -ge $script:BoostMinSessions) { $b.Active = $true; $b.Sessions = [math]::Min($n, $script:BoostMaxSessions) }
    return $b
}

function Format-LoopBoost {
    param($Boost)
    if (-not $Boost -or -not $Boost.Active) { return '' }
    return "並列数を上げている（同じ PC で $($Boost.Sessions) セッションまで、$($Boost.Until.LocalDateTime.ToString('yyyy-MM-dd HH:mm')) まで$(if ($Boost.By) { "。$($Boost.By) が設定" })$(if ($Boost.Reason) { "。理由: $($Boost.Reason)" })）"
}

# 並列数を上げる期間を書く・消す（Clear）。戻り値は Set-ControlPeriod
function Set-LoopBoost {
    param($Config, $Until = $null, [int]$Sessions = 2, [switch]$Clear, [string]$By = '', [string]$Reason = '')
    if (-not $Clear -and ($Sessions -lt $script:BoostMinSessions -or $Sessions -gt $script:BoostMaxSessions)) { return "failed: セッションの数は $script:BoostMinSessions〜$script:BoostMaxSessions" }
    return Set-ControlPeriod $Config -Name boost -Until $Until -Clear:$Clear -By $By -Reason $Reason -Extra @{ sessions = $Sessions }
}

# いま同じ PC で同時に手を動かしてよいセッションの数（ふだんは 1）
function Get-SessionLimit { param($Config) $b = try { Get-LoopBoost $Config } catch { $null }; if ($b -and $b.Active) { return [int]$b.Sessions } else { return 1 } }

# 期限の引数（日数、または日付・日時の文字列）を [datetimeoffset] にする。日付だけなら、その日の終わり（翌日 0:00）まで。読めない・過去なら投げる（pause.ps1・boost.ps1）
function ConvertTo-PeriodEnd {
    param([double]$Days = 0, [string]$Until = '')
    if ($Days -gt 0) { return [datetimeoffset]::Now.AddDays($Days) }
    $s = $Until.Trim()
    $inv = [Globalization.CultureInfo]::InvariantCulture
    $none = [Globalization.DateTimeStyles]::None
    $d = [datetime]::MinValue; $o = [datetimeoffset]::MinValue
    if ([datetime]::TryParseExact($s, 'yyyy-MM-dd', $inv, $none, [ref]$d)) { $at = [datetimeoffset]$d.AddDays(1) }
    elseif ([datetime]::TryParseExact($s, [string[]]@('yyyy-MM-ddTHH:mm', 'yyyy-MM-dd HH:mm', 'yyyy-MM-ddTHH:mm:ss', 'yyyy-MM-dd HH:mm:ss'), $inv, $none, [ref]$d)) { $at = [datetimeoffset]$d }
    elseif ([datetimeoffset]::TryParse($s, $inv, $none, [ref]$o)) { $at = $o }
    else { throw "-Until の形が読めない（$s）。例 2026-12-25 / 2026-12-25T09:00" }
    if ($at -le [datetimeoffset]::Now) { throw "-Until が過去（$($at.ToString('yyyy-MM-dd HH:mm'))）" }
    return $at
}

# 一時停止で、この PC が止めたもの（解除で戻すのは、自分が止めたものだけ）。~/.claude/auto-loop/state/pause-local.json
function Read-PauseLocal {
    $f = Join-Path (Get-LoopHome) 'state/pause-local.json'
    $h = @{ autoResumeDisabled = $false; weeklyDisabled = $false }
    if (Test-Path -LiteralPath $f) { try { $j = [IO.File]::ReadAllText($f, $script:Utf8NoBom) | ConvertFrom-Json; foreach ($k in @('autoResumeDisabled', 'weeklyDisabled')) { if ($j.PSObject.Properties[$k]) { $h[$k] = [bool]$j.$k } } } catch { } }
    return $h
}
function Write-PauseLocal {
    param([hashtable]$State)
    $f = Join-Path (Get-LoopHome) 'state/pause-local.json'
    New-Item -ItemType Directory -Force (Split-Path -Parent $f) | Out-Null
    $State.at = Get-NowIso
    Write-LoopText $f ((([pscustomobject]$State) | ConvertTo-Json) + "`n")
}

# 一時停止の間、auto-resume-global を止める（上限からの自動再開・解除時刻の復帰）。auto-resume-global の disabled の印を置き、
# 置いたことを state/pause-local.json に残す。解除・期限切れで、自分が置いた印だけを消す（利用者が手で置いた disabled は消さない）。
# 戻り値: 'disabled' / 'enabled' / 'unchanged' / 'not-installed' / 'dry: …' / 'failed: …'
function Sync-PauseAutoResume {
    param($Pause, [string]$ArHome, [switch]$NoWrite)
    if (-not $ArHome -or -not (Test-Path -LiteralPath (Join-Path $ArHome 'config.json'))) { return 'not-installed' }
    $mark = Join-Path $ArHome 'disabled'
    $st = Read-PauseLocal
    $exists = Test-Path -LiteralPath $mark
    try {
        if ($Pause -and $Pause.Active) {
            if ($exists) { return 'unchanged' }
            if ($NoWrite) { return 'dry: disabled を置く' }
            Write-LoopText $mark "auto-loop のエージェントの一時停止（state/pause.json）で置いた。解除・期限切れで auto-loop が消す`n"
            $st.autoResumeDisabled = $true; Write-PauseLocal $st
            return 'disabled'
        }
        if (-not $st.autoResumeDisabled) { return 'unchanged' }
        if ($NoWrite) { return 'dry: disabled を消す' }
        if ($exists) { Remove-Item -LiteralPath $mark -Force }
        $st.autoResumeDisabled = $false; Write-PauseLocal $st
        return 'enabled'
    }
    catch { return "failed: $($_.Exception.Message)" }
}

# 一時停止の間、週の解除時刻の起動（タスク AutoLoopKickWeekly。PC を起こす）を無効にする。解除・期限切れで、自分が無効にしたものだけを有効に戻す。
# 戻り値: 'disabled' / 'enabled' / 'unchanged' / 'absent' / 'off' / 'dry: …' / 'failed: …'
function Sync-PauseWeeklyTask {
    param($Pause, [switch]$NoWrite, [switch]$SkipSystemChecks)
    if (-not $IsWindows -or $SkipSystemChecks) { return 'off' }
    $name = 'AutoLoopKickWeekly'
    $st = Read-PauseLocal
    try {
        $task = Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue
        if (-not $task) { if ($st.weeklyDisabled -and -not $NoWrite) { $st.weeklyDisabled = $false; Write-PauseLocal $st }; return 'absent' }
        if ($Pause -and $Pause.Active) {
            if ($task.State -eq 'Disabled') { return 'unchanged' }
            if ($NoWrite) { return 'dry: 無効にする' }
            Disable-ScheduledTask -TaskName $name | Out-Null
            $st.weeklyDisabled = $true; Write-PauseLocal $st
            return 'disabled'
        }
        if (-not $st.weeklyDisabled) { return 'unchanged' }
        if ($NoWrite) { return 'dry: 有効に戻す' }
        if ($task.State -eq 'Disabled') { Enable-ScheduledTask -TaskName $name | Out-Null }
        $st.weeklyDisabled = $false; Write-PauseLocal $st
        return 'enabled'
    }
    catch { return "failed: $($_.Exception.Message)" }
}

# 開いている PR / MR を集める（20261223-loopkit-unmerged-pr-display）。ダッシュボードのトークンで読めないもの（GitLab の MR・対象外の非公開リポジトリ）を補うため。
# 対象は、案件の「リポジトリ」の表にある github.com・gitlab.com のリポジトリと、gh のアカウントが作った PR。GitHub は GraphQL で 50 リポジトリごとに 1 回、GitLab はリポジトリごとに 1 回。
# 戻り値: Read = 読めたリポジトリ（<ホスト>/<パス>）、Failed = 通信・認証の失敗で読めなかったもの（権限が無い・存在しないものは含めない）、Items = PR / MR
function Get-OpenPrList {
    param($Config)
    $ErrorActionPreference = 'Continue'
    $repos = @(Get-ChildItem -Path (Join-Path ([string]$Config.controlRepoPath) 'projects/*/project.md') -ErrorAction SilentlyContinue | ForEach-Object { Get-ProjectRepos $_.FullName })
    $gh = @($repos | Where-Object { $_.host -eq 'github.com' -and $_.repo -match '^[A-Za-z0-9-]+/[A-Za-z0-9._-]+$' } | ForEach-Object { $_.repo } | Sort-Object -Unique)
    $gl = @($repos | Where-Object { $_.host -eq 'gitlab.com' -and $_.repo -match '^[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)+$' } | ForEach-Object { $_.repo } | Sort-Object -Unique)
    $read = [System.Collections.Generic.List[string]]::new()
    $failed = [System.Collections.Generic.List[string]]::new()
    $items = [ordered]@{}
    $fields = 'url title isDraft updatedAt baseRefName headRefName author { login }'
    $addGh = {
        param($n)
        if ($null -eq $n -or -not $n['url']) { return }
        $items[[string]$n['url']] = [ordered]@{ url = [string]$n['url']; title = [string]$n['title']; author = $(if ($n['author']) { [string]$n['author']['login'] } else { '' })
            base = [string]$n['baseRefName']; head = [string]$n['headRefName']; draft = [bool]$n['isDraft']; updatedAt = [string](ConvertTo-IsoText $n['updatedAt']) }
    }
    for ($i = 0; $i -eq 0 -or $i -lt $gh.Count; $i += 50) {
        $part = @($gh | Select-Object -Skip $i -First 50)
        $q = if ($i -eq 0) { "mine: search(query: `"is:pr is:open archived:false author:@me`", type: ISSUE, first: 100) { nodes { ... on PullRequest { $fields } } } " } else { '' }
        for ($k = 0; $k -lt $part.Count; $k++) {
            $o, $r = $part[$k] -split '/', 2
            $q += "r${k}: repository(owner: `"$o`", name: `"$r`") { pullRequests(states: OPEN, first: 100, orderBy: {field: UPDATED_AT, direction: DESC}) { nodes { $fields } } } "
        }
        # 読めないリポジトリが混じると、gh は終了コード 1 でも読めた分の data を返す
        $data = $null
        try { $data = ((@{ query = "query { $q}" } | ConvertTo-Json -Compress) | & gh api graphql --input - 2>$null | Out-String | ConvertFrom-Json -AsHashtable)['data'] } catch { }
        if ($null -eq $data) { foreach ($x in $part) { $failed.Add("github.com/$x") }; continue }
        if ($data['mine']) { foreach ($n in @($data['mine']['nodes'])) { & $addGh $n } }
        for ($k = 0; $k -lt $part.Count; $k++) {
            $r = $data["r$k"]
            if ($null -eq $r) { continue }
            $read.Add("github.com/$($part[$k])")
            foreach ($n in @($r['pullRequests']['nodes'])) { & $addGh $n }
        }
    }
    foreach ($x in $gl) {
        $list = $null
        try {
            $j = (& glab api --hostname gitlab.com "projects/$([uri]::EscapeDataString($x))/merge_requests?state=opened&per_page=100" 2>$null | Out-String).Trim()
            if ($LASTEXITCODE -eq 0 -and $j.StartsWith('[')) { $list = @($j | ConvertFrom-Json -AsHashtable) }
        } catch { }
        if ($null -eq $list) { $failed.Add("gitlab.com/$x"); continue }
        $read.Add("gitlab.com/$x")
        foreach ($n in $list) {
            if ($null -eq $n -or -not $n['web_url']) { continue }
            $items[[string]$n['web_url']] = [ordered]@{ url = [string]$n['web_url']; title = [string]$n['title']; author = $(if ($n['author']) { [string]$n['author']['username'] } else { '' })
                base = [string]$n['target_branch']; head = [string]$n['source_branch']; draft = [bool]$n['draft']; updatedAt = [string](ConvertTo-IsoText $n['updated_at']) }
        }
    }
    return [pscustomobject]@{ Read = @($read | Sort-Object); Failed = @($failed); Items = @($items.Values | Sort-Object { $_.url }) }
}

# 集めた一覧を state/prs/<agentId>.json に書く。中身が変わったときだけ（updatedAt は書いた時刻）。コミットと push は PC の状況（Update-PcRunning）と同じ。
# 通信・認証の失敗で読めなかったリポジトリは、前の記録を残す（一時的な失敗で一覧から消さない）
# 戻り値: 'written-pushed' / 'written-local…' / 'unchanged' / 'changed（書かない）' / 'failed: …'
function Update-OpenPrs {
    param($Config, $List = (Get-OpenPrList $Config), [switch]$NoWrite)
    $repo = [string]$Config.controlRepoPath
    if (-not $repo -or -not (Test-Path -LiteralPath $repo)) { return 'failed: 指令リポジトリが無い' }
    $id = [string]$Config.agentId
    $rel = "state/prs/$id.json"
    $file = Join-Path $repo $rel
    $read = @($List.Read); $items = @($List.Items | ForEach-Object { [pscustomobject]$_ })
    if (-not $read.Count -and @($List.Failed).Count) { return 'failed: gh・glab で 1 つも読めない（認証・通信）' }
    $old = $null
    if (Test-Path -LiteralPath $file) { try { $old = Read-JsonKeepText (Read-LoopText $file) } catch { } }
    $sig = { param($r, $i) ConvertTo-Json -InputObject @(@($r), @($i | ForEach-Object { "$($_.url)|$($_.title)|$($_.author)|$($_.base)|$($_.head)|$($_.draft)|$($_.updatedAt)" })) -Depth 3 -Compress }
    $oldSig = ''
    if ($old -is [Newtonsoft.Json.Linq.JObject]) {
        $str = { param($o, $k) if ($null -ne $o[$k]) { [string]$o[$k].Value } else { '' } }
        $oldRead = @($old['read'] | ForEach-Object { [string]$_ })
        $oldItems = @($old['items'] | ForEach-Object { [pscustomobject][ordered]@{ url = & $str $_ 'url'; title = & $str $_ 'title'; author = & $str $_ 'author'; base = & $str $_ 'base'; head = & $str $_ 'head'; draft = ((& $str $_ 'draft') -eq 'True'); updatedAt = & $str $_ 'updatedAt' } })
        $keep = @($List.Failed | Where-Object { $_ -in $oldRead })
        if ($keep.Count) {
            $have = @($items | ForEach-Object { $_.url })
            $read = @($read + $keep | Sort-Object -Unique)
            $items = @($items + @($oldItems | Where-Object { (($_.url -replace '^https://', '') -replace '/(pull|-/merge_requests)/\d+$', '') -in $keep -and $_.url -notin $have }) | Sort-Object url)
        }
        $oldSig = & $sig $oldRead $oldItems
    }
    if ($oldSig -and $oldSig -ceq (& $sig $read $items)) { return 'unchanged' }
    if ($NoWrite) { return 'changed（書かない）' }
    $text = ([ordered]@{ agentId = $id; updatedAt = (Get-NowIso); read = @($read); items = @($items) } | ConvertTo-Json -Depth 4) -replace "`r`n", "`n"
    $lock = Enter-ControlLock $Config
    try {
        New-Item -ItemType Directory -Force (Split-Path -Parent $file) | Out-Null
        Write-LoopText $file ($text + "`n")
        Invoke-Git $repo @('add', '--', $rel) | Out-Null
        $c = Invoke-Git $repo @('commit', '-m', "[$id] pc-prs", '--', $rel)
        if ($c.Code -ne 0) { return "failed: commit $($c.Text.Trim())" }
    }
    catch { return "failed: $($_.Exception.Message)" }
    finally { Exit-ControlLock $lock }
    if ((Invoke-Git $repo @('status', '--porcelain')).Text.Trim()) { return 'written-local' }
    $r = Sync-ControlRepo $Config -Message "[$id] pc-prs"
    if ($r.Ok) { return 'written-pushed' } else { return "written-local（push できなかった: $($r.Reason)）" }
}

Export-ModuleMember -Function *
