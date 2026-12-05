#requires -Version 7.0
<#
.SYNOPSIS
  指定した分だけ、PC がスリープしないようにする（kick-poll.ps1 が、作業中のセッションがあるときに、ウィンドウを出さずに起動する）。
.DESCRIPTION
  Claude Code のセッションは、作業中でも Windows のスリープを止めない。スリープ解除タイマーで起こされた PC（無人の復帰）は、
  利用者の操作が無いと、スリープを止める要求が無くなった直後にまたスリープする（無人のスリープのタイムアウト。既定 2 分）。
  auto-resume-global の resume-session.ps1・kick-session.ps1 は、自分が起こしたセッションの間だけ止めるので、それが終わると、
  ほかのセッション（keep_session のタスクのセッション、手で開いたセッション）が作業中でも眠る（2026-12-05 15:14 の実例。20261205-loopkit-check-sleep-timing）。
  kick-poll.ps1 が見回り（kick.pollMinutes 分ごと）のたびに、作業中のセッションがあれば、このスクリプトを数分ぶん起動し直す。
  同時に 1 つだけ。後から起動されたほうが前のものを止めて置き換えるので、見回りが続く限り切れ目なく延びる。
  作業中のセッションが無くなれば、最後に起動した分が過ぎたところで抑止が解ける（上限の解除待ちのスリープ〈auto-resume-global〉は妨げない）。
  画面は消えてよい（ES_DISPLAY_REQUIRED は使わない）。
.PARAMETER Minutes
  起こしておく分（1〜240）。
.EXAMPLE
  pwsh -NoProfile -File hold-awake.ps1 -Minutes 8
#>
param([ValidateRange(1, 240)][int]$Minutes = 8)
$ErrorActionPreference = 'Stop'

Add-Type -Namespace AutoLoopHoldAwake -Name Power -MemberDefinition '[DllImport("kernel32.dll")] public static extern uint SetThreadExecutionState(uint esFlags);'
# 前のプロセスを止める前に、自分の抑止をかける（止めてから かけると、その一瞬に無人のスリープに入ることがある。
# 2026-12-05 15:14 は、抑止が解けた 1 秒後に眠った）
[AutoLoopHoldAwake.Power]::SetThreadExecutionState([uint32]'0x80000001') | Out-Null   # ES_CONTINUOUS | ES_SYSTEM_REQUIRED
$mutex = New-Object Threading.Mutex($false, 'Local\AutoLoop-HoldAwake')
$owned = $false
try {
    try { $owned = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $owned = $true }
    if (-not $owned) {
        $others = Get-CimInstance Win32_Process -Filter "Name like 'p%sh%.exe'" | Where-Object { $_.CommandLine -like '*hold-awake.ps1*' -and $_.ProcessId -ne $PID }
        foreach ($p in $others) { Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue }
        try { $owned = $mutex.WaitOne(5000) } catch [Threading.AbandonedMutexException] { $owned = $true }   # 止めたプロセスが持っていた
        if (-not $owned) { exit 0 }
    }
    Start-Sleep -Seconds ($Minutes * 60)
}
finally {
    [AutoLoopHoldAwake.Power]::SetThreadExecutionState([uint32]'0x80000000') | Out-Null   # 抑止を解く
    if ($owned) { $mutex.ReleaseMutex() }
}
