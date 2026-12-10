#requires -Version 7.0
# 猶予の知らせ (usageLimitNote: wrap_up) で止まったセッションの扱いの試験 (偽のセッション記録。-DryRun -NoTask で、何も起動・登録しない)
# pwsh -NoProfile -File tests/auto-resume-wrapup.ps1
param([string]$Scripts = (Join-Path $PSScriptRoot '..\skills\auto-resume-global\scripts'))
$ErrorActionPreference = 'Stop'
$root = Join-Path ([IO.Path]::GetTempPath()) ("wrapup-test-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
$sd = Join-Path $root 'ar'
New-Item -ItemType Directory -Path $sd, (Join-Path $root 'proj\p1'), (Join-Path $root 'state') -Force | Out-Null
Copy-Item (Join-Path $Scripts '*.ps1') $sd
$cwd = Join-Path $root 'cwd'; New-Item -ItemType Directory $cwd | Out-Null
$usage = Join-Path $root 'usage.json'
[ordered]@{ shellPath = (Get-Process -Id $PID).Path; action = 'resume'; sleepOnLimit = $true; permissionMode = 'auto'; fallbackPermissionMode = 'auto'; forkSession = $true
    marginMinutes = 3; fallbackWaitMinutes = 60; maxAgeHours = 192; excludeCwd = @(); usageSnapshotPath = $usage } | ConvertTo-Json | Set-Content (Join-Path $sd 'config.json') -Encoding utf8
$now = [DateTimeOffset]::Now
function T([int]$min) { $now.AddMinutes($min).UtcDateTime.ToString('yyyy-MM-ddTHH:mm:ss.fffZ') }
$script:n = 0
function Rec([string]$sid, [string]$type, [int]$min, [hashtable]$extra) {
    $script:n++
    $r = [ordered]@{ parentUuid = $null; isSidechain = $false; type = $type; uuid = "u$($script:n)"; timestamp = (T $min); sessionId = $sid; entrypoint = 'cli'; cwd = $cwd }
    foreach ($k in $extra.Keys) { $r[$k] = $extra[$k] }
    $r | ConvertTo-Json -Depth 6 -Compress
}
function Session([string]$sid, [int]$stopMin, [string[]]$tailKinds) {
    $l = @(
        (Rec $sid 'user' ($stopMin - 3) @{ message = @{ role = 'user'; content = 'work' } })
        (Rec $sid 'assistant' ($stopMin - 2) @{ message = @{ role = 'assistant'; stop_reason = 'tool_use'; content = @(@{ type = 'tool_use'; id = 't1'; name = 'Bash'; input = @{} }) } })
        (Rec $sid 'user' ($stopMin - 1) @{ message = @{ role = 'user'; content = @(@{ type = 'tool_result'; tool_use_id = 't1'; content = 'ok' }) } })
    )
    foreach ($k in $tailKinds) {
        switch ($k) {
            'wrap' { $l += Rec $sid 'user' ($stopMin - 1) @{ isMeta = $true; usageLimitNote = 'wrap_up'; message = @{ role = 'user'; content = '[Usage limit reached; a short grace allowance remains ...]' } } }
            'end' { $l += Rec $sid 'assistant' $stopMin @{ message = @{ role = 'assistant'; stop_reason = 'end_turn'; content = @(@{ type = 'text'; text = 'limit' }) } } }
            'notify' { $l += Rec $sid 'user' ($stopMin + 1) @{ origin = @{ kind = 'task-notification' }; message = @{ role = 'user'; content = '<task-notification>x</task-notification>' } } }
            'human' { $l += Rec $sid 'user' ($stopMin + 1) @{ message = @{ role = 'user'; content = 'go on' } } }
            'midtool' { $l += Rec $sid 'assistant' $stopMin @{ message = @{ role = 'assistant'; stop_reason = 'tool_use'; content = @(@{ type = 'tool_use'; id = 't2'; name = 'Bash'; input = @{} }) } } }
        }
    }
    [IO.File]::WriteAllText((Join-Path $root "proj\p1\$sid.jsonl"), (($l -join "`n") + "`n"))
}
$ids = @{ A = 'aaaaaaaa-0000-0000-0000-000000000001'; B = 'bbbbbbbb-0000-0000-0000-000000000002'; C = 'cccccccc-0000-0000-0000-000000000003'; D = 'dddddddd-0000-0000-0000-000000000004'; E = 'eeeeeeee-0000-0000-0000-000000000005'; F = 'ffffffff-0000-0000-0000-000000000006'; G = '99999999-0000-0000-0000-000000000007' }
Session $ids.A -5 @('wrap', 'end')                   # 知らせ → 止まった (5 分前)
Session $ids.B -5 @('wrap', 'end', 'human')          # 知らせ → 止まった → 利用者が続けた
Session $ids.C -5 @('wrap', 'end', 'notify')         # 知らせ → 止まった → 通知 (利用者の入力ではない)
Session $ids.D -5 @('end')                           # 知らせなしの普通の終わり
Session $ids.E (-20 * 60) @('wrap', 'end')           # 20 時間前 (古い)
Session $ids.F -5 @('wrap', 'midtool')               # 知らせのあと、まだ作業中
Session $ids.G -120 @('wrap', 'end')                 # 2 時間前
$script:fails = 0
function Check([string]$name, [bool]$ok, [string]$detail) { if ($ok) { "OK  $name" } else { "NG  $name`n$detail"; $script:fails++ } }
function Run { & pwsh -NoProfile -File (Join-Path $sd 'auto-resume.ps1') -DryRun -NoTask -ProjectsDir (Join-Path $root 'proj') -StateDir (Join-Path $root 'state') *>&1 | Out-String }

# 1. 使用率の控え: 5 時間の窓 97%、2 時間後に解除
$reset = $now.AddHours(2).AddSeconds(-$now.Second)
@{ capturedAt = $now.AddMinutes(-4).ToString('o'); fiveHour = @{ usedPercentage = 97.0; resetsAt = $reset.ToString('o') }; sevenDay = @{ usedPercentage = 30.0; resetsAt = $now.AddDays(3).ToString('o') } } | ConvertTo-Json | Set-Content $usage -Encoding utf8
$o = Run
$due = $reset.LocalDateTime.AddMinutes(3).ToString('MM/dd HH:mm')
Check '1A 知らせのあと止まったものを待つ (控えの解除時刻 + 余裕)' ($o -match "待機 $($ids.A) .*five_hour \(wrap_up\) の上限 → $([regex]::Escape($due))") $o
Check '1A スリープの確認を出す' ($o -match "スリープの確認を出す $($ids.A)") $o
Check '1C 通知が後ろに付いても同じ' ($o -match "待機 $($ids.C) ") $o
foreach ($k in 'B', 'D', 'E', 'F') { Check "1$k 対象にしない" ($o -notmatch $ids.$k) $o }
Check '1G 2 時間前のものも待つ (解除前)' ($o -match "待機 $($ids.G) ") $o
Check '1G 30 分を過ぎたものにはスリープの確認を出さない' ($o -notmatch "スリープの確認を出す $($ids.G)") $o

# 2. 控えが無い: 解除時刻なし → 止まった時刻 + fallbackWaitMinutes
Remove-Item $usage
$o = Run
Check '2A 控えが無ければ予備の時刻で待つ (種類 wrap_up)' ($o -match "待機 $($ids.A) \(.*\) wrap_up の上限") $o
Check '2G 予備の時刻を過ぎたものは再開する' ($o -match "再開 $($ids.G) .*wrap_up の上限") $o

# 3. 控えが古い・使用率が低い: 解除時刻を使わない
@{ capturedAt = $now.AddHours(-3).ToString('o'); fiveHour = @{ usedPercentage = 97.0; resetsAt = $reset.ToString('o') } } | ConvertTo-Json | Set-Content $usage -Encoding utf8
$o = Run; Check '3 古い控えは使わない' ($o -match "待機 $($ids.A) \(.*\) wrap_up の上限") $o
@{ capturedAt = $now.ToString('o'); fiveHour = @{ usedPercentage = 40.0; resetsAt = $reset.ToString('o') } } | ConvertTo-Json | Set-Content $usage -Encoding utf8
$o = Run; Check '3 使用率が低い窓は使わない' ($o -match "待機 $($ids.A) \(.*\) wrap_up の上限") $o

# 4. sleep-prompt.ps1 が知らせの止まり方を上限として扱う (DryRun。確認の画面はすぐキャンセル)
@{ capturedAt = $now.ToString('o'); fiveHour = @{ usedPercentage = 97.0; resetsAt = $reset.ToString('o') } } | ConvertTo-Json | Set-Content $usage -Encoding utf8
$o = & pwsh -NoProfile -STA -File (Join-Path $sd 'sleep-prompt.ps1') -TranscriptPath (Join-Path $root "proj\p1\$($ids.A).jsonl") -DryRun -Seconds 2 -WaitRecordSeconds 1 -SimulateClick cancel *>&1 | Out-String
Check '4A sleep-prompt: 知らせの止まり方を上限として扱う' ($o -notmatch '利用上限の記録が無い') $o
$o2 = & pwsh -NoProfile -STA -File (Join-Path $sd 'sleep-prompt.ps1') -TranscriptPath (Join-Path $root "proj\p1\$($ids.D).jsonl") -DryRun -Seconds 2 -WaitRecordSeconds 1 -SimulateClick cancel *>&1 | Out-String
Check '4D sleep-prompt: 普通の終わりではスリープしない' ($o2 -match '利用上限の記録が無い') $o2
'--- sleep-prompt A の出力 ---'; $o

# 5. Stop フックから (-WrapUpOnly): 知らせのあと止まったときだけ確認を出す。それ以外・確認済みは何も書かない
$sp = { param($sid) & pwsh -NoProfile -STA -File (Join-Path $sd 'sleep-prompt.ps1') -TranscriptPath (Join-Path $root "proj\p1\$sid.jsonl") -DryRun -WrapUpOnly -Seconds 2 -WaitRecordSeconds 1 -SimulateClick cancel *>&1 | Out-String }
$o = & $sp $ids.A
Check '5A -WrapUpOnly: 知らせのあと止まったものは確認を出す' ($o -match "猶予の知らせのあと止まった: $($ids.A) \(Stop フック\)") $o
foreach ($k in 'B', 'D', 'F') { $o = & $sp $ids.$k; Check "5$k -WrapUpOnly: 対象でなければ何も書かない" ([string]::IsNullOrWhiteSpace($o)) $o }
$wrapUuid = (Get-Content (Join-Path $root "proj\p1\$($ids.A).jsonl") | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.PSObject.Properties['usageLimitNote'] }).uuid
New-Item -ItemType Directory (Join-Path $sd 'state') -Force | Out-Null
@{ "$($ids.A)/$wrapUuid" = (Get-Date).ToString('o') } | ConvertTo-Json | Set-Content (Join-Path $sd 'state\wrapup-sleep.json') -Encoding utf8
$o = & $sp $ids.A
Check '5A 確認済み (wrapup-sleep.json) なら出さない' ([string]::IsNullOrWhiteSpace($o)) $o
Remove-Item (Join-Path $sd 'state\wrapup-sleep.json')

# 6. sleep-on-limit.ps1 (Stop フック): 記録に知らせが無ければ起動しない。あれば sleep-prompt.ps1 -WrapUpOnly を起動する
#    (起動するシェルを、引数を書き出すだけの .cmd に差し替える。本物の確認・スリープはしない)
$argsOut = Join-Path $root 'launched.txt'
$rec = Join-Path $root 'record.cmd'
[IO.File]::WriteAllText($rec, "@echo %* > `"$argsOut`"`r`n")
$c = Get-Content (Join-Path $sd 'config.json') -Raw | ConvertFrom-Json; $c.shellPath = $rec; $c | ConvertTo-Json | Set-Content (Join-Path $sd 'config.json') -Encoding utf8
$hookIn = { param($sid, $active) [ordered]@{ session_id = $sid; transcript_path = (Join-Path $root "proj\p1\$sid.jsonl"); hook_event_name = 'Stop'; stop_hook_active = [bool]$active } | ConvertTo-Json -Compress }
$launched = { param($json) if (Test-Path $argsOut) { Remove-Item $argsOut }; $json | & pwsh -NoProfile -File (Join-Path $sd 'sleep-on-limit.ps1'); $t = (Get-Date).AddSeconds(5); while (-not (Test-Path $argsOut) -and (Get-Date) -lt $t) { Start-Sleep -Milliseconds 200 }; if (Test-Path $argsOut) { Get-Content $argsOut -Raw } else { $null } }
$a = & $launched (& $hookIn $ids.A $false)
Check '6A Stop: 知らせがあれば sleep-prompt.ps1 -WrapUpOnly を起動する' ($a -match 'sleep-prompt\.ps1' -and $a -match '-WrapUpOnly') "$a"
$a = & $launched (& $hookIn $ids.D $false)
Check '6D Stop: 知らせが無ければ起動しない' ($null -eq $a) "$a"
$a = & $launched (& $hookIn $ids.A $true)
Check '6A Stop: stop_hook_active なら起動しない' ($null -eq $a) "$a"
$a = & $launched (([ordered]@{ session_id = $ids.A; transcript_path = (Join-Path $root "proj\p1\$($ids.A).jsonl"); hook_event_name = 'StopFailure'; error = 'rate_limit' }) | ConvertTo-Json -Compress)
Check '6 StopFailure (rate_limit) は従来どおり起動する (-WrapUpOnly なし)' ($a -match 'sleep-prompt\.ps1' -and $a -notmatch 'WrapUpOnly') "$a"
Remove-Item $root -Recurse -Force
if ($script:fails) { "NG $($script:fails)"; exit 1 } else { 'ALL OK'; exit 0 }
