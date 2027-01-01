#requires -Version 7.0
<#
.SYNOPSIS
  auto-loop のスクリプトの通し試験。一時フォルダに「リモート（bare）+ エージェント 2 つ分の clone」を作って確かめる。
.DESCRIPTION
  ネットワーク・GitHub・利用者の ~/.claude には触れない（AUTO_LOOP_HOME を一時フォルダに向ける）。
  確かめること: 起票 → 一覧 → 担当の主張 → 二重の主張の拒否 → push の競り負け → 印 → 引き継ぎ → 主張の喪失の検出 → 解放と保管 → 同期の競合 → 着手前の確認
              → 優先度（緊急）と一覧の順 → 自動起動の判断（kick.ps1 -DryRun。セッションは起こさない）→ 手が空いた時のタスクの定義 → 再開の指示の案内 → 配布先とのずれ（比べ方）
  自動起動・自動再開の場所は、環境変数（AUTO_LOOP_AUTO_RESUME_HOME・AUTO_LOOP_CLAUDE_PROJECTS）で一時フォルダに向ける。タスクスケジューラには触れない
.EXAMPLE
  pwsh -NoProfile -File tests/smoke.ps1
  pwsh -NoProfile -File tests/smoke.ps1 -Keep    # 一時フォルダを残す
  pwsh -NoProfile -File tests/smoke.ps1 -SkillsRepo <yzkn/skills の clone>   # 配布先とのずれも見る（手元に取得済みの upstream/main と。取得はしない）
#>
param(
    [switch]$Keep,
    [string]$SkillsRepo = '',            # 配布先 yzkn/skills の clone（空なら AUTO_LOOP_SKILLS_REPO。どちらも無ければ実物との比較は飛ばす）
    [string]$SkillsRef = 'upstream/main', # 配布先の比べる版（手元に取得済みのもの）
    [string]$KitRef = 'HEAD'              # キット（正本）の比べる版
)
$ErrorActionPreference = 'Stop'
$scripts = Join-Path (Split-Path -Parent $PSScriptRoot) 'skills/auto-loop/scripts'
$root = Join-Path ([IO.Path]::GetTempPath()) ('auto-loop-smoke-' + [Guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force $root | Out-Null
$script:fail = 0; $script:pass = 0
# 裏で起こすプロセスの窓を隠す指定。Start-Process の -WindowStyle は Windows 以外では使えない
$hidden = if ($IsWindows) { @{ WindowStyle = 'Hidden' } } else { @{} }

function Check([string]$Name, [bool]$Cond, [string]$Detail = '') {
    if ($Cond) { $script:pass++; Write-Output "  ok   $Name" }
    else { $script:fail++; Write-Output "  FAIL $Name $(if ($Detail) { "`n       $($Detail -replace "`n", "`n       ")" })" }
}
function Run([string]$Agent, [string]$Script, [string[]]$ScriptArgs = @()) {
    $env:AUTO_LOOP_HOME = Join-Path $root "home-$Agent"
    $env:AUTO_LOOP_AGENT_ID = $null
    $ErrorActionPreference = 'Continue'
    $out = @(& pwsh -NoProfile -File (Join-Path $scripts $Script) @ScriptArgs 2>&1 | ForEach-Object { "$_" })
    return [pscustomobject]@{ Code = $LASTEXITCODE; Text = ($out -join "`n") }
}
function Gx([string]$Dir, [string[]]$GitArgs) {
    $ErrorActionPreference = 'Continue'
    $out = @(& git -C $Dir @GitArgs 2>&1 | ForEach-Object { "$_" })
    return [pscustomobject]@{ Code = $LASTEXITCODE; Text = ($out -join "`n") }
}
# どこから流しても同じ条件にする: 印には架空のセッション（プロセスも記録も無い = 手放している）を書く。流した Claude Code のセッションが
# 印に書かれると、自動起動の判断が「別のセッションが担当中」になる
$env:CLAUDE_CODE_SESSION_ID = 'smoke-self'; $env:CLAUDE_PID = $null
$utf8 = [Text.UTF8Encoding]::new($false)
try { [Console]::OutputEncoding = $utf8 } catch { }

# キット（正本）と配布先（yzkn/skills）の対応。値は git の blob・ツリーの値で比べる（改行の展開に左右されない）
$distMap = @(
    [pscustomobject]@{ Name = 'auto-loop'; Kit = 'skills/auto-loop'; Dist = 'packages/claude-skill-auto-loop/skills/auto-loop' }
    [pscustomobject]@{ Name = 'auto-resume-global/SKILL.md'; Kit = 'skills/auto-resume-global/SKILL.md'; Dist = 'packages/claude-skill-auto-resume-global/skills/auto-resume-global/SKILL.md' }
    [pscustomobject]@{ Name = 'auto-resume-global/scripts'; Kit = 'skills/auto-resume-global/scripts'; Dist = 'packages/claude-skill-auto-resume-global/skills/auto-resume-global/scripts' }
    [pscustomobject]@{ Name = 'auto-resume-global/README.md'; Kit = 'skills/auto-resume-global/README.md'; Dist = 'packages/claude-skill-auto-resume-global/README.md' }
    [pscustomobject]@{ Name = 'auto-resume-global/MANUAL.md'; Kit = 'skills/auto-resume-global/MANUAL.md'; Dist = 'packages/claude-skill-auto-resume-global/MANUAL.md' }
)
function Compare-Distribution([string]$KitDir, [string]$KitRef, [string]$DistDir, [string]$DistRef) {
    $val = { param($Dir, $Spec) $r = Gx $Dir @('rev-parse', '--verify', '-q', $Spec); if ($r.Code -eq 0) { $r.Text.Trim() } else { '(無い)' } }
    foreach ($m in $distMap) {
        $k = & $val $KitDir "${KitRef}:$($m.Kit)"; $d = & $val $DistDir "${DistRef}:$($m.Dist)"
        [pscustomobject]@{ Name = $m.Name; Same = ($k -eq $d -and $k -ne '(無い)'); KitValue = $k; DistValue = $d }
    }
    # 配布先のスキルのフォルダに、キットに無いものが足されていないか（README・MANUAL はパッケージの直下へ、DISTRIBUTION.md は配らない）
    $names = { param($Dir, $Spec) $r = Gx $Dir @('ls-tree', '--name-only', $Spec); if ($r.Code -eq 0) { (@($r.Text -split "`n" | ForEach-Object { Split-Path -Leaf $_.Trim() } | Where-Object { $_ }) | Sort-Object) -join ',' } else { '(無い)' } }
    $kn = (@((& $names $KitDir "${KitRef}:skills/auto-resume-global") -split ',' | Where-Object { $_ -notin @('README.md', 'MANUAL.md', 'DISTRIBUTION.md') })) -join ','
    $dn = & $names $DistDir "${DistRef}:packages/claude-skill-auto-resume-global/skills/auto-resume-global"
    [pscustomobject]@{ Name = 'auto-resume-global の中身（名前）'; Same = ($kn -eq $dn); KitValue = $kn; DistValue = $dn }
}

try {
    $a = Join-Path $root 'ctl-a'; $b = Join-Path $root 'ctl-b'; $bare = Join-Path $root 'ctl.git'

    Write-Output '1. 指令リポジトリの作成と導入'
    $env:AUTO_LOOP_HOME = Join-Path $root 'home-a'
    $r = (Run 'a' 'new-control-repo.ps1' @('-Path', $a)).Text
    Check 'ひな形から作れる' ((Test-Path (Join-Path $a 'AGENTS.md')) -and (Test-Path (Join-Path $a '.gitattributes'))) $r
    & git init -q --bare -b main $bare
    Gx $a @('remote', 'add', 'origin', $bare) | Out-Null
    Check '最初の push' ((Gx $a @('push', '-q', 'origin', 'main')).Code -eq 0)
    Gx $root @('clone', '-q', $bare, $b) | Out-Null
    foreach ($x in @(@('a', $a), @('b', $b))) {
        $i = Run $x[0] 'install.ps1' @('-NoCopy', '-AgentId', "pc-$($x[0])-claude", '-ControlRepoPath', $x[1])
        Check "導入 $($x[0])" ($i.Code -eq 0 -and (Test-Path (Join-Path $root "home-$($x[0])/config.json"))) $i.Text
    }
    $i2 = Run 'a' 'install.ps1' @('-NoCopy')
    $cfgA = Get-Content (Join-Path $root 'home-a/config.json') -Raw | ConvertFrom-Json
    Check '導入の 2 回目は設定を保つ' ($cfgA.agentId -eq 'pc-a-claude' -and $cfgA.controlRepoPath) $i2.Text

    Write-Output '2. 案件と起票'
    New-Item -ItemType Directory -Force (Join-Path $a 'projects/demo') | Out-Null
    $target = Join-Path $root 'target'; $targetBare = Join-Path $root 'target.git'
    $proj = [IO.File]::ReadAllText((Join-Path $a 'templates/project.md'), $utf8)
    $proj = $proj + "`n## リポジトリ`n`n| キー | ホスト | リポジトリ | アカウント | 本流リモート | 基準ブランチ | 備考 |`n|---|---|---|---|---|---|---|`n| ``main`` | - | ``target`` | - | ``origin`` | ``main`` | 試験用 |`n"
    $proj = $proj -replace '(?s)## リポジトリ.*?(?=## 進め方)', ''
    [IO.File]::WriteAllText((Join-Path $a 'projects/demo/project.md'), $proj, $utf8)
    $n = Run 'a' 'new-task.ps1' @('-Project', 'demo', '-Title', '試験: 競合の確認', '-Slug', 'race', '-Stage', 'implement', '-Request', '原文 $1 そのまま')
    $id = (($n.Text -split "`n")[0] -replace '^OK ', '').Trim()
    $taskRel = "projects/demo/tasks/$id.md"
    Check '起票できる' ($n.Code -eq 0 -and (Test-Path (Join-Path $a $taskRel))) $n.Text
    $taskText = [IO.File]::ReadAllText((Join-Path $a $taskRel), $utf8)
    Check 'ひな形の置き換えが残っていない・原文がそのまま' ($taskText -notmatch '\{\{' -and $taskText.Contains('原文 $1 そのまま') -and -not $taskText.Contains("`r"))
    Check '「: 」を含む件名は囲む（YAML として読める）・見出しには囲みを付けない' ($taskText -match '(?m)^title: "試験: 競合の確認"$' -and $taskText -match '(?m)^# 試験: 競合の確認$') $taskText
    & {
        Import-Module (Join-Path $scripts 'lib/AutoLoop.psm1') -Force
        $fmText = "---`ntitle: x`n---`n"
        $bad = @()
        foreach ($v in @('a: b', '先行 全て 完了 → 開始: a, b', '末尾:', 'a #b', '"q" で始まる', "'q' で始まる", '[x] y', '- x', '@x', '`x`', 'a: "b" \ c $1')) {
            $o = Set-FrontMatterValue $fmText 'title' $v
            if ($o -notmatch '(?m)^title: ".*"$' -or (Get-FrontMatter $o)['title'] -cne $v -or (Set-FrontMatterValue $o 'title' $v) -cne $o) { $bad += "囲む: $v → $o" }
        }
        foreach ($v in @('ふつう', 'any', '2026-12-23T05:41:27+09:00', 'https://example.com/a:b', 'C#', '途中の "q" と末尾の "q"', '-5')) {
            $o = Set-FrontMatterValue $fmText 'title' $v
            if ($o -cne "---`ntitle: $v`n---`n" -or (Get-FrontMatter $o)['title'] -cne $v) { $bad += "囲まない: $v → $o" }
        }
        if ((Get-FrontMatter "---`ntitle: 記事: 古い件名`n---`n")['title'] -cne '記事: 古い件名') { $bad += '囲みの無い古い件名' }
        if ((Get-FrontMatter "---`ntitle: 'it''s: x'`n---`n")['title'] -cne "it's: x") { $bad += "'…' の囲み" }
        Check 'フロントマターの値: YAML として読めない値だけを囲み、読むと元に戻る' ($bad.Count -eq 0) ($bad -join "`n")
    }
    $n2 = Run 'a' 'new-task.ps1' @('-Project', 'demo', '-Title', '2 件目', '-Slug', 'race')
    Check '同じ名前は -2 になる' ($n2.Text -match "OK $id-2")
    $n3 = Run 'a' 'new-task.ps1' @('-Project', 'nope', '-Title', 'x')
    Check '無い案件は起票しない' ($n3.Code -eq 1)
    $s = Run 'a' 'sync.ps1' @('-Message', 'intake: demo に 2 件')
    Check '同期（push）' ($s.Code -eq 0 -and $s.Text -match 'pushed') $s.Text
    $st = Run 'b' 'status.ps1' @('-Json')
    $j = $st.Text | ConvertFrom-Json
    Check 'b から 2 件見える' (@($j.tasks).Count -eq 2 -and $j.agentId -eq 'pc-b-claude') $st.Text

    Write-Output '3. 担当の主張'
    $c1 = Run 'a' 'claim.ps1' @('claim', $id)
    Check 'a が担当できる' ($c1.Code -eq 0 -and (Test-Path (Join-Path $root "home-a/state/active/demo--$id.json"))) $c1.Text
    $c2 = Run 'b' 'claim.ps1' @('claim', $id)
    Check 'b は担当できない（終了コード 2）' ($c2.Code -eq 2 -and $c2.Text -match 'pc-a-claude が担当中') $c2.Text
    Check 'b の作業コピーは汚れていない' (-not (Gx $b @('status', '--porcelain')).Text.Trim())
    $c3 = Run 'a' 'claim.ps1' @('claim', $id)
    Check 'a の再主張は継続になる' ($c3.Code -eq 0) $c3.Text

    Write-Output '3b. 同じ PC・同じエージェントの 2 つのセッション（20261120-no-parallel-sessions）'
    $oldSid = $env:CLAUDE_CODE_SESSION_ID; $oldPid = $env:CLAUDE_PID; $oldProj = $env:AUTO_LOOP_CLAUDE_PROJECTS
    $sessProj = Join-Path $root 'sess-projects'; New-Item -ItemType Directory -Force (Join-Path $sessProj 'p') | Out-Null
    $env:AUTO_LOOP_CLAUDE_PROJECTS = $sessProj
    $holder = Start-Process -FilePath 'pwsh' -ArgumentList @('-NoProfile', '-Command', 'Start-Sleep -Seconds 600') -PassThru @hidden
    try {
        $sidX = 'sess-x-' + [Guid]::NewGuid().ToString('N').Substring(0, 8); $sidY = 'sess-y-' + [Guid]::NewGuid().ToString('N').Substring(0, 8)
        $logX = Join-Path $sessProj "p/$sidX.jsonl"; $logY = Join-Path $sessProj "p/$sidY.jsonl"
        $recWork = '{"type":"user","message":{"role":"user","content":"作業して"}}'
        $recTool = '{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"t1","name":"Bash","input":{}}]}}'
        $recDone = '{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"終わりました"}]}}'
        $recLimit = '{"type":"assistant","error":"rate_limit","apiError":"usage_limit_reached","message":{"role":"assistant","content":[{"type":"text","text":"limit"}]}}'
        $as = { param($Sid, $ProcId) $env:CLAUDE_CODE_SESSION_ID = $Sid; $env:CLAUDE_PID = "$ProcId" }
        $markOf = { param($T) Get-Content (Join-Path $root "home-a/state/active/demo--$T.json") -Raw | ConvertFrom-Json }
        # X は手を動かしている（最後が利用者の入力）
        [IO.File]::WriteAllText($logX, "$recWork`n", $utf8)
        $n3 = Run 'a' 'new-task.ps1' @('-Project', 'demo', '-Title', '試験: セッション', '-Slug', 'sess', '-Stage', 'implement')
        $id3 = (($n3.Text -split "`n")[0] -replace '^OK ', '').Trim()
        Run 'a' 'sync.ps1' @('-Message', 'intake sess') | Out-Null
        & $as $sidX $holder.Id
        $s1 = Run 'a' 'claim.ps1' @('claim', $id3)
        $mark = & $markOf $id3
        Check 'X が担当し、印にセッションが残る' ($s1.Code -eq 0 -and $mark.sessionId -eq $sidX -and $mark.pid -eq $holder.Id -and $mark.processStart) $s1.Text
        & $as $sidY $PID
        $s2 = Run 'a' 'claim.ps1' @('claim', $id3)
        Check 'Y は claim できない（X が作業中。終了コード 2）' ($s2.Code -eq 2 -and $s2.Text -match '別のセッション') $s2.Text
        $s3 = Run 'a' 'claim.ps1' @('heartbeat', $id3, '-Note', 'Y から')
        Check 'Y は heartbeat もできない' ($s3.Code -eq 2) $s3.Text
        $s4 = Run 'a' 'claim.ps1' @('release', $id3, '-Status', 'ready')
        Check 'Y は release もできない（印は残る）' ($s4.Code -eq 2 -and (Test-Path (Join-Path $root "home-a/state/active/demo--$id3.json"))) $s4.Text
        Check 'Y の失敗で作業コピーは汚れない' (-not (Gx $a @('status', '--porcelain')).Text.Trim())
        $st6 = Run 'a' 'status.ps1' @('-Json', '-NoPull')
        $act = @(($st6.Text | ConvertFrom-Json).active | Where-Object { $_.task -eq $id3 })
        Check '一覧（Y から）: 別のセッションが作業中と出る' ($act.Count -eq 1 -and $act[0].otherSessionLive -and $act[0].sessionState -eq 'working') $st6.Text
        Check '一覧（-Json）: thisSession は真偽で出る' ($act.Count -eq 1 -and $act[0].thisSession -is [bool] -and -not $act[0].thisSession) $st6.Text
        # X が上限で止まった → Y（フォークの再開など）が続けられる
        [IO.File]::AppendAllText($logX, "$recLimit`n", $utf8)
        $s5 = Run 'a' 'claim.ps1' @('heartbeat', $id3, '-Note', 'Y が続ける')
        $mark = & $markOf $id3
        Check 'X が上限で止まれば、Y が続けられ、印が Y になる' ($s5.Code -eq 0 -and $mark.sessionId -eq $sidY -and $mark.pid -eq $PID) $s5.Text
        # Y が作業中なら、X が戻ってきても止まる
        [IO.File]::WriteAllText($logY, "$recTool`n", $utf8)
        & $as $sidX $holder.Id
        $s6 = Run 'a' 'claim.ps1' @('heartbeat', $id3, '-Note', 'X から')
        Check 'Y の作業中に X が戻っても止まる' ($s6.Code -eq 2) $s6.Text
        # Y が入力待ちになれば、X が続けられる
        [IO.File]::WriteAllText($logY, "$recDone`n", $utf8)
        $s7 = Run 'a' 'claim.ps1' @('claim', $id3)
        Check 'Y が入力待ちなら X が続けられる' ($s7.Code -eq 0 -and (& $markOf $id3).sessionId -eq $sidX) $s7.Text
        # X のプロセスが終われば、Y が続けられる（記録が作業中の形のままでも）
        [IO.File]::WriteAllText($logX, "$recWork`n", $utf8)
        Stop-Process -Id $holder.Id -Force; $holder.WaitForExit()
        & $as $sidY $PID
        $s8 = Run 'a' 'claim.ps1' @('release', $id3, '-Status', 'done', '-Note', '試験の後始末')
        Check 'X のプロセスが終われば、Y が解放できる' ($s8.Code -eq 0) $s8.Text
        # セッションの情報が無い道具（環境変数が無い）は、エージェント ID 単位のまま
        & $as $null $null; $env:CLAUDE_PID = $null
        $n4 = Run 'a' 'new-task.ps1' @('-Project', 'demo', '-Title', '試験: セッション無し', '-Slug', 'nosess', '-Stage', 'implement')
        $id4 = (($n4.Text -split "`n")[0] -replace '^OK ', '').Trim()
        Run 'a' 'sync.ps1' @('-Message', 'intake nosess') | Out-Null
        $s9 = Run 'a' 'claim.ps1' @('claim', $id4); $s10 = Run 'a' 'claim.ps1' @('claim', $id4)
        $mark4 = & $markOf $id4
        Check 'セッションの情報が無ければ、いまの動きのまま（継続できる・印に sessionId が無い）' ($s9.Code -eq 0 -and $s10.Code -eq 0 -and -not $mark4.PSObject.Properties['sessionId']) "$($s9.Text)`n$($s10.Text)"
        Run 'a' 'claim.ps1' @('release', $id4, '-Status', 'done') | Out-Null
        # 指令リポジトリの排他: 別のプロセスが持っている間は取れず、放せば取れる
        Import-Module (Join-Path $scripts 'lib/AutoLoop.psm1') -Force
        $ready = Join-Path $root 'lock-held'
        $q = { param($S) $S.Replace("'", "''") }
        $holdCmd = "Import-Module '$(& $q (Join-Path $scripts 'lib/AutoLoop.psm1'))'; `$l = Enter-ControlLock ([pscustomobject]@{ controlRepoPath = '$(& $q $a)' }); New-Item -ItemType File '$(& $q $ready)' | Out-Null; Start-Sleep -Seconds 4; Exit-ControlLock `$l"
        $lk = Start-Process -FilePath 'pwsh' -PassThru @hidden -ArgumentList @('-NoProfile', '-Command', $holdCmd)
        for ($w = 0; $w -lt 150 -and -not (Test-Path $ready); $w++) { Start-Sleep -Milliseconds 100 }
        $blocked = $false
        try { $l2 = Enter-ControlLock ([pscustomobject]@{ controlRepoPath = $a }) -TimeoutSeconds 1; Exit-ControlLock $l2 } catch { $blocked = $true }
        $lk.WaitForExit()
        $l3 = $null; try { $l3 = Enter-ControlLock ([pscustomobject]@{ controlRepoPath = $a }) -TimeoutSeconds 5 } catch { }
        Check '指令リポジトリの排他（持たれている間は待ち、放されれば取れる）' ((Test-Path $ready) -and $blocked -and $null -ne $l3)
        Exit-ControlLock $l3
    }
    finally {
        if (-not $holder.HasExited) { Stop-Process -Id $holder.Id -Force -ErrorAction SilentlyContinue }
        $env:CLAUDE_CODE_SESSION_ID = $oldSid; $env:CLAUDE_PID = $oldPid; $env:AUTO_LOOP_CLAUDE_PROJECTS = $oldProj
    }

    Write-Output '3c. 別の案件の同じ ID と、古い名前の印（20261121-task-id-collision）'
    New-Item -ItemType Directory -Force (Join-Path $a 'projects/demo2') | Out-Null
    Copy-Item (Join-Path $a 'projects/demo/project.md') (Join-Path $a 'projects/demo2/project.md')
    $nx = Run 'a' 'new-task.ps1' @('-Project', 'demo2', '-Title', '別の案件', '-Slug', 'race')
    Check '別の案件でも、全案件で重ならない ID になる' ($nx.Code -eq 0 -and $nx.Text -match "OK $id-3") $nx.Text
    Remove-Item -Recurse -Force (Join-Path $a 'projects/demo2')   # 送らない（後の試験の件数を変えない）
    $actDir = Join-Path $root 'home-a/state/active'
    $newMark = Join-Path $actDir "demo--$id.json"; $legacy = Join-Path $actDir "$id.json"
    # 古い名前の印が別の案件のもの → 読まない・消さない
    [IO.File]::WriteAllText($legacy, (@{ task = $id; project = 'demo2'; agentId = 'pc-a-claude'; cwd = $root } | ConvertTo-Json), $utf8)
    $hx = Run 'a' 'claim.ps1' @('heartbeat', $id, '-Project', 'demo', '-Note', '別の案件の古い印')
    $stx = @((Run 'a' 'status.ps1' @('-Json', '-NoPull')).Text | ConvertFrom-Json | ForEach-Object { $_.active } | Where-Object { $_.task -eq $id })
    Check '別の案件の古い名前の印は残し、自分の印は新しい名前' ($hx.Code -eq 0 -and (Test-Path $legacy) -and (Test-Path $newMark) -and ((Get-Content $legacy -Raw | ConvertFrom-Json).project -eq 'demo2')) $hx.Text
    Check '一覧には案件ごとに 1 つずつ出る' ($stx.Count -eq 2 -and (@($stx.project) -contains 'demo') -and (@($stx.project) -contains 'demo2')) ($stx | ConvertTo-Json)
    Remove-Item $legacy -Force
    # 古い名前の印が同じ案件のもの → 新しい名前に移す
    Move-Item $newMark $legacy
    $stl = @((Run 'a' 'status.ps1' @('-Json', '-NoPull')).Text | ConvertFrom-Json | ForEach-Object { $_.active } | Where-Object { $_.task -eq $id })
    Check '一覧は古い名前の印も読む' ($stl.Count -eq 1 -and $stl[0].project -eq 'demo')
    $hm = Run 'a' 'claim.ps1' @('heartbeat', $id, '-Note', '古い印の移し替え')
    Check '同じ案件の古い名前の印は、新しい名前に移る' ($hm.Code -eq 0 -and (Test-Path $newMark) -and -not (Test-Path $legacy)) $hm.Text

    Write-Output '4. push の競り負け（b の push の直前に a が主張する）'
    $id2 = "$id-2"
    $hook = Join-Path $b '.git/hooks/pre-push'
    $marker = (Join-Path $root 'raced').Replace('\', '/')
    $hookBody = "#!/bin/sh`nif [ ! -f '$marker' ]; then`n  touch '$marker'`n  unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_PREFIX`n  AUTO_LOOP_HOME='$((Join-Path $root 'home-a').Replace('\', '/'))' pwsh -NoProfile -File '$((Join-Path $scripts 'claim.ps1').Replace('\', '/'))' claim $id2 >/dev/null 2>&1`nfi`nexit 0`n"
    [IO.File]::WriteAllText($hook, $hookBody, $utf8)
    # Windows 以外の git は、実行権限の無いフックを動かさない
    if (-not $IsWindows) { & chmod +x $hook }
    $c4 = Run 'b' 'claim.ps1' @('claim', $id2)
    Remove-Item $hook -Force
    Check 'b は競り負けて引き下がる' ($c4.Code -eq 2 -and $c4.Text -match 'pc-a-claude が担当中') $c4.Text
    Check '競り負けのあと b に残骸が無い' (-not (Gx $b @('status', '--porcelain')).Text.Trim() -and (Gx $b @('rev-list', '--count', 'origin/main..HEAD')).Text.Trim() -eq '0')
    Check 'リモートの担当は a' ((Gx $b @('show', "origin/main:projects/demo/tasks/$id2.md")).Text -match 'claimed_by: pc-a-claude')

    Write-Output '5. 印・引き継ぎ・主張の喪失'
    $fileA = Join-Path $a $taskRel
    [IO.File]::WriteAllText($fileA, ([IO.File]::ReadAllText($fileA, $utf8) -replace '- 次の一手:', '- 次の一手: B を実装する'), $utf8)
    $h = Run 'a' 'claim.ps1' @('heartbeat', $id, '-Status', 'waiting', '-Note', 'E-2 の判断待ち')
    Check '印と本文の変更が送られる' ($h.Code -eq 0 -and (Gx $b @('pull', '-q', '--rebase')).Code -eq 0 -and ([IO.File]::ReadAllText((Join-Path $b $taskRel), $utf8) -match '(?s)status: waiting.*次の一手: B を実装する.*checkpoint（waiting）: E-2 の判断待ち')) $h.Text
    # 待ちの種類（wait。20261128-status-labels）
    $hw = Run 'a' 'claim.ps1' @('heartbeat', $id, '-Status', 'waiting', '-Wait', 'command', '-Note', 'コマンドの実行を依頼')
    $hwText = [IO.File]::ReadAllText($fileA, $utf8)
    Check 'waiting の種類（wait）を先頭に書き、ログに残す' ($hw.Code -eq 0 -and $hwText -match '(?m)^wait: command$' -and $hwText -match 'checkpoint（waiting・command）: コマンドの実行を依頼') $hw.Text
    $hwx = Run 'a' 'claim.ps1' @('heartbeat', $id, '-Status', 'doing', '-Wait', 'spec')
    Check '-Wait は -Status waiting のときだけ（終了コード 1、書かない）' ($hwx.Code -eq 1 -and [IO.File]::ReadAllText($fileA, $utf8) -match '(?m)^wait: command$') $hwx.Text
    # 会話の回答の転記（answer.ps1。20261210-answer-format）
    [IO.File]::WriteAllText($fileA, ([IO.File]::ReadAllText($fileA, $utf8) -replace '(## 利用者への質問と回答\r?\n\r?\n)', "`$1- Q1（試験）: A と B のどちら`n  - (a) A`n  - 回答:`n- Q2（試験）: 済み`n  - 回答（2026-12-01、利用者）: はい`n"), $utf8)
    Gx $a @('commit', '-qam', 'q') | Out-Null
    $sq0 = Run 'a' 'status.ps1' @('-NoPull')
    Check 'status.ps1: waiting で未回答が残るのは正しいので、質問の注意を出さない' ($sq0.Text -notmatch '質問の注意') $sq0.Text
    $an0 = Run 'a' 'answer.ps1' @($id, 'Q2', 'いいえ')
    Check 'answer.ps1: 回答済み（括弧付きの形も）は -Force が無ければ書き換えない' ($an0.Code -eq 1 -and $an0.Text -match 'もう回答がある') $an0.Text
    $an = Run 'a' 'answer.ps1' @($id, '1', 'B にする')
    $anText = [IO.File]::ReadAllText($fileA, $utf8)
    Check 'answer.ps1: 決まった形で転記し、未回答が無くなれば doing に戻して送る' ($an.Code -eq 0 -and $anText -match '(?m)^  - 回答: B にする（\d{4}-\d{2}-\d{2}、利用者・会話、pc-a-claude が転記）\r?$' -and $anText -match '(?m)^status: doing\r?$' -and $anText -match '(?m)^wait:\s*$' -and $anText -match 'Q1 に回答を転記（会話）。未回答が無くなったので doing に戻す' -and (Gx $a @('status', '--porcelain')).Text.Trim() -eq '') "$($an.Text)`n$anText"
    # 転記漏れ・読めない回答の行の警告（status.ps1。20261210-answer-lint）
    $qOrig = [IO.File]::ReadAllText($fileA, $utf8)
    [IO.File]::WriteAllText($fileA, ($qOrig -replace '(- Q2（試験）: 済み\r?\n  - 回答（2026-12-01、利用者）: はい\r?\n)', "`$1- Q3（試験）: 未回答`n  - 回答:`n- 回答: 字下げの無い回答`n"), $utf8)
    $sq1 = Run 'a' 'status.ps1' @('-NoPull')
    Check 'status.ps1: waiting でないのに未回答が残ると、質問の注意を出す' ($sq1.Text -match "質問の注意: $([regex]::Escape($id)) — Q3 が未回答なのに status: doing") $sq1.Text
    Check 'status.ps1: 読めない形の回答の行を、行番号つきで注意する' ($sq1.Text -match '質問の注意: .*\d+ 行の回答の行が読めない形: - 回答: 字下げの無い回答') $sq1.Text
    $sqj = (Run 'a' 'status.ps1' @('-NoPull', '-Json')).Text | ConvertFrom-Json
    $sqRow = @($sqj.tasks | Where-Object { $_.id -eq $id })[0]
    Check 'status.ps1 -Json: questionWarnings に 2 件、印に question' (@($sqRow.questionWarnings).Count -eq 2 -and $sqRow.flag -match 'question') ($sqRow | ConvertTo-Json -Depth 3)
    [IO.File]::WriteAllText($fileA, ($qOrig -replace '(?m)^status: doing\r?$', 'status: waiting'), $utf8)
    $sq2 = Run 'a' 'status.ps1' @('-NoPull')
    Check 'status.ps1: waiting なのに未回答が無いと、戻し忘れを注意する' ($sq2.Text -match "質問の注意: $([regex]::Escape($id)) — 未回答の質問が無いのに status: waiting") $sq2.Text
    [IO.File]::WriteAllText($fileA, $qOrig, $utf8)
    Gx $b @('pull', '-q', '--rebase') | Out-Null
    $t = Run 'b' 'claim.ps1' @('takeover', $id, '-Note', '利用者の指示')
    Check 'b が引き継げる' ($t.Code -eq 0 -and $t.Text -match 'pc-b-claude が担当') $t.Text
    Check '担当すると（doing）待ちの種類を消す' ([IO.File]::ReadAllText((Join-Path $b $taskRel), $utf8) -match '(?m)^wait:\s*$') ([IO.File]::ReadAllText((Join-Path $b $taskRel), $utf8) -split "`n" | Select-Object -First 16 | Out-String)
    $h2 = Run 'a' 'claim.ps1' @('heartbeat', $id, '-Note', '続き')
    Check 'a は主張の喪失に気づく（終了コード 2）' ($h2.Code -eq 2 -and $h2.Text -match '主張が失われている') $h2.Text

    Write-Output '6. 解放と保管'
    $rv = Run 'b' 'claim.ps1' @('heartbeat', $id, '-Status', 'review', '-Note', 'PR を作成。マージ待ち')
    Check 'マージ待ち（review）にでき、担当は保たれる' ($rv.Code -eq 0 -and ([IO.File]::ReadAllText((Join-Path $b $taskRel), $utf8) -match '(?s)status: review.*claimed_by: pc-b-claude')) $rv.Text
    $rvs = Run 'b' 'status.ps1' @()
    Check '一覧で review は人の対応が要るものに数える' ($rvs.Text -match '人の対応が要る: \d+ 件（[^）]*review') $rvs.Text
    $rl = Run 'b' 'claim.ps1' @('release', $id, '-Status', 'done', '-Note', '完了')
    Check '完了で archive に移る' ($rl.Code -eq 0 -and (Test-Path (Join-Path $b "projects/demo/archive/$id.md")) -and -not (Test-Path (Join-Path $b $taskRel)) -and -not (Test-Path (Join-Path $root "home-b/state/active/demo--$id.json"))) $rl.Text
    $c5 = Run 'a' 'claim.ps1' @('claim', $id)
    Check '保管済みは担当できない' ($c5.Code -eq 2) $c5.Text
    $st2 = Run 'a' 'status.ps1' @()
    Check '一覧は未完了だけ（1 件）' ($st2.Text -match [regex]::Escape($id2) -and $st2.Text -notmatch "$([regex]::Escape($id))\s") $st2.Text

    Write-Output '7. 受付の件数と、同期の競合'
    Run 'a' 'sync.ps1' @('-PullOnly') | Out-Null; Gx $b @('pull', '-q', '--rebase') | Out-Null
    [IO.File]::AppendAllText((Join-Path $a 'inbox.md'), "`n## demo: a からの依頼`n本文`n", $utf8)
    [IO.File]::AppendAllText((Join-Path $b 'inbox.md'), "`n## demo: b からの依頼`n本文`n", $utf8)
    $sa = Run 'a' 'sync.ps1' @('-Message', 'inbox a')
    $sb = Run 'b' 'sync.ps1' @('-Message', 'inbox b')
    Check '後から送った側は競合を報告する' ($sa.Code -eq 0 -and $sb.Code -eq 1 -and $sb.Text -match 'conflict') $sb.Text
    Check '競合のあと rebase の途中で残らない' ((Gx $b @('status')).Text -notmatch 'rebase in progress')
    $st3 = Run 'a' 'status.ps1' @('-Json', '-NoPull')
    Check '受付の未整理が 1 件' (($st3.Text | ConvertFrom-Json).inbox -eq 1) $st3.Text

    Write-Output '8. 着手前の確認'
    & git init -q --bare -b main $targetBare
    Gx $root @('clone', '-q', $targetBare, $target) | Out-Null
    [IO.File]::WriteAllText((Join-Path $target 'a.txt'), "x`n", $utf8)
    Gx $target @('add', '-A') | Out-Null; Gx $target @('commit', '-q', '-m', 'init') | Out-Null; Gx $target @('push', '-q', 'origin', 'HEAD:main') | Out-Null
    $wt = Join-Path $root 'target-wt'
    Gx $target @('worktree', 'add', '-q', '-b', 'loop/x', $wt) | Out-Null
    [IO.File]::WriteAllText((Join-Path $wt 'half.txt'), "途中`n", $utf8)
    $p0 = Run 'a' 'preflight.ps1' @('-Project', 'demo')
    Check '場所が未登録なら WARN' ($p0.Text -match 'WARN 作業コピー main: この PC での場所が未登録') $p0.Text
    $cfgPath = Join-Path $root 'home-a/config.json'
    $cfg = Get-Content $cfgPath -Raw | ConvertFrom-Json
    $cfg.repoPaths = [pscustomobject]@{ 'demo/main' = $target }
    [IO.File]::WriteAllText($cfgPath, ($cfg | ConvertTo-Json -Depth 5), $utf8)
    $p1 = Run 'a' 'preflight.ps1' @('-Project', 'demo')
    Check '作業コピーと、作業ツリーの置き土産を検出する' ($p1.Code -eq 0 -and $p1.Text -match 'OK\s+作業コピー main' -and $p1.Text -match '未コミットの変更が 1 件。止まった委任') $p1.Text
    Gx $target @('remote', 'set-url', 'origin', (Join-Path $root 'missing.git')) | Out-Null
    $p2 = Run 'a' 'preflight.ps1' @('-Project', 'demo')
    Check '本流のリモートが違えば NG（終了コード 1）' ($p2.Code -eq 1 -and $p2.Text -match 'NG\s+作業コピー main') $p2.Text
    Gx $target @('remote', 'set-url', 'origin', $targetBare) | Out-Null
    Gx $target @('worktree', 'add', '-q', '-b', 'loop/y', (Join-Path $root 'target-wt2')) | Out-Null
    $p3 = Run 'a' 'preflight.ps1' @('-Project', 'demo')
    Check '変更の無い作業ツリーは 1 行にまとめる' ($p3.Text -match '変更の無い作業ツリーが 1 本' -and $p3.Text -notmatch 'target-wt2') $p3.Text
    Check 'ログに残る' ((Get-Content (Join-Path $root 'home-a/logs/auto-loop.log') -Raw) -match '\[preflight\].*NG=1')

    Write-Output '9. 優先度（緊急）と一覧の順'
    $u = Run 'a' 'new-task.ps1' @('-Project', 'demo', '-Title', '低い', '-Slug', 'low', '-Priority', 'low', '-Source', 'idle')
    $u2 = Run 'a' 'new-task.ps1' @('-Project', 'demo', '-Title', '緊急の件', '-Slug', 'hot', '-Priority', 'urgent')
    $hotId = (($u2.Text -split "`n")[0] -replace '^OK ', '').Trim()
    $lowId = (($u.Text -split "`n")[0] -replace '^OK ', '').Trim()
    $hotText = [IO.File]::ReadAllText((Join-Path $a "projects/demo/tasks/$hotId.md"), $utf8)
    $lowText = [IO.File]::ReadAllText((Join-Path $a "projects/demo/tasks/$lowId.md"), $utf8)
    Check 'urgent・idle で起票できる' ($u.Code -eq 0 -and $u2.Code -eq 0 -and $hotText -match '(?m)^priority: urgent$' -and $lowText -match '(?m)^source: idle$') "$($u.Text)`n$($u2.Text)"
    $st4 = Run 'a' 'status.ps1' @('-Json', '-NoPull')
    $readyIds = @(($st4.Text | ConvertFrom-Json).tasks | Where-Object { $_.status -eq 'ready' } | ForEach-Object { $_.id })
    Check '一覧は、ready の中で緊急が先・低いものが後' ($readyIds.Count -ge 2 -and $readyIds[0] -eq $hotId -and $readyIds[-1] -eq $lowId) $st4.Text
    # order: 同じ優先度（normal）の中では order の小さいものが先、order の無いものは後ろ（古い順）
    $o1 = Run 'a' 'new-task.ps1' @('-Project', 'demo', '-Title', '順 1', '-Slug', 'ord1')
    $o2 = Run 'a' 'new-task.ps1' @('-Project', 'demo', '-Title', '順 2', '-Slug', 'ord2')
    $o3 = Run 'a' 'new-task.ps1' @('-Project', 'demo', '-Title', '順 3', '-Slug', 'ord3')
    $oIds = @($o1, $o2, $o3 | ForEach-Object { (($_.Text -split "`n")[0] -replace '^OK ', '').Trim() })
    foreach ($pair in @(@($oIds[2], '5'), @($oIds[1], '20'))) {
        $f = Join-Path $a "projects/demo/tasks/$($pair[0]).md"
        [IO.File]::WriteAllText($f, ([IO.File]::ReadAllText($f, $utf8) -replace '(?m)^order:.*$', "order: $($pair[1])"), $utf8)
    }
    $st4b = Run 'a' 'status.ps1' @('-Json', '-NoPull')
    $normIds = @(($st4b.Text | ConvertFrom-Json).tasks | Where-Object { $_.status -eq 'ready' -and $_.id -in $oIds } | ForEach-Object { $_.id })
    Check '同じ優先度の中は order の順・無いものは後ろ' (($normIds -join ',') -eq (@($oIds[2], $oIds[1], $oIds[0]) -join ',')) ($normIds -join ',')
    Check 'ひな形に order の行がある' ([IO.File]::ReadAllText((Join-Path $a "projects/demo/tasks/$($oIds[0]).md"), $utf8) -match '(?m)^order:\s*$')
    $st5 = Run 'a' 'status.ps1' @('-NoPull')
    Check '一覧に緊急の件数が出る' ($st5.Text -match '緊急（priority: urgent）: 1 件') $st5.Text
    # 単独（solo）: 緊急の次・高の前。同じアカウントのエージェントが doing の間は exclusive に出る（AGENTS.md 7.3）
    $sl = Run 'a' 'new-task.ps1' @('-Project', 'demo', '-Title', '単独の件', '-Slug', 'solo', '-Priority', 'solo')
    $hi = Run 'a' 'new-task.ps1' @('-Project', 'demo', '-Title', '高い件', '-Slug', 'hi', '-Priority', 'high')
    $soloId = (($sl.Text -split "`n")[0] -replace '^OK ', '').Trim(); $hiId = (($hi.Text -split "`n")[0] -replace '^OK ', '').Trim()
    $st6 = Run 'a' 'status.ps1' @('-Json', '-NoPull')
    $readyIds6 = @(($st6.Text | ConvertFrom-Json).tasks | Where-Object { $_.status -eq 'ready' } | ForEach-Object { $_.id })
    Check 'solo で起票でき、緊急の次・高の前に並ぶ' ($sl.Code -eq 0 -and ($readyIds6[0..2] -join ',') -eq "$hotId,$soloId,$hiId") ($readyIds6 -join ',')
    $soloFile = Join-Path $a "projects/demo/tasks/$soloId.md"; $soloOrig = [IO.File]::ReadAllText($soloFile, $utf8)
    $rosterFile = Join-Path $a 'roster.md'; $rosterOrig = [IO.File]::ReadAllText($rosterFile, $utf8)
    [IO.File]::WriteAllText($soloFile, ($soloOrig -replace '(?m)^status:.*$', 'status: doing' -replace '(?m)^claimed_by:.*$', 'claimed_by: pc-z-claude'), $utf8)
    $rosterRows = "| ID | PC | 道具 | AI のアカウント | 得意・制約 | 備考 |`n|---|---|---|---|---|---|`n| ``pc-a-claude`` | A | Claude Code | ``acct1`` | | |`n| ``pc-z-claude`` | Z | Claude Code | {0} | | |`n"
    [IO.File]::WriteAllText($rosterFile, "# 名簿`n`n" + ($rosterRows -f '`acct1`'), $utf8)
    $ex1 = (Run 'a' 'status.ps1' @('-Json', '-NoPull')).Text | ConvertFrom-Json
    $ex1t = Run 'a' 'status.ps1' @('-NoPull')
    [IO.File]::WriteAllText($rosterFile, "# 名簿`n`n" + ($rosterRows -f '`acct2`'), $utf8)
    $ex2 = (Run 'a' 'status.ps1' @('-Json', '-NoPull')).Text | ConvertFrom-Json
    [IO.File]::WriteAllText($rosterFile, "# 名簿`n`n" + ($rosterRows -f '`<アカウントの呼び名>`'), $utf8)
    $ex3 = (Run 'a' 'status.ps1' @('-Json', '-NoPull')).Text | ConvertFrom-Json
    $rosterBlank = "| ID | PC | 道具 | AI のアカウント | 得意・制約 | 備考 |`n|---|---|---|---|---|---|`n| ``pc-a-claude`` | A | Claude Code | ``<アカウントの呼び名>`` | | |`n| ``pc-z-claude`` | Z | Claude Code | | | |`n| ``pc-z-copilot`` | Z | Copilot | | | |`n"
    [IO.File]::WriteAllText($rosterFile, "# 名簿`n`n" + $rosterBlank, $utf8)
    $ex4 = (Run 'a' 'status.ps1' @('-Json', '-NoPull')).Text | ConvertFrom-Json
    [IO.File]::WriteAllText($soloFile, ($soloOrig -replace '(?m)^status:.*$', 'status: doing' -replace '(?m)^claimed_by:.*$', 'claimed_by: pc-z-copilot'), $utf8)
    $ex5 = (Run 'a' 'status.ps1' @('-Json', '-NoPull')).Text | ConvertFrom-Json
    [IO.File]::WriteAllText($soloFile, ($soloOrig -replace '(?m)^status:.*$', 'status: doing' -replace '(?m)^claimed_by:.*$', 'claimed_by: pc-y-claude'), $utf8)
    $ex6 = (Run 'a' 'status.ps1' @('-Json', '-NoPull')).Text | ConvertFrom-Json
    Check '同じアカウントのエージェントの単独の doing は exclusive に出る' (@($ex1.exclusive).Count -eq 1 -and @($ex1.exclusive)[0].id -eq $soloId -and $ex1t.Text -match '緊急・単独の着手中（同じアカウント）') ($ex1 | ConvertTo-Json -Depth 4)
    Check 'アカウントが違えば exclusive に出ない（書いた呼び名と、空の既定の Claude も別）' (@($ex2.exclusive).Count -eq 0 -and @($ex3.exclusive).Count -eq 0) "$(@($ex2.exclusive).Count) / $(@($ex3.exclusive).Count)"
    Check 'アカウントの列が空・例のままなら、Claude のエージェントは全部同じアカウント（名簿に無い ID も）' (@($ex4.exclusive).Count -eq 1 -and @($ex6.exclusive).Count -eq 1) "$(@($ex4.exclusive).Count) / $(@($ex6.exclusive).Count)"
    Check 'Claude でないエージェントの単独の doing は、列が空なら exclusive に出ない' (@($ex5.exclusive).Count -eq 0) "$(@($ex5.exclusive).Count)"
    [IO.File]::WriteAllText($rosterFile, $rosterOrig, $utf8)
    [IO.File]::WriteAllText($soloFile, ($soloOrig -replace '(?m)^status:.*$', 'status: dropped'), $utf8)
    [IO.File]::WriteAllText((Join-Path $a "projects/demo/tasks/$hiId.md"), ([IO.File]::ReadAllText((Join-Path $a "projects/demo/tasks/$hiId.md"), $utf8) -replace '(?m)^status:.*$', 'status: dropped'), $utf8)

    Write-Output '9b. 一時停止（paused）'
    $pz = Run 'a' 'new-task.ps1' @('-Project', 'demo', '-Title', '一時停止の件', '-Slug', 'paused', '-Priority', 'solo')
    $pzId = (($pz.Text -split "`n")[0] -replace '^OK ', '').Trim()
    $pzFile = Join-Path $a "projects/demo/tasks/$pzId.md"; $pzOrig = [IO.File]::ReadAllText($pzFile, $utf8)
    Check 'ひな形に paused・keep_session の行がある' ($pzOrig -match '(?m)^paused:\s*$' -and $pzOrig -match '(?m)^keep_session:\s*$')
    [IO.File]::WriteAllText($pzFile, ($pzOrig -replace '(?m)^paused:.*$', 'paused: 利用者の確認待ち'), $utf8)
    Run 'a' 'sync.ps1' @('-Message', 'paused') | Out-Null
    $pc = Run 'a' 'claim.ps1' @('claim', $pzId)
    $pst = (Run 'a' 'status.ps1' @('-Json', '-NoPull')).Text | ConvertFrom-Json
    $pt = @($pst.tasks | Where-Object { $_.id -eq $pzId })[0]
    $pstT = Run 'a' 'status.ps1' @('-NoPull')
    Check 'paused のタスクは claim できない（終了コード 2）・一覧に paused が出る' ($pc.Code -eq 2 -and $pc.Text -match '一時停止' -and $pt.paused -and $pt.flag -match 'paused' -and $pstT.Text -match '一時停止（paused）: 1 件') "$($pc.Code) $($pc.Text) / $($pt | ConvertTo-Json -Compress)"
    # 担当中（doing）の単独でも、一時停止なら exclusive に数えない
    [IO.File]::WriteAllText($pzFile, ($pzOrig -replace '(?m)^paused:.*$', 'paused: true' -replace '(?m)^status:.*$', 'status: doing' -replace '(?m)^claimed_by:.*$', 'claimed_by: pc-a-claude'), $utf8)
    $pex1 = (Run 'a' 'status.ps1' @('-Json', '-NoPull')).Text | ConvertFrom-Json
    [IO.File]::WriteAllText($pzFile, ($pzOrig -replace '(?m)^paused:.*$', 'paused: false' -replace '(?m)^status:.*$', 'status: doing' -replace '(?m)^claimed_by:.*$', 'claimed_by: pc-a-claude'), $utf8)
    $pex2 = (Run 'a' 'status.ps1' @('-Json', '-NoPull')).Text | ConvertFrom-Json
    Check '一時停止の単独は exclusive に数えない（paused: false は一時停止でない）' (@($pex1.exclusive).Count -eq 0 -and @($pex2.exclusive).Count -eq 1 -and -not @($pex2.tasks | Where-Object { $_.id -eq $pzId })[0].paused) "$(@($pex1.exclusive).Count) / $(@($pex2.exclusive).Count)"
    [IO.File]::WriteAllText($pzFile, ($pzOrig -replace '(?m)^status:.*$', 'status: dropped'), $utf8)
    Run 'a' 'sync.ps1' @('-Message', 'paused done') | Out-Null

    Write-Output '9b2. Chrome が要るタスク（chrome）'
    $cr = Run 'a' 'new-task.ps1' @('-Project', 'demo', '-Title', 'Chrome の件', '-Slug', 'chrome', '-Chrome')
    $crId = (($cr.Text -split "`n")[0] -replace '^OK ', '').Trim()
    $crFile = Join-Path $a "projects/demo/tasks/$crId.md"; $crOrig = [IO.File]::ReadAllText($crFile, $utf8)
    Check 'new-task.ps1 -Chrome で chrome: true が入る（ひな形の chrome: の行を埋める。行は 1 つ）' ($crOrig -match '(?m)^chrome: true\s*$' -and ([regex]::Matches($crOrig, '(?m)^chrome:')).Count -eq 1) $crOrig.Substring(0, [math]::Min(400, $crOrig.Length))
    $cst = (Run 'a' 'status.ps1' @('-Json', '-NoPull')).Text | ConvertFrom-Json
    $ct = @($cst.tasks | Where-Object { $_.id -eq $crId })[0]
    Check '一覧に chrome が出る' ($ct.chrome -and $ct.flag -match 'chrome') ($ct | ConvertTo-Json -Compress)
    # ひな形に chrome: の行が無い古い指令リポジトリでも、keep_session: の次に足す
    $tplPath = Join-Path $a 'templates/task.md'; $tplOrig = [IO.File]::ReadAllText($tplPath, $utf8)
    [IO.File]::WriteAllText($tplPath, ($tplOrig -replace '(?m)^chrome:\r?\n', ''), $utf8)
    $cr2 = Run 'a' 'new-task.ps1' @('-Project', 'demo', '-Title', 'Chrome の件（古いひな形）', '-Slug', 'chrome-old', '-Chrome')
    $cr2File = Join-Path $a "projects/demo/tasks/$((($cr2.Text -split "`n")[0] -replace '^OK ', '').Trim()).md"
    $cr2Text = [IO.File]::ReadAllText($cr2File, $utf8)
    Check '古いひな形でも -Chrome は keep_session: の次に chrome: true を足す' ($tplOrig -match '(?m)^chrome:\s*$' -and $cr2Text -match '(?m)^keep_session:.*\nchrome: true') $cr2Text.Substring(0, [math]::Min(400, $cr2Text.Length))
    [IO.File]::WriteAllText($tplPath, $tplOrig, $utf8)
    Remove-Item -LiteralPath $cr2File -Force
    [IO.File]::WriteAllText($crFile, ($crOrig -replace '(?m)^status:.*$', 'status: dropped'), $utf8)
    Run 'a' 'sync.ps1' @('-Message', 'chrome done') | Out-Null
    # 自動起動の Chrome の有効・無効（Get-KickChromeMode）
    Import-Module (Join-Path $scripts 'lib/AutoLoop.psm1') -Force
    # 質問と回答の読み方（Get-TaskQuestions。parse.js の parseQuestions と同じ。20261210-answer-lint）
    $tq = Get-TaskQuestions @('# t', '', '## 利用者への質問と回答', '', '<!-- - Q9: 注釈 -->', '- Q1（2026-12-10、a）: 質問', '  - (a) 選択肢', '  - 回答（2026-12-04、利用者）: はい', '- Q2: 未回答', '  - 回答:', '```', '- Q8: コードの中', '```', '- Q3: 行が無い', '  - 補足', '回答: 字下げも - も無い', '## ログ', '- Q7: 節の外')
    $tqIds = (@($tq.Questions | ForEach-Object { "$($_.Id)=$($_.Answered)" }) -join ',')
    Check 'Get-TaskQuestions: 節の中の質問だけを読み、括弧付きの回答を回答済みにする' ($tqIds -eq 'Q1=True,Q2=False,Q3=False') $tqIds
    Check 'Get-TaskQuestions: 回答の行・補足の行の位置（0 始まり）' ($tq.Questions[0].AnswerLine -eq 7 -and $tq.Questions[1].AnswerLine -eq 9 -and $tq.Questions[2].AnswerLine -eq -1 -and $tq.Questions[2].LastDetail -eq 14) (($tq.Questions | ConvertTo-Json -Compress))
    Check 'Get-TaskQuestions: 読めない回答の行を拾う' (@($tq.BadAnswerLines).Count -eq 1 -and $tq.BadAnswerLines[0].Line -eq 15) (($tq.BadAnswerLines | ConvertTo-Json -Compress))
    $tw = @(Get-QuestionWarnings 'waiting' 'command' ([pscustomobject]@{ Questions = @([pscustomobject]@{ Id = 'Q1'; Answered = $true }); BadAnswerLines = @() }))
    Check 'Get-QuestionWarnings: wait: command の waiting は、未回答が無くても注意しない' ($tw.Count -eq 0) ($tw -join ' / ')
    $kT = [pscustomobject]@{ chrome = 'task' }; $kI = [pscustomobject]@{ chrome = 'inherit' }
    $tC = [pscustomobject]@{ id = '20261210-c'; chrome = $true }; $tN = [pscustomobject]@{ id = '20261210-n'; chrome = $false }
    $m1 = Get-KickChromeMode $kT 'work' @($tN, $tC) '' @($tN, $tC)
    $m2 = Get-KickChromeMode $kT 'work' @($tN) '' @($tN, $tC)
    $m3 = Get-KickChromeMode $kT 'work' @($tC) '20261210-n' @($tN, $tC)
    $m4 = Get-KickChromeMode $kT 'work' @($tN) '20261210-c' @($tN, $tC)
    $m5 = Get-KickChromeMode $kT 'idle' @($tC) '' @($tN, $tC)
    $m6 = Get-KickChromeMode $kI 'work' @($tC) '' @($tC)
    $m7 = Get-KickChromeMode (Get-KickConfig ([pscustomobject]@{ kick = [pscustomobject]@{ enabled = $false } })) 'work' @($tC) '' @($tC)
    Check 'kick.chrome=task: きっかけのタスクに chrome があれば on、無ければ off。即時実行は指定のタスクで決める。idle は off。inherit は付けない。既定は task' (
        $m1.Mode -eq 'on' -and ($m1.Tasks -join ',') -eq '20261210-c' -and $m2.Mode -eq 'off' -and $m3.Mode -eq 'off' -and $m4.Mode -eq 'on' -and ($m4.Tasks -join ',') -eq '20261210-c' -and
        $m5.Mode -eq 'off' -and $m6.Mode -eq '' -and $m7.Mode -eq 'on') "$($m1.Mode) $($m2.Mode) $($m3.Mode) $($m4.Mode) $($m5.Mode) '$($m6.Mode)' $($m7.Mode)"

    # Chrome の自動起動（chrome-check.ps1。20261217-chrome-autostart）。実物の Chrome は起動しない
    $kS = Get-KickConfig ([pscustomobject]@{ kick = [pscustomobject]@{} }); $kOff = Get-KickConfig ([pscustomobject]@{ kick = [pscustomobject]@{ startChrome = $false } })
    $plans = @((Get-ChromeStartPlan $kS $true 'x'), (Get-ChromeStartPlan $kS $false 'x'), (Get-ChromeStartPlan $kS $false ''), (Get-ChromeStartPlan $kOff $false 'x')) -join ','
    Check 'Chrome の起動の判断: 動いていれば何もしない・無ければ起動・見つからない・設定で無効' ($plans -eq 'running,start,missing,disabled') $plans
    $mains = @('"C:\p\chrome.exe"', '"C:\p\chrome.exe" --restore-last-session', '"C:\p\chrome.exe" --type=renderer', 'chrome.exe --headless=new', 'chrome.exe --user-data-dir=C:\t') | ForEach-Object { Test-ChromeMainCommand $_ }
    Check 'ふだんの Chrome の本体だけを数える（子プロセス・ヘッドレス・別のプロファイルは数えない）' (($mains -join ',') -eq 'True,True,False,False,False') ($mains -join ',')
    Check 'chromePath の指定が無い場所なら、ほかを探さずに空を返す' ((Find-ChromePath (Join-Path $root 'no-chrome.exe')) -eq '')
    $mk = @([pscustomobject]@{ task = 't-c'; sessionId = 'S1' }, [pscustomobject]@{ task = 't-n'; sessionId = 'S1' }, [pscustomobject]@{ task = 't-p'; sessionId = 'S1' }, [pscustomobject]@{ task = 't-d'; sessionId = 'S1' }, [pscustomobject]@{ task = 't-o'; sessionId = 'S2' })
    $tk = @(@('t-c', $true, $false, 'doing'), @('t-n', $false, $false, 'doing'), @('t-p', $true, $true, 'doing'), @('t-d', $true, $false, 'done'), @('t-o', $true, $false, 'doing')) | ForEach-Object { [pscustomobject]@{ id = $_[0]; chrome = $_[1]; paused = $_[2]; status = $_[3] } }
    $sc = @(Get-SessionChromeTasks $mk $tk 'S1') -join ','; $sc0 = @(Get-SessionChromeTasks $mk $tk '').Count
    Check 'セッションの担当のうち chrome のタスクだけを返す（一時停止・完了・別のセッションは除く）' ($sc -eq 't-c' -and $sc0 -eq 0) "$sc / $sc0"
    $scNone = try { "$(@(Get-SessionChromeTasks $null $tk 'S1').Count)" } catch { $_.Exception.Message }
    Check 'セッションの chrome のタスク: 進行中の印が 1 件も無くても失敗しない' ($scNone -eq '0') $scNone
    $cc = Run 'a' 'chrome-check.ps1' @('-SessionId', 'no-such-session', '-Start')
    Check 'chrome-check.ps1: 担当に chrome のタスクが無いセッションでは off（Chrome に触れない）' ($cc.Code -eq 0 -and $cc.Text -match '^off chrome=- tasks=') $cc.Text

    # Claude Desktop への引き継ぎ（computer_use。20261219-computer-use-handover）。実物の Desktop は開かない
    $u1 = Get-DesktopHandoverUrl 'C:\r\loop control' '20261219-x'
    $u2 = Get-DesktopHandoverUrl '' '20261219-x'
    $u3 = Get-DesktopHandoverUrl 'C:\r' '20261219-x' 'abc-123'
    Check 'Desktop の URL: code/new に folder と q（/auto-loop resume <ID>）を符号化して入れる。Session なら resume' (
        $u1 -eq 'claude://code/new?folder=C%3A%5Cr%5Cloop%20control&q=%2Fauto-loop%20resume%2020261219-x' -and
        $u2 -eq 'claude://code/new?q=%2Fauto-loop%20resume%2020261219-x' -and $u3 -eq 'claude://resume?session=abc-123') "$u1 / $u2 / $u3"
    $dt = @(
        @('d-doing', $true, $false, 'doing', '', 'me'), @('d-cmd', $true, $false, 'waiting', 'command', 'me'), @('d-ans', $true, $false, 'waiting', 'answer', 'me'),
        @('d-pause', $true, $true, 'doing', '', 'me'), @('d-other', $true, $false, 'doing', '', 'you'), @('d-plain', $false, $false, 'doing', '', 'me'), @('d-ready', $true, $false, 'ready', '', '')
    ) | ForEach-Object { [pscustomobject]@{ id = $_[0]; computerUse = $_[1]; paused = $_[2]; status = $_[3]; wait = $_[4]; claimedBy = $_[5] } }
    $dts = @(Get-DesktopHandoverTargets $dt 'me' | ForEach-Object { $_.id }) -join ','
    Check 'Desktop で続けるタスク: 自分の担当の computer_use で doing か waiting（wait: command）。一時停止・ほかの担当・ready は除く' ($dts -eq 'd-doing,d-cmd') $dts
    $saveHome = $env:AUTO_LOOP_HOME; $env:AUTO_LOOP_HOME = Join-Path $root 'home-desktop'
    try {
        $due0 = Test-DesktopHandoverDue 'd-doing' 12
        $sp = Get-DesktopHandoverStatePath 'd-doing'; New-Item -ItemType Directory -Force (Split-Path -Parent $sp) | Out-Null
        [IO.File]::WriteAllText($sp, (@{ task = 'd-doing'; openedAt = (Get-Date).AddHours(-2).ToString('o') } | ConvertTo-Json), $utf8)
        $due1 = Test-DesktopHandoverDue 'd-doing' 12; $due2 = Test-DesktopHandoverDue 'd-doing' 1
        $dry = Open-DesktopHandover 'd-doing' 'claude://code/new' -DryRun
    }
    finally { $env:AUTO_LOOP_HOME = $saveHome }
    Check 'Desktop の下書きは、記録が無いか desktopHandoverHours を過ぎたときだけ開き直す。DryRun は開かない' ($due0 -and -not $due1 -and $due2 -and $dry -in @('would', 'unsupported')) "$due0 $due1 $due2 $dry"
    $kD = Get-KickConfig ([pscustomobject]@{ kick = [pscustomobject]@{} })
    Check 'kick.desktopHandover の既定は有効・12 時間' ($kD.desktopHandover -eq $true -and [double]$kD.desktopHandoverHours -eq 12)
    $dhr = Run 'a' 'desktop-handover.ps1' @()
    Check 'desktop-handover.ps1: 対象が無ければ none（Desktop に触れない）' ($dhr.Code -eq 0 -and $dhr.Text.Trim() -eq 'none') $dhr.Text

    # 上限・再起動のあとの再開で --chrome を付けるか（引数を記録するだけの claude の代役と、答えを返すだけの chrome-check の代役で確かめる）
    if ($IsWindows) {
        $rs = Join-Path $root 'resume'; New-Item -ItemType Directory -Force $rs | Out-Null
        Copy-Item (Join-Path (Split-Path -Parent $PSScriptRoot) 'skills/auto-resume-global/scripts/resume-session.ps1') $rs
        [IO.File]::WriteAllText((Join-Path $rs 'claude.cmd'), "@echo off`r`necho %* > `"%~dp0args.txt`"`r`n", $utf8)
        $chkF = Join-Path $rs 'check.ps1'
        $rcfg = @{ claudePath = (Join-Path $rs 'claude.cmd'); forkSession = $true; remoteControl = $false; archivePreviousRemoteSession = $false; resumePrompt = 'go'; chromeCheckScript = $chkF }
        [IO.File]::WriteAllText((Join-Path $rs 'config.json'), ($rcfg | ConvertTo-Json), $utf8)
        $argsOf = { param($Answer)
            if ($null -eq $Answer) { Remove-Item $chkF -Force -ErrorAction SilentlyContinue } else { [IO.File]::WriteAllText($chkF, "param([string]`$SessionId, [switch]`$Start)`nWrite-Output '$Answer'`n", $utf8) }
            Remove-Item (Join-Path $rs 'args.txt') -Force -ErrorAction SilentlyContinue
            & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $rs 'resume-session.ps1') -SessionId s-old -Cwd $rs -NewSessionId s-new *> $null
            if (Test-Path (Join-Path $rs 'args.txt')) { [IO.File]::ReadAllText((Join-Path $rs 'args.txt')).Trim() } else { '(起動していない)' }
        }
        $rOn = & $argsOf 'on chrome=running tasks=t'; $rOff = & $argsOf 'off chrome=- tasks='; $rNone = & $argsOf $null
        Check '再開: chrome-check が on なら --chrome を付け、off・スクリプトが無いときは付けずに再開する' ($rOn -match '--resume s-old .*--chrome' -and $rOff -match '--resume s-old' -and $rOff -notmatch '--chrome' -and $rNone -match '--resume s-old' -and $rNone -notmatch '--chrome') "$rOn / $rOff / $rNone"
    }

    Write-Output '9c. 依存（depends）とアーカイブ（archived）'
    $dA = Run 'a' 'new-task.ps1' @('-Project', 'demo', '-Title', '依存の先行', '-Slug', 'dep-pre')
    $dAId = (($dA.Text -split "`n")[0] -replace '^OK ', '').Trim()
    $dB = Run 'a' 'new-task.ps1' @('-Project', 'demo', '-Title', '依存の後続', '-Slug', 'dep-post')
    $dBId = (($dB.Text -split "`n")[0] -replace '^OK ', '').Trim()
    $dC = Run 'a' 'new-task.ps1' @('-Project', 'demo', '-Title', '依存で完了', '-Slug', 'dep-umbrella')
    $dCId = (($dC.Text -split "`n")[0] -replace '^OK ', '').Trim()
    $dBFile = Join-Path $a "projects/demo/tasks/$dBId.md"; $dCFile = Join-Path $a "projects/demo/tasks/$dCId.md"; $dAFile = Join-Path $a "projects/demo/tasks/$dAId.md"
    Check 'ひな形に depends の行がある' ([IO.File]::ReadAllText($dBFile, $utf8) -match '(?m)^depends:\s*$')
    [IO.File]::WriteAllText($dBFile, ([IO.File]::ReadAllText($dBFile, $utf8) -replace '(?m)^depends:.*$', "depends: 先行 全て 完了 → 開始: $dAId"), $utf8)
    [IO.File]::WriteAllText($dCFile, ([IO.File]::ReadAllText($dCFile, $utf8) -replace '(?m)^depends:.*$', "depends: pred any start -> done: $dAId, 20990101-missing"), $utf8)
    Run 'a' 'sync.ps1' @('-Message', 'deps') | Out-Null
    $pd = ConvertFrom-DependsText "先行 全て 完了 → 開始: x-1, x-2 ; 後続 1 つでも 着手 -> 完了: y-1 ; へんな規則"
    Check '依存の書式: 日本語・英語・区切りを読み、読めない規則は Errors に入れる' (@($pd.Rules).Count -eq 2 -and $pd.Rules[0].Mode -eq 'all' -and $pd.Rules[0].Do -eq 'start' -and @($pd.Rules[0].Ids).Count -eq 2 -and $pd.Rules[1].Rel -eq 'succ' -and $pd.Rules[1].Mode -eq 'any' -and $pd.Rules[1].Do -eq 'done' -and @($pd.Errors).Count -eq 1) ($pd | ConvertTo-Json -Depth 4 -Compress)
    $dc1 = Run 'a' 'claim.ps1' @('claim', $dBId)
    $ds1 = (Run 'a' 'status.ps1' @('-Json', '-NoPull')).Text | ConvertFrom-Json
    $dsB = @($ds1.tasks | Where-Object { $_.id -eq $dBId })[0]
    Check '依存待ち: claim できない（終了コード 2）・一覧に dependsBlocked と理由が出る' ($dc1.Code -eq 2 -and $dc1.Text -match '依存待ち' -and $dsB.dependsBlocked -and $dsB.flag -match 'deps' -and $dsB.dependsNote -match $dAId) "$($dc1.Code) $($dc1.Text) / $($dsB | ConvertTo-Json -Compress)"
    # 先行（A）に着手すると、「1つでも 着手 → 完了」の C は見回りで完了になる（見つからない ID があっても 1つでもなら満たす）
    Run 'a' 'claim.ps1' @('claim', $dAId) | Out-Null
    $env:AUTO_LOOP_HOME = Join-Path $root 'home-a'
    $cfgD = Get-LoopConfig
    $au1 = @(Invoke-TaskAutomation $cfgD -ArchiveAfterDays 7)
    Check '依存の完了: 条件を満たしたタスクを done にして archive/ に移し、ログに理由を書く' ($au1 -match $dCId -and -not (Test-Path $dCFile) -and ([IO.File]::ReadAllText((Join-Path $a "projects/demo/archive/$dCId.md"), $utf8) -match '(?m)^status: done' ) -and ([IO.File]::ReadAllText((Join-Path $a "projects/demo/archive/$dCId.md"), $utf8) -match '依存の条件を満たしたので完了') -and (Gx $a @('log', '-1', '--format=%s')).Text -match "auto: done $dCId") ($au1 -join "`n")
    # 先行（A）を完了すると、B に着手できる
    Run 'a' 'claim.ps1' @('release', $dAId, '-Status', 'done') | Out-Null
    $dc2 = Run 'a' 'claim.ps1' @('claim', $dBId)
    Check '依存を満たせば claim できる' ($dc2.Code -eq 0) $dc2.Text
    Run 'a' 'claim.ps1' @('release', $dBId, '-Status', 'dropped') | Out-Null
    # 循環の警告
    $cy = @(Find-DependencyCycles @([pscustomobject]@{ id = 'c-1'; depends = '先行 全て 完了 → 開始: c-2' }, [pscustomobject]@{ id = 'c-2'; depends = '先行 全て 完了 → 開始: c-1' }, [pscustomobject]@{ id = 'c-3'; depends = '先行 全て 完了 → 開始: c-1' }))
    Check '依存の循環を見つける' ($cy.Count -eq 1 -and $cy[0] -match 'c-1' -and $cy[0] -match 'c-2' -and $cy[0] -notmatch 'c-3') ($cy -join ' / ')
    # アーカイブ: 完了から 7 日経った done を archived にする（6 日なら しない）
    $dAArch = Join-Path $a "projects/demo/archive/$dAId.md"
    $old8 = [datetimeoffset]::Now.AddDays(-8).ToString('yyyy-MM-ddTHH:mm:sszzz')
    [IO.File]::WriteAllText($dAArch, ([IO.File]::ReadAllText($dAArch, $utf8) -replace '(?m)^updated:.*$', "updated: $old8"), $utf8)
    Run 'a' 'sync.ps1' @('-Message', 'age') | Out-Null
    $au0 = @(Invoke-TaskAutomation $cfgD -ArchiveAfterDays 10 -NoWrite)
    $au2 = @(Invoke-TaskAutomation $cfgD -ArchiveAfterDays 7)
    $dAArchived = Join-Path $a "projects/demo/archived/$dAId.md"
    $arch = if (Test-Path $dAArchived) { [IO.File]::ReadAllText($dAArchived, $utf8) } else { '' }
    Check 'アーカイブ: 日数に満たなければしない・満たせば archived にして archived/ に移し、ログを足し push する' (-not ($au0 -match $dAId) -and ($au2 -match $dAId) -and -not (Test-Path $dAArch) -and $arch -match '(?m)^status: archived' -and $arch -match 'アーカイブ（archived）' -and (Gx $a @('ls-remote', 'origin', 'main')).Text -match (Gx $a @('rev-parse', 'HEAD')).Text.Trim()) "$($au0 -join ' / ') // $($au2 -join ' / ')"
    # 件数が多くても、コマンド長の上限（Windows で約 32,000 文字）にかからず、1 コミットで終わる（20270101-auto-archive-long-command）
    $manyIds = @(1..300 | ForEach-Object { '20990103-many-archive-long-task-name-for-command-length-{0:d3}' -f $_ })
    foreach ($id in $manyIds) { [IO.File]::WriteAllText((Join-Path $a "projects/demo/archive/$id.md"), "---`nid: $id`nstatus: done`nupdated: $old8`n---`n`n# 試験`n`n## ログ`n`n- x`n", $utf8) }
    Run 'a' 'sync.ps1' @('-Message', 'many') | Out-Null
    $manyHead = (Gx $a @('rev-parse', 'HEAD')).Text.Trim()
    $manyErr = ''; $many = @(try { Invoke-TaskAutomation $cfgD -ArchiveAfterDays 7 } catch { $manyErr = "$_" })
    $manyLeft = @($manyIds | Where-Object { (Test-Path (Join-Path $a "projects/demo/archive/$_.md")) -or -not (Test-Path (Join-Path $a "projects/demo/archived/$_.md")) }).Count
    $manySubject = (Gx $a @('log', '-1', '--format=%s')).Text.Trim()
    Check 'アーカイブ: 300 件でも 1 コミットで終わり、push して作業ツリーに変更を残さない' (-not $manyErr -and $many.Count -eq 300 -and $manyLeft -eq 0 -and $manySubject -match 'auto: archive 300 件$' -and (Gx $a @('rev-list', '--count', "$manyHead..HEAD")).Text.Trim() -eq '1' -and -not (Gx $a @('status', '--porcelain')).Text.Trim() -and (Gx $a @('ls-remote', 'origin', 'main')).Text -match (Gx $a @('rev-parse', 'HEAD')).Text.Trim()) "err=$manyErr count=$($many.Count) left=$manyLeft subject=$manySubject"
    Remove-Item -Path (Join-Path $a 'projects/demo/archived/20990103-many-*.md')   # 後の試験が遅くならないように消す
    Run 'a' 'sync.ps1' @('-Message', 'many cleanup') | Out-Null
    # マージ待ち（review）: PR / MR がすべてマージ済み・閉じたら、見回りが doing に戻す（20261223-loopkit-merge-status-stale）
    $rm = [ordered]@{}
    foreach ($x in @('all', 'open', 'unread', 'paused', 'other')) {
        $f = Join-Path $a "projects/demo/tasks/20990102-rv-$x.md"; $rm[$x] = $f
        [IO.File]::WriteAllText($f, "---`nid: 20990102-rv-$x`nstatus: review`nstage: implement`npriority: normal`nassignee: any`nclaimed_by: $(if ($x -eq 'other') { 'pc-b-claude' } else { 'pc-a-claude' })`npaused: $(if ($x -eq 'paused') { 'true' })`nupdated: 2099-01-02T00:00:00+09:00`n---`n`n# 試験`n`n## 成果物`n`n- https://gitlab.com/g/r/-/merge_requests/1`n- https://github.com/o/r/pull/$(switch ($x) { 'open' { 2 } 'unread' { 3 } default { 1 } })`n`n## ログ`n`n- 2099-01-02T00:00:00+09:00 [pc-a-claude] checkpoint（review）: マージ待ち`n", $utf8)
    }
    Run 'a' 'sync.ps1' @('-Message', 'review') | Out-Null
    $env:AUTO_LOOP_PR_STATES = Join-Path $root 'pr-states-auto.json'
    [IO.File]::WriteAllText($env:AUTO_LOOP_PR_STATES, (@{ 'https://gitlab.com/g/r/-/merge_requests/1' = 'merged'; 'https://github.com/o/r/pull/1' = 'CLOSED'; 'https://github.com/o/r/pull/2' = 'OPEN' } | ConvertTo-Json), $utf8)
    $rn = @(Invoke-TaskAutomation $cfgD -NoWrite)
    $rn0 = [IO.File]::ReadAllText($rm['all'], $utf8)
    $ra = @(Invoke-TaskAutomation $cfgD)
    $rt = [IO.File]::ReadAllText($rm['all'], $utf8)
    Check 'マージ済みの review: 見回りが doing に戻し（担当は保つ）、ログを足して push する。-NoWrite では書かない' (@($rn -match 'rv-all').Count -eq 1 -and $rn0 -match '(?m)^status: review' -and $ra.Count -eq 1 -and $rt -match '(?m)^status: doing' -and $rt -match '(?m)^claimed_by: pc-a-claude' -and $rt -match '\[pc-a-claude\] マージ済みを確認（見回り。2 件' -and (Gx $a @('log', '-1', '--format=%s')).Text -match 'auto: merged 20990102-rv-all' -and (Gx $a @('ls-remote', 'origin', 'main')).Text -match (Gx $a @('rev-parse', 'HEAD')).Text.Trim()) "$($rn -join ' / ') // $($ra -join ' / ')`n$rt"
    Check '開いている・読めない PR があるもの、一時停止、ほかの担当の review は変えない' (@('open', 'unread', 'paused', 'other' | Where-Object { [IO.File]::ReadAllText($rm[$_], $utf8) -notmatch '(?m)^status: review' }).Count -eq 0)
    Check '戻したあとは、続けて見ても書かない' (@(Invoke-TaskAutomation $cfgD).Count -eq 0)
    $env:AUTO_LOOP_PR_STATES = $null
    # GitLab の MR は glab api で読む（glab mr view は git リポジトリの外で失敗する）。偽の glab で、渡す引数と状態の読み替えを見る
    $glArgs = & (Get-Module AutoLoop) {
        function glab { $script:seen = $args -join ' '; $global:LASTEXITCODE = 0; '{"state":"merged"}' }
        $st = Get-PrState 'https://gitlab.example.com/g/sub/r/-/merge_requests/12'
        "$st|$script:seen"
    }
    Check 'GitLab の MR の状態を、場所によらない glab api で読む' ($glArgs -eq 'MERGED|api --hostname gitlab.example.com projects/g%2Fsub%2Fr/merge_requests/12') $glArgs
    # 開いている PR / MR の収集（state/prs/<ID>.json）。偽の gh・glab で、表のリポジトリ・自分の PR・読めないもの・失敗したときを見る
    $prProj = Join-Path $a 'projects/pr-demo/project.md'
    New-Item -ItemType Directory -Force (Split-Path -Parent $prProj) | Out-Null
    [IO.File]::WriteAllText($prProj, "---`nproject: pr-demo`n---`n`n## リポジトリ`n`n| キー | ホスト | リポジトリ |`n|---|---|---|`n| ``a`` | ``github.com`` | ``zz/one`` |`n| ``b`` | ``github.com`` | ``zz/hidden`` |`n| ``c`` | ``gitlab.com`` | ``g/sub/r`` |`n", $utf8)
    Run 'a' 'sync.ps1' @('-Message', 'pr-demo') | Out-Null
    $prRun = {
        param($Cfg, [string]$Mode)
        $script:prMode = $Mode; $script:prSeen = @()
        function gh {
            $body = ($input | Out-String); $script:prSeen += $body
            if ($script:prMode -eq 'down') { $global:LASTEXITCODE = 1; return }
            $global:LASTEXITCODE = 1   # 読めないリポジトリが混じると 1
            $key = @{}; foreach ($m in [regex]::Matches(($body | ConvertFrom-Json).query, '(r\d+): repository\(owner: "([^"]+)", name: "([^"]+)"\)')) { $key["$($m.Groups[2].Value)/$($m.Groups[3].Value)"] = $m.Groups[1].Value }
            $n = @{ url = 'https://github.com/zz/one/pull/1'; title = '題名「日本語」'; isDraft = $false; updatedAt = '2026-12-23T01:02:03Z'; baseRefName = 'main'; headRefName = 'x'; author = @{ login = 'me' } }
            $d = @{ mine = @{ nodes = @($n, @{ url = 'https://github.com/other/new/pull/9'; title = 't'; isDraft = $true; updatedAt = '2026-12-23T01:02:03Z'; baseRefName = 'main'; headRefName = 'y'; author = $null }) } }
            $d[$key['zz/one']] = @{ pullRequests = @{ nodes = @($n) } }; $d[$key['zz/hidden']] = $null
            @{ data = $d } | ConvertTo-Json -Depth 8
        }
        function glab {
            $script:prSeen += ($args -join ' ')
            if ($script:prMode -ne 'ok') { $global:LASTEXITCODE = 1; return }
            $global:LASTEXITCODE = 0; '[{"web_url":"https://gitlab.com/g/sub/r/-/merge_requests/3","title":"mr","draft":false,"updated_at":"2026-12-22T01:02:03.000Z","target_branch":"main","source_branch":"z","author":{"username":"u"}}]'
        }
        $r = Update-OpenPrs $Cfg
        [pscustomobject]@{ Result = $r; Seen = ($script:prSeen -join "`n") }
    }
    $prFile = Join-Path $a "state/prs/$($cfgD.agentId).json"
    $p1 = & (Get-Module AutoLoop) $prRun $cfgD 'ok'
    $pj = if (Test-Path $prFile) { [IO.File]::ReadAllText($prFile, $utf8) } else { '' }
    $po = $pj | ConvertFrom-Json
    Check '開いている PR / MR: 表のリポジトリ・表に無い自分の PR・GitLab の MR を重ねずに集めて push する' ($p1.Result -eq 'written-pushed' -and (@($po.items.url) -join ' ') -eq 'https://github.com/other/new/pull/9 https://github.com/zz/one/pull/1 https://gitlab.com/g/sub/r/-/merge_requests/3' -and $pj -match '題名「日本語」' -and $pj -match '"updatedAt": "2026-12-23T' -and (Gx $a @('log', '-1', '--format=%s')).Text.Trim() -eq "[$($cfgD.agentId)] pc-prs") "$($p1.Result)`n$pj"
    Check '読めないリポジトリは read に入れず、GitLab はパスをエスケープして開いているものだけを読む' (@($po.read) -contains 'github.com/zz/one' -and @($po.read) -contains 'gitlab.com/g/sub/r' -and @($po.read) -notcontains 'github.com/zz/hidden' -and $p1.Seen -match 'projects/g%2Fsub%2Fr/merge_requests\?state=opened') "$(@($po.read) -join ' ')`n$($p1.Seen)"
    Check '中身が同じなら書き直さない' ((& (Get-Module AutoLoop) $prRun $cfgD 'ok').Result -eq 'unchanged')
    $p2 = & (Get-Module AutoLoop) $prRun $cfgD 'gitlab-down'
    Check 'GitLab だけ失敗しても、前の MR の記録を残す' ($p2.Result -eq 'unchanged') $p2.Result
    $p3 = & (Get-Module AutoLoop) $prRun $cfgD 'down'
    Check 'どちらも失敗したら書かない' ($p3.Result -like 'failed*' -and [IO.File]::ReadAllText($prFile, $utf8) -ceq $pj) $p3.Result
    Remove-Item (Split-Path -Parent $prProj) -Recurse -Force; Remove-Item $prFile -Force
    Remove-Item @($rm.Values) -Force
    Run 'a' 'sync.ps1' @('-Message', 'review-clean') | Out-Null
    $ds2 = (Run 'a' 'status.ps1' @('-Json', '-NoPull')).Text | ConvertFrom-Json
    $ds3 = (Run 'a' 'status.ps1' @('-Json', '-NoPull', '-All')).Text | ConvertFrom-Json
    $ca = Run 'a' 'claim.ps1' @('claim', $dAId)
    Check 'archived は一覧の既定に出ず（-All で出る）、claim できない' (-not @($ds2.tasks | Where-Object { $_.id -eq $dAId }).Count -and @($ds3.tasks | Where-Object { $_.id -eq $dAId -and $_.status -eq 'archived' }).Count -eq 1 -and $ca.Code -eq 2) "$($ca.Code) $($ca.Text)"

    Write-Output '10. 自動起動の判断（起こさない）'
    $arFake = Join-Path $root 'auto-resume-global'; $projFake = Join-Path $root 'claude-projects'
    New-Item -ItemType Directory -Force $projFake | Out-Null
    $env:AUTO_LOOP_AUTO_RESUME_HOME = $arFake; $env:AUTO_LOOP_CLAUDE_PROJECTS = $projFake
    $k0 = Run 'a' 'kick.ps1' @('-DryRun', '-SkipSystemChecks')
    Check 'auto-resume-global が無ければ見送る' ($k0.Code -eq 0 -and $k0.Text -match 'SKIP auto-resume-global が導入されていない') $k0.Text
    New-Item -ItemType Directory -Force $arFake | Out-Null
    $oldAdd = 'auto-loop で管理している作業（~/.claude/auto-loop/state/active/ に印がある）なら、続ける前に /auto-loop resume を実行し、指令リポジトリの状態ファイルを読んで前提を確かめ直してください。'
    [IO.File]::WriteAllText((Join-Path $arFake 'config.json'), (@{ resumePrompt = "続けてください。 $oldAdd"; rebootResumePrompt = '続けてください。' } | ConvertTo-Json), $utf8)
    $k1 = Run 'a' 'kick.ps1' @('-DryRun', '-SkipSystemChecks')
    Check '担当中・ready があれば work を起こす判断' ($k1.Text -match 'KICK work' -and $k1.Text -match 'doing=1' -and $k1.Text -match '緊急=1') $k1.Text
    # マージ待ち（review）: 最後に書いたのが自分でも、成果物の PR がすべてマージ済み・閉じていれば数える（PR の状態は AUTO_LOOP_PR_STATES から読む）
    $rvFile = Join-Path $a 'projects/demo/tasks/20990101-review-pr.md'
    $prA = 'https://github.com/o/r/pull/1'; $prB = 'https://gitlab.com/g/r/-/merge_requests/2'
    [IO.File]::WriteAllText($rvFile, "---`nstatus: review`nstage: implement`npriority: normal`nassignee: any`nclaimed_by: pc-a-claude`n---`n`n# 試験`n`n## 依頼（原文）`n`nhttps://github.com/o/r/pull/9 を参考に`n`n## 成果物`n`n- $prA`n- $prB（MR）`n`n## ログ`n", $utf8)
    Import-Module (Join-Path $scripts 'lib/AutoLoop.psm1') -Force
    $prUrls = @(Get-TaskPrUrls ([IO.File]::ReadAllText($rvFile, $utf8)))
    Check '成果物の節の PR / MR の URL だけを拾う' ($prUrls.Count -eq 2 -and $prUrls[0] -eq $prA -and $prUrls[1] -eq $prB) ($prUrls -join ' ')
    $prStates = Join-Path $root 'pr-states.json'; $env:AUTO_LOOP_PR_STATES = $prStates
    [IO.File]::WriteAllText($prStates, (@{ $prA = 'MERGED'; $prB = 'OPEN' } | ConvertTo-Json), $utf8)
    $kr1 = Run 'a' 'kick.ps1' @('-DryRun', '-SkipSystemChecks')
    [IO.File]::WriteAllText($prStates, (@{ $prA = 'MERGED'; $prB = 'closed' } | ConvertTo-Json), $utf8)
    $kr2 = Run 'a' 'kick.ps1' @('-DryRun', '-SkipSystemChecks')
    [IO.File]::WriteAllText($prStates, (@{ $prA = 'MERGED' } | ConvertTo-Json), $utf8)
    $kr3 = Run 'a' 'kick.ps1' @('-DryRun', '-SkipSystemChecks')
    Check 'review: 開いている PR があれば数えない' ($kr1.Text -match 'KICK work' -and $kr1.Text -notmatch 'マージ済み=') $kr1.Text
    Check 'review: PR / MR がすべてマージ済み・閉じていれば数える' ($kr2.Text -match 'うちマージ済み=20990101-review-pr') $kr2.Text
    Check 'review: 状態を読めない PR があれば数えない' ($kr3.Text -notmatch 'マージ済み=') $kr3.Text
    Remove-Item $rvFile -Force; $env:AUTO_LOOP_PR_STATES = $null
    # 同じアカウントのほかのエージェントが単独を doing の間は起こさない（緊急の ready があれば起こす）。自分の単独なら起こす
    $hotFile = Join-Path $a "projects/demo/tasks/$hotId.md"; $hotOrig = [IO.File]::ReadAllText($hotFile, $utf8)
    [IO.File]::WriteAllText($rosterFile, "# 名簿`n`n" + ($rosterRows -f '`acct1`'), $utf8)
    [IO.File]::WriteAllText($soloFile, ($soloOrig -replace '(?m)^status:.*$', 'status: doing' -replace '(?m)^claimed_by:.*$', 'claimed_by: pc-z-claude'), $utf8)
    $kx1 = Run 'a' 'kick.ps1' @('-DryRun', '-SkipSystemChecks')
    [IO.File]::WriteAllText($hotFile, ($hotOrig -replace '(?m)^status:.*$', 'status: dropped'), $utf8)
    $kx2 = Run 'a' 'kick.ps1' @('-DryRun', '-SkipSystemChecks')
    [IO.File]::WriteAllText($soloFile, ($soloOrig -replace '(?m)^status:.*$', 'status: doing' -replace '(?m)^claimed_by:.*$', 'claimed_by: pc-a-claude'), $utf8)
    $kx3 = Run 'a' 'kick.ps1' @('-DryRun', '-SkipSystemChecks')
    Check '同じアカウントのほかの単独の着手中: 緊急が無ければ見送り、あれば起こす' ($kx1.Text -match 'KICK work' -and $kx2.Text -match 'SKIP 同じアカウントのほかのエージェントが緊急・単独' ) "$($kx1.Text)`n$($kx2.Text)"
    Check '自分の単独の着手中は起こす（next が再開する）' ($kx3.Text -match 'KICK work' -and $kx3.Text -match "緊急・単独の着手中=$soloId") $kx3.Text
    [IO.File]::WriteAllText($hotFile, $hotOrig, $utf8); [IO.File]::WriteAllText($rosterFile, $rosterOrig, $utf8)
    [IO.File]::WriteAllText($soloFile, ($soloOrig -replace '(?m)^status:.*$', 'status: dropped'), $utf8)
    $k2 = Run 'a' 'kick.ps1' @('-SkipSystemChecks')
    Check '有効にしていなければ起こさない' ($k2.Text -match 'SKIP kick.enabled が false' -and -not (Test-Path (Join-Path $root 'home-a/state/kick.json'))) $k2.Text
    New-Item -ItemType Directory -Force (Join-Path $projFake 'p1') | Out-Null
    # セッションの記録の形（Claude Code の内部形式の要点だけ）
    $recUser = '{"parentUuid":null,"type":"user","message":{"role":"user","content":"作業して"}}'
    $recTool = '{"parentUuid":"a","type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"t1","name":"Bash","input":{}}]}}'
    $recDone = '{"parentUuid":"b","type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"終わりました"}]}}'
    $recNote = '{"parentUuid":"c","type":"user","origin":{"kind":"task-notification"},"message":{"role":"user","content":"<task-notification>done</task-notification>"}}'
    $recLimit = '{"parentUuid":"d","type":"assistant","apiError":"usage_limit_reached","message":{"role":"assistant","content":[{"type":"text","text":"limit"}]}}'
    $sFile = Join-Path $projFake 'p1/s.jsonl'
    [IO.File]::WriteAllText($sFile, "$recUser`n$recTool`n", $utf8)
    $k3 = Run 'a' 'kick.ps1' @('-DryRun', '-SkipSystemChecks')
    Check 'ほかのセッションが動いていれば見送る（ツールの呼び出し中）' ($k3.Text -match 'SKIP ほかのセッションが動いている') $k3.Text
    $selfSaved = $env:CLAUDE_CODE_SESSION_ID; $env:CLAUDE_CODE_SESSION_ID = 's'
    $k3s = Run 'a' 'kick.ps1' @('-DryRun', '-SkipSystemChecks')
    $env:CLAUDE_CODE_SESSION_ID = $selfSaved
    Check '呼び出し元のセッション自身なら、その旨を添える' ($k3s.Text -match 'SKIP ほかのセッションが動いている.*呼んだセッション自身') $k3s.Text
    Check '別のセッションには添えない' ($k3.Text -notmatch '呼んだセッション自身') $k3.Text
    [IO.File]::WriteAllText($sFile, "$recUser`n$recTool`n$recDone`n$recNote`n", $utf8)
    $k3b = Run 'a' 'kick.ps1' @('-DryRun', '-SkipSystemChecks')
    Check '入力待ちのセッションは数えない（あとに付いた通知は飛ばす）' ($k3b.Text -match 'KICK work' -and $k3b.Text -match 'waiting-input=1') $k3b.Text
    [IO.File]::WriteAllText($sFile, "$recUser`n$recLimit`n", $utf8)
    $k3c = Run 'a' 'kick.ps1' @('-DryRun', '-SkipSystemChecks')
    Check '上限で止まったセッションは数えない' ($k3c.Text -match 'KICK work' -and $k3c.Text -match 'limit=1') $k3c.Text
    [IO.File]::WriteAllText($sFile, '', $utf8)
    $k3d = Run 'a' 'kick.ps1' @('-DryRun', '-SkipSystemChecks')
    Check '指示の無いセッションは数えない' ($k3d.Text -match 'KICK work' -and $k3d.Text -match 'empty=1') $k3d.Text
    # 本体の記録は古いが、サブエージェントの記録が新しい → 動いている
    [IO.File]::WriteAllText($sFile, "$recUser`n$recTool`n", $utf8)
    (Get-Item $sFile).LastWriteTime = (Get-Date).AddMinutes(-40)
    New-Item -ItemType Directory -Force (Join-Path $projFake 'p1/s/subagents') | Out-Null
    [IO.File]::WriteAllText((Join-Path $projFake 'p1/s/subagents/agent-1.jsonl'), "$recUser`n", $utf8)
    $k3e = Run 'a' 'kick.ps1' @('-DryRun', '-SkipSystemChecks')
    Check 'サブエージェントが書いていれば動いているとみなす' ($k3e.Text -match 'SKIP ほかのセッションが動いている') $k3e.Text
    Remove-Item (Join-Path $projFake 'p1/s') -Recurse -Force
    (Get-Item $sFile).LastWriteTime = (Get-Date).AddMinutes(-40)
    Import-Module (Join-Path $scripts 'lib/AutoLoop.psm1') -Force
    Check '長く書かれていない作業中の形は stale（数えない）' ((Get-SessionActivity -Path $sFile -BusyMinutes 15).State -eq 'stale')
    $aLong = Get-SessionActivity -Path $sFile -BusyMinutes 15 -LongToolMinutes 240
    Check 'ツールの実行中（結果がまだ無い）は、longToolMinutes までは動いているとみなす' ($aLong.State -eq 'working' -and $aLong.PendingTool) ($aLong | Out-String)
    (Get-Item $sFile).LastWriteTime = (Get-Date).AddMinutes(-300)
    Check 'ツールの実行中でも、longToolMinutes を超えれば stale' ((Get-SessionActivity -Path $sFile -BusyMinutes 15 -LongToolMinutes 240).State -eq 'stale')
    [IO.File]::WriteAllText($sFile, "$recUser`n", $utf8)
    (Get-Item $sFile).LastWriteTime = (Get-Date).AddMinutes(-40)
    $aUser = Get-SessionActivity -Path $sFile -BusyMinutes 15 -LongToolMinutes 240
    Check 'ツールの実行中でなければ、longToolMinutes は効かない（stale）' ($aUser.State -eq 'stale' -and -not $aUser.PendingTool) ($aUser | Out-String)
    # 並列の一部だけ結果が返った形・まだ始まっていない呼び出し・圧縮の要約（20261223-loopkit-stale-kick-claim）
    $setS = { param($Text, $Min) [IO.File]::WriteAllText($sFile, $Text, $utf8); (Get-Item $sFile).LastWriteTime = (Get-Date).AddMinutes(-$Min) }
    $use2 = '{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"tA","name":"Bash","input":{}},{"type":"tool_use","id":"tB","name":"Bash","input":{}}]}}'
    $resA = '{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"tA","content":"ok"}]}}'
    $started = { param($Id) '{"type":"call-started","toolUseId":"' + $Id + '","name":"Bash","input":{}}' }
    & $setS "$recUser`n$use2`n$resA`n" 40
    $sp1 = Get-SessionActivity -Path $sFile -BusyMinutes 15 -LongToolMinutes 240
    & $setS "$recUser`n$use2`n$(& $started 'tA')`n$(& $started 'tB')`n$resA`n" 40
    $sp2 = Get-SessionActivity -Path $sFile -BusyMinutes 15 -LongToolMinutes 240
    Check '並列のツールの一部だけ結果が返り、残りが実行中なら、longToolMinutes までは動いているとみなす' ($sp1.State -eq 'working' -and $sp1.PendingTool -and $sp2.State -eq 'working') "$($sp1.State) / $($sp2.State)"
    & $setS "$recUser`n$use2`n$(& $started 'tA')`n$resA`n" 40
    $sp3 = Get-SessionActivity -Path $sFile -BusyMinutes 15 -LongToolMinutes 240
    Check '結果の無い呼び出しがまだ始まっていなければ（権限の確認待ち）、longToolMinutes を待たずに stale' ($sp3.State -eq 'stale' -and $sp3.OpenTool -and $sp3.NotStarted -and $sp3.PendingTool) ($sp3 | Out-String)
    $sum = '{"type":"user","isCompactSummary":true,"isVisibleInTranscriptOnly":true,"message":{"role":"user","content":"This session is being continued from a previous conversation"}}'
    & $setS "$recUser`n$recDone`n$sum`n" 1
    $sc1 = (Get-SessionActivity -Path $sFile).State
    & $setS "$recUser`n$recTool`n$sum`n" 1
    $sc2 = (Get-SessionActivity -Path $sFile).State
    & $setS "$sum`n" 1
    $sc3 = (Get-SessionActivity -Path $sFile).State
    Check '自動圧縮の要約は利用者の入力とみなさない（入力待ちの間の圧縮は入力待ち、作業中の圧縮は作業中）' ($sc1 -eq 'waiting-input' -and $sc2 -eq 'working' -and $sc3 -eq 'working') "$sc1 / $sc2 / $sc3"
    # バックグラウンドのタスクの終わりを待って、ターンを終えたセッション（20261205-loopkit-busy-bg-task。2026-12-05 の a32fce54 の形）
    $bgTs = (Get-Date).AddMinutes(-3).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
    $bgLaunch = { param($id) '{"parentUuid":"p","isSidechain":false,"type":"user","timestamp":"' + $bgTs + '","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t","content":"Command running in background with ID: ' + $id + '."}]},"toolUseResult":{"stdout":"","stderr":"","interrupted":false,"backgroundTaskId":"' + $id + '"}}' }
    $agLaunch = '{"parentUuid":"p","isSidechain":false,"type":"user","timestamp":"' + $bgTs + '","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t2","content":"Async agent launched"}]},"toolUseResult":{"isAsync":true,"status":"async_launched","agentId":"a0123456789abcdef"}}'
    $endTurn = '{"parentUuid":"p","isSidechain":false,"type":"assistant","timestamp":"' + $bgTs + '","message":{"role":"assistant","stop_reason":"end_turn","content":[{"type":"text","text":"待ちます"}]}}'
    $notice = { param($id) '{"parentUuid":"p","isSidechain":false,"type":"user","timestamp":"' + $bgTs + '","origin":{"kind":"task-notification"},"message":{"role":"user","content":"<task-notification>\n<task-id>' + $id + '</task-id>\n<status>completed</status>\n</task-notification>"}}' }
    $queued = { param($id) '{"type":"queue-operation","operation":"enqueue","timestamp":"' + $bgTs + '","content":"<task-notification>\n<task-id>' + $id + '</task-id>\n<status>completed</status>"}' }
    [IO.File]::WriteAllText($sFile, "$recUser`n$(& $bgLaunch 'b8kdcz9mj')`n$(& $bgLaunch 'bljlqhxhz')`n$endTurn`n", $utf8)
    $aBg = Get-SessionActivity -Path $sFile -BusyMinutes 15 -LongToolMinutes 240
    Check 'バックグラウンドのタスクの終わりを待つセッションは、入力待ちではなく動いているとみなす' ($aBg.State -eq 'working' -and $aBg.PendingTool -and $aBg.BackgroundTasks -eq 2) ($aBg | Out-String)
    [IO.File]::WriteAllText($sFile, "$recUser`n$(& $bgLaunch 'b8kdcz9mj')`n$endTurn`n$(& $notice 'b8kdcz9mj')`n", $utf8)
    Check '終わりの通知が届けば、入力待ち' ((Get-SessionActivity -Path $sFile -BusyMinutes 15 -LongToolMinutes 240).State -eq 'waiting-input')
    [IO.File]::WriteAllText($sFile, "$recUser`n$(& $bgLaunch 'b8kdcz9mj')`n$(& $queued 'b8kdcz9mj')`n$endTurn`n", $utf8)
    Check '通知が queue-operation だけでも、届いたとみなす' ((Get-SessionActivity -Path $sFile -BusyMinutes 15 -LongToolMinutes 240).State -eq 'waiting-input')
    [IO.File]::WriteAllText($sFile, "$recUser`n$agLaunch`n$endTurn`n", $utf8)
    $aAg = Get-SessionActivity -Path $sFile -BusyMinutes 15 -LongToolMinutes 240
    Check 'バックグラウンドのサブエージェントの終わりを待つセッションも、動いているとみなす' ($aAg.State -eq 'working' -and $aAg.BackgroundTasks -eq 1) ($aAg | Out-String)
    [IO.File]::WriteAllText($sFile, "$recUser`n$(& $bgLaunch 'b8kdcz9mj')`n$endTurn`n", $utf8)
    $bgOld = (Get-Date).AddMinutes(-300).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
    [IO.File]::WriteAllText($sFile, ((Get-Content $sFile -Raw) -replace [regex]::Escape($bgTs), $bgOld), $utf8)
    Check 'バックグラウンドのタスクを待っていても、longToolMinutes を超えれば stale' ((Get-SessionActivity -Path $sFile -BusyMinutes 15 -LongToolMinutes 240).State -eq 'stale')
    # セッションのプロセスの印（~/.claude/sessions/<pid>.json）があれば、プロセスが動いているときだけ数える
    [IO.File]::WriteAllText($sFile, "$recUser`n$(& $bgLaunch 'b8kdcz9mj')`n$endTurn`n", $utf8)
    $sessDir = Join-Path (Split-Path $projFake) 'sessions'
    New-Item -ItemType Directory -Force $sessDir | Out-Null
    $sid0 = [IO.Path]::GetFileNameWithoutExtension($sFile)
    Check 'セッションのプロセスの印が無ければ（終わった）、バックグラウンドのタスクを数えない' ((Get-SessionActivity -Path $sFile -BusyMinutes 15 -LongToolMinutes 240).State -eq 'waiting-input')
    [IO.File]::WriteAllText((Join-Path $sessDir "$PID.json"), (@{ pid = $PID; sessionId = $sid0 } | ConvertTo-Json), $utf8)
    Check 'セッションのプロセスが動いていれば、バックグラウンドのタスクを数える' ((Get-SessionActivity -Path $sFile -BusyMinutes 15 -LongToolMinutes 240).State -eq 'working')
    [IO.File]::WriteAllText((Join-Path $sessDir "$PID.json"), (@{ pid = 999999; sessionId = $sid0 } | ConvertTo-Json), $utf8)
    Check 'プロセスが終わっていれば（pid が無い）数えない' ((Get-SessionActivity -Path $sFile -BusyMinutes 15 -LongToolMinutes 240).State -eq 'waiting-input')
    Remove-Item $sessDir -Recurse -Force
    Remove-Item $sFile -Force
    [IO.File]::WriteAllText((Join-Path $arFake 'disabled'), '', $utf8)
    $k4 = Run 'a' 'kick.ps1' @('-DryRun', '-SkipSystemChecks')
    Check 'auto-resume-global が停止中なら見送る' ($k4.Text -match 'SKIP auto-resume-global が停止中') $k4.Text
    Remove-Item (Join-Path $arFake 'disabled') -Force
    [IO.File]::WriteAllText((Join-Path $root 'home-a/state/kick.json'), (@{ lastLaunchedAt = (Get-Date).AddMinutes(-10).ToString('yyyy-MM-ddTHH:mm:sszzz'); lastKind = 'work'; lastIdleAt = '' } | ConvertTo-Json), $utf8)
    $k5 = Run 'a' 'kick.ps1' @('-DryRun', '-SkipSystemChecks')
    Check '前に起こしてから間が無ければ見送る' ($k5.Text -match 'SKIP 前に起こしてから') $k5.Text
    $reqPathP = Join-Path $a 'state/kick/pc-a-claude.json'
    $writeReqP = { param([string]$T) New-Item -ItemType Directory -Force (Split-Path -Parent $reqPathP) | Out-Null; [IO.File]::WriteAllText($reqPathP, (@{ requestedAt = (Get-Date).ToString('yyyy-MM-ddTHH:mm:sszzz'); by = 'dashboard:test'; task = $T } | ConvertTo-Json), $utf8) }
    # エージェントの一時停止（state/pause.json。20261218-claude-usage-pause）
    $pzFile = Join-Path $a 'state/pause.json'; $arMark = Join-Path $arFake 'disabled'
    $pz0 = Run 'a' 'pause.ps1' @('-Until', '2000-01-01')
    Check '一時停止: 過去の期限は受け付けない' ($pz0.Code -eq 1 -and -not (Test-Path $pzFile)) $pz0.Text
    $pz1 = Run 'a' 'pause.ps1' @('-Days', '2', '-Reason', '試験の停止')
    $pzJ = if (Test-Path $pzFile) { Get-Content $pzFile -Raw | ConvertFrom-Json } else { $null }
    Check '一時停止: pause.ps1 -Days が state/pause.json を書いてコミットし、auto-resume-global に disabled を置く' ($pz1.Code -eq 0 -and $pzJ -and $pzJ.reason -eq '試験の停止' -and (Gx $a @('log', '-1', '--format=%s', '--', 'state/pause.json')).Text -match 'pause' -and (Test-Path $arMark) -and $pz1.Text -match 'auto-resume-global: disabled') $pz1.Text
    $kp1 = Run 'a' 'kick.ps1' @('-DryRun', '-SkipSystemChecks')
    & $writeReqP ''
    $kp2 = Run 'a' 'kick.ps1' @('-DryRun', '-SkipSystemChecks', '-Trigger', 'now')
    Remove-Item $reqPathP -Force
    Check '一時停止: 自動起動・即時実行のどちらも見送る（理由に期限と理由）' ($kp1.Text -match 'SKIP エージェントの一時停止中（\d{4}-\d{2}-\d{2} \d{2}:\d{2} まで' -and $kp1.Text -match '試験の停止' -and $kp2.Text -match 'SKIP エージェントの一時停止中') "$($kp1.Text)`n$($kp2.Text)"
    $kpF = Run 'a' 'kick.ps1' @('-DryRun', '-SkipSystemChecks', '-Force')
    Check '一時停止: -Force では見ない' ($kpF.Text -notmatch '一時停止中') $kpF.Text
    $sp = (Run 'a' 'status.ps1' @('-Json', '-NoPull')).Text | ConvertFrom-Json
    $spT = (Run 'a' 'status.ps1' @('-NoPull')).Text
    Check '一時停止: 一覧に出る（JSON の pause・文の 1 行）' ($sp.pause.active -eq $true -and $sp.pause.reason -eq '試験の停止' -and $spT -match 'エージェントの一時停止中') $spT
    $pp = Run 'a' 'kick-poll.ps1' @('-DryRun', '-SkipSystemChecks')
    Check '一時停止: 見回りが一時停止を見る' ($pp.Text -match 'INFO 一時停止: エージェントの一時停止中' -and $pp.Text -match 'auto-resume-global: unchanged') $pp.Text
    Import-Module (Join-Path $scripts 'lib/AutoLoop.psm1') -Force
    $cfgP = [pscustomobject]@{ controlRepoPath = $a; agentId = 'pc-a-claude' }
    $pNow = Get-LoopPause $cfgP
    $cwP = Sync-CheckWakeTask -Kick ([pscustomobject]@{ checkWakeTimes = '06:00,12:00'; enabled = $true }) -KickScript 'x' -Pause $pNow -NoWrite
    $cwN = Sync-CheckWakeTask -Kick ([pscustomobject]@{ checkWakeTimes = '06:00,12:00'; enabled = $true }) -KickScript 'x' -NoWrite
    Check '一時停止: 確認の復帰は期限の後に回す' ($cwP.At -and $cwP.At -gt $pNow.Until.LocalDateTime -and $cwN.At -and $cwN.At -lt $cwP.At) "pause=$($cwP.At) none=$($cwN.At) until=$($pNow.Until)"
    [IO.File]::WriteAllText($pzFile, '{ "until": "", "by": "test" }', $utf8)
    $pInf = Get-LoopPause $cfgP
    $cwI = Sync-CheckWakeTask -Kick ([pscustomobject]@{ checkWakeTimes = '06:00'; enabled = $true }) -KickScript 'x' -Pause $pInf -NoWrite
    [IO.File]::WriteAllText($pzFile, (@{ until = (Get-Date).AddMinutes(-5).ToString('yyyy-MM-ddTHH:mm:sszzz'); by = 'test' } | ConvertTo-Json), $utf8)
    $pExp = Get-LoopPause $cfgP
    $kpE = Run 'a' 'kick.ps1' @('-DryRun', '-SkipSystemChecks')
    Check '一時停止: 期限が空なら解除まで止める（確認の復帰なし）・期限切れなら止めない' ($pInf.Active -and -not $pInf.Until -and -not $cwI.At -and -not $pExp.Active -and $pExp.Expired -and $kpE.Text -notmatch '一時停止中') $kpE.Text
    Gx $a @('checkout', '--', 'state/pause.json') | Out-Null
    $pz2 = Run 'a' 'pause.ps1' @('-Off')
    Check '一時停止: -Off で state/pause.json を消し、自分が置いた disabled だけを消す' ($pz2.Code -eq 0 -and -not (Test-Path $pzFile) -and -not (Test-Path $arMark) -and $pz2.Text -match 'auto-resume-global: enabled') $pz2.Text
    [IO.File]::WriteAllText($arMark, '', $utf8)
    $pz3 = Run 'a' 'pause.ps1' @('-Until', '2099-01-01')
    $pz3u = (Get-LoopPause $cfgP).UntilText
    $pz4 = Run 'a' 'pause.ps1' @('-Off')
    Check '一時停止: 日付だけの期限はその日の終わりまで・利用者が置いた disabled は消さない' ($pz3.Code -eq 0 -and $pz3u -like '2099-01-02T00:00:00*' -and $pz4.Code -eq 0 -and (Test-Path $arMark)) "$($pz3.Text)`n$pz3u`n$($pz4.Text)"
    Remove-Item $arMark -Force

    # 並列数を上げる期間（state/boost.json。20261224-boost-parallel-period）
    $bsFile = Join-Path $a 'state/boost.json'
    $bs0 = @((Run 'a' 'boost.ps1' @('-Sessions', '3')), (Run 'a' 'boost.ps1' @('-Days', '1', '-Sessions', '9')), (Run 'a' 'boost.ps1' @('-Until', '2000-01-01')), (Run 'a' 'boost.ps1' @('-Days', '1', '-Off')))
    Check '並列数: 期限なし・範囲の外・過去の期限・重なった指定は受け付けない' (@($bs0 | Where-Object { $_.Code -ne 1 }).Count -eq 0 -and -not (Test-Path $bsFile)) (($bs0 | ForEach-Object { $_.Text }) -join "`n")
    foreach ($n in 'w1', 'w2') { [IO.File]::WriteAllText((Join-Path $projFake "p1/$n.jsonl"), "$recUser`n$recTool`n", $utf8) }
    $bk0 = Run 'a' 'kick.ps1' @('-DryRun', '-SkipSystemChecks', '-Force')
    $bs1 = Run 'a' 'boost.ps1' @('-Days', '2', '-Sessions', '3', '-Reason', '試験の増量')
    $bsJ = if (Test-Path $bsFile) { Get-Content $bsFile -Raw | ConvertFrom-Json } else { $null }
    Check '並列数: boost.ps1 が state/boost.json だけを書いてコミットする' ($bs1.Code -eq 0 -and $bsJ -and $bsJ.sessions -eq 3 -and $bsJ.reason -eq '試験の増量' -and (Gx $a @('log', '-1', '--format=%s', '--', 'state/boost.json')) -match 'boost: .* まで') $bs1.Text
    $bk1 = Run 'a' 'kick.ps1' @('-DryRun', '-SkipSystemChecks', '-Force')
    Check '並列数: ふだんは 1 本でも動いていれば見送り、期間中は空きがあれば起こす' ($bk0.Text -match 'SKIP ほかのセッションが動いている' -and $bk1.Text -match 'KICK work' -and $bk1.Text -match '並列 3 / 3 本目') "$($bk0.Text)`n$($bk1.Text)"
    [IO.File]::WriteAllText((Join-Path $projFake 'p1/w3.jsonl'), "$recUser`n$recTool`n", $utf8)
    $bk2 = Run 'a' 'kick.ps1' @('-DryRun', '-SkipSystemChecks', '-Force')
    Check '並列数: 設定の数に達していれば見送る' ($bk2.Text -match 'SKIP 同時に動かすセッションの数に達している（3 / 3') $bk2.Text
    Remove-Item (Join-Path $projFake 'p1/w3.jsonl') -Force
    $bst = (Run 'a' 'status.ps1' @('-Json', '-NoPull')).Text | ConvertFrom-Json
    $bstT = (Run 'a' 'status.ps1' @('-NoPull')).Text
    Check '並列数: 一覧に出る（JSON の boost・parallel と、文の 1 行）' ($bst.boost.active -eq $true -and $bst.boost.sessions -eq 3 -and $bst.parallel.limit -eq 3 -and $bst.parallel.canStart -eq $true -and $bstT -match '並列数を上げている（同じ PC で 3 セッションまで') $bstT
    # 緊急・単独を、この PC の別のセッションが着手中なら増やさない
    $soloKeep = [IO.File]::ReadAllText($soloFile, $utf8); $hotKeep = [IO.File]::ReadAllText($hotFile, $utf8)
    [IO.File]::WriteAllText($soloFile, ($soloOrig -replace '(?m)^status:.*$', 'status: doing' -replace '(?m)^claimed_by:.*$', 'claimed_by: pc-a-claude'), $utf8)
    [IO.File]::WriteAllText($hotFile, ($hotOrig -replace '(?m)^status:.*$', 'status: dropped'), $utf8)
    $bMark = Join-Path $root "home-a/state/active/demo--$soloId.json"
    New-Item -ItemType Directory -Force (Split-Path -Parent $bMark) | Out-Null
    [IO.File]::WriteAllText($bMark, (@{ task = $soloId; project = 'demo'; file = "projects/demo/tasks/$soloId.md"; agentId = 'pc-a-claude'; cwd = $a; claimedAt = (Get-Date).ToString('yyyy-MM-ddTHH:mm:sszzz'); sessionId = 'w1'; pid = $PID; processStart = (Get-Process -Id $PID).StartTime.ToString('o') } | ConvertTo-Json), $utf8)
    $bk3 = Run 'a' 'kick.ps1' @('-DryRun', '-SkipSystemChecks', '-Force')
    Check '並列数: この PC の別のセッションが単独のタスクを着手中なら増やさない' ($bk3.Text -match 'SKIP この PC の別のセッションが緊急・単独のタスクを着手中') $bk3.Text
    Remove-Item $bMark -Force; [IO.File]::WriteAllText($soloFile, $soloKeep, $utf8); [IO.File]::WriteAllText($hotFile, $hotKeep, $utf8)
    # 見回り: 期間中は、即時実行の印が無くても kick.ps1 を呼ぶ（10 分に 1 回）
    $bpFile = Join-Path $root 'home-a/state/boost-poll.json'
    $bp1 = Run 'a' 'kick-poll.ps1' @('-DryRun', '-SkipSystemChecks')
    [IO.File]::WriteAllText($bpFile, (@{ at = (Get-Date).ToString('yyyy-MM-ddTHH:mm:sszzz') } | ConvertTo-Json), $utf8)
    $bp2 = Run 'a' 'kick-poll.ps1' @('-DryRun', '-SkipSystemChecks')
    Remove-Item $bpFile -Force
    Check '並列数: 見回りが空きを見て kick.ps1 を呼ぶ（10 分に 1 回）' ($bp1.Text -match 'INFO 上限の窓|SKIP 前に起こしてから|KICK work' -and $bp2.Text -match 'SKIP (即時実行の印が無い|指令リポジトリの先頭は前と同じ)') "$($bp1.Text)`n---`n$($bp2.Text)"
    # 一時停止が優先・期限切れや読めない値はふだんの数
    $bpz = Run 'a' 'pause.ps1' @('-Days', '1')
    $bk4 = Run 'a' 'kick.ps1' @('-DryRun', '-SkipSystemChecks')
    $bpo = Run 'a' 'pause.ps1' @('-Off')
    Check '並列数: 一時停止が優先' ($bpz.Code -eq 0 -and $bk4.Text -match 'SKIP エージェントの一時停止中' -and $bpo.Code -eq 0) $bk4.Text
    $limits = @()
    foreach ($x in @('{ "until": "", "sessions": 3 }', '{ "until": "いつか", "sessions": 3 }', '{ broken', (@{ until = (Get-Date).AddMinutes(-5).ToString('yyyy-MM-ddTHH:mm:sszzz'); sessions = 3 } | ConvertTo-Json), (@{ until = (Get-Date).AddDays(1).ToString('yyyy-MM-ddTHH:mm:sszzz'); sessions = 'x' } | ConvertTo-Json), (@{ until = (Get-Date).AddDays(1).ToString('yyyy-MM-ddTHH:mm:sszzz'); sessions = 99 } | ConvertTo-Json))) {
        [IO.File]::WriteAllText($bsFile, $x, $utf8); $limits += Get-SessionLimit $cfgP
    }
    Check '並列数: 期限が無い・読めない・期限切れ・数が読めないなら 1、多すぎる数は 4 まで' (($limits -join ',') -eq '1,1,1,1,1,4') ($limits -join ',')
    Gx $a @('checkout', '--', 'state/boost.json') | Out-Null
    $bs2 = Run 'a' 'boost.ps1' @('-Off')
    Check '並列数: -Off で state/boost.json を消し、ふだんの数に戻る' ($bs2.Code -eq 0 -and -not (Test-Path $bsFile) -and (Get-SessionLimit $cfgP) -eq 1) $bs2.Text
    foreach ($n in 'w1', 'w2') { Remove-Item (Join-Path $projFake "p1/$n.jsonl") -Force }

    # 即時実行の印（ダッシュボードの「いま実行」「このタスクを実行」。state/kick/<ID>.json）
    $kn0 = Run 'a' 'kick.ps1' @('-DryRun', '-SkipSystemChecks', '-Trigger', 'now')
    Check '即時実行: 印が無ければ何もしない' ($kn0.Text -match 'SKIP 即時実行の印が無い') $kn0.Text
    $reqRel = 'state/kick/pc-a-claude.json'; $reqPath = Join-Path $a $reqRel
    New-Item -ItemType Directory -Force (Split-Path -Parent $reqPath) | Out-Null
    $writeReq = { param([string]$T, [double]$AgoHours = 0) [IO.File]::WriteAllText($reqPath, (@{ requestedAt = (Get-Date).AddHours(-$AgoHours).ToString('yyyy-MM-ddTHH:mm:sszzz'); by = 'dashboard:test'; task = $T } | ConvertTo-Json), $utf8) }
    & $writeReq ''
    $kn1 = Run 'a' 'kick.ps1' @('-DryRun', '-SkipSystemChecks', '-Trigger', 'now')
    Check '即時実行: 前に起こしてから間が無くても起こす判断' ($kn1.Text -match 'KICK work') $kn1.Text
    $mineId = @((Run 'a' 'status.ps1' @('-Json', '-NoPull')).Text | ConvertFrom-Json | ForEach-Object { $_.tasks } | Where-Object { $_.claimedBy -eq 'pc-a-claude' } | ForEach-Object { $_.id })[0]
    & $writeReq $mineId
    $kn2 = Run 'a' 'kick.ps1' @('-DryRun', '-SkipSystemChecks', '-Trigger', 'now')
    Check '即時実行: 指定のタスクを渡す' ($kn2.Text -match 'KICK work' -and $kn2.Text -match "指定=$([regex]::Escape([string]$mineId))") $kn2.Text
    # ほかのエージェントが担当するタスクを指定されたら、見送らずにそのエージェントに回す（エスカレーション）
    $nE = Run 'a' 'new-task.ps1' @('-Project', 'demo', '-Title', '試験: エスカレーション', '-Slug', 'escalate', '-Stage', 'implement')
    $idE = (($nE.Text -split "`n")[0] -replace '^OK ', '').Trim()
    $relE = "projects/demo/tasks/$idE.md"
    # 担当はほかのエージェント（pc-b-claude）。b の clone は 7 の競合の試験のあとなので、a の手元で担当を書いてコミットする
    $pE = Join-Path $a $relE
    [IO.File]::WriteAllText($pE, ([IO.File]::ReadAllText($pE, $utf8) -replace '(?m)^status: .*$', 'status: doing' -replace '(?m)^claimed_by:.*$', 'claimed_by: pc-b-claude'), $utf8)
    Gx $a @('add', '--', $relE) | Out-Null
    $gcE = Gx $a @('commit', '-q', '-m', 'claim by b', '--', $relE)
    $okE = ([IO.File]::ReadAllText($pE, $utf8) -match '(?m)^claimed_by: pc-b-claude$') -and $gcE.Code -eq 0
    $otherT = if ($okE) { [pscustomobject]@{ id = $idE; claimedBy = 'pc-b-claude' } } else { $null }
    if ($otherT) {
        & $writeReq $otherT.id
        $knE = Run 'a' 'kick.ps1' @('-DryRun', '-SkipSystemChecks', '-Trigger', 'now')
        Check '即時実行: ほかのエージェントが担当するタスクは、そのエージェントに回す（DryRun）' ($knE.Text -match "ESCALATE $([regex]::Escape([string]$otherT.claimedBy))（DryRun") $knE.Text
        $toRelE = "state/kick/$($otherT.claimedBy).json"
        Gx $a @('add', '--', $reqRel) | Out-Null; Gx $a @('commit', '-q', '-m', 'kick request', '--', $reqRel) | Out-Null
        $knE2 = Run 'a' 'kick.ps1' @('-SkipSystemChecks', '-Trigger', 'now')
        $toJ = if (Test-Path (Join-Path $a $toRelE)) { [IO.File]::ReadAllText((Join-Path $a $toRelE), $utf8) | ConvertFrom-Json } else { $null }
        Check '即時実行: 回し先の印を書き、自分の印を消して 1 コミット（無効の PC でも回す）' ($knE2.Text -match "ESCALATE $([regex]::Escape([string]$otherT.claimedBy)):" -and -not (Test-Path $reqPath) -and $toJ -and $toJ.task -eq $otherT.id -and $toJ.escalatedFrom -eq 'pc-a-claude' -and $toJ.by -eq 'dashboard:test' -and (Gx $a @('log', '-1', '--format=%s')).Text -match 'エスカレーション' -and -not (Gx $a @('ls-files', '--', $reqRel)).Text.Trim()) "$($knE2.Text) / $((Gx $a @('log', '-1', '--stat')).Text)"
        # 回された依頼（escalatedFrom あり）は、回し直さない
        [IO.File]::WriteAllText($reqPath, (@{ requestedAt = (Get-Date).ToString('yyyy-MM-ddTHH:mm:sszzz'); by = 'dashboard:test'; task = $otherT.id; escalatedFrom = 'x-y' } | ConvertTo-Json), $utf8)
        $knE3 = Run 'a' 'kick.ps1' @('-DryRun', '-SkipSystemChecks', '-Trigger', 'now')
        Check '即時実行: 回された依頼は回し直さず、見送る' ($knE3.Text -cnotmatch '(?m)^ESCALATE' -and $knE3.Text -match 'SKIP 即時実行の指定のタスク') $knE3.Text
        Gx $a @('rm', '-q', '--', $toRelE) | Out-Null; Gx $a @('commit', '-q', '-m', 'cleanup', '--', $toRelE) | Out-Null
        Gx $a @('rm', '-q', '--', $relE) | Out-Null; Gx $a @('commit', '-q', '-m', 'cleanup escalate task', '--', $relE) | Out-Null
    }
    else { Check '即時実行のエスカレーション: 試験の前提（ほかのエージェントが担当するタスク）がある' $false "担当を書けなかった: $($nE.Text) / commit $($gcE.Text)" }
    & $writeReq '20991231-none'
    $kn3 = Run 'a' 'kick.ps1' @('-DryRun', '-SkipSystemChecks', '-Trigger', 'now')
    Check '即時実行: 着手・再開できないタスクの指定は見送る' ($kn3.Text -match 'SKIP 即時実行の指定のタスク 20991231-none は') $kn3.Text
    & $writeReq 'x; rm -rf'
    $kn4 = Run 'a' 'kick.ps1' @('-DryRun', '-SkipSystemChecks', '-Trigger', 'now')
    Check '即時実行: タスク ID の形が違えば見送る' ($kn4.Text -match 'SKIP 即時実行の印のタスク ID の形が違う') $kn4.Text
    & $writeReq '' 30
    $kn5 = Run 'a' 'kick.ps1' @('-DryRun', '-SkipSystemChecks', '-Trigger', 'now')
    Check '即時実行: 古い印（24 時間超）は見送る' ($kn5.Text -match 'SKIP 即時実行の印が古い') $kn5.Text
    & $writeReq ''
    $kp1 = Run 'a' 'kick-poll.ps1' @('-DryRun', '-SkipSystemChecks')
    Check 'kick-poll: 印があれば kick.ps1 -Trigger now を呼ぶ' ($kp1.Text -match 'KICK work') $kp1.Text
    Gx $a @('add', '--', $reqRel) | Out-Null; Gx $a @('commit', '-q', '-m', 'kick request', '--', $reqRel) | Out-Null
    $kn6 = Run 'a' 'kick.ps1' @('-SkipSystemChecks', '-Trigger', 'now')
    $tracked = (Gx $a @('ls-files', '--', $reqRel)).Text.Trim()
    Check '即時実行: 起こせない理由が続く見送り（無効）では印を消してコミットする' ($kn6.Text -match 'SKIP kick.enabled が false' -and -not (Test-Path $reqPath) -and -not $tracked -and (Gx $a @('log', '-1', '--format=%s')).Text -match 'kick-request') $kn6.Text
    Remove-Item (Join-Path $root 'home-a/state/kick.json') -Force
    Check '見送りの理由がログに残る' ((Get-Content (Join-Path $root 'home-a/logs/auto-loop.log') -Raw) -match '\[kick\] 見送り')

    Write-Output '10a. セッションの記録の上限（復帰タスクが無くても、解除時刻が先なら起こさない）'
    $tsOf = { param([double]$Min) (Get-Date).AddMinutes($Min).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ') }
    $unixOf = { param([double]$Min) [DateTimeOffset]::new((Get-Date).AddMinutes($Min)).ToUnixTimeSeconds() }
    $recLim = { param([double]$ResetMin, [string]$Kind, [double]$AtMin) '{"parentUuid":"f","type":"assistant","timestamp":"' + (& $tsOf $AtMin) + '","error":"rate_limit","apiErrorParams":{"rate_limit_info":{"status":"rejected","resetsAt":' + (& $unixOf $ResetMin) + ',"rateLimitType":"' + $Kind + '"}},"message":{"role":"assistant","content":[{"type":"text","text":"limit"}]}}' }
    $recOk = { param([double]$AtMin) '{"parentUuid":"g","type":"assistant","timestamp":"' + (& $tsOf $AtMin) + '","message":{"role":"assistant","content":[{"type":"text","text":"ok"}]}}' }
    $lFile = Join-Path $projFake 'p1/l.jsonl'; $oFile = Join-Path $projFake 'p2/o.jsonl'
    New-Item -ItemType Directory -Force (Join-Path $projFake 'p2') | Out-Null
    # 上限の前の応答は、解除の印にならない
    [IO.File]::WriteAllText($lFile, "$recUser`n$(& $recOk -30)`n$recUser`n$(& $recLim 120 'five_hour' -10)`n", $utf8)
    $kl1 = Run 'a' 'kick.ps1' @('-DryRun', '-SkipSystemChecks')
    Check '復帰タスクが無くても、記録の上限の解除時刻が先なら見送る（次の復帰に出す）' (($kl1.Text -match 'SKIP 上限の解除待ち（セッションの記録: five_hour') -and $kl1.Text -match 'INFO 次の復帰: 記録の上限の解除 ') $kl1.Text
    $kl1f = Run 'a' 'kick.ps1' @('-DryRun', '-SkipSystemChecks', '-Force')
    Check '-Force では記録の上限を見ない' ($kl1f.Text -match 'KICK work') $kl1f.Text
    [IO.File]::AppendAllText($lFile, "$recUser`n", $utf8)
    $kl2 = Run 'a' 'kick.ps1' @('-DryRun', '-SkipSystemChecks')
    Check '上限のあとに利用者が入力しただけなら、まだ見送る' ($kl2.Text -match 'SKIP 上限の解除待ち') $kl2.Text
    [IO.File]::WriteAllText($lFile, "$recUser`n$(& $recLim 120 'five_hour' -10)`n", $utf8)   # 末尾の入力を外す（手を動かしているセッションに数えないため）
    [IO.File]::WriteAllText($oFile, "$recUser`n$(& $recOk -1)`n", $utf8)
    $kl3 = Run 'a' 'kick.ps1' @('-DryRun', '-SkipSystemChecks')
    Check '上限のあとに別のセッションで普通の応答があれば、解除済みとみなす' ($kl3.Text -match 'KICK work') $kl3.Text
    Remove-Item $oFile -Force
    [IO.File]::WriteAllText($lFile, "$recUser`n$(& $recLim -5 'five_hour' -300)`n", $utf8)
    $kl4 = Run 'a' 'kick.ps1' @('-DryRun', '-SkipSystemChecks')
    Check '解除時刻が過ぎた上限では見送らない' ($kl4.Text -match 'KICK work') $kl4.Text
    [IO.File]::WriteAllText($lFile, "$recUser`n$(& $recLim 60 'five_hour' -20)`n", $utf8)
    # 週の解除時刻は 1 つの時刻から、記録（resetsAt）と期待値の両方を作る（別々に今の時刻を読むと、分の境目をまたいだときに 1 分ずれる）
    $weekAt = (Get-Date).AddMinutes(3 * 1440)
    $recWeek = (& $recLim (3 * 1440) 'seven_day' -10) -replace '"resetsAt":\d+', ('"resetsAt":' + [DateTimeOffset]::new($weekAt).ToUnixTimeSeconds())
    [IO.File]::WriteAllText($oFile, "$recUser`n$recWeek`n", $utf8)
    $kl5 = Run 'a' 'kick.ps1' @('-DryRun', '-SkipSystemChecks')
    $expWeek = $weekAt.ToString('MM/dd HH:mm')
    Check '5 時間と週の上限が両方なら、遅いほう（週）の解除時刻で見送る' ($kl5.Text -match 'SKIP 上限の解除待ち（セッションの記録: seven_day、解除 ' + [regex]::Escape($expWeek)) $kl5.Text
    Import-Module (Join-Path $scripts 'lib/AutoLoop.psm1') -Force
    # 記録の timestamp（UTC）は、この PC のタイムゾーンに直して返す（UTC の環境では、直し忘れを見つけられない）
    $atRec = Get-LimitRecordInfo ('{"type":"assistant","timestamp":"2026-01-15T12:00:00.000Z","apiError":"usage_limit_reached"}' | ConvertFrom-Json)
    $atExp = [DateTimeOffset]::new(2026, 1, 15, 12, 0, 0, [TimeSpan]::Zero).LocalDateTime
    Check '上限の記録の時刻は、この PC の時刻になる' ($atRec.At -eq $atExp) "$($atRec.At) / $atExp"
    (Get-Item $lFile).LastWriteTime = (Get-Date).AddHours(-200); (Get-Item $oFile).LastWriteTime = (Get-Date).AddHours(-200)
    Check '調べる範囲（LookbackHours）より前に書かれた記録は読まない' ($null -eq (Find-PendingLimit -ProjectsDir $projFake -LookbackHours 170))
    Check '範囲を広げれば読む' ((Find-PendingLimit -ProjectsDir $projFake -LookbackHours 300).Kind -eq 'seven_day')
    Remove-Item $lFile, $oFile -Force

    Write-Output '10b. 起動のきっかけ（週の解除時刻・一定間隔。タスクスケジューラには登録しない）'
    Import-Module (Join-Path $scripts 'lib/AutoLoop.psm1') -Force
    $kw0 = Run 'a' 'kick.ps1' @('-DryRun', '-SkipSystemChecks')
    Check '週の上限の記録が無ければ、解除時刻は分からない' ($kw0.Text -match 'INFO 週の解除時刻: 分からない') $kw0.Text
    $resetUnix = [DateTimeOffset]::new((Get-Date).Date.AddDays(-2).AddHours(8)).ToUnixTimeSeconds()   # 2 日前の 08:00
    $recWeek = '{"parentUuid":"e","type":"assistant","error":"rate_limit","apiErrorParams":{"rate_limit_info":{"status":"rejected","resetsAt":' + $resetUnix + ',"rateLimitType":"seven_day"}},"message":{"role":"assistant","content":[{"type":"text","text":"limit"}]}}'
    $wFile = Join-Path $projFake 'p1/w.jsonl'
    [IO.File]::WriteAllText($wFile, "$recUser`n$recWeek`n", $utf8)
    $expReset = [DateTimeOffset]::FromUnixTimeSeconds($resetUnix).LocalDateTime
    $found = Find-WeeklyResetFromTranscripts -ProjectsDir $projFake -Since (Get-Date).AddDays(-1)
    Check '記録から週の上限の解除時刻を読む' ($found -eq $expReset) "$found / $expReset"
    $slot = Get-NextWeeklySlot -ResetAt $expReset -Now (Get-Date)
    Check '次の起動は解除時刻 + 6 分の 7 日刻みで、これから 7 日の内' ($slot -gt (Get-Date) -and $slot -le (Get-Date).AddDays(7) -and $slot.DayOfWeek -eq $expReset.DayOfWeek -and $slot.ToString('HH:mm') -eq $expReset.AddMinutes(6).ToString('HH:mm')) "$slot"
    $kw1 = Run 'a' 'kick.ps1' @('-DryRun', '-SkipSystemChecks')
    Check 'DryRun で週の解除時刻と次の起動を表示する（状態は書かない）' ($kw1.Text -match 'INFO 週の解除時刻: .*セッションの記録' -and -not (Test-Path (Join-Path $root 'home-a/state/kick-weekly.json'))) $kw1.Text
    $man = ConvertFrom-WeeklyText 'Thu 08:00'
    Check '手で書いた曜日・時刻を読む（Thu 08:00・木 8:00）' ($man.DayOfWeek -eq 'Thursday' -and $man.ToString('HH:mm') -eq '08:00' -and $man -le (Get-Date) -and (ConvertFrom-WeeklyText '木 8:00') -eq $man -and -not (ConvertFrom-WeeklyText 'あとで'))
    $xm = [xml](New-KickTaskXml -Kind main -KickScript 'C:\x y\kick.ps1' -Shell 'C:\pwsh.exe' -User 'PC\me' -IntervalMinutes 15)
    $xw = [xml](New-KickTaskXml -Kind weekly -KickScript 'C:\x y\kick.ps1' -Shell 'C:\pwsh.exe' -User 'PC\me' -WeeklyAt $slot)
    Check 'タスクの XML: 間隔の繰り返し（PT15M）と、週次は PC を起こして -Trigger weekly' ($xm.Task.Triggers.TimeTrigger.Repetition.Interval -eq 'PT15M' -and $xm.Task.Settings.WakeToRun -eq 'false' -and $xw.Task.Settings.WakeToRun -eq 'true' -and $xw.Task.Triggers.CalendarTrigger.ScheduleByWeek.WeeksInterval -eq '1' -and $xw.Task.Actions.Exec.Arguments -match '-Trigger weekly$')
    $gn = [datetime]'2026-12-11T09:00:00'
    $g1 = Get-KickTriggerGuess -Now $gn -WokeAt $gn.AddMinutes(-4) -LogonAt $gn.AddHours(-3) -IntervalMinutes 30
    $g2 = Get-KickTriggerGuess -Now $gn -WokeAt $gn.AddHours(-5) -LogonAt $gn.AddMinutes(-3) -IntervalMinutes 30
    $g3 = Get-KickTriggerGuess -Now $gn -WokeAt $gn.AddHours(-5) -LogonAt $gn.AddHours(-3) -IntervalMinutes 30
    $g4 = Get-KickTriggerGuess -Now $gn -IntervalMinutes 0
    Check 'きっかけの推定: 10 分の内の復帰 = wake、ログオン = logon、どちらも古ければ interval、間隔も無ければ unknown' ($g1.Trigger -eq 'wake' -and $g2.Trigger -eq 'logon' -and $g3.Trigger -eq 'interval' -and $g4.Trigger -eq 'unknown' -and $g1.Note -match '^推定。直近の復帰 12/11 08:56') "$($g1.Trigger) $($g2.Trigger) $($g3.Trigger) $($g4.Trigger) / $($g1.Note)"
    Check 'DryRun（-Trigger なし）で推定したきっかけを表示し、ログにも書く' ($kw1.Text -match 'INFO 起動のきっかけ: (interval|unknown)（推定。' -and (Get-Content (Join-Path $root 'home-a/logs/auto-loop.log') -Raw) -match '\[kick\] 起動のきっかけ: (interval|unknown)（推定。') $kw1.Text
    # 確認の復帰（kick.checkWakeTimes。タスク AutoLoopKickCheck。20261211-troubleshooting-waking）
    $cn = [datetime]'2026-12-12T10:00:00'
    $times = '03:00,09:00,15:00,21:00'
    Check '確認の復帰: 次の時刻（同じ日の次・日をまたぐ・並びが乱れていても・読めない時刻は飛ばす）' ((Get-CheckWakeSlot $times -Now $cn) -eq [datetime]'2026-12-12T15:00:00' -and (Get-CheckWakeSlot $times -Now ([datetime]'2026-12-12T21:00:00')) -eq [datetime]'2026-12-13T03:00:00' -and (Get-CheckWakeSlot '21:00, 3:00 x 25:00' -Now $cn) -eq [datetime]'2026-12-12T21:00:00' -and $null -eq (Get-CheckWakeSlot '' -Now $cn))
    Check '確認の復帰: 上限の解除（BlockedUntil）までの時刻は飛ばす' ((Get-CheckWakeSlot $times -Now $cn -BlockedUntil ([datetime]'2026-12-15T08:10:00')) -eq [datetime]'2026-12-15T09:00:00' -and (Get-CheckWakeSlot $times -Now $cn -BlockedUntil ([datetime]'2026-12-12T08:00:00')) -eq [datetime]'2026-12-12T15:00:00')
    # 利用率の控えの時刻は +09:00 なので、「いま」も同じ瞬間をこの PC の時刻にする（+09:00 より東では、時差の分だけ前後が変わる）
    $un = [datetimeoffset]::Parse('2026-12-12T10:00:00+09:00').LocalDateTime
    $uFull = @{ capturedAt = '2026-12-12T09:00:00+09:00'; fiveHour = @{ usedPercentage = 40; resetsAt = '2026-12-12T12:00:00+09:00' }; sevenDay = @{ usedPercentage = 100; resetsAt = '2026-12-15T08:00:00+09:00' } }
    $uOk = @{ capturedAt = '2026-12-12T09:00:00+09:00'; sevenDay = @{ usedPercentage = 99.5; resetsAt = '2026-12-15T08:00:00+09:00' } }
    $uPast = @{ capturedAt = '2026-12-12T09:00:00+09:00'; fiveHour = @{ usedPercentage = 100; resetsAt = '2026-12-12T09:30:00+09:00' } }
    Check '確認の復帰: 使い切った窓（100%）の解除がまだ先なら、その時刻まで飛ばす（使い切っていない・解除済みなら飛ばさない）' ((Get-UsageBlockedUntil $uFull -Now $un) -eq ([datetimeoffset]::Parse('2026-12-15T08:00:00+09:00')).LocalDateTime -and $null -eq (Get-UsageBlockedUntil $uOk -Now $un) -and $null -eq (Get-UsageBlockedUntil $uPast -Now $un) -and $null -eq (Get-UsageBlockedUntil $null))
    $xc = [xml](New-KickTaskXml -Kind check -KickScript 'C:\x y\kick.ps1' -Shell 'C:\pwsh.exe' -User 'PC\me' -At ([datetime]'2026-12-12T15:00:00'))
    Check 'タスクの XML: 確認の復帰は 1 回だけのトリガーで PC を起こし、-Trigger check' ($xc.Task.Settings.WakeToRun -eq 'true' -and $xc.Task.Triggers.TimeTrigger.StartBoundary -eq '2026-12-12T15:00:00' -and -not $xc.Task.Triggers.TimeTrigger.Repetition -and $xc.Task.Actions.Exec.Arguments -match '-Trigger check$')
    $cwD = Sync-CheckWakeTask -Kick ([pscustomobject]@{ enabled = $true; checkWakeTimes = $times }) -KickScript 'C:\k.ps1' -NoWrite -Now $cn
    Check '確認の復帰: -NoWrite では登録しない（dry）' ($cwD.Result -eq 'dry' -and $cwD.At -eq [datetime]'2026-12-12T15:00:00') "$($cwD.Result) $($cwD.At)"
    $kc1 = Run 'a' 'kick.ps1' @('-DryRun', '-SkipSystemChecks', '-Trigger', 'check')
    Check 'kick.ps1 -Trigger check: 確認の復帰の次の時刻を表示し、間隔を見ない' ($kc1.Text -match 'INFO 確認の復帰: 次 ' -and $kc1.Text -notmatch '前に起こしてから') $kc1.Text
    $xm0 = [xml](New-KickTaskXml -Kind main -KickScript 'C:\k.ps1' -Shell 'C:\pwsh.exe' -User 'PC\me' -IntervalMinutes 0)
    Check '間隔 0 なら繰り返しのトリガーを付けない' (-not $xm0.Task.Triggers.TimeTrigger)
    [IO.File]::WriteAllText((Join-Path $root 'home-a/state/kick.json'), (@{ lastLaunchedAt = (Get-Date).AddHours(-1).ToString('yyyy-MM-ddTHH:mm:sszzz'); lastKind = 'work'; lastIdleAt = '' } | ConvertTo-Json), $utf8)
    $kw2 = Run 'a' 'kick.ps1' @('-DryRun', '-SkipSystemChecks', '-Trigger', 'weekly')
    Check '週の解除時刻の起動では、前に起こしてからの間隔を見ない' ($kw2.Text -match 'KICK work') $kw2.Text
    Remove-Item (Join-Path $root 'home-a/state/kick.json') -Force
    Remove-Item $wFile -Force

    Write-Output '10b2. 利用率（ステータスラインの JSON → state/usage.json → PC の状況）'
    $env:AUTO_LOOP_HOME = Join-Path $root 'home-a'
    $usageFile = Join-Path $root 'home-a/state/usage.json'
    $reset5 = [DateTimeOffset]::new((Get-Date).AddHours(2)).ToUnixTimeSeconds(); $reset7 = [DateTimeOffset]::new((Get-Date).AddDays(3)).ToUnixTimeSeconds()
    $slJson = '{"model":{"display_name":"Opus"},"rate_limits":{"five_hour":{"used_percentage":23.46,"resets_at":' + $reset5 + '},"seven_day":{"used_percentage":41,"resets_at":' + $reset7 + '}}}'
    $cfgU = Get-Content $cfgPath -Raw | ConvertFrom-Json
    $innerCmd = if ($IsWindows) { 'findstr /c:display_name' } else { 'grep display_name' }
    $cfgU | Add-Member -NotePropertyName usage -NotePropertyValue ([pscustomobject]@{ statusLineCommand = $innerCmd }) -Force
    [IO.File]::WriteAllText($cfgPath, ($cfgU | ConvertTo-Json -Depth 5), $utf8)
    $ErrorActionPreference = 'Continue'
    $slOut = (@($slJson | & pwsh -NoProfile -File (Join-Path $scripts 'statusline-usage.ps1') 2>&1) -join "`n")
    $ErrorActionPreference = 'Stop'
    $uj = if (Test-Path $usageFile) { Get-Content $usageFile -Raw | ConvertFrom-Json } else { $null }
    Check 'ステータスラインの JSON の利用率を書き出す（% は小数 1 桁、解除時刻は ISO）' ($uj -and $uj.fiveHour.usedPercentage -eq 23.5 -and $uj.sevenDay.usedPercentage -eq 41 -and [DateTimeOffset]::Parse($uj.fiveHour.resetsAt).ToUnixTimeSeconds() -eq $reset5 -and $uj.capturedAt) "$(if (Test-Path $usageFile) { Get-Content $usageFile -Raw })"
    Check '表示は元のコマンドに同じ JSON を渡して任せる' ($slOut -match 'display_name') $slOut
    $ErrorActionPreference = 'Continue'
    '{"model":{"display_name":"Opus"}}' | & pwsh -NoProfile -File (Join-Path $scripts 'statusline-usage.ps1') 2>&1 | Out-Null
    $ErrorActionPreference = 'Stop'
    Check 'rate_limits が無い JSON では前の値を残す' ((Get-Content $usageFile -Raw | ConvertFrom-Json).fiveHour.usedPercentage -eq 23.5)
    # 5 時間の窓が切れたあと、次の窓が始まるまでは five_hour が出ない。その窓だけ前の値を残す（ダッシュボードが「解除済み」と出す）
    $ErrorActionPreference = 'Continue'
    ('{"rate_limits":{"seven_day":{"used_percentage":41,"resets_at":' + ($reset7 + 60) + '}}}') | & pwsh -NoProfile -File (Join-Path $scripts 'statusline-usage.ps1') 2>&1 | Out-Null
    $ErrorActionPreference = 'Stop'
    $ujRaw = Get-Content $usageFile -Raw; $uj2 = $ujRaw | ConvertFrom-Json
    Check 'five_hour だけが無い JSON では、5 時間の窓は前の値を残し、週は新しい値にする' ($uj2.fiveHour.usedPercentage -eq 23.5 -and [DateTimeOffset]::Parse($uj2.fiveHour.resetsAt).ToUnixTimeSeconds() -eq $reset5 -and [DateTimeOffset]::Parse($uj2.sevenDay.resetsAt).ToUnixTimeSeconds() -eq ($reset7 + 60) -and $ujRaw -match '"fiveHour":\s*\{[^}]*"resetsAt":\s*"\d{4}-\d{2}-\d{2}T') $ujRaw
    $ku = Run 'a' 'kick.ps1' @('-DryRun', '-SkipSystemChecks')
    Check '自動起動の判断に利用率と次の復帰を出す' ($ku.Text -match 'INFO 利用率: 5 時間 23\.5%（解除 ' -and $ku.Text -match '週 41%' -and $ku.Text -match 'INFO 次の復帰: なし') $ku.Text
    # install.ps1 -CaptureUsage / -NoCaptureUsage（settings.json は一時フォルダのもの）
    $fakeSettings = Join-Path $root 'claude-settings.json'
    [IO.File]::WriteAllText($fakeSettings, '{"model":"opus","statusLine":{"type":"command","command":"npx -y ccstatusline@latest","padding":0,"refreshInterval":10}}', $utf8)
    $env:AUTO_LOOP_CLAUDE_SETTINGS = $fakeSettings
    $iu1 = Run 'a' 'install.ps1' @('-NoCopy', '-CaptureUsage')
    $s1 = Get-Content $fakeSettings -Raw | ConvertFrom-Json; $c1 = Get-Content $cfgPath -Raw | ConvertFrom-Json
    Check 'install -CaptureUsage: ステータスラインに書き出しを挟み、元のコマンドを控える（ほかの設定は残す）' ($s1.statusLine.command -match 'statusline-usage\.ps1' -and $s1.statusLine.refreshInterval -eq 10 -and $s1.statusLine.padding -eq 0 -and $s1.model -eq 'opus' -and $c1.usage.statusLineCommand -eq 'npx -y ccstatusline@latest' -and @(Get-ChildItem (Join-Path $root 'home-a/state') -Filter 'claude-settings.*.json').Count -eq 1) $iu1.Text
    $iu2 = Run 'a' 'install.ps1' @('-NoCopy', '-CaptureUsage')
    Check 'install -CaptureUsage: 2 回目は何もしない（控えを上書きしない）' ($iu2.Text -match '挟んである。何もしない' -and (Get-Content $cfgPath -Raw | ConvertFrom-Json).usage.statusLineCommand -eq 'npx -y ccstatusline@latest') $iu2.Text
    $iu3 = Run 'a' 'install.ps1' @('-NoCopy', '-NoCaptureUsage')
    $s3 = Get-Content $fakeSettings -Raw | ConvertFrom-Json
    Check 'install -NoCaptureUsage: 元のコマンドに戻す' ($s3.statusLine.command -eq 'npx -y ccstatusline@latest' -and $s3.statusLine.refreshInterval -eq 10 -and -not (Get-Content $cfgPath -Raw | ConvertFrom-Json).usage.statusLineCommand) $iu3.Text
    $env:AUTO_LOOP_CLAUDE_SETTINGS = $null
    $cfgU = Get-Content $cfgPath -Raw | ConvertFrom-Json; $cfgU.PSObject.Properties.Remove('usage')
    [IO.File]::WriteAllText($cfgPath, ($cfgU | ConvertTo-Json -Depth 5), $utf8)

    Write-Output '10c. PC の状況（指令リポジトリの state/pcs/<ID>.json）'
    Run 'a' 'sync.ps1' @('-Message', '前の節の起票を送る') | Out-Null    # 作業ツリーをきれいにしておく（ほかの変更があると push しないため）
    $cfgK = Get-Content $cfgPath -Raw | ConvertFrom-Json
    $cfgK | Add-Member -NotePropertyName kick -NotePropertyValue ([pscustomobject]@{ enabled = $true; statusEveryMinutes = 60 }) -Force
    [IO.File]::WriteAllText($cfgPath, ($cfgK | ConvertTo-Json -Depth 5), $utf8)
    [IO.File]::WriteAllText($sFile, "$recUser`n$recTool`n", $utf8)      # 手を動かしているセッション → 見送り（ウィンドウは開かない）
    $before = (Gx $a @('rev-list', '--count', 'HEAD')).Text.Trim()
    $ks1 = Run 'a' 'kick.ps1' @('-SkipSystemChecks')
    $pcFile = Join-Path $a 'state/pcs/pc-a-claude.json'
    $pc = if (Test-Path $pcFile) { Get-Content $pcFile -Raw | ConvertFrom-Json } else { $null }
    Check '見送りでも状況を書く（判断・理由・セッションの数）' ($ks1.Text -match 'SKIP ほかのセッション' -and $pc -and $pc.decision -eq 'skip' -and $pc.sessions.working -eq 1 -and $pc.agentId -eq 'pc-a-claude' -and $pc.kickEnabled) $ks1.Text
    $pcRaw = if (Test-Path $pcFile) { Get-Content $pcFile -Raw } else { '' }
    Check '状況に利用率を載せる（見送りでも）' ($pc -and $pc.usage.fiveHour.usedPercentage -eq 23.5 -and $pc.usage.sevenDay.resetsAt) $pcRaw
    Check '状況の利用率の時刻は ISO のまま（ダッシュボードが読める形）' ($pcRaw -match '"resetsAt": "\d{4}-\d{2}-\d{2}T' -and $pcRaw -match '"capturedAt": "\d{4}-\d{2}-\d{2}T' -and $pcRaw -notmatch '"(resetsAt|capturedAt|startsAt)": "\d{1,2}/') $pcRaw
    Check '状況にパスを書かない' ($pcRaw -and $pcRaw -notmatch [regex]::Escape($root) -and $pcRaw -notmatch '[A-Za-z]:\\\\')
    Check '状況のファイルだけをコミットして push する' ((Gx $a @('log', '-1', '--format=%s')).Text.Trim() -eq '[pc-a-claude] pc-status' -and (Gx $a @('ls-remote', 'origin', 'main')).Text -match (Gx $a @('rev-parse', 'HEAD')).Text.Trim())
    $mid = (Gx $a @('rev-list', '--count', 'HEAD')).Text.Trim()
    $ks2 = Run 'a' 'kick.ps1' @('-SkipSystemChecks')
    Check '中身が同じなら書き直さない（コミットが増えない）' ((Gx $a @('rev-list', '--count', 'HEAD')).Text.Trim() -eq $mid -and [int]$mid -eq [int]$before + 1) "$before → $mid → $((Gx $a @('rev-list', '--count', 'HEAD')).Text.Trim())"
    # ほかの変更（別のセッションの書きかけ）があれば、状況はコミットしても push しない。書きかけはコミットに入れない
    [IO.File]::WriteAllText((Join-Path $a 'half-edit.md'), "書きかけ`n", $utf8)
    [IO.File]::WriteAllText($sFile, "$recUser`n$recTool`n$recDone`n", $utf8)   # 入力待ち → 中身が変わる（見送りの理由も変わる）
    $ks3 = Run 'a' 'kick.ps1' @('-SkipSystemChecks', '-DryRun')
    Check 'DryRun では状況を書かない' ((Gx $a @('rev-list', '--count', 'HEAD')).Text.Trim() -eq $mid)
    $cfgK.kick | Add-Member -NotePropertyName minIntervalHours -NotePropertyValue 0 -Force
    [IO.File]::WriteAllText((Join-Path $root 'home-a/state/kick.json'), (@{ lastLaunchedAt = (Get-Date).AddMinutes(-5).ToString('yyyy-MM-ddTHH:mm:sszzz'); lastKind = 'work'; lastIdleAt = '' } | ConvertTo-Json), $utf8)
    $cfgK.kick.minIntervalHours = 1
    [IO.File]::WriteAllText($cfgPath, ($cfgK | ConvertTo-Json -Depth 5), $utf8)
    $ks4 = Run 'a' 'kick.ps1' @('-SkipSystemChecks')     # 間隔で見送り（ウィンドウは開かない）
    $tracked = (Gx $a @('ls-files', 'half-edit.md')).Text.Trim()
    Check '書きかけがあれば、状況はコミットだけして push しない（書きかけは入れない）' ($ks4.Text -match 'SKIP 前に起こしてから' -and -not $tracked -and (Gx $a @('log', '-1', '--format=%s')).Text.Trim() -eq '[pc-a-claude] pc-status' -and (Gx $a @('ls-remote', 'origin', 'main')).Text -notmatch (Gx $a @('rev-parse', 'HEAD')).Text.Trim()) $ks4.Text
    Remove-Item (Join-Path $a 'half-edit.md') -Force
    Gx $a @('push', '-q', 'origin', 'HEAD:main') | Out-Null
    # 見回り（kick-poll.ps1）が、利用率の変化（% か解除時刻）だけを状況に反映して push する（20261128-dashboard-pc-usage-percent）
    $isoNow = { param([double]$H) [DateTimeOffset]::Now.AddHours($H).ToString('yyyy-MM-ddTHH:mm:sszzz') }
    $pcRaw0 = Get-Content $pcFile -Raw
    $upd0 = if ($pcRaw0 -match '"updatedAt": "([^"]+)"') { $Matches[1] } else { '' }
    $newReset5 = & $isoNow 3
    $writeUsage = { param([double]$P5, [string]$At) [IO.File]::WriteAllText($usageFile, ([ordered]@{ capturedAt = $At; fiveHour = [ordered]@{ usedPercentage = $P5; resetsAt = $newReset5 }; sevenDay = [ordered]@{ usedPercentage = 41; resetsAt = $newReset5 } } | ConvertTo-Json -Depth 4), $utf8) }
    & $writeUsage 61.5 (& $isoNow 0)
    $cnt0 = (Gx $a @('rev-list', '--count', 'HEAD')).Text.Trim()
    # 開いている PR / MR の収集は、自動処理の時刻（autoAt。先頭が変わるたびに進む）ではなく、前に集めた時刻で決める
    $prsStamp = Join-Path $root 'home-a/state/open-prs.json'; $pollState = Join-Path $root 'home-a/state/kick-poll.json'
    $pollBefore = if (Test-Path $pollState) { [IO.File]::ReadAllText($pollState, $utf8) } else { $null }
    $nowIso = (Get-Date).ToString('yyyy-MM-ddTHH:mm:sszzz')
    [IO.File]::WriteAllText($pollState, (@{ head = (Gx $a @('rev-parse', 'origin/main')).Text.Trim(); checkedAt = $nowIso; autoAt = $nowIso } | ConvertTo-Json), $utf8)
    $prsDue1 = Run 'a' 'kick-poll.ps1' @('-SkipSystemChecks', '-DryRun')
    [IO.File]::WriteAllText($prsStamp, (@{ at = $nowIso } | ConvertTo-Json), $utf8)
    $prsDue2 = Run 'a' 'kick-poll.ps1' @('-SkipSystemChecks', '-DryRun')
    [IO.File]::WriteAllText($prsStamp, (@{ at = (Get-Date).AddMinutes(-11).ToString('yyyy-MM-ddTHH:mm:sszzz') } | ConvertTo-Json), $utf8)
    $prsDue3 = Run 'a' 'kick-poll.ps1' @('-SkipSystemChecks', '-DryRun')
    Check '開いている PR / MR: 自動処理の直後でも、前に集めてから 10 分経っていれば集める。集めた直後は集めない' ($prsDue1.Text -match 'MR: 集める時刻' -and $prsDue2.Text -notmatch 'MR: 集める時刻' -and $prsDue3.Text -match 'MR: 集める時刻') "$($prsDue1.Text)`n--`n$($prsDue2.Text)`n--`n$($prsDue3.Text)"
    [IO.File]::WriteAllText($prsStamp, (@{ at = $nowIso } | ConvertTo-Json), $utf8)
    if ($null -ne $pollBefore) { [IO.File]::WriteAllText($pollState, $pollBefore, $utf8) } else { Remove-Item $pollState -Force }
    $kpU1 = Run 'a' 'kick-poll.ps1' @('-SkipSystemChecks')
    $pcRawU = Get-Content $pcFile -Raw
    Check 'kick-poll: 利用率が変われば usage だけを書き換えて push する' ($pcRawU -match '"usedPercentage": 61\.5' -and (Gx $a @('log', '-1', '--format=%s')).Text.Trim() -eq '[pc-a-claude] pc-usage' -and (Gx $a @('ls-remote', 'origin', 'main')).Text -match (Gx $a @('rev-parse', 'HEAD')).Text.Trim()) "$($kpU1.Text)`n$pcRawU"
    Check 'kick-poll: 最後の判断の時刻（updatedAt）・判断は変えず、時刻は ISO のまま' ($upd0 -and $pcRawU -match ('"updatedAt": "' + [regex]::Escape($upd0) + '"') -and $pcRawU -match '"decision": "skip"' -and $pcRawU -notmatch '"(resetsAt|capturedAt|startsAt|updatedAt|handledAt)": "\d{1,2}/' -and $pcRawU -notmatch "`r") $pcRawU
    & $writeUsage 61.5 (& $isoNow 0.1)     # capturedAt だけが違う
    $cnt1 = (Gx $a @('rev-list', '--count', 'HEAD')).Text.Trim()
    Run 'a' 'kick-poll.ps1' @('-SkipSystemChecks') | Out-Null
    Check 'kick-poll: % と解除時刻が同じなら書かない（コミットが増えない）' ([int]$cnt1 -eq [int]$cnt0 + 1 -and (Gx $a @('rev-list', '--count', 'HEAD')).Text.Trim() -eq $cnt1) "$cnt0 → $cnt1 → $((Gx $a @('rev-list', '--count', 'HEAD')).Text.Trim())"
    $kpU3 = Run 'a' 'kick-poll.ps1' @('-SkipSystemChecks', '-DryRun')
    & $writeUsage 70 (& $isoNow 0.2)
    $kpU4 = Run 'a' 'kick-poll.ps1' @('-SkipSystemChecks', '-DryRun')
    Check 'kick-poll -DryRun: 利用率の判断を出し、書かない' ($kpU3.Text -match 'INFO 利用率: unchanged' -and $kpU4.Text -match 'INFO 利用率: changed' -and (Gx $a @('rev-list', '--count', 'HEAD')).Text.Trim() -eq $cnt1) "$($kpU3.Text)`n$($kpU4.Text)"
    # 見回りが、この PC で手を動かしているセッションの担当（進行中の印）を running に反映する（20261128-status-labels）
    [IO.File]::WriteAllText($sFile, "$recUser`n$recTool`n", $utf8)      # セッション s は手を動かしている
    $runMark = Join-Path $root 'home-a/state/active/demo--20991231-run.json'
    New-Item -ItemType Directory -Force (Split-Path -Parent $runMark) | Out-Null
    [IO.File]::WriteAllText($runMark, ([ordered]@{ task = '20991231-run'; project = 'demo'; agentId = 'pc-a-claude'; sessionId = 's'; pid = $PID; processStart = (Get-Process -Id $PID).StartTime.ToString('o') } | ConvertTo-Json), $utf8)
    $kpR1 = Run 'a' 'kick-poll.ps1' @('-SkipSystemChecks')
    $pcR = Get-Content $pcFile -Raw | ConvertFrom-Json
    Check 'kick-poll: 実行中のタスクを running に書いて push する（ID と案件だけ）' (@($pcR.running | Where-Object { $_.task -eq '20991231-run' -and $_.project -eq 'demo' }).Count -eq 1 -and -not (Get-Content $pcFile -Raw).Contains('"sessionId"') -and (Gx $a @('log', '-1', '--format=%s')).Text.Trim() -eq '[pc-a-claude] pc-running' -and (Gx $a @('ls-remote', 'origin', 'main')).Text -match (Gx $a @('rev-parse', 'HEAD')).Text.Trim()) "$($kpR1.Text)`n$(Get-Content $pcFile -Raw)"
    $cntR = (Gx $a @('rev-list', '--count', 'HEAD')).Text.Trim()
    Run 'a' 'kick-poll.ps1' @('-SkipSystemChecks') | Out-Null
    Check 'kick-poll: 実行中のタスクが同じなら書かない' ((Gx $a @('rev-list', '--count', 'HEAD')).Text.Trim() -eq $cntR)
    [IO.File]::WriteAllText($sFile, "$recUser`n$recTool`n$recDone`n", $utf8)   # 入力待ち → 手放した
    $kpR2 = Run 'a' 'kick-poll.ps1' @('-SkipSystemChecks', '-DryRun')
    Check 'kick-poll -DryRun: 実行中のタスクの変化を出し、書かない' ($kpR2.Text -match 'INFO 実行中のタスク: changed' -and (Gx $a @('rev-list', '--count', 'HEAD')).Text.Trim() -eq $cntR) $kpR2.Text
    Run 'a' 'kick-poll.ps1' @('-SkipSystemChecks') | Out-Null
    Check 'kick-poll: 手が止まれば running から外す' (@((Get-Content $pcFile -Raw | ConvertFrom-Json).running | Where-Object { $_.task -eq '20991231-run' }).Count -eq 0) (Get-Content $pcFile -Raw)
    # 直近のスリープを PC の状況の lastSleep に書く（20261205-loopkit-check-sleep-timing。イベント ログの代わりに記録を渡す）
    $env:AUTO_LOOP_HOME = Join-Path $root 'home-a'
    $cfgS = Get-LoopConfig
    # 見回りが載せた usage の capturedAt は今から 0.2 時間後なので、入った時刻をその後にする（usageBefore に写す例）
    $recS = [ordered]@{ sleptAt = (& $isoNow 0.3); wokeAt = (& $isoNow 0.5); hours = 0.2; reason = 'system-idle'; wake = 'user'; wakeTask = '' }
    $s1 = Update-PcSleep $cfgS -Record $recS
    $pcSRaw = Get-Content $pcFile -Raw; $pcS = $pcSRaw | ConvertFrom-Json
    Check 'スリープの記録: lastSleep に書いて push する（直前の利用率を usageBefore に写す。時刻は ISO）' ($s1.Result -eq 'written-pushed' -and $pcS.lastSleep.reason -eq 'system-idle' -and [double]$pcS.lastSleep.usageBefore.fiveHour.usedPercentage -eq 70 -and $pcSRaw -notmatch '"(sleptAt|wokeAt)": "\d{1,2}/' -and (Gx $a @('log', '-1', '--format=%s')).Text.Trim() -eq '[pc-a-claude] pc-sleep' -and (Gx $a @('ls-remote', 'origin', 'main')).Text -match (Gx $a @('rev-parse', 'HEAD')).Text.Trim()) "$($s1.Result)`n$pcSRaw"
    $cntS = (Gx $a @('rev-list', '--count', 'HEAD')).Text.Trim()
    $s2 = Update-PcSleep $cfgS -Record $recS
    Check 'スリープの記録: 入った時刻が同じなら書かない' ($s2.Result -eq 'unchanged' -and (Gx $a @('rev-list', '--count', 'HEAD')).Text.Trim() -eq $cntS) $s2.Result
    $lineS = Format-SleepRecord $s1.Record
    Check 'スリープの記録: ログの 1 行に理由・復帰・直前の利用率を書く' ($lineS -match 'System Idle' -and $lineS -match '利用者の操作' -and $lineS -match '直前の利用率: 5 時間 70%') $lineS
    # kick.ps1 が状況を書き直しても、lastSleep・lastRequest は消えない（消えると、次の見回りが同じスリープを書き直し、そのときの usage を usageBefore に写す。20261210-sleep-usage-before）
    $lrS = [ordered]@{ requestedAt = (& $isoNow -1); by = 'dashboard:test'; task = ''; handledAt = (& $isoNow -1); result = 'test'; kept = $false }
    $wS1 = Write-PcStatus -Config $cfgS -Status @{ decision = 'skip'; reason = 'test-1'; lastRequest = $lrS } -EveryMinutes 60
    $wS2 = Write-PcStatus -Config $cfgS -Status @{ decision = 'skip'; reason = 'test-2' } -EveryMinutes 60
    $pcWRaw = Get-Content $pcFile -Raw; $pcW = $pcWRaw | ConvertFrom-Json
    Check 'PC の状況: kick.ps1 が書き直しても、lastSleep（usageBefore も）・running・前回の lastRequest を引き継ぐ（時刻は ISO のまま）' ($wS1 -like 'written*' -and $wS2 -like 'written*' -and $pcW.reason -eq 'test-2' -and $pcWRaw.Contains('"sleptAt": "' + $recS.sleptAt + '"') -and [double]$pcW.lastSleep.usageBefore.fiveHour.usedPercentage -eq 70 -and $pcW.lastRequest.result -eq 'test' -and $pcW.PSObject.Properties['running'] -and $pcWRaw -notmatch '"(sleptAt|wokeAt|capturedAt|resetsAt|requestedAt|handledAt|updatedAt)": "\d{1,2}/' -and $pcWRaw -notmatch "`r") "$wS1 / $wS2`n$pcWRaw"
    $cntW = (Gx $a @('rev-list', '--count', 'HEAD')).Text.Trim()
    $s3 = Update-PcSleep $cfgS -Record $recS
    Check 'PC の状況: 書き直した後も、同じスリープは書き直さない（コミットが増えない）' ($s3.Result -eq 'unchanged' -and (Gx $a @('rev-list', '--count', 'HEAD')).Text.Trim() -eq $cntW) $s3.Result
    $wS3 = Write-PcStatus -Config $cfgS -Status @{ decision = 'skip'; reason = 'test-2' } -EveryMinutes 60
    Check 'PC の状況: 引き継いだ中身が同じなら書かない' ($wS3 -eq 'unchanged') $wS3
    # usageBefore は、usage を取った時刻が入った時刻より前のときだけ写す（起きた後の値を「直前の利用率」にしない）
    $recLate = [ordered]@{ sleptAt = (& $isoNow -5); wokeAt = (& $isoNow -0.5); hours = 4.5; reason = 'system-idle'; wake = 'user'; wakeTask = '' }
    $s4 = Update-PcSleep $cfgS -Record $recLate
    $pcL = Get-Content $pcFile -Raw | ConvertFrom-Json
    Check 'スリープの記録: usage が入った時刻より後に取ったものなら、usageBefore を写さない' ($s4.Result -like 'written*' -and (Get-Content $pcFile -Raw).Contains('"sleptAt": "' + $recLate.sleptAt + '"') -and -not $pcL.lastSleep.PSObject.Properties['usageBefore'] -and -not $s4.Record.Contains('usageBeforeText') -and (Format-SleepRecord $s4.Record) -notmatch '直前の利用率') "$($s4.Result)`n$(Get-Content $pcFile -Raw)"
    Check 'スリープの記録: usageBefore を写す条件（前 / 後 / capturedAt が無い / 読めない）' ((Test-UsageBeforeSleep @{ capturedAt = '2026-12-10T16:00:00+09:00' } '2026-12-10T16:38:40+09:00') -and -not (Test-UsageBeforeSleep @{ capturedAt = '2026-12-10T20:30:00+09:00' } '2026-12-10T16:38:40+09:00') -and -not (Test-UsageBeforeSleep @{ fiveHour = @{} } '2026-12-10T16:38:40+09:00') -and -not (Test-UsageBeforeSleep @{ capturedAt = 'x' } '2026-12-10T16:38:40+09:00') -and (Test-UsageBeforeSleep @{ capturedAt = '2026-12-10T07:00:00Z' } '2026-12-10T16:38:40+09:00'))

    # スリープの予定・入った印（sleepState）と次の復帰（nextWake）。pc-sleep-note.ps1 が書き、起きた後の見回りが古いものを消す（20261211-troubleshooting-waking）
    $nS = Run 'a' 'pc-sleep-note.ps1' @('-State', 'pending', '-PlannedAt', (& $isoNow 0.05), '-Via', 'sleep-prompt', '-Reason', '上限 five_hour (C:\Users\x\p)')
    $pcN = Get-Content $pcFile -Raw | ConvertFrom-Json
    Check 'スリープの印: pending を sleepState に書いて push する（予定の時刻・理由。パスは伏せる）' ($nS.Text -match 'OK pending written-pushed' -and $pcN.sleepState.state -eq 'pending' -and $pcN.sleepState.plannedAt -and $pcN.sleepState.reason -match '<パス>' -and $pcN.sleepState.reason -notmatch 'Users' -and (Gx $a @('log', '-1', '--format=%s')).Text.Trim() -eq '[pc-a-claude] pc-power') "$($nS.Text)`n$(Get-Content $pcFile -Raw)"
    Run 'a' 'pc-sleep-note.ps1' @('-State', 'sleeping', '-Via', 'sleep-prompt') | Out-Null
    Run 'a' 'pc-sleep-note.ps1' @('-State', 'pending', '-PlannedAt', (& $isoNow 0.05)) | Out-Null
    $pcN2 = Get-Content $pcFile -Raw | ConvertFrom-Json
    Check 'スリープの印: sleeping（入った時刻 since）は、後から届いた pending で上書きしない' ($pcN2.sleepState.state -eq 'sleeping' -and $pcN2.sleepState.since) (Get-Content $pcFile -Raw)
    $wN = Write-PcStatus -Config $cfgS -Status @{ decision = 'skip'; reason = 'test-3' } -EveryMinutes 60
    Check 'スリープの印: kick.ps1 が PC の状況を書き直しても sleepState を引き継ぐ' ((Get-Content $pcFile -Raw | ConvertFrom-Json).sleepState.state -eq 'sleeping') "$wN`n$(Get-Content $pcFile -Raw)"
    $cntN = (Gx $a @('rev-list', '--count', 'HEAD')).Text.Trim()
    Check 'スリープの印: 入って間もない印は消さない（変わらなければ書かない）' ((Update-PcPower $cfgS -ClearStale) -eq 'unchanged' -and (Gx $a @('rev-list', '--count', 'HEAD')).Text.Trim() -eq $cntN)
    $pN = Update-PcPower $cfgS -ClearStale -Now (Get-Date).AddMinutes(10)
    Check 'スリープの印: 起きた後の見回り（入ってから 3 分より後）は古い印を消す' ($pN -eq 'written-pushed' -and -not (Get-Content $pcFile -Raw | ConvertFrom-Json).PSObject.Properties['sleepState']) "$pN`n$(Get-Content $pcFile -Raw)"
    Run 'a' 'pc-sleep-note.ps1' @('-State', 'pending') | Out-Null
    Run 'a' 'pc-sleep-note.ps1' @('-State', 'cancel') | Out-Null
    Check 'スリープの印: cancel で消す' (-not (Get-Content $pcFile -Raw | ConvertFrom-Json).PSObject.Properties['sleepState']) (Get-Content $pcFile -Raw)
    $tN = [datetime]'2026-12-12T10:00:00'
    # 時刻は、$tN と同じく実行する PC のタイムゾーンで作る（固定の +09:00 だと、ほかのタイムゾーンで差がずれる）
    $atN = { param([int]$Min) ([datetimeoffset]$tN.AddMinutes($Min)).ToString('yyyy-MM-ddTHH:mm:sszzz') }
    Check 'スリープの印の古さ: since・plannedAt から 3 分 / 無い・読めないものは古い' (-not (Test-SleepStateStale @{ since = (& $atN -2) } -Now $tN) -and (Test-SleepStateStale @{ since = (& $atN -10) } -Now $tN) -and -not (Test-SleepStateStale @{ plannedAt = (& $atN 1) } -Now $tN) -and (Test-SleepStateStale @{ state = 'pending' } -Now $tN) -and -not (Test-SleepStateStale $null))
    if ($IsWindows) {
        # hold-awake.ps1: 後から起動したほうが前のものを置き換え、1 つだけ残る
        $ha = Join-Path $scripts 'hold-awake.ps1'
        $shellPath = (Get-Process -Id $PID).Path
        $h1 = Start-Process -FilePath $shellPath -ArgumentList @('-NoProfile', '-File', "`"$ha`"", '-Minutes', '2') -WindowStyle Hidden -PassThru
        Start-Sleep -Seconds 3
        $h2 = Start-Process -FilePath $shellPath -ArgumentList @('-NoProfile', '-File', "`"$ha`"", '-Minutes', '2') -WindowStyle Hidden -PassThru
        Start-Sleep -Seconds 4
        $h1.Refresh(); $h2.Refresh()
        Check 'hold-awake: 後から起動したほうが残り、前のものは止まる' ($h1.HasExited -and -not $h2.HasExited) "h1 exited=$($h1.HasExited) h2 exited=$($h2.HasExited)"
        Stop-Process -Id $h2.Id -Force -ErrorAction SilentlyContinue
    }
    Remove-Item $runMark -Force
    Remove-Item (Join-Path $root 'home-a/state/kick.json') -Force
    $cfgK.kick.enabled = $false
    [IO.File]::WriteAllText($cfgPath, ($cfgK | ConvertTo-Json -Depth 5), $utf8)
    Remove-Item $sFile -Force

    # 上限の窓（ダッシュボードの帯。20261121-dashboard-improve）: 関数を直接呼ぶ（kick は起こさない）
    Import-Module (Join-Path $scripts 'lib/AutoLoop.psm1') -Force
    $limProj = Join-Path $root 'lim-projects'; New-Item -ItemType Directory -Force (Join-Path $limProj 'p') | Out-Null
    $oldHome = $env:AUTO_LOOP_HOME; $env:AUTO_LOOP_HOME = Join-Path $root 'home-lim'
    $ux = { param([double]$H) [DateTimeOffset]::Now.AddHours($H).ToUnixTimeSeconds() }
    $limRec = { param($Reset, [string]$Kind, [string]$St) '{"type":"assistant","error":"rate_limit","apiErrorParams":{"rate_limit_info":{"status":"' + $St + '","resetsAt":' + $Reset + ',"rateLimitType":"' + $Kind + '"}}}' }
    $r5 = & $ux 2; $r7 = & $ux 72; $rOld = & $ux (-200)
    [IO.File]::WriteAllText((Join-Path $limProj 'p/a.jsonl'), ((& $limRec $r5 'five_hour' 'allowed_warning'), (& $limRec $r5 'five_hour' 'rejected'), (& $limRec $r7 'seven_day_overage_included' 'rejected'), (& $limRec $rOld 'five_hour' 'rejected')) -join "`n", $utf8)
    $lw = @(Update-LimitWindows -ProjectsDir $limProj -Days 7)
    $w5 = @($lw | Where-Object { $_.kind -eq 'five_hour' }); $w7 = @($lw | Where-Object { $_.kind -eq 'seven_day' })
    Check '上限の窓: 種類と解除時刻ごとに 1 件、7 日より前は捨てる、週の派生の種類は seven_day' ($lw.Count -eq 2 -and $w5.Count -eq 1 -and $w5[0].hit -and $w7.Count -eq 1 -and ([datetimeoffset]::Parse($w5[0].resetsAt).ToUnixTimeSeconds() -eq $r5) -and (([datetimeoffset]::Parse($w5[0].resetsAt) - [datetimeoffset]::Parse($w5[0].startsAt)).TotalHours -eq 5) -and (([datetimeoffset]::Parse($w7[0].resetsAt) - [datetimeoffset]::Parse($w7[0].startsAt)).TotalDays -eq 7)) ($lw | ConvertTo-Json)
    # 2 回目: 古い記録のファイルは読まず（前回の結果を使う）、新しく書かれた記録だけを足す
    (Get-Item (Join-Path $limProj 'p/a.jsonl')).LastWriteTime = (Get-Date).AddHours(-1)
    $r5b = & $ux 6
    [IO.File]::WriteAllText((Join-Path $limProj 'p/b.jsonl'), (& $limRec $r5b 'five_hour' 'rejected'), $utf8)
    $lw2 = @(Update-LimitWindows -ProjectsDir $limProj -Days 7)
    Check '上限の窓: 前回の結果に、新しい記録の分を足す' ($lw2.Count -eq 3 -and @($lw2 | Where-Object { $_.kind -eq 'five_hour' }).Count -eq 2 -and (Test-Path (Join-Path $root 'home-lim/state/kick-limits.json'))) ($lw2 | ConvertTo-Json)
    Check '上限の窓: 前回の結果から読んだ時刻も ISO のまま' (@($lw2 | Where-Object { [string]$_.startsAt -notmatch '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}[+-]\d{2}:\d{2}$' -or [string]$_.resetsAt -notmatch '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}[+-]\d{2}:\d{2}$' }).Count -eq 0) ($lw2 | ConvertTo-Json)
    Check 'ConvertTo-IsoText: 日時・前の版の形の文字列を ISO に、ISO はそのまま' (((ConvertTo-IsoText ([datetimeoffset]'2026-11-26T23:00:00+09:00')) -eq '2026-11-26T23:00:00+09:00') -and ((ConvertTo-IsoText '2026-11-26T23:00:00+09:00') -eq '2026-11-26T23:00:00+09:00') -and ((ConvertTo-IsoText '11/26/2026 23:00:00') -match '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}[+-]\d{2}:\d{2}$') -and ((ConvertTo-IsoText ('{"t":"2026-11-26T23:00:00+09:00"}' | ConvertFrom-Json).t) -match '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}[+-]\d{2}:\d{2}$'))
    # ステータスラインが見た窓（上限に近づかなかった窓）も limits に入る（20261128-limit-band-fix）
    $uwFile = Join-Path $root 'home-lim/state/usage-windows.json'
    $iso = { param([double]$H) [DateTimeOffset]::Now.AddHours($H).ToString('yyyy-MM-ddTHH:mm:sszzz') }
    $u5a = & $iso 3; $u7a = & $iso 100
    $snapA = [ordered]@{ capturedAt = (& $iso 0); fiveHour = [ordered]@{ usedPercentage = 20.0; resetsAt = $u5a }; sevenDay = [ordered]@{ usedPercentage = 50.0; resetsAt = $u7a } }
    $wrote1 = Add-UsageWindows $snapA -Path $uwFile
    $snapA.fiveHour.usedPercentage = 35.0
    $wrote2 = Add-UsageWindows $snapA -Path $uwFile
    $snapA.fiveHour.usedPercentage = 30.0
    $wrote3 = Add-UsageWindows $snapA -Path $uwFile
    $uw = @(Read-UsageWindows -Path $uwFile)
    Check '利用率の窓の履歴: 新しい窓と peak の上昇だけ書く、peak は最大、一時ファイルを残さない' ($wrote1 -and $wrote2 -and -not $wrote3 -and $uw.Count -eq 2 -and (@($uw | Where-Object { $_.kind -eq 'five_hour' })[0].peak -eq 35) -and -not (Get-ChildItem (Split-Path $uwFile) -Filter '*.tmp')) (Get-Content $uwFile -Raw)
    $u5old = & $iso (-4)
    [void](Add-UsageWindows ([ordered]@{ capturedAt = (& $iso 0); fiveHour = [ordered]@{ usedPercentage = 100.0; resetsAt = $u5old } }) -Path $uwFile)
    $lw3 = @(Update-LimitWindows -ProjectsDir $limProj -Days 7 -UsageWindows (Read-UsageWindows -Path $uwFile))
    $m5 = @($lw3 | Where-Object { $_.kind -eq 'five_hour' -and $_.resetsAt -eq $u5a })
    $m5old = @($lw3 | Where-Object { $_.kind -eq 'five_hour' -and $_.resetsAt -eq $u5old })
    $m7 = @($lw3 | Where-Object { $_.kind -eq 'seven_day' -and $_.resetsAt -eq $u7a })
    Check '上限の窓: ステータスラインが見た窓も入る（当たっていない窓は hit なし・peak 付き、100% は hit、開始は解除 − 窓の長さ）' ($m5.Count -eq 1 -and -not $m5[0].hit -and $m5[0].peak -eq 35 -and (([datetimeoffset]::Parse($m5[0].resetsAt) - [datetimeoffset]::Parse($m5[0].startsAt)).TotalHours -eq 5) -and $m5old.Count -eq 1 -and $m5old[0].hit -and $m7.Count -eq 1 -and $m7[0].peak -eq 50 -and (([datetimeoffset]::Parse($m7[0].resetsAt) - [datetimeoffset]::Parse($m7[0].startsAt)).TotalDays -eq 7)) ($lw3 | ConvertTo-Json)
    # 記録の窓と同じ解除時刻なら 1 件にまとめ、hit は記録の値を残し peak を足す
    $r5iso = [DateTimeOffset]::FromUnixTimeSeconds($r5).ToLocalTime().ToString('yyyy-MM-ddTHH:mm:sszzz')
    $lw4 = @(Update-LimitWindows -ProjectsDir $limProj -Days 7 -UsageWindows @([ordered]@{ kind = 'five_hour'; resetsAt = $r5iso; peak = 90.0 }))
    $m5r = @($lw4 | Where-Object { $_.kind -eq 'five_hour' -and $_.resetsAt -eq $r5iso })
    Check '上限の窓: 記録とステータスラインの同じ窓は 1 件（hit は残り、peak が付く）' ($m5r.Count -eq 1 -and $m5r[0].hit -and $m5r[0].peak -eq 90) ($lw4 | ConvertTo-Json)
    $env:AUTO_LOOP_HOME = $oldHome

    Write-Output '10d. 判断待ち・完了で終わらせる見張り（close-watch.ps1。Windows だけ）'
    if (-not $IsWindows) { Write-Output '  skip Windows ではない' }
    else {
        Import-Module (Join-Path $scripts 'lib/AutoLoop.psm1') -Force
        $oldSidW = $env:CLAUDE_CODE_SESSION_ID; $oldPidW = $env:CLAUDE_PID
        $env:CLAUDE_CODE_SESSION_ID = $null; $env:CLAUDE_PID = $null     # 印にセッションを書かない（試験を流すセッションのものにしない）
        $hostsW = @()
        # claude の代わりに ping を子に持つシェル（見張りは子だけを終わらせ、シェルは自分で終わる）
        $newHost = {
            $h = Start-Process -FilePath 'pwsh' -PassThru -WindowStyle Hidden -ArgumentList @('-NoProfile', '-Command', '& ping.exe -n 120 127.0.0.1 | Out-Null')
            for ($w = 0; $w -lt 50 -and -not @(Get-CimInstance Win32_Process -Filter "ParentProcessId=$($h.Id)" | Where-Object Name -eq 'PING.EXE').Count; $w++) { Start-Sleep -Milliseconds 100 }
            $h
        }
        try {
            $nw = Run 'a' 'new-task.ps1' @('-Project', 'demo', '-Title', '試験: 見張り', '-Slug', 'closewatch', '-Stage', 'implement')
            $idW = (($nw.Text -split "`n")[0] -replace '^OK ', '').Trim()
            Run 'a' 'sync.ps1' @('-Message', 'intake closewatch') | Out-Null
            $cw0 = Run 'a' 'claim.ps1' @('claim', $idW)
            New-Item -ItemType Directory -Force (Join-Path $projFake 'p3') | Out-Null
            $sidK = 'cw-k-' + [Guid]::NewGuid().ToString('N').Substring(0, 8)
            $kFile = Join-Path $projFake "p3/$sidK.jsonl"
            $recClaim = '{"parentUuid":"h","type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"t2","name":"PowerShell","input":{"command":"pwsh -NoProfile -File \"C:\\x\\claim.ps1\" claim ' + $idW + ' -Note \"着手\""}}]}}'
            $recMention = '{"parentUuid":"i","type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"例: claim.ps1 heartbeat 20991231-other"}]}}'
            [IO.File]::WriteAllText($kFile, "$recUser`n$recClaim`n$recMention`n$recDone`n", $utf8)
            (Get-Item $kFile).LastWriteTime = (Get-Date).AddMinutes(-10)
            $refs = @(Get-SessionTaskRefs @($kFile))
            Check '記録から、claim.ps1 で触れたタスクを拾う（文中の例は拾わない）' ($cw0.Code -eq 0 -and $refs.Count -eq 1 -and $refs[0] -eq $idW) "$($cw0.Text) / $($refs -join ',')"
            $h1 = & $newHost; $hostsW += $h1
            $w1 = Run 'a' 'close-watch.ps1' @('-SessionId', $sidK, '-HostPid', $h1.Id, '-Once')
            Check '担当中（doing）のタスクがあれば終わらせない' ($w1.Text -match "KEEP waiting-input（担当中: $([regex]::Escape($idW))=doing" -and -not $h1.HasExited) $w1.Text
            Run 'a' 'claim.ps1' @('heartbeat', $idW, '-Status', 'waiting', '-Note', '判断待ち') | Out-Null
            (Get-Item $kFile).LastWriteTime = (Get-Date).AddMinutes(-1)
            $w2 = Run 'a' 'close-watch.ps1' @('-SessionId', $sidK, '-HostPid', $h1.Id, '-Once')
            Check '入力待ちになって間もなければ（settledCloseMinutes の内）終わらせない' ($w2.Text -match 'KEEP waiting-input（1\.\d 分）' -and -not $h1.HasExited) $w2.Text
            (Get-Item $kFile).LastWriteTime = (Get-Date).AddMinutes(-10)
            $sidR = 'cw-r-' + [Guid]::NewGuid().ToString('N').Substring(0, 8)
            $rFile = Join-Path $projFake "p3/$sidR.jsonl"
            [IO.File]::WriteAllText($rFile, "$recUser`n$recDone`n", $utf8)
            (Get-Item $rFile).LastWriteTime = (Get-Date).AddMinutes(-10)
            $w3 = Run 'a' 'close-watch.ps1' @('-SessionId', $sidR, '-HostPid', $h1.Id, '-Source', 'resume', '-Once')
            Check '再開したセッションは、auto-loop のタスクに触れていなければ終わらせない' ($w3.Text -match 'KEEP waiting-input（auto-loop のタスクに触れていない）' -and -not $h1.HasExited) $w3.Text
            # 判断待ちになった → 別のプロセスの見張り（Start-CloseWatch）が claude（ping）を終わらせ、シェルも終わる
            Start-CloseWatch -SessionId $sidK -HostPid $h1.Id -Source kick -IntervalSeconds 1 | Out-Null
            $h1.WaitForExit(30000) | Out-Null
            $lockW = Join-Path $root "home-a/state/close-watch/$sidK.json"
            for ($w = 0; $w -lt 100 -and (Test-Path $lockW); $w++) { Start-Sleep -Milliseconds 100 }
            $logW = Get-Content (Join-Path $root 'home-a/logs/auto-loop.log') -Raw
            Check '判断待ちになれば、見張りが claude を終わらせ、シェルも終わる（ログ・印の片付け）' ($h1.HasExited -and $logW -match "閉じた: kick session=$([regex]::Escape($sidK.Substring(0, 8))) host=\d+ settled-close.*$([regex]::Escape($idW))=waiting.*PING\.EXE" -and $logW -match '見張りを始めた: kick' -and -not (Test-Path $lockW)) (($logW -split "`n" | Select-String 'close-watch') -join "`n")
            # 再開したセッション: 印が再開元の ID のままなら自分のもの、別のセッションの印なら自分のものとしない
            Run 'a' 'claim.ps1' @('heartbeat', $idW, '-Status', 'doing', '-Note', '再開') | Out-Null
            $mkW = Join-Path $root "home-a/state/active/demo--$idW.json"
            $setOwner = { param($Sid) $mk = Get-Content $mkW -Raw | ConvertFrom-Json; $mk | Add-Member -NotePropertyName sessionId -NotePropertyValue $Sid -Force; [IO.File]::WriteAllText($mkW, ($mk | ConvertTo-Json), $utf8) }
            & $setOwner 'cw-parent'
            [IO.File]::WriteAllText($rFile, "$recUser`n$recClaim`n$recDone`n", $utf8)
            (Get-Item $rFile).LastWriteTime = (Get-Date).AddMinutes(-10)
            $h2 = & $newHost; $hostsW += $h2
            $w4 = Run 'a' 'close-watch.ps1' @('-SessionId', $sidR, '-HostPid', $h2.Id, '-Source', 'resume', '-ParentSessionId', 'cw-parent', '-Once')
            & $setOwner 'cw-other'
            $w5 = Run 'a' 'close-watch.ps1' @('-SessionId', $sidR, '-HostPid', $h2.Id, '-Source', 'resume', '-ParentSessionId', 'cw-parent', '-Once')
            Check '再開元の ID の印は自分のもの、別のセッションの印は自分のものとしない' ($w4.Text -match 'KEEP waiting-input（担当中' -and $w5.Text -match '(?m)^CLOSE settled-close') "$($w4.Text)`n$($w5.Text)"
            $h2.WaitForExit(10000) | Out-Null
            Check '終わらせればシェルも終わる（再開のセッション）' $h2.HasExited
            # 記録が書かれない（自動起動のセッションだけ。見張りの開始から数える）
            $iFile = Join-Path $projFake 'p3/cw-i.jsonl'
            [IO.File]::WriteAllText($iFile, "$recUser`n", $utf8)
            (Get-Item $iFile).LastWriteTime = (Get-Date).AddMinutes(-90)
            $env:AUTO_LOOP_HOME = Join-Path $root 'home-a'
            $cfgW = Get-LoopConfig
            $dk = Get-CloseDecision -Config $cfgW -Source kick -SessionIds @('cw-i') -TranscriptPaths @($iFile) -WatchStartedAt (Get-Date).AddMinutes(-90)
            $dr = Get-CloseDecision -Config $cfgW -Source resume -SessionIds @('cw-i') -TranscriptPaths @($iFile) -WatchStartedAt (Get-Date).AddMinutes(-90)
            $dn = Get-CloseDecision -Config $cfgW -Source kick -SessionIds @('cw-i') -TranscriptPaths @($iFile) -WatchStartedAt (Get-Date).AddMinutes(-5)
            Check '記録が idleCloseMinutes 分書かれなければ、自動起動のセッションだけ終わらせる' ($dk.Close -and $dk.Reason -match '^idle-close' -and -not $dr.Close -and -not $dn.Close) "$($dk.Reason) / $($dr.Reason) / $($dn.Reason)"
            # ツールの実行中（試験などの長い実行）は、longToolMinutes（既定 240 分）までは終わらせない
            [IO.File]::WriteAllText($iFile, "$recUser`n$recTool`n", $utf8)
            (Get-Item $iFile).LastWriteTime = (Get-Date).AddMinutes(-90)
            $dt1 = Get-CloseDecision -Config $cfgW -Source kick -SessionIds @('cw-i') -TranscriptPaths @($iFile) -WatchStartedAt (Get-Date).AddMinutes(-90)
            (Get-Item $iFile).LastWriteTime = (Get-Date).AddMinutes(-300)
            $dt2 = Get-CloseDecision -Config $cfgW -Source kick -SessionIds @('cw-i') -TranscriptPaths @($iFile) -WatchStartedAt (Get-Date).AddMinutes(-300)
            Check 'ツールの実行中は longToolMinutes まで終わらせない（超えれば終わらせる）' (-not $dt1.Close -and $dt1.Reason -match '^tool-running' -and $dt2.Close -and $dt2.Reason -match '^idle-close') "$($dt1.Reason) / $($dt2.Reason)"
            # long-run のスキルを使った・利用者が「終了しないで」と書いたセッションは、終わらせない
            $recSkill = '{"parentUuid":"s","type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"t9","name":"Skill","input":{"skill":"my-plugin:long-run"}}]}}'
            [IO.File]::WriteAllText($iFile, "$recUser`n$recSkill`n$recDone`n", $utf8)
            (Get-Item $iFile).LastWriteTime = (Get-Date).AddMinutes(-90)
            $dks = Get-CloseDecision -Config $cfgW -Source kick -SessionIds @('cw-i') -TranscriptPaths @($iFile) -WatchStartedAt (Get-Date).AddMinutes(-90)
            $recKeep = '{"parentUuid":"k","type":"user","message":{"role":"user","content":[{"type":"text","text":"今日は Keep Open で、終了しないでください"}]}}'
            [IO.File]::WriteAllText($iFile, "$recKeep`n$recDone`n", $utf8)
            (Get-Item $iFile).LastWriteTime = (Get-Date).AddMinutes(-90)
            $dkp = Get-CloseDecision -Config $cfgW -Source kick -SessionIds @('cw-i') -TranscriptPaths @($iFile) -WatchStartedAt (Get-Date).AddMinutes(-90)
            # ツールの結果・通知に同じ言い回しがあっても、利用者の入力ではないので数えない
            $recRes = '{"parentUuid":"r","type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","content":"終了しないで"}]}}'
            [IO.File]::WriteAllText($iFile, "$recUser`n$recTool`n$recRes`n$recNote`n$recDone`n", $utf8)
            (Get-Item $iFile).LastWriteTime = (Get-Date).AddMinutes(-90)
            $dkn = Get-CloseDecision -Config $cfgW -Source kick -SessionIds @('cw-i') -TranscriptPaths @($iFile) -WatchStartedAt (Get-Date).AddMinutes(-90)
            Check 'long-run のスキル・利用者の「終了しないで」があれば終わらせない（ツールの結果の文は数えない）' (-not $dks.Close -and $dks.Reason -match '^keep-open.*long-run' -and -not $dkp.Close -and $dkp.Reason -match '^keep-open' -and $dkn.Close) "$($dks.Reason) / $($dkp.Reason) / $($dkn.Reason)"
            # 開いているセッションは、別のセッションの起動のたびに時刻の無いメタデータの行を書き足す（ファイルの更新時刻が新しくなる）。
            # 最後の時刻つきの行で数える（2026-11-21 の本番で、60 分の見張りが一度も働かなかった原因）
            $tsOld = (Get-Date).AddMinutes(-90).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
            $mFile = Join-Path $projFake 'p3/cw-m.jsonl'
            [IO.File]::WriteAllText($mFile, ($recUser -replace '^\{', ('{"timestamp":"' + $tsOld + '",')) + "`n" + ($recDone -replace '^\{', ('{"timestamp":"' + $tsOld + '",')) + "`n" + '{"type":"ai-title","aiTitle":"x","sessionId":"cw-m"}' + "`n" + '{"type":"bridge-session","sessionId":"cw-m"}' + "`n", $utf8)
            $am = Get-SessionActivity -Path $mFile
            $dm = Get-CloseDecision -Config $cfgW -Source kick -SessionIds @('cw-m') -TranscriptPaths @($mFile) -WatchStartedAt (Get-Date).AddMinutes(-90)
            Check '記録の更新時刻ではなく、最後の時刻つきの行で数える（メタデータの書き足しで見張りがのびない）' ($am.State -eq 'waiting-input' -and ((Get-Date) - $am.LastWrite).TotalMinutes -gt 85 -and $dm.Close -and $dm.Reason -match '^idle-close') "$($am.LastWrite) / $($dm.Reason)"
            Remove-Item $mFile -Force
            $de = Get-CloseDecision -Config $cfgW -Source kick -SessionIds @('cw-none') -TranscriptPaths @() -WatchStartedAt (Get-Date)
            Check '記録がまだ無ければ、終わらせずに待つ（起動の直後）' (-not $de.Close -and $de.State -eq 'empty') $de.Reason
            # keep_session: claim.ps1 で触れたタスクに付いていれば、記録が書かれなくても・入力待ちが続いても終わらせない
            $fKeep = Join-Path $a "projects/demo/tasks/$idW.md"; $keepOrig = [IO.File]::ReadAllText($fKeep, $utf8)
            [IO.File]::WriteAllText($iFile, "$recUser`n$recClaim`n$recDone`n", $utf8)
            (Get-Item $iFile).LastWriteTime = (Get-Date).AddMinutes(-90)
            & $setOwner 'cw-i'   # 印はこのセッションのもの（別のセッションに移っていれば、keep_session でも保たない）
            $dq0 = Get-CloseDecision -Config $cfgW -Source kick -SessionIds @('cw-i') -TranscriptPaths @($iFile) -WatchStartedAt (Get-Date).AddMinutes(-90)
            [IO.File]::WriteAllText($fKeep, ($keepOrig -replace '(?m)^keep_session:.*$', 'keep_session: true' -replace '(?m)^status:.*$', 'status: waiting'), $utf8)
            $dq1 = Get-CloseDecision -Config $cfgW -Source kick -SessionIds @('cw-i') -TranscriptPaths @($iFile) -WatchStartedAt (Get-Date).AddMinutes(-90)
            $dq2 = Get-CloseDecision -Config $cfgW -Source resume -SessionIds @('cw-i') -TranscriptPaths @($iFile) -WatchStartedAt (Get-Date).AddMinutes(-90)
            [IO.File]::WriteAllText($fKeep, ($keepOrig -replace '(?m)^keep_session:.*$', 'keep_session: true' -replace '(?m)^status:.*$', 'status: done'), $utf8)
            $dq3 = Get-CloseDecision -Config $cfgW -Source kick -SessionIds @('cw-i') -TranscriptPaths @($iFile) -WatchStartedAt (Get-Date).AddMinutes(-90)
            Check 'keep_session のタスクに触れたセッションは終わらせない（done になれば、ふつうの判断に戻る）' ($dq0.Close -and $dq0.Reason -match '^idle-close' -and -not $dq1.Close -and $dq1.Reason -match "^keep-session.*$([regex]::Escape($idW))=waiting" -and -not $dq2.Close -and $dq2.Reason -match '^keep-session' -and $dq3.Close) "$($dq0.Reason) / $($dq1.Reason) / $($dq2.Reason) / $($dq3.Reason)"
            [IO.File]::WriteAllText($fKeep, $keepOrig, $utf8)
            # keep_session: 入力待ちでも、keepIdleMinutes 分までは「生きている」。過ぎたら手放した（20261212-keep-session-stall）
            $mkK = [pscustomobject]@{ sessionId = 'cw-i'; pid = $PID }
            $setI = { param($Text, $Min) [IO.File]::WriteAllText($iFile, $Text, $utf8); (Get-Item $iFile).LastWriteTime = (Get-Date).AddMinutes(-$Min) }
            & $setI "$recUser`n$recDone`n" 5
            $lk0 = Test-SessionLive $mkK; $lk1 = Test-SessionLive $mkK -KeepSession
            $lk2 = Test-SessionLive ([pscustomobject]@{ sessionId = 'cw-i'; pid = $h2.Id }) -KeepSession
            & $setI "$recUser`n$recDone`n" 90
            $lk3 = Test-SessionLive $mkK -KeepSession; $lk4 = Test-SessionLive $mkK -KeepSession -KeepIdleMinutes 0
            Check 'keep_session なら、入力待ちでも keepIdleMinutes 分までは生きているとみなし、過ぎれば手放した（0 ならプロセスが終わるまで保つ）' (-not $lk0.Live -and $lk0.Reason -eq 'waiting-input' -and $lk1.Live -and $lk1.Reason -eq 'keep-session' -and -not $lk2.Live -and -not $lk3.Live -and $lk3.Reason -eq 'keep-idle' -and $lk4.Live) "$($lk0.Reason) / $($lk1.Reason) / $($lk2.Reason) / $($lk3.Reason) / $($lk4.Reason)"
            # ツールの実行中は longToolMinutes まで、上限は解除時刻から数える
            $recLim = { param($ResetMin) '{"parentUuid":"l","type":"assistant","error":"rate_limit","apiError":"usage_limit_reached","quotaLimits":[{"resetsAt":' + [DateTimeOffset]::Now.AddMinutes($ResetMin).ToUnixTimeSeconds() + ',"rateLimitType":"five_hour"}],"message":{"role":"assistant","content":[{"type":"text","text":"limit"}]}}' }
            & $setI "$recUser`n$recTool`n" 90; $lt1 = Test-SessionLive $mkK -KeepSession
            & $setI "$recUser`n$recTool`n" 300; $lt2 = Test-SessionLive $mkK -KeepSession
            & $setI "$recUser`n$(& $recLim 60)`n" 200; $ll1 = Test-SessionLive $mkK -KeepSession
            & $setI "$recUser`n$(& $recLim -5)`n" 200; $ll2 = Test-SessionLive $mkK -KeepSession
            & $setI "$recUser`n$(& $recLim -30)`n" 200; $ll3 = Test-SessionLive $mkK -KeepSession
            Check 'keep_session: ツールの実行中は longToolMinutes まで、上限は解除時刻から keepIdleMinutes 分まで保つ' ($lt1.Live -and -not $lt2.Live -and $ll1.Live -and $ll2.Live -and -not $ll3.Live) "$($lt1.Reason) / $($lt2.Reason) / $($ll1.Reason) / $($ll2.Reason) / $($ll3.Reason)"
            # 応答待ちで固まった形（最後がツールの結果で、ほかに実行中のツールが無い）は、longToolMinutes まで待たない
            $recUse2 = '{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"tA","name":"Bash","input":{}},{"type":"tool_use","id":"tB","name":"Bash","input":{}}]}}'
            $recRes = { param($Id) '{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"' + $Id + '","content":"ok"}]}}' }
            $allRes = "$recUser`n$recUse2`n$(& $recRes 'tA')`n$(& $recRes 'tB')`n"
            & $setI $allRes 20; $ls1 = Test-SessionLive $mkK -KeepSession
            & $setI $allRes 40; $ls2 = Test-SessionLive $mkK -KeepSession
            & $setI "$recUser`n$recUse2`n$(& $recRes 'tA')`n" 40; $ls3 = Test-SessionLive $mkK -KeepSession
            & $setI "$recUser`n$recUse2`n$(& $recRes 'tA')`n" 300; $ls4 = Test-SessionLive $mkK -KeepSession
            Check 'keep_session: 応答待ちで固まったら 30 分で手放した（並列のツールが 1 つでも実行中なら longToolMinutes まで保つ）' ($ls1.Live -and -not $ls2.Live -and $ls2.Reason -eq 'keep-idle' -and $ls3.Live -and -not $ls4.Live) "$($ls1.Reason) / $($ls2.Reason) / $($ls3.Reason) / $($ls4.Reason)"
            # keep_session でないタスクも、stale には期限がある（20261223-loopkit-stale-kick-claim）
            & $setI $allRes 20; $ln1 = Test-SessionLive $mkK
            & $setI $allRes 40; $ln2 = Test-SessionLive $mkK
            & $setI "$recUser`n$recUse2`n$(& $recRes 'tA')`n" 40; $ln3 = Test-SessionLive $mkK
            & $setI "$recUser`n$recUse2`n$(& $recRes 'tA')`n" 300; $ln4 = Test-SessionLive $mkK
            $recSt = '{"type":"call-started","toolUseId":"tA","name":"Bash","input":{}}'
            & $setI "$recUser`n$recUse2`n$recSt`n$(& $recRes 'tA')`n" 20; $ln5 = Test-SessionLive $mkK
            & $setI "$recUser`n$recUse2`n$recSt`n$(& $recRes 'tA')`n" 40; $ln6 = Test-SessionLive $mkK
            Check 'ふつうのタスクでも、固まった・権限の確認待ちのセッションは 30 分、ツールの実行中は longToolMinutes で手放したとみなす' ($ln1.Live -and $ln1.Reason -eq 'stale' -and -not $ln2.Live -and $ln2.Reason -eq 'stale-timeout' -and $ln3.Live -and -not $ln4.Live -and $ln5.Live -and -not $ln6.Live) "$($ln1.Reason) / $($ln2.Reason) / $($ln3.Reason) / $($ln4.Reason) / $($ln5.Reason) / $($ln6.Reason)"
            # 一連: 保つセッションが手を止めたら、自動起動が引き継ぎ（chrome のタスクなら --chrome）、claim で印が移り、前のセッションは閉じてよい
            $markOrig = [IO.File]::ReadAllText($mkW, $utf8)
            $mkSelf = $markOrig | ConvertFrom-Json
            foreach ($kv in @(@('sessionId', 'cw-i'), @('pid', $PID), @('processStart', ''))) { $mkSelf | Add-Member -NotePropertyName $kv[0] -NotePropertyValue $kv[1] -Force }
            [IO.File]::WriteAllText($mkW, ($mkSelf | ConvertTo-Json), $utf8)
            # 自動起動と claim の判定がそろう: 手が止まって間もない間は、自動起動が数えず、claim も止まる。期限を過ぎれば、どちらも通る
            [IO.File]::WriteAllText($fKeep, ($keepOrig -replace '(?m)^status:.*$', 'status: doing'), $utf8)
            Gx $a @('commit', '--allow-empty', '-am', 'stale の試験') | Out-Null; Gx $a @('push') | Out-Null
            $env:CLAUDE_CODE_SESSION_ID = 'cw-new'; $env:CLAUDE_PID = "$PID"
            & $setI $allRes 20
            $hn1 = Run 'a' 'kick.ps1' @('-DryRun', '-SkipSystemChecks'); $hn2 = Run 'a' 'claim.ps1' @('claim', $idW)
            & $setI $allRes 40
            $hn3 = Run 'a' 'kick.ps1' @('-DryRun', '-SkipSystemChecks'); $hn4 = Run 'a' 'claim.ps1' @('claim', $idW)
            Check 'keep_session でないタスクも、自動起動と claim の判定がそろう（stale の間は数えず・止まり、期限を過ぎれば引き継ぐ）' ($hn1.Text -match " 別のセッションが担当=$([regex]::Escape($idW))" -and $hn2.Code -eq 2 -and $hn3.Text -notmatch '別のセッションが担当=' -and $hn4.Code -eq 0 -and (Get-Content $mkW -Raw | ConvertFrom-Json).sessionId -eq 'cw-new') "$($hn1.Text)`n$($hn2.Text)`n$($hn3.Text)`n$($hn4.Text)"
            [IO.File]::WriteAllText($mkW, ($mkSelf | ConvertTo-Json), $utf8)
            $keepText = $keepOrig -replace '(?m)^keep_session:.*$', 'keep_session: true' -replace '(?m)^chrome:.*$', 'chrome: true' -replace '(?m)^status:.*$', 'status: doing'
            [IO.File]::WriteAllText($fKeep, $keepText, $utf8)
            Gx $a @('commit', '-am', 'keep_session の試験') | Out-Null; Gx $a @('push') | Out-Null
            $env:CLAUDE_CODE_SESSION_ID = 'cw-new'; $env:CLAUDE_PID = "$PID"
            & $setI "$recUser`n$recClaim`n$recDone`n" 5
            $hk1 = Run 'a' 'kick.ps1' @('-DryRun', '-SkipSystemChecks')
            $hs1 = (Run 'a' 'status.ps1' @('-Json', '-NoPull')).Text
            $hc1 = Run 'a' 'claim.ps1' @('claim', $idW)
            & $setI "$recUser`n$recClaim`n$recDone`n" 90
            $hk2 = Run 'a' 'kick.ps1' @('-DryRun', '-SkipSystemChecks')
            $hs2 = (Run 'a' 'status.ps1' @('-Json', '-NoPull')).Text
            $env:AUTO_LOOP_HOME = Join-Path $root 'home-a'
            $hd1 = Get-CloseDecision -Config $cfgW -Source kick -SessionIds @('cw-i') -TranscriptPaths @($iFile) -WatchStartedAt (Get-Date).AddMinutes(-90)
            $hc2 = Run 'a' 'claim.ps1' @('claim', $idW)
            $env:AUTO_LOOP_HOME = Join-Path $root 'home-a'
            $hd2 = Get-CloseDecision -Config $cfgW -Source kick -SessionIds @('cw-i') -TranscriptPaths @($iFile) -WatchStartedAt (Get-Date).AddMinutes(-90)
            Check '保つセッションが手を止めて間もない間は、自動起動も claim も引き継がない' ($hk1.Text -match "保つセッションが担当=$([regex]::Escape($idW))" -and $hs1 -match '"keptBySession": true' -and $hc1.Code -eq 2) "$($hk1.Text)`n$($hc1.Text)"
            Check '手を止めて keepIdleMinutes 分を過ぎたら、自動起動がやることに数え（--chrome）、claim で印が移る' ($hk2.Text -match 'KICK work' -and $hk2.Text -match "保つセッションの手が止まった=$([regex]::Escape($idW))" -and $hk2.Text -match "chrome=on（[^）]*$([regex]::Escape($idW))" -and $hs2 -notmatch '"keptBySession": true' -and $hc2.Code -eq 0 -and (Get-Content $mkW -Raw | ConvertFrom-Json).sessionId -eq 'cw-new') "$($hk2.Text)`n$($hc2.Text)"
            Check '前のセッションは、印が移るまで閉じず、移ったら閉じる' (-not $hd1.Close -and $hd1.Reason -match '^keep-session' -and $hd2.Close) "$($hd1.Reason) / $($hd2.Reason)"
            [IO.File]::WriteAllText($fKeep, ([IO.File]::ReadAllText($fKeep, $utf8) -replace '(?m)^keep_session:.*$', 'keep_session:' -replace '(?m)^chrome:.*$', 'chrome:'), $utf8)
            Gx $a @('commit', '-am', 'keep_session の試験の後始末') | Out-Null; Gx $a @('push') | Out-Null
            # 保留の印（auto-resume-global の state/hold）。auto-resume-global が無ければ書かない
            $holdF = Join-Path $arFake 'state/hold/cw-hold.json'
            $hs = Set-SessionHold ([pscustomobject]@{ SessionId = 'cw-hold'; Pid = $PID; ProcessStart = '' }) 'demo' $idW
            $hsOk = (Test-Path $holdF) -and ((Get-Content $holdF -Raw | ConvertFrom-Json).task -eq $idW)
            Remove-SessionHold 'cw-hold'
            Check '保留の印を書き・消す（auto-resume-global の state/hold）' ($hs -and $hsOk -and -not (Test-Path $holdF)) "$hs $hsOk"
            # 再開したセッションの一覧（auto-resume-global の state/running の印。pid が動いているものだけ）
            $h3 = & $newHost; $hostsW += $h3
            $runW = Join-Path $arFake 'state/running'; New-Item -ItemType Directory -Force $runW | Out-Null
            [IO.File]::WriteAllText((Join-Path $runW 'live.json'), (@{ sessionId = 'live'; parentSessionId = 'p0'; pid = $h3.Id; startedAt = (Get-Date).ToString('o') } | ConvertTo-Json), $utf8)
            [IO.File]::WriteAllText((Join-Path $runW 'gone.json'), (@{ sessionId = 'gone'; pid = $h2.Id; startedAt = (Get-Date).ToString('o') } | ConvertTo-Json), $utf8)
            $rsW = @(Get-ResumedSessions $arFake)
            Check '再開したセッションは、印のうち pid が動いているものだけ' ($rsW.Count -eq 1 -and $rsW[0].SessionId -eq 'live' -and $rsW[0].ParentSessionId -eq 'p0') ($rsW | Out-String)
            $kd = Run 'a' 'kick.ps1' @('-DryRun', '-SkipSystemChecks')
            Check 'DryRun で、見張りを付ける再開のセッションを表示する' ($kd.Text -match 'INFO 再開したセッション live') $kd.Text
            # 印の時刻は ConvertFrom-Json で DateTime になる。ISO 8601 に戻して渡し、見張りが引数の誤りで止まらない
            Start-CloseWatch -SessionId 'live' -HostPid $h3.Id -Source resume -ParentSessionId 'p0' -HostStartedAt $rsW[0].StartedAt -IntervalSeconds 1 | Out-Null
            $startedW = $false
            for ($w = 0; $w -lt 100 -and -not $startedW; $w++) { Start-Sleep -Milliseconds 100; $startedW = (Get-Content (Join-Path $root 'home-a/logs/auto-loop.log') -Raw) -match '見張りを始めた: resume session=live' }
            Check '再開の印の時刻を渡しても、見張りが動き始める' ($startedW -and $rsW[0].StartedAt -match '^\d{4}-\d\d-\d\dT' -and (Test-CloseWatchRunning 'live')) $rsW[0].StartedAt
            $kd2 = Run 'a' 'kick.ps1' @('-DryRun', '-SkipSystemChecks')
            Check '見張りが動いていれば、付け直さない' ($kd2.Text -notmatch 'INFO 再開したセッション live') $kd2.Text
            Remove-Item $runW -Recurse -Force
            Remove-Item $kFile, $rFile, $iFile -Force
            Run 'a' 'claim.ps1' @('release', $idW, '-Status', 'done', '-Note', '試験の後始末') | Out-Null
        }
        finally {
            foreach ($h in $hostsW) { if (-not $h.HasExited) { & taskkill.exe /PID $h.Id /T /F 2>&1 | Out-Null } }
            $env:CLAUDE_CODE_SESSION_ID = $oldSidW; $env:CLAUDE_PID = $oldPidW
        }
    }

    Write-Output '11. 手が空いた時のタスク（リモートの無い指令リポジトリ）'
    $c = Join-Path $root 'ctl-c'
    Run 'c' 'new-control-repo.ps1' @('-Path', $c) | Out-Null
    Run 'c' 'install.ps1' @('-NoCopy', '-AgentId', 'pc-c-claude', '-ControlRepoPath', $c) | Out-Null
    $inboxC = Join-Path $c 'inbox.md'
    $st6 = (Run 'c' 'status.ps1' @('-Json')).Text | ConvertFrom-Json
    Check 'ひな形の例は止めてある（定義 0 件・受付 0 件）' (@($st6.idle).Count -eq 0 -and $st6.inbox -eq 0)
    $k6 = Run 'c' 'kick.ps1' @('-DryRun', '-SkipSystemChecks')
    Check '通常のタスクも定義も無ければ idle を起こす判断' ($k6.Text -match 'KICK idle') $k6.Text
    $t0 = [IO.File]::ReadAllText($inboxC, $utf8)
    $t1 = $t0.Replace('### （停止）my-app: 小さなリファクタリング', '### my-app: 小さなリファクタリング')
    [IO.File]::WriteAllText($inboxC, $t1, $utf8)
    $st7 = (Run 'c' 'status.ps1' @('-Json')).Text | ConvertFrom-Json
    $d0 = @($st7.idle)[0]
    Check '定義を読む（案件・段階・間隔）' (@($st7.idle).Count -eq 1 -and $d0.project -eq 'my-app' -and $d0.stage -eq 'implement' -and $d0.intervalDays -eq 1 -and $d0.interval -eq '毎日' -and $d0.due -and $st7.inbox -eq 0) ($st7 | ConvertTo-Json -Depth 5)
    $mark = "範囲: 1 回に PR / MR 1 本（1 つのモジュール・変更 200 行まで）`n最終実施:"
    [IO.File]::WriteAllText($inboxC, $t1.Replace($mark, "$mark $((Get-Date).ToString('yyyy-MM-dd')) 済み"), $utf8)
    $k7 = Run 'c' 'kick.ps1' @('-DryRun', '-SkipSystemChecks')
    Check '間隔の内に実施済みなら見送る' ($k7.Text -match 'SKIP やることが無い') $k7.Text
    [IO.File]::WriteAllText($inboxC, $t1.Replace($mark, "$mark $((Get-Date).AddDays(-8).ToString('yyyy-MM-dd')) 済み"), $utf8)
    $k8 = Run 'c' 'kick.ps1' @('-DryRun', '-SkipSystemChecks')
    Check '間隔を過ぎていれば idle を起こす判断' ($k8.Text -match 'KICK idle') $k8.Text
    [IO.File]::AppendAllText($inboxC, "`n## demo: 急ぎ`n優先: 緊急`n本文`n", $utf8)
    $k9 = Run 'c' 'kick.ps1' @('-DryRun', '-SkipSystemChecks')
    Check '受付に件があれば work（緊急を数える）' ($k9.Text -match 'KICK work' -and $k9.Text -match '受付=1 緊急=1') $k9.Text
    # 冒頭の案内（「この下に足してください」）の直後、「手が空いた時」の節より上に書いた依頼も数える
    $t2 = [IO.File]::ReadAllText($inboxC, $utf8)
    $t3 = $t2.Replace("`n## 手が空いた時に実行するタスク", "`n## demo: 冒頭に書いた依頼`n優先: 高`n本文`n`n## demo: 冒頭に書いた急ぎ`n優先: 緊急`n本文`n`n## 手が空いた時に実行するタスク")
    [IO.File]::WriteAllText($inboxC, $t3, $utf8)
    $st8 = (Run 'c' 'status.ps1' @('-Json')).Text | ConvertFrom-Json
    Check '目印より上に書いた依頼も数える（例の囲みと定義は数えない）' ($st8.inbox -eq 3 -and $st8.inboxUrgent -eq 2 -and @($st8.idle).Count -eq 1) ($st8 | ConvertTo-Json -Depth 5)

    Write-Output '12. 再開の指示の案内（auto-resume-global の設定は一時フォルダ）'
    $l1 = Run 'c' 'install.ps1' @('-NoCopy', '-LinkAutoResume')
    $arj = [IO.File]::ReadAllText((Join-Path $arFake 'config.json'), $utf8) | ConvertFrom-Json
    $n1 = ([regex]::Matches($arj.resumePrompt, '/auto-loop resume')).Count
    Check '前の版の案内を置き換え、無いほうには足す' ($arj.resumePrompt -match '/auto-loop next' -and $n1 -eq 1 -and $arj.rebootResumePrompt -match '/auto-loop next' -and (Get-ChildItem (Join-Path $root 'home-c/state') -Filter 'auto-resume-global.config.*.json').Count -eq 1) $l1.Text
    $l2 = Run 'c' 'install.ps1' @('-NoCopy', '-LinkAutoResume')
    Check '2 回目は何もしない' ($l2.Text -match '案内は入っている')

    Write-Output '13. 配布先とのずれ（比べ方は一時の git で確かめる）'
    $kf = Join-Path $root 'kit-fake'; $sf = Join-Path $root 'skills-fake'
    foreach ($d in @($kf, $sf)) { & git init -q -b main $d; Gx $d @('config', 'user.email', 'smoke@example.invalid') | Out-Null; Gx $d @('config', 'user.name', 'smoke') | Out-Null }
    $put = { param($Base, $Rel, $Text) $p = Join-Path $Base $Rel; New-Item -ItemType Directory -Force (Split-Path -Parent $p) | Out-Null; [IO.File]::WriteAllText($p, $Text, $utf8) }
    foreach ($m in $distMap) {
        $isDir = $m.Name -match 'auto-loop$|scripts$'
        foreach ($pair in @(@($kf, $m.Kit), @($sf, $m.Dist))) { if ($isDir) { & $put $pair[0] "$($pair[1])/a.ps1" "x $($m.Name)" } else { & $put $pair[0] $pair[1] "x $($m.Name)" } }
    }
    & $put $kf 'skills/auto-resume-global/DISTRIBUTION.md' 'not distributed'
    foreach ($d in @($kf, $sf)) { Gx $d @('add', '-A') | Out-Null; Gx $d @('commit', '-q', '-m', 'init') | Out-Null }
    $c1 = Compare-Distribution $kf 'HEAD' $sf 'HEAD'
    Check 'そろっていれば、ずれなし' (@($c1 | Where-Object { -not $_.Same }).Count -eq 0 -and @($c1).Count -eq $distMap.Count + 1) ($c1 | Format-Table | Out-String)
    & $put $kf 'skills/auto-resume-global/scripts/a.ps1' 'changed in kit'
    & $put $sf 'packages/claude-skill-auto-resume-global/skills/auto-resume-global/extra.md' 'only in dist'
    foreach ($d in @($kf, $sf)) { Gx $d @('add', '-A') | Out-Null; Gx $d @('commit', '-q', '-m', 'drift') | Out-Null }
    $c2 = Compare-Distribution $kf 'HEAD' $sf 'HEAD'
    $bad = @($c2 | Where-Object { -not $_.Same } | ForEach-Object Name)
    Check 'キットだけ変えた・配布先にだけ足したものを見つける' ($bad.Count -eq 2 -and ($bad -contains 'auto-resume-global/scripts') -and ($bad -contains 'auto-resume-global の中身（名前）')) ($c2 | Format-Table | Out-String)

    # 実物の配布先（-SkillsRepo か AUTO_LOOP_SKILLS_REPO を渡したときだけ。手元に取得済みの版で比べ、取得はしない）
    if (-not $SkillsRepo) { $SkillsRepo = $env:AUTO_LOOP_SKILLS_REPO }
    $kitDir = Split-Path -Parent $PSScriptRoot
    if (-not $SkillsRepo) { Write-Output '  skip 実物の配布先（-SkillsRepo <yzkn/skills の clone> で比べる）' }
    elseif (-not (Test-Path -LiteralPath (Join-Path $SkillsRepo '.git'))) { Write-Output "  skip 実物の配布先: git の clone ではない（$SkillsRepo）" }
    elseif ((Gx $SkillsRepo @('rev-parse', '--verify', '-q', "$SkillsRef^{commit}")).Code -ne 0) { Write-Output "  skip 実物の配布先: $SkillsRef が無い（-SkillsRef で替える。先に git fetch しておく）" }
    else {
        $c3 = Compare-Distribution $kitDir $KitRef $SkillsRepo $SkillsRef
        foreach ($x in $c3) { Check "配布先とそろっている: $($x.Name)（キット $KitRef / 配布先 $SkillsRef）" $x.Same "キット $($x.KitValue) / 配布先 $($x.DistValue)。キットを直したなら配布先に PR を出す（skills/auto-resume-global/DISTRIBUTION.md）" }
    }

    Write-Output ''
    Write-Output '14. claude の場所（claudePath が無くなったときの探し直し）'
    $kitDir14 = Split-Path -Parent $PSScriptRoot
    $fakeBin = Join-Path $root 'fake-bin'; New-Item -ItemType Directory -Force -Path $fakeBin | Out-Null
    # PATH から探すのは claude という名前のコマンド。Windows では claude.exe、ほかでは実行権限のある claude
    $fakeClaude = Join-Path $fakeBin $(if ($IsWindows) { 'claude.exe' } else { 'claude' }); [IO.File]::WriteAllText($fakeClaude, '')
    if (-not $IsWindows) { & chmod +x $fakeClaude }
    $oldPath = $env:PATH
    foreach ($rel in @('skills/auto-resume-global/scripts/auto-resume.ps1', 'skills/auto-resume-global/scripts/resume-session.ps1')) {
        $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $kitDir14 $rel), [ref]$null, [ref]$null)
        $fn = $ast.Find({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Resolve-ClaudePath' }, $true)
        if (-not $fn) { Check "$rel に Resolve-ClaudePath がある" $false; continue }
        . ([scriptblock]::Create($fn.Extent.Text))
        try {
            $env:PATH = $fakeBin
            $r1 = Resolve-ClaudePath $fakeClaude
            $r2 = Resolve-ClaudePath (Join-Path $root 'gone\claude.exe')
            $env:PATH = Join-Path $root 'empty-bin'
            $r3 = Resolve-ClaudePath (Join-Path $root 'gone\claude.exe')
        } finally { $env:PATH = $oldPath }
        $native = Join-Path $HOME '.local\bin\claude.exe'
        Check "$(Split-Path -Leaf $rel): claudePath があればそれ、無ければ PATH の claude、どちらも無ければネイティブ版の場所か空" ($r1 -eq $fakeClaude -and $r2 -eq $fakeClaude -and ((-not $r3) -or $r3 -eq $native)) "r1=$r1 r2=$r2 r3=$r3"
    }
    $ks = [IO.File]::ReadAllText((Join-Path $kitDir14 'skills/auto-loop/scripts/kick-session.ps1'))
    Check 'kick-session.ps1 もネイティブ版の場所を探す' ($ks -match [regex]::Escape(".local\bin\claude.exe")) ''
}
finally {
    $env:AUTO_LOOP_HOME = $null
    $env:AUTO_LOOP_AUTO_RESUME_HOME = $null; $env:AUTO_LOOP_CLAUDE_PROJECTS = $null
    Write-Output ''
    Write-Output "結果: 成功 $script:pass / 失敗 $script:fail"
    if ($Keep -or $script:fail) { Write-Output "一時フォルダ: $root" }
    else { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
}
if ($script:fail) { exit 1 } else { exit 0 }
