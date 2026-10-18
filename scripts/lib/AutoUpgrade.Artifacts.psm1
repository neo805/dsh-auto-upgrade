#requires -Version 7.0
<#
.SYNOPSIS
    Artifact writers: profile snapshots, scan reports, and the root entry file.

.DESCRIPTION
    Every function here writes only inside the paths the caller passes. Snapshots are
    file copies plus a hash manifest — no git, no archive dependency, so the workflow
    keeps working on machines without git installed.
#>

Set-StrictMode -Version Latest

Import-Module (Join-Path $PSScriptRoot 'AutoUpgrade.Core.psm1')

$script:MaxSnapshotFileBytes = 1MB
# Only live configuration is worth snapshotting. Profiles accumulate hand-made
# `*.bak-*` copies and runtime ledgers; capturing them would bloat snapshots and make
# a restore resurrect stale backups.
$script:ManifestFileNames = @(
    'package.json'
    'cordis.patch.yml'
    'cordis.yml'
    'pnpm-workspace.yaml'
    'pnpm-lock.yaml'
    'settings.yaml'
    'compatibility.json'
)
# Literal placeholder used in generated documents; never expand the real home into them.
$script:HomePlaceholder = '$DSH_HOME'

function New-ProfileSnapshot {
    <#
    .SYNOPSIS  Copy the profile's manifest files into a snapshot dir and write manifest.json.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$DshHome,
        [Parameter(Mandatory = $true)][string]$Profile,
        [Parameter(Mandatory = $true)][string]$SnapshotRoot,
        [Parameter(Mandatory = $true)][string]$Now,
        [AllowNull()][string]$DshVersion
    )

    $profileDir = Join-Path $DshHome (Join-Path 'profiles' $Profile)
    if (-not (Test-Path -LiteralPath $profileDir)) {
        throw "snapshot: profile directory not found: $Profile"
    }

    $files = @(Get-ChildItem -LiteralPath $profileDir -File |
        Where-Object { $_.Length -le $script:MaxSnapshotFileBytes -and $script:ManifestFileNames -contains $_.Name } |
        Sort-Object Name)

    $entries = @(foreach ($file in $files) {
            [ordered]@{
                path = $file.Name
                size = $file.Length
                hash = Get-FileHashHex -Path $file.FullName
            }
        })

    $core = [ordered]@{ profile = $Profile; files = $entries }
    $id = New-SnapshotId -Profile $Profile -Now $Now -ManifestJson (ConvertTo-CanonicalJson -Value $core)
    $snapshotDir = Join-Path $SnapshotRoot $id
    $filesDir = Join-Path $snapshotDir 'files'
    New-Item -ItemType Directory -Force -Path $filesDir | Out-Null

    foreach ($file in $files) {
        Copy-Item -LiteralPath $file.FullName -Destination (Join-Path $filesDir $file.Name) -Force
    }

    $manifest = [ordered]@{
        schemaVersion = 1
        snapshotId    = $id
        createdAt     = $Now
        profile       = $Profile
        dshVersion    = $DshVersion
        files         = $entries
    }
    Write-TextAtomic -Path (Join-Path $snapshotDir 'manifest.json') -Text ((ConvertTo-CanonicalJson -Value $manifest) + "`n")

    return [pscustomobject]@{
        id      = $id
        path    = $snapshotDir
        fileCount = $files.Count
        manifest = $manifest
    }
}

function Test-SnapshotIntegrity {
    param([Parameter(Mandatory = $true)][string]$SnapshotDir)

    $manifestPath = Join-Path $SnapshotDir 'manifest.json'
    if (-not (Test-Path -LiteralPath $manifestPath)) {
        return [pscustomobject]@{ ok = $false; checked = 0; mismatches = @('manifest.json missing') }
    }
    $manifest = Get-JsonFile -Path $manifestPath
    $bad = [System.Collections.Generic.List[string]]::new()
    $checked = 0
    foreach ($entry in $manifest.files) {
        $file = Join-Path (Join-Path $SnapshotDir 'files') $entry.path
        if (-not (Test-Path -LiteralPath $file)) { $bad.Add("$($entry.path): missing"); continue }
        $checked++
        if ((Get-FileHashHex -Path $file) -ne $entry.hash) { $bad.Add("$($entry.path): hash mismatch") }
    }
    return [pscustomobject]@{ ok = ($bad.Count -eq 0); checked = $checked; mismatches = $bad.ToArray() }
}

function Write-ScanReport {
    <#
    .SYNOPSIS  Render the scan result as Markdown (three sections, always).
    #>
    param(
        [Parameter(Mandatory = $true)]$Result,
        [Parameter(Mandatory = $true)][string]$Path
    )

    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add("# 扫描报告 · $($Result.generatedAt)")
    $lines.Add('')
    $lines.Add("- DSH 版本：``$($Result.dsh.version)``（$($Result.dsh.source)）")
    $lines.Add("- 工具：git=$(if ($Result.tooling.git) { 'available' } else { 'unavailable' })，online=$(if ($Result.tooling.online) { 'yes' } else { 'no' })")
    $lines.Add('- 数据目录：`$DSH_HOME/auto-upgrade`')
    $lines.Add('')

    $lines.Add('## 1. 插件状态')
    $lines.Add('')
    foreach ($profileName in $Result.profiles.Keys) {
        $profile = $Result.profiles[$profileName]
        $lines.Add("### $profileName")
        $lines.Add('')
        $snapshotId = if ($profile.Contains('snapshot') -and $profile['snapshot']) { $profile['snapshot']['id'] } else { 'skipped (-NoSnapshot)' }
        $undeclared = @($profile['dependencies'] | Where-Object { $_['gate'] -eq 'unknown' }).Count
        $lines.Add("闸门：dump-default exit=$($profile.gate.dumpDefaultExit)，警告 $($profile.gate.warnings) 条；快照 ``$snapshotId``")
        if ($profile.gate.Contains('note') -and $profile.gate['note']) {
            $lines.Add("闸门说明：$($profile.gate['note'])")
        }
        if ($undeclared -gt 0) {
            $lines.Add("未声明兼容范围：$undeclared 项（无 engines/peer 声明，不构成风险，仅记录）")
        }
        $lines.Add('')
        if (-not $profile.dependencies -or $profile.dependencies.Count -eq 0) {
            $lines.Add('（该 profile 无依赖记录）')
            $lines.Add('')
            continue
        }
        $lines.Add('| 插件 | 来源 | 现值 | 声明 | 闸门 | 结论 |')
        $lines.Add('|---|---|---|---|---|---|')
        foreach ($dep in $profile.dependencies) {
            $version = if ($dep.installed) { $dep.installed } else { '（未安装）' }
            $lines.Add("| ``$($dep.name)`` | $($dep.kind) | $version | ``$($dep.spec)`` | $($dep.gate) | $($dep.decision) |")
        }
        $lines.Add('')
    }

    $lines.Add('## 2. 功能变化')
    $lines.Add('')
    $lines.Add('本次为只读扫描：只比较声明与安装状态，不执行任何插件调用。真实功能 diff 在 apply 报告里。')
    $lines.Add('')

    $lines.Add('## 3. 待决事项')
    $lines.Add('')
    if (-not $Result.pending -or $Result.pending.Count -eq 0) {
        $lines.Add('（无）')
    } else {
        foreach ($item in $Result.pending) {
            $lines.Add("- **$($item.item)**：$($item.why)")
            foreach ($note in $item.options) { $lines.Add("  - 可选：$note") }
        }
    }
    $lines.Add('')
    $lines.Add("---")
    $lines.Add("证据：``$($Result.evidenceRoot)`` · 扫描耗时 $($Result.durationMs) ms")

    Write-TextAtomic -Path $Path -Text (($lines -join "`n") + "`n")
}

function Set-AutoUpgradeEntryFile {
    <#
    .SYNOPSIS  Rewrite $DSH_HOME/AUTO-UPGRADE-START-HERE.md — the four answers, no DSH needed.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$DshHome,
        [Parameter(Mandatory = $true)][string]$Phase,
        [Parameter(Mandatory = $true)][string]$Summary,
        [Parameter(Mandatory = $true)][string]$ProductionState,
        [Parameter(Mandatory = $true)][string]$RecoveryCommand,
        [Parameter(Mandatory = $true)][string]$Evidence,
        [Parameter(Mandatory = $true)][string]$Now
    )

    $text = @"
# DSH 自动升级 · 当前状态

更新时间：$Now
阶段：$Phase

## 1. 现在到哪一步了
$Summary

## 2. 生产面状态
$ProductionState

## 3. 一条恢复命令
``````powershell
$RecoveryCommand
``````

## 4. 证据在哪
$Evidence

---
**交给第三方 Agent 时**：把本文件 + $($script:HomePlaceholder)/auto-upgrade/journal.jsonl 末 50 行 +
reports/ 里最新一份报告一起给它。**先别重启 DSH**，让它先读 journal 判断停在哪一步。

> 本文件由 dsh-auto-upgrade 维护；它不依赖 DSH 能否启动，纯文件即可读。
"@
    # Strip the accidental extra blank line introduced by the heredoc on some editors.
    Write-TextAtomic -Path (Join-Path $DshHome 'AUTO-UPGRADE-START-HERE.md') -Text $text
}

Export-ModuleMember -Function @(
    'New-ProfileSnapshot'
    'Test-SnapshotIntegrity'
    'Write-ScanReport'
    'Set-AutoUpgradeEntryFile'
)
