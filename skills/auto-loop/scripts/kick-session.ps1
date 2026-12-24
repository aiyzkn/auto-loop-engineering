#requires -Version 7.0
<#
.SYNOPSIS
  kick.ps1 が新しいウィンドウで起動する。指令リポジトリで claude を起動し、/auto-loop next を実行させる。
.DESCRIPTION
  - claude が動いている間は、PC をスリープさせない（終われば解く）
  - 動いている間は state/kick-running.json を置く（kick.ps1 が、二重に起こさないために見る）
  - 見張り（close-watch.ps1。別のプロセス）を付ける。入力待ちが kick.settledCloseMinutes 分続き、担当したタスクが判断待ち・完了などになった、
    または記録が kick.idleCloseMinutes 分のあいだ書かれなければ、claude を終わらせる（どちらも 0 なら付けない）。claude が終わると、このスクリプトも終わり、
    ウィンドウが閉じる。対話のセッションは自分では終わらないので、終わらせないとウィンドウが溜まり、PC も眠れない。
    状態はタスクファイルにあるので、続きは次のセッションが読んで行う
  - claudePath などは auto-resume-global の config.json を使う（無ければ PATH の claude）
#>
param(
    [Parameter(Mandatory)][string]$SessionId,
    [ValidateSet('work', 'idle')][string]$Kind = 'work',
    [ValidatePattern('^$|^\d{8}-[A-Za-z0-9][A-Za-z0-9-]*$')][string]$Task = '',   # 即時実行で指定されたタスク（kick.ps1 -Trigger now）
    # Claude in Chrome: on = --chrome（chrome: true のタスクのために起こす）/ off = --no-chrome / 空 = どちらも付けない（kick.chrome = inherit）
    [ValidateSet('', 'on', 'off')][string]$Chrome = '',
    [string]$ChromeTasks = ''   # on のとき、Chrome が要るタスクの ID（カンマ区切り。指示に書く）
)
$ErrorActionPreference = 'Stop'

# Claude Code の中から起動された場合に引き継いだ、親セッションの環境変数を外す
# （CLAUDE_CODE_CHILD_SESSION が残っていると、子セッションとみなされて記録を保存しない）
foreach ($n in @('CLAUDECODE', 'CLAUDE_PID', 'CLAUDE_CODE_CHILD_SESSION', 'CLAUDE_CODE_SESSION_ID', 'CLAUDE_CODE_BRIDGE_SESSION_ID',
        'CLAUDE_CODE_MESSAGING_SOCKET', 'CLAUDE_CODE_MESSAGING_TOKEN', 'CLAUDE_CODE_SESSION_ATTENDED', 'CLAUDE_CODE_ENTRYPOINT')) {
    Remove-Item -LiteralPath "Env:$n" -ErrorAction SilentlyContinue
}

Import-Module (Join-Path $PSScriptRoot 'lib/AutoLoop.psm1') -Force
$cfg = Get-LoopConfig
$kick = Get-KickConfig $cfg
$utf8 = [Text.UTF8Encoding]::new($false)
$repo = [string]$cfg.controlRepoPath
$arHome = if ($env:AUTO_LOOP_AUTO_RESUME_HOME) { $env:AUTO_LOOP_AUTO_RESUME_HOME } else { Join-Path $HOME '.claude/auto-resume-global' }
$arCfg = $null
try { $arCfg = [IO.File]::ReadAllText((Join-Path $arHome 'config.json'), $utf8) | ConvertFrom-Json } catch { }

$claude = ''
if ($arCfg -and $arCfg.PSObject.Properties['claudePath'] -and $arCfg.claudePath -and (Test-Path -LiteralPath $arCfg.claudePath)) { $claude = [string]$arCfg.claudePath }
else {
    # claudePath が無くなっていたら (WinGet 版からネイティブ版への移行など)、PATH の claude、ネイティブ版の既定の場所の順に探す
    $c = Get-Command claude -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($c) { $claude = $c.Source }
    elseif (Test-Path -LiteralPath (Join-Path $HOME '.local\bin\claude.exe')) { $claude = Join-Path $HOME '.local\bin\claude.exe' }
    if ($claude -and $arCfg -and $arCfg.PSObject.Properties['claudePath'] -and $arCfg.claudePath) { Write-LoopLog 'kick' "auto-resume-global の claudePath ($($arCfg.claudePath)) が無い。$claude を使う（auto-resume-global の install.ps1 を実行し直すと直る）" }
}
if (-not $claude) { Write-LoopLog 'kick' 'claude が見つからない（auto-resume-global の claudePath も PATH も ~\.local\bin も無い）'; Write-Host 'claude が見つかりません'; exit 1 }

# スリープさせない要求（プロセスが持つハンドルに付く。claude が終われば解く）
$power = [IntPtr]::Zero
if ($IsWindows) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
namespace AutoLoopKick {
    public static class Power {
        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        public struct REASON_CONTEXT {
            public uint Version;
            public uint Flags;
            [MarshalAs(UnmanagedType.LPWStr)] public string SimpleReasonString;
        }
        [DllImport("kernel32.dll", SetLastError = true)] public static extern IntPtr PowerCreateRequest(ref REASON_CONTEXT context);
        [DllImport("kernel32.dll", SetLastError = true)] public static extern bool PowerSetRequest(IntPtr handle, int requestType);
        [DllImport("kernel32.dll", SetLastError = true)] public static extern bool PowerClearRequest(IntPtr handle, int requestType);
        [DllImport("kernel32.dll", SetLastError = true)] public static extern bool CloseHandle(IntPtr handle);
        [DllImport("kernel32.dll")] public static extern uint SetThreadExecutionState(uint esFlags);
        public static IntPtr Request(string reason) {
            REASON_CONTEXT c = new REASON_CONTEXT();
            c.Version = 0;
            c.Flags = 1;
            c.SimpleReasonString = reason;
            IntPtr h = PowerCreateRequest(ref c);
            if (h == IntPtr.Zero || h == new IntPtr(-1)) return IntPtr.Zero;
            if (!PowerSetRequest(h, 1)) { CloseHandle(h); return IntPtr.Zero; }
            return h;
        }
        public static void Release(IntPtr h) {
            if (h == IntPtr.Zero) return;
            PowerClearRequest(h, 1);
            CloseHandle(h);
        }
    }
}
'@
    $power = [AutoLoopKick.Power]::Request("auto-loop: 起動時・スリープ解除時に起こしたセッション ($SessionId) が動いている")
    [AutoLoopKick.Power]::SetThreadExecutionState([uint32]'0x80000001') | Out-Null   # ES_CONTINUOUS | ES_SYSTEM_REQUIRED
}

Set-Location -LiteralPath $repo
$Host.UI.RawUI.WindowTitle = "auto-loop $Kind $SessionId"
Write-Host "auto-loop: 起動時・スリープ解除時の確認で、セッションを起こします（$Kind、mode=$($kick.permissionMode)$(if ($Chrome) { "、chrome=$Chrome" })）" -ForegroundColor Cyan
if ($kick.idleCloseMinutes -gt 0) { Write-Host "記録が $($kick.idleCloseMinutes) 分のあいだ書かれなければ、このセッションを終わらせます（状態はタスクファイルに残ります）" -ForegroundColor DarkGray }

$prompt = [string]$kick.prompt
# 指示は短くする。人が見ていないときの決まり（承認が要る操作は書いて待つ・区切りごとに記録・やることが無くなったら止まる）は
# next.md の「人が見ていないとき」、Chrome の確かめ方は start.md の 4 にある。ここには、この起動に固有のことだけを書く
if (-not $prompt) {
    $prompt = 'auto-loop の自動起動です。/auto-loop next を、人が見ていない前提（next.md の「人が見ていないとき」）で実行してください。'
    if ($Kind -eq 'idle') { $prompt += ' 着手できる通常のタスクはありません。手が空いたときの作業（AGENTS.md 7.5）を 1 件だけ行ってください。' }
}
if ($Task) {
    $prompt += " ダッシュボードからタスク $Task の即時実行の依頼があります。優先度の判定より先に、このタスクを再開・着手してください（緊急と承認の境界はいつもどおり）。"
}
if ($Chrome -eq 'on') {
    $prompt += " Claude in Chrome を有効にして起動しました（Chrome が要るタスク: $ChromeTasks）。"
    $chromeState = Start-ChromeIfNeeded $kick   # PC の再起動のあとなど、Chrome が動いていなければ起動する（kick.startChrome）
    Write-Host "Chrome: $chromeState" -ForegroundColor DarkGray
}
elseif ($Chrome -eq 'off') {
    # AGENTS.md「Chrome が要るタスク」が、この一句で Chrome を無効にしたセッションを見分ける
    $prompt += ' Claude in Chrome を無効にして起動しました（chrome: true のタスクは次の自動起動に任せる）。'
}
$claudeArgs = @('--session-id', $SessionId)
if ($Chrome -eq 'on') { $claudeArgs += '--chrome' } elseif ($Chrome -eq 'off') { $claudeArgs += '--no-chrome' }
if ($kick.remoteControl) { $claudeArgs += @('--remote-control', "auto-loop ($(if ($Task) { "即時実行 $Task" } elseif ($Kind -eq 'idle') { '手が空いたとき' } else { '自動起動' }) $(Get-Date -Format 'MM/dd HH:mm'))") }
$claudeArgs += @('--permission-mode', [string]$kick.permissionMode, $prompt)

$runFile = Join-Path (Get-LoopHome) 'state/kick-running.json'
[IO.File]::WriteAllText($runFile, ([ordered]@{ sessionId = $SessionId; kind = $Kind; task = $Task; pid = $PID; startedAt = (Get-NowIso) } | ConvertTo-Json), $utf8)
Write-LoopLog 'kick' "セッションを起動: $Kind session=$SessionId pid=$PID"

# 判断待ち・完了になった・記録が書かれなくなったら終わらせる見張り（close-watch.ps1。別のプロセスで、ウィンドウを出さない）
if ($IsWindows -and ($kick.settledCloseMinutes -gt 0 -or $kick.idleCloseMinutes -gt 0)) {
    try { Start-CloseWatch -SessionId $SessionId -HostPid $PID -Source kick -HostStartedAt (Get-NowIso) | Out-Null }
    catch { Write-LoopLog 'kick' "見張りを起動できなかった: $($_.Exception.Message)" }
}

$code = $null
try {
    & $claude @claudeArgs
    $code = $LASTEXITCODE
}
finally {
    # 並列数を上げている間は、あとから起きたセッションが印を書き換えている。自分の印だけを消す
    $mark = try { [IO.File]::ReadAllText($runFile, $utf8) | ConvertFrom-Json } catch { $null }
    if (-not $mark -or [string]$mark.sessionId -eq $SessionId) { Remove-Item -LiteralPath $runFile -Force -ErrorAction SilentlyContinue }
    if ($IsWindows) {
        [AutoLoopKick.Power]::Release($power)
        [AutoLoopKick.Power]::SetThreadExecutionState([uint32]'0x80000000') | Out-Null
    }
    Write-LoopLog 'kick' "セッションが終わった: session=$SessionId 終了コード=$code（見張りが終わらせたときは、理由が close-watch の行にある）"
}
