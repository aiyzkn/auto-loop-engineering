<#
.SYNOPSIS
  Claude Code の StopFailure フック (matcher: rate_limit) と Stop フックから呼ばれる。利用上限で止まったら、確認のうえ Windows をスリープする。
  Stop: 上限の手前の猶予の知らせ (usageLimitNote: wrap_up) を受けて Claude が自分でターンを終えたとき (上限のエラーも StopFailure も出ない)。
  ターンが終わるたびに呼ばれるので、セッション記録の末尾 (256 KB) に知らせが無ければ何もせずに終わる。あれば sleep-prompt.ps1 -WrapUpOnly
  (知らせのあと止まったときだけ確認を出す。それ以外は何も書かずに終わる)。
.DESCRIPTION
  Claude Code を待たせないよう、確認 (sleep-prompt.ps1) を別のプロセスで起動して、すぐに終わる。
  一時的な 429 (利用上限でないもの) でも error は rate_limit になるため、利用上限かどうかは sleep-prompt.ps1 がセッション記録で確かめる。
  標準入力: フックの JSON ({ session_id, transcript_path, cwd, hook_event_name, error, error_details, last_assistant_message })
  config.json の sleepOnLimit が true のときだけ動く (install.ps1 -EnableSleepOnLimit)。disabled ファイルがあれば何もしない。
#>
$ErrorActionPreference = 'Stop'
$Root = $PSScriptRoot
try {
    if (Test-Path (Join-Path $Root 'disabled')) { exit 0 }
    $cfg = Get-Content (Join-Path $Root 'config.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    if (-not ($cfg.PSObject.Properties['sleepOnLimit'] -and $cfg.sleepOnLimit)) { exit 0 }
    $hook = [Console]::In.ReadToEnd() | ConvertFrom-Json
    if (-not $hook.transcript_path) { exit 0 }
    $extra = @()
    if ($hook.PSObject.Properties['hook_event_name'] -and $hook.hook_event_name -eq 'Stop') {
        if ($hook.PSObject.Properties['stop_hook_active'] -and $hook.stop_hook_active) { exit 0 }
        if (-not (Test-Path -LiteralPath $hook.transcript_path)) { exit 0 }
        $fs = [IO.FileStream]::new($hook.transcript_path, [IO.FileMode]::Open, [IO.FileAccess]::Read, ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
        try {
            $start = [math]::Max([long]0, $fs.Length - 256KB)
            [void]$fs.Seek($start, [IO.SeekOrigin]::Begin)
            $buf = [byte[]]::new([int]($fs.Length - $start))
            $n = 0
            while ($n -lt $buf.Length) { $k = $fs.Read($buf, $n, $buf.Length - $n); if ($k -le 0) { break }; $n += $k }
        } finally { $fs.Dispose() }
        if (-not [Text.Encoding]::UTF8.GetString($buf, 0, $n).Contains('"usageLimitNote":"wrap_up"')) { exit 0 }
        $extra = @('-WrapUpOnly', '-WaitRecordSeconds', '5')
    }
    elseif ($hook.error -ne 'rate_limit') { exit 0 }
    $quote = { param($s) if ($s -match '[\s"]') { '"' + ($s -replace '"', '\"') + '"' } else { $s } }
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-STA', '-WindowStyle', 'Hidden',
        '-File', (Join-Path $Root 'sleep-prompt.ps1'), '-TranscriptPath', $hook.transcript_path) + $extra | ForEach-Object { & $quote $_ }
    Start-Process -FilePath $cfg.shellPath -ArgumentList $argList -WindowStyle Hidden
}
catch {
    # フックの失敗で Claude Code を妨げない (StopFailure の終了コードは無視されるが、念のため 0 で終わる)
}
exit 0
