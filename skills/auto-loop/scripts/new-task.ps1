#requires -Version 7.0
<#
.SYNOPSIS
  タスクファイルを、指令リポジトリの templates/task.md から作る（コミットはしない）。
.DESCRIPTION
  ID は「日付-スラグ」（例 20261115-ui-unify）。連番を使わないので、複数のエージェントが同時に起票しても重ならない。
  作ったあと、本文（依頼の原文・目的と完了条件・計画）を埋めて sync.ps1 で送る。
.EXAMPLE
  pwsh -NoProfile -File new-task.ps1 -Project my-app -Title '動的 UI の不統一を洗い出す' -Slug ui-audit -Stage propose -Source direct
#>
param(
    [Parameter(Mandatory)][string]$Project,
    [Parameter(Mandatory)][string]$Title,
    [string]$Slug = '',
    [ValidateSet('propose', 'implement', 'merge')][string]$Stage = 'propose',
    [ValidateSet('low', 'normal', 'high', 'solo', 'urgent')][string]$Priority = 'normal',   # urgent（緊急）・solo（単独）は利用者が指定したときだけ
    [ValidateSet('inbox', 'direct', 'file', 'idle')][string]$Source = 'direct',     # idle = 手が空いたときの作業
    [string]$Assignee = 'any',
    [string]$Request = '',
    [string]$RequestFile = '',
    [switch]$Chrome,   # Claude in Chrome が要るタスク（chrome: true。自動起動はこのタスクのためのセッションだけ --chrome で起こす）
    [switch]$ComputerUse   # Claude Desktop の Computer use が要るタスク（computer_use: true。自動起動はこのタスクのためにセッションを起こさない）
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib/AutoLoop.psm1') -Force

try { $cfg = Get-LoopConfig } catch { Write-Output "NG $($_.Exception.Message)"; exit 1 }
$repo = [string]$cfg.controlRepoPath
$projDir = Join-Path $repo "projects/$Project"
if (-not (Test-Path -LiteralPath (Join-Path $projDir 'project.md'))) {
    Write-Output "NG 案件がありません: projects/$Project/project.md（templates/project.md を写して作る）"; exit 1
}
$template = Join-Path $repo 'templates/task.md'
if (-not (Test-Path -LiteralPath $template)) { Write-Output "NG ひな形がありません: $template"; exit 1 }

if (-not $Slug) { $Slug = (($Title.ToLowerInvariant() -replace '[^a-z0-9]+', '-').Trim('-')) }
$Slug = (($Slug.ToLowerInvariant() -replace '[^a-z0-9-]+', '-').Trim('-'))
if (-not $Slug) { $Slug = 'task' }
if ($Slug.Length -gt 40) { $Slug = $Slug.Substring(0, 40).Trim('-') }

$base = '{0}-{1}' -f (Get-Date).ToString('yyyyMMdd'), $Slug
# ID の重なりは、全案件の tasks/・archive/ で見る（ID だけで探す道具があるため。20261121-task-id-collision）
$projectsDir = Join-Path $repo 'projects'
function Test-TaskIdUsed([string]$Id) {
    foreach ($d in @(Get-ChildItem -LiteralPath $projectsDir -Directory)) {
        foreach ($sub in @('tasks', 'archive', 'archived')) {
            if (Test-Path -LiteralPath (Join-Path $d.FullName "$sub/$Id.md")) { return $true }
        }
    }
    return $false
}
$id = $base; $n = 2
while (Test-TaskIdUsed $id) { $id = "$base-$n"; $n++ }

if ($RequestFile) { $Request = Read-LoopText $RequestFile }
if (-not $Request) { $Request = '（依頼の原文をここに写す）' }
$now = Get-NowIso
$text = Read-LoopText $template
$map = [ordered]@{ '{{id}}' = $id; '{{title}}' = ($Title -replace '\r?\n', ' '); '{{project}}' = $Project; '{{stage}}' = $Stage
    '{{priority}}' = $Priority; '{{source}}' = $Source; '{{assignee}}' = $Assignee; '{{now}}' = $now; '{{agent}}' = [string]$cfg.agentId; '{{request}}' = $Request.Trim()
}
foreach ($k in $map.Keys) { $text = $text.Replace($k, [string]$map[$k]) }
$text = Set-FrontMatterValue $text 'title' $map['{{title}}']   # 「: 」などを含む件名は囲む（ひな形の囲みの有無によらない）
if ($Chrome) {
    # ひな形に chrome: の行が無い（古い指令リポジトリ）ときは、keep_session: の次（それも無ければ status: の次）に足す
    if ($text -match '(?m)^chrome:.*$') { $text = $text -replace '(?m)^chrome:.*$', 'chrome: true' }
    elseif ($text -match '(?m)^keep_session:.*$') { $text = $text -replace '(?m)^(keep_session:.*)$', "`$1`nchrome: true" }
    else { $text = $text -replace '(?m)^(status:.*)$', "`$1`nchrome: true" }
}
if ($ComputerUse) {
    # ひな形に computer_use: の行が無い（古い指令リポジトリ）ときは、chrome: の次（それも無ければ status: の次）に足す
    if ($text -match '(?m)^computer_use:.*$') { $text = $text -replace '(?m)^computer_use:.*$', 'computer_use: true' }
    elseif ($text -match '(?m)^chrome:.*$') { $text = $text -replace '(?m)^(chrome:.*)$', "`$1`ncomputer_use: true" }
    else { $text = $text -replace '(?m)^(status:.*)$', "`$1`ncomputer_use: true" }
}

New-Item -ItemType Directory -Force (Join-Path $projDir 'tasks') | Out-Null
$path = Join-Path $projDir "tasks/$id.md"
Write-LoopText $path $text
Write-LoopLog 'new-task' "$Project/$id ($Stage, $Source, $Priority)"
Write-Output "OK $id"
Write-Output $path
