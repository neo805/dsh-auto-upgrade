#requires -Version 7.0
<#
.SYNOPSIS
    Read-only scan of installed DSH profiles.

.DESCRIPTION
    Answers, without changing anything: what is installed, where each dependency comes
    from, whether the declared engine/peer ranges still cover the running host, and
    which items need a human decision. It never installs, never edits a profile and
    never calls a model.

    Side effects are confined to `$DSH_HOME/auto-upgrade/` plus the root entry file
    `$DSH_HOME/AUTO-UPGRADE-START-HERE.md`.

.PARAMETER Online
    Opt-in network lookups (npm dist-tags). Off by default so a scan stays fast and
    works on an air-gapped machine.

.PARAMETER NoSnapshot
    Skip the profile snapshot (useful for a quick look; the report marks it).

.EXAMPLE
    pwsh -File Invoke-AutoUpgradeScan.ps1 -Profiles web
#>
[CmdletBinding()]
param(
    [string]$DshHome,
    [string[]]$Profiles = @('web', 'desktop'),
    [switch]$Online,
    [switch]$NoSnapshot,
    [string]$OutputPath
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib\AutoUpgrade.Core.psm1')
Import-Module (Join-Path $PSScriptRoot 'lib\AutoUpgrade.Artifacts.psm1')

$script:TagCache = @{}

function Invoke-DumpGate {
    param([Parameter(Mandatory = $true)][string]$ProfileName)

    $cmd = Get-Command dsh -ErrorAction SilentlyContinue
    if ($null -eq $cmd) {
        return [pscustomobject]@{ exit = $null; warnings = $null; note = 'dsh not on PATH' }
    }
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $output = & $cmd.Source --profile $ProfileName --dump-default-config 2>&1 | Out-String
        $code = $LASTEXITCODE
    } catch {
        return [pscustomobject]@{ exit = $null; warnings = $null; note = "dump failed: $($_.Exception.Message)" }
    } finally {
        $ErrorActionPreference = $previous
    }
    $warnings = [regex]::Matches($output, 'patch:\s*entry\s+\S+\s+not found').Count
    $note = $null
    if ($code -ne 0) {
        # A nonzero exit is data, not a crash: the desktop profile, for instance, is
        # refused by the CLI ("managed exclusively by the Electron application").
        $firstLine = ($output -split "`n" | Where-Object { $_.Trim() -ne '' } | Select-Object -First 1)
        if ($firstLine) { $note = $firstLine.Trim() }
    }
    return [pscustomobject]@{ exit = $code; warnings = $warnings; note = $note }
}

function Get-NpmDistTags {
    param([Parameter(Mandatory = $true)][string]$Package)

    if ($script:TagCache.ContainsKey($Package)) { return $script:TagCache[$Package] }
    $encoded = $Package -replace '/', '%2F'
    $uri = "https://registry.npmjs.org/-/package/$encoded/dist-tags"
    $tags = $null
    try { $tags = Invoke-RestMethod -Uri $uri -TimeoutSec 8 -ErrorAction Stop } catch { $tags = $null }
    $script:TagCache[$Package] = $tags
    return $tags
}

function Get-HighestTagVersion {
    param([AllowNull()]$Tags)

    if ($null -eq $Tags) { return $null }
    $best = $null
    foreach ($value in $Tags.PSObject.Properties.Value) {
        $candidate = [string]$value
        if ($null -eq (ConvertTo-SemVer -Version $candidate)) { continue }
        if ($null -eq $best -or (Compare-SemVer -Left $candidate -Right $best) -gt 0) { $best = $candidate }
    }
    return $best
}

$started = Get-Date
$now = $started.ToString('o')
$stamp = $started.ToString('yyyyMMdd-HHmmss')
$resolvedHome = Resolve-DshHome -Override $DshHome

# `pwsh -File ... -Profiles web,desktop` arrives as one comma-joined string, so normalize here.
$profileList = @($Profiles |
    ForEach-Object { "$_" -split ',' } |
    ForEach-Object { $_.Trim() } |
    Where-Object { $_ -ne '' } |
    Select-Object -Unique)
if ($profileList.Count -eq 0) { $profileList = @('web', 'desktop') }

$dataDir = Join-Path $resolvedHome 'auto-upgrade'
$reportsDir = Join-Path $dataDir 'reports'
$baselineDir = Join-Path $dataDir 'baseline'
$snapshotRoot = Join-Path $dataDir 'snapshots'
$journalPath = Join-Path $dataDir 'journal.jsonl'
$statePath = Join-Path $dataDir 'state.json'
$lockPath = Join-Path $dataDir 'locks\upgrade.lock'
New-Item -ItemType Directory -Force -Path $reportsDir, $baselineDir, $snapshotRoot | Out-Null

$lock = Enter-AutoUpgradeLock -Path $lockPath
if ($null -eq $lock) {
    $busy = [ordered]@{
        ok          = $true
        phase       = 'SCANNING'
        generatedAt = $now
        skipped     = 'locked'
        message     = 'another transaction holds the lock'
    }
    $json = ConvertTo-Json -InputObject $busy -Compress -Depth 6
    if ($OutputPath) { Write-TextAtomic -Path $OutputPath -Text ($json + "`n") }
    Write-Output $json
    exit 0
}

try {
    Add-JournalEntry -Path $journalPath -Phase 'SCANNING' -Target ($profileList -join ',') -Op 'scan.start' -Ok $true

    $dsh = Get-DshVersion -DshHome $resolvedHome
    $gitAvailable = $null -ne (Get-Command git -ErrorAction SilentlyContinue)
    $profilesResult = [ordered]@{}
    $pending = [System.Collections.Generic.List[object]]::new()
    $scanned = 0

    foreach ($profileName in $profileList) {
        $profileDir = Join-Path $resolvedHome (Join-Path 'profiles' $profileName)
        $manifestPath = Join-Path $profileDir 'package.json'
        if (-not (Test-Path -LiteralPath $manifestPath)) { continue }
        $scanned++

        $gate = Invoke-DumpGate -ProfileName $profileName
        $deps = @(Get-ProfileDependencies -DshHome $resolvedHome -Profile $profileName)
        $enriched = [System.Collections.Generic.List[object]]::new()

        foreach ($dep in $deps) {
            $compat = Test-PluginCompatibility -Dependency $dep -DshVersion $dsh.version
            $latest = $null
            $updateAvailable = $false

            if ($Online -and $dep.kind -eq 'npm' -and $dep.installed) {
                $tags = Get-NpmDistTags -Package $dep.name
                if ($null -ne $tags -and $tags.PSObject.Properties.Name -contains 'latest') {
                    $latest = [string]$tags.latest
                    if ($null -ne (ConvertTo-SemVer -Version $latest) -and $null -ne (ConvertTo-SemVer -Version $dep.installed)) {
                        $updateAvailable = (Compare-SemVer -Left $dep.installed -Right $latest) -lt 0
                    }
                }
            }

            $decision = switch ($compat.gate) {
                'ok' { if ($updateAvailable) { 'upgrade-available' } else { 'hold' } }
                'version-mismatch' { 'pending' }
                'broken' { 'pending' }
                # No declaration is a normal state, not a defect: report it, do not queue it.
                default { 'hold' }
            }

            $entry = [ordered]@{
                name            = $dep.name
                spec            = $dep.spec
                kind            = $dep.kind
                installed       = $dep.installed
                engines         = $dep.engines
                latest          = $latest
                updateAvailable = $updateAvailable
                gate            = $compat.gate
                reasons         = @($compat.reasons)
                decision        = $decision
            }
            $enriched.Add($entry)

            if ($compat.gate -eq 'version-mismatch' -or $compat.gate -eq 'broken') {
                $all = @($compat.reasons)
                $why = if ($all.Count -le 3) { $all -join '; ' } else { ($all[0..2] -join '; ') + " (+$($all.Count - 3) more)" }
                $pending.Add([ordered]@{
                        item    = "$profileName/$($dep.name)"
                        why     = $why
                        options = @('等上游适配后重试', '开版本豁免并进候选实测（需证据）', '保持现状')
                    })
            } elseif ($updateAvailable) {
                $pending.Add([ordered]@{
                        item    = "$profileName/$($dep.name)"
                        why     = "installed $($dep.installed), latest $latest"
                        options = @('进候选做 A/B', '暂钉当前版本')
                    })
            }
        }

        $snapshot = $null
        if (-not $NoSnapshot) {
            $snapshot = New-ProfileSnapshot -DshHome $resolvedHome -Profile $profileName -SnapshotRoot $snapshotRoot -Now $now -DshVersion $dsh.version
        }

        $profileResult = [ordered]@{
            gate         = [ordered]@{ dumpDefaultExit = $gate.exit; warnings = $gate.warnings; note = $gate.note }
            snapshot     = if ($snapshot) { [ordered]@{ id = $snapshot.id; path = $snapshot.path; files = $snapshot.fileCount } } else { $null }
            dependencies = @($enriched)
        }
        $profilesResult[$profileName] = $profileResult

        $baseline = [ordered]@{
            schemaVersion = 1
            generatedAt   = $now
            profile       = $profileName
            dshVersion    = $dsh.version
            gate          = $profileResult.gate
            snapshot      = $profileResult.snapshot
            dependencies  = @($enriched)
        }
        Write-TextAtomic -Path (Join-Path $baselineDir "$profileName-$stamp.json") -Text ((ConvertTo-CanonicalJson -Value $baseline) + "`n")
    }

    # Core update check (only when online; never on by default).
    if ($Online) {
        $coreTags = Get-NpmDistTags -Package '@deepseek-ai/dsh'
        $coreLatest = Get-HighestTagVersion -Tags $coreTags
        if ($coreLatest -and $dsh.version -and (Compare-SemVer -Left $dsh.version -Right $coreLatest) -lt 0) {
            $pending.Add([ordered]@{
                    item    = 'DSH core'
                    why     = "running $($dsh.version), highest dist-tag $coreLatest"
                    options = @('走单端候选路线', '等稳定窗口再升')
                })
        }
    }

    $durationMs = [int]((Get-Date) - $started).TotalMilliseconds
    $result = [ordered]@{
        ok           = ($scanned -gt 0)
        phase        = 'SCANNED'
        generatedAt  = $now
        mode         = 'scan'
        dsh          = [ordered]@{ version = $dsh.version; source = $dsh.source }
        tooling      = [ordered]@{ git = $gitAvailable; online = [bool]$Online }
        profiles     = $profilesResult
        pending      = @($pending)
        evidenceRoot = '$DSH_HOME/auto-upgrade'
        durationMs   = $durationMs
    }

    $reportJson = Join-Path $reportsDir "$stamp-scan.json"
    $reportMd = Join-Path $reportsDir "$stamp-scan.md"
    Write-TextAtomic -Path $reportJson -Text ((ConvertTo-CanonicalJson -Value $result) + "`n")
    Write-ScanReport -Result ([pscustomobject]$result) -Path $reportMd

    $state = [ordered]@{
        schemaVersion = 1
        phase         = 'IDLE'
        lastScan      = $now
        lastReport    = $reportMd
        lastScanOk    = $result.ok
        profile       = $profileList
    }
    Write-TextAtomic -Path $statePath -Text ((ConvertTo-CanonicalJson -Value $state) + "`n")

    Set-AutoUpgradeEntryFile -DshHome $resolvedHome -Phase 'IDLE（只读扫描完成）' `
        -Summary "已扫描 $scanned 个 profile，共 $(@($pending).Count) 条待决事项。没有执行任何安装或切换。" `
        -ProductionState '未动。本阶段只读：只读 package.json / node_modules 元数据、跑 --dump-default-config、复制快照。' `
        -RecoveryCommand "pwsh -File `$DSH_HOME\auto-upgrade\scripts\Invoke-AutoUpgradeScan.ps1 -Profiles $($profileList -join ',')" `
        -Evidence ('- 报告：$DSH_HOME/auto-upgrade/reports/' + $stamp + '-scan.md' + "`n" + '- 快照：$DSH_HOME/auto-upgrade/snapshots/' + "`n" + '- 事务日志：$DSH_HOME/auto-upgrade/journal.jsonl') `
        -Now $now

    Add-JournalEntry -Path $journalPath -Phase 'SCANNED' -Target ($profileList -join ',') -Op 'scan.end' -Ok $true -Detail ([ordered]@{ profiles = $scanned; pending = @($pending).Count; durationMs = $durationMs })

    $summary = [ordered]@{
        ok          = $result.ok
        phase       = 'SCANNED'
        generatedAt = $now
        dsh         = $dsh.version
        profiles    = @($profilesResult.Keys)
        pending     = @($pending).Count
        report      = $reportMd
        durationMs  = $durationMs
    }
    $json = ConvertTo-Json -InputObject $summary -Compress -Depth 6
    if ($OutputPath) { Write-TextAtomic -Path $OutputPath -Text ($json + "`n") }
    Write-Output $json
    exit 0
} catch {
    $message = $_.Exception.Message
    Add-JournalEntry -Path $journalPath -Phase 'SCANNING' -Target ($profileList -join ',') -Op 'scan.error' -Ok $false -Detail @{ error = $message }
    $failure = [ordered]@{ ok = $false; phase = 'SCANNING'; error = $message }
    Write-Output (ConvertTo-Json -InputObject $failure -Compress -Depth 4)
    exit 1
} finally {
    Exit-AutoUpgradeLock -Lock $lock
}
