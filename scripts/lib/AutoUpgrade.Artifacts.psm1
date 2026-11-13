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
# a restore resurrect stale backups. The list lives in Core so snapshots and
# transaction fingerprints cannot drift.
$script:ManifestFileNames = @(Get-AutoUpgradeManifestFileNames)
# Literal placeholder used in generated documents; never expand the real home into them.
$script:HomePlaceholder = '$DSH_HOME'

function Get-ProfileManifestFileNames {
    <# .SYNOPSIS Shared allowlist of live profile configuration files. #>
    return @($script:ManifestFileNames)
}

function Copy-AutoUpgradeProfileState {
    <#
    .SYNOPSIS  Materialize a complete profile state directory for an isolated candidate.
    .DESCRIPTION  Copies every live entry except the top-level `node_modules` tree, which the
                  candidate installer rebuilds. Hidden directories, empty directories, old
                  backups, ledgers and nested node_modules are state and must survive. With
                  `-SkipAllNodeModules`, nested dependency trees are skipped too: the caller
                  then mounts one live root `node_modules` junction for an impact-domain
                  profile. Any other reparse point is refused and never followed. The copy is
                  staged beside the destination and published by one directory move, so a
                  failed copy cannot leave a partial profile.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$SourceProfile,
        [Parameter(Mandatory = $true)][string]$DestinationProfile,
        [switch]$SkipAllNodeModules
    )

    if (-not (Test-Path -LiteralPath $SourceProfile -PathType Container)) {
        throw "profile copy: source directory not found: $SourceProfile"
    }
    $sourceFull = [System.IO.Path]::GetFullPath($SourceProfile).TrimEnd('\', '/')
    $destinationFull = [System.IO.Path]::GetFullPath($DestinationProfile).TrimEnd('\', '/')
    if ($sourceFull -eq $destinationFull) { throw 'profile copy: source and destination are the same directory' }
    if ($destinationFull.StartsWith($sourceFull + [System.IO.Path]::DirectorySeparatorChar, [System.StringComparison]::OrdinalIgnoreCase) -or
        $destinationFull.StartsWith($sourceFull + [System.IO.Path]::AltDirectorySeparatorChar, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw 'profile copy: destination cannot be inside the source profile'
    }
    if (Test-Path -LiteralPath $destinationFull) { throw "profile copy: destination already exists: $DestinationProfile" }
    $sourceRoot = Get-Item -LiteralPath $sourceFull -Force
    if (($sourceRoot.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw 'profile copy: source profile is a reparse point'
    }

    $copyEntry = {
        param([string]$SourceDir, [string]$DestinationDir, [bool]$IsRoot)
        foreach ($entry in @(Get-ChildItem -LiteralPath $SourceDir -Force)) {
            if ($entry.Name -ceq 'node_modules' -and ($IsRoot -or $SkipAllNodeModules)) { continue }
            $relative = [System.IO.Path]::GetRelativePath($sourceFull, $entry.FullName)
            if (($entry.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw "profile copy: refusing reparse point '$relative'"
            }
            $target = Join-Path $DestinationDir $entry.Name
            if ($entry.PSIsContainer) {
                $null = New-Item -ItemType Directory -Force -Path $target
                & $copyEntry $entry.FullName $target $false
            } else {
                Copy-Item -LiteralPath $entry.FullName -Destination $target -Force
            }
        }
    }

    $parent = Split-Path -Parent $destinationFull
    if (-not [string]::IsNullOrWhiteSpace($parent)) {
        $null = New-Item -ItemType Directory -Force -Path $parent
    }
    $staging = Join-Path $parent ('.au-profile-copy-' + [guid]::NewGuid().ToString('N'))
    $published = $false
    try {
        $null = New-Item -ItemType Directory -Path $staging
        & $copyEntry $sourceFull $staging $true
        [System.IO.Directory]::Move($staging, $destinationFull)
        $published = $true
    } finally {
        if (-not $published -and (Test-Path -LiteralPath $staging -PathType Container)) {
            Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
    return $destinationFull
}

function Mount-AutoUpgradeProfileDependencies {
    <#
    .SYNOPSIS  Reuse a live profile's dependency tree from an isolated impact-domain copy.
    .DESCRIPTION  Core impact profiles are copied without any node_modules tree. This
                  creates one root junction to the live `node_modules`, so the candidate
                  host loads the exact same installed plugins without duplicating gigabytes.
                  Refuses to replace an existing path.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$SourceProfile,
        [Parameter(Mandatory = $true)][string]$DestinationProfile
    )

    $sourceNodeModules = Join-Path $SourceProfile 'node_modules'
    if (-not (Test-Path -LiteralPath $sourceNodeModules -PathType Container)) { return $false }
    $destinationNodeModules = Join-Path $DestinationProfile 'node_modules'
    if (Test-Path -LiteralPath $destinationNodeModules) {
        throw "profile mount: destination node_modules already exists: $destinationNodeModules"
    }
    $target = [System.IO.Path]::GetFullPath($sourceNodeModules)
    $null = New-Item -ItemType Junction -Path $destinationNodeModules -Target $target
    return $true
}

function Set-AutoUpgradePnpmVirtualStore {
    <#
    .SYNOPSIS  Point a candidate's pnpm metadata at the post-promotion profile path.
    .DESCRIPTION  pnpm records `virtualStoreDir` as an absolute path in
                  `node_modules/.modules.yaml`. A candidate built under the shadow directory
                  would otherwise keep pointing there after the directory is renamed, and the
                  next `dsh plugin add` fails with ERR_PNPM_UNEXPECTED_VIRTUAL_STORE. With the
                  hoisted linker no package link depends on that path, so retargeting the
                  metadata before promotion is sufficient and keeps the rename atomic.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$ProfilePath,
        [Parameter(Mandatory = $true)][string]$VirtualStoreDir
    )
    if ([string]::IsNullOrWhiteSpace($VirtualStoreDir)) { throw 'pnpm metadata: virtual store directory is required' }
    $metadataPath = Join-Path (Join-Path $ProfilePath 'node_modules') '.modules.yaml'
    if (-not (Test-Path -LiteralPath $metadataPath -PathType Leaf)) { return $false }
    $metadata = Get-Content -LiteralPath $metadataPath -Raw | ConvertFrom-Json -AsHashtable
    if (-not $metadata.Contains('virtualStoreDir') -or [string]::IsNullOrWhiteSpace([string]$metadata['virtualStoreDir'])) {
        return $false
    }
    $metadata['virtualStoreDir'] = [System.IO.Path]::GetFullPath($VirtualStoreDir)
    Write-TextAtomic -Path $metadataPath -Text ((ConvertTo-Json -InputObject $metadata -Depth 20) + "`n")
    return $true
}

function New-AutoUpgradeSilentOverlay {
    <#
    .SYNOPSIS  Write an ordered native loader overlay that disables external side effects.
    .DESCRIPTION  The overlay is a regular `--patch` layer, never a rewrite of the production
                  patch file. It lives in the transaction directory, so promotion cannot
                  carry verification-only disables into the live profile.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][string[]]$EntryIds
    )

    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $lines = [System.Collections.Generic.List[string]]::new()
    foreach ($entryId in @($EntryIds)) {
        $id = [string]$entryId
        if ($id -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$') {
            throw "silent overlay: invalid loader entry id '$id'"
        }
        if (-not $seen.Add($id)) { continue }
        $lines.Add("- id: $id")
        $lines.Add('  disabled: true')
    }
    if ($lines.Count -eq 0) { throw 'silent overlay: at least one loader entry id is required' }
    $text = ($lines -join "`n") + "`n"
    Write-TextAtomic -Path $Path -Text $text
    return [System.IO.Path]::GetFullPath($Path)
}

function Get-AutoUpgradeState {
    <# .SYNOPSIS Read the merged global state; a missing file is an empty state. #>
    param([Parameter(Mandatory = $true)][string]$DshHome)
    $path = Join-Path (Join-Path $DshHome 'auto-upgrade') 'state.json'
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        return [ordered]@{ schemaVersion = 1 }
    }
    $state = Get-JsonFile -Path $path
    if ($null -eq $state) { return [ordered]@{ schemaVersion = 1 } }
    return $state
}

function Set-AutoUpgradeStateValues {
    <#
    .SYNOPSIS  Merge explicit values into state.json; never replace unrelated fields.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$DshHome,
        [Parameter(Mandatory = $true)][System.Collections.IDictionary]$Values
    )
    $state = Get-AutoUpgradeState -DshHome $DshHome
    foreach ($key in $Values.Keys) { $state[$key] = $Values[$key] }
    $state['schemaVersion'] = 1
    $state['updatedAt'] = (Get-Date).ToString('o')
    $path = Join-Path (Join-Path $DshHome 'auto-upgrade') 'state.json'
    Write-TextAtomic -Path $path -Text ((ConvertTo-CanonicalJson -Value $state) + "`n")
    return $state
}

function Set-AutoUpgradeActiveTransaction {
    <# .SYNOPSIS Point global entry ownership at a transaction; callers hold the lock. #>
    param(
        [Parameter(Mandatory = $true)][string]$DshHome,
        [Parameter(Mandatory = $true)][string]$TxnId
    )
    return (Set-AutoUpgradeStateValues -DshHome $DshHome -Values ([ordered]@{
                phase             = 'ACTIVE'
                activeTransaction = $TxnId
            }))
}

function Clear-AutoUpgradeActiveTransaction {
    <#
    .SYNOPSIS  Compare-and-clear ownership, so an old transaction cannot erase a newer one.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$DshHome,
        [Parameter(Mandatory = $true)][string]$TxnId
    )
    $state = Get-AutoUpgradeState -DshHome $DshHome
    $active = if ($state.Contains('activeTransaction')) { [string]$state['activeTransaction'] } else { $null }
    if ([string]::IsNullOrWhiteSpace($active) -or $active -ne $TxnId) { return $false }
    $null = Set-AutoUpgradeStateValues -DshHome $DshHome -Values ([ordered]@{
            phase             = 'IDLE'
            activeTransaction = $null
        })
    return $true
}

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

    $null = Assert-AutoUpgradeProfileName -Profile $Profile
    $profileDir = Join-Path $DshHome (Join-Path 'profiles' $Profile)
    if (-not (Test-Path -LiteralPath $profileDir)) {
        throw "snapshot: profile directory not found: $Profile"
    }

    $files = @(Get-ChildItem -LiteralPath $profileDir -File |
        Where-Object { $script:ManifestFileNames -contains $_.Name } |
        Sort-Object Name)

    $entries = @(foreach ($file in $files) {
            [ordered]@{
                path   = $file.Name
                size   = $file.Length
                hash   = Get-FileHashHex -Path $file.FullName
                stored = ($file.Length -le $script:MaxSnapshotFileBytes)
            }
        })

    $core = [ordered]@{ profile = $Profile; files = $entries }
    $baseId = New-SnapshotId -Profile $Profile -Now $Now -ManifestJson (ConvertTo-CanonicalJson -Value $core)
    $id = $baseId
    $collision = 0
    while (Test-Path -LiteralPath (Join-Path $SnapshotRoot $id)) {
        $collision++
        if ($collision -gt 99) { throw "snapshot: cannot allocate an id for $baseId after 99 collisions" }
        $id = "$baseId-$($collision.ToString('d2'))"
    }
    $snapshotDir = Assert-AutoUpgradePathWithin -Path (Join-Path $SnapshotRoot $id) -Root $SnapshotRoot
    $stagingName = ".staging-$id-$([guid]::NewGuid().ToString('N'))"
    $stageDir = Assert-AutoUpgradePathWithin -Path (Join-Path $SnapshotRoot $stagingName) -Root $SnapshotRoot
    $published = $false
    try {
        $filesDir = Join-Path $stageDir 'files'
        New-Item -ItemType Directory -Force -Path $filesDir | Out-Null

        foreach ($file in $files) {
            if ($file.Length -le $script:MaxSnapshotFileBytes) {
                Copy-Item -LiteralPath $file.FullName -Destination (Join-Path $filesDir $file.Name) -Force
            }
        }

        $manifest = [ordered]@{
            schemaVersion = 1
            snapshotId    = $id
            createdAt     = $Now
            profile       = $Profile
            dshVersion    = $DshVersion
            files         = $entries
        }
        Write-TextAtomic -Path (Join-Path $stageDir 'manifest.json') -Text ((ConvertTo-CanonicalJson -Value $manifest) + "`n")
        [System.IO.Directory]::Move($stageDir, $snapshotDir)
        $published = $true
    } finally {
        if (-not $published -and (Test-Path -LiteralPath $stageDir -PathType Container)) {
            Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    return [pscustomobject]@{
        id             = $id
        path           = $snapshotDir
        fileCount      = $files.Count
        storedFileCount = @($entries | Where-Object { $_.stored }).Count
        manifest       = $manifest
    }
}

function New-AutoUpgradeArtifactId {
    <#
    .SYNOPSIS  Allocate a UTC millisecond artifact id with a deterministic collision suffix.
    .DESCRIPTION  Path templates contain `{id}`; every listed path must be free. The suffix is
                  allocated only on a real collision, so normal evidence names stay stable.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Now,
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][string[]]$PathTemplates
    )
    $base = ([datetimeoffset]::Parse($Now)).ToUniversalTime().ToString('yyyyMMdd-HHmmss-fff')
    for ($collision = 0; $collision -le 99; $collision++) {
        $id = if ($collision -eq 0) { $base } else { "$base-$($collision.ToString('d2'))" }
        $free = $true
        foreach ($template in $PathTemplates) {
            if (Test-Path -LiteralPath $template.Replace('{id}', $id)) { $free = $false; break }
        }
        if ($free) { return $id }
    }
    throw "artifact id: cannot allocate a collision-free id for $base after 99 attempts"
}

function New-SnapshotIntegrityFailure {
    param([AllowEmptyCollection()][string[]]$Mismatches)
    return [pscustomobject]@{
        ok = $false; checked = 0; hashOnly = 0; mismatches = @($Mismatches)
    }
}

function Test-SnapshotIntegrity {
    param([Parameter(Mandatory = $true)][string]$SnapshotDir)

    $manifestPath = Join-Path $SnapshotDir 'manifest.json'
    if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) {
        return (New-SnapshotIntegrityFailure -Mismatches @('manifest.json missing'))
    }
    try {
        $manifest = Get-JsonFile -Path $manifestPath
    } catch {
        return (New-SnapshotIntegrityFailure -Mismatches @("manifest.json is not readable: $($_.Exception.Message)"))
    }
    if ($null -eq $manifest -or $manifest -isnot [System.Collections.IDictionary] -or -not $manifest.Contains('files')) {
        return (New-SnapshotIntegrityFailure -Mismatches @('manifest.json has no files collection'))
    }
    $filesValue = $manifest['files']
    if ($null -eq $filesValue -or $filesValue -is [string] -or
        $filesValue -is [System.Collections.IDictionary] -or $filesValue -isnot [System.Collections.IEnumerable]) {
        return (New-SnapshotIntegrityFailure -Mismatches @('manifest.json files is not an array'))
    }

    $bad = [System.Collections.Generic.List[string]]::new()
    $checked = 0
    $hashOnly = 0
    foreach ($entry in @($filesValue)) {
        if ($entry -isnot [System.Collections.IDictionary] -and
            $entry -isnot [System.Management.Automation.PSCustomObject]) {
            $bad.Add('manifest entry is not an object')
            continue
        }
        $path = if ($entry -is [System.Collections.IDictionary]) {
            if ($entry.Contains('path')) { [string]$entry['path'] } else { $null }
        } else {
            if ($entry.PSObject.Properties.Name -contains 'path') { [string]$entry.path } else { $null }
        }
        $hash = if ($entry -is [System.Collections.IDictionary]) {
            if ($entry.Contains('hash')) { [string]$entry['hash'] } else { $null }
        } else {
            if ($entry.PSObject.Properties.Name -contains 'hash') { [string]$entry.hash } else { $null }
        }
        $entryName = if ([string]::IsNullOrWhiteSpace($path)) { '<missing-path>' } else { $path }
        if ([string]::IsNullOrWhiteSpace($path) -or $path -in @('.', '..') -or
            $path -match '[\\/]' -or [System.IO.Path]::IsPathRooted($path)) {
            $bad.Add("${entryName}: invalid path")
            continue
        }
        if ($hash -notmatch '^[0-9a-fA-F]{64}$') {
            $bad.Add("$path`: invalid hash")
            continue
        }

        $stored = $true
        if ($entry -is [System.Collections.IDictionary] -and $entry.Contains('stored')) {
            $storedValue = $entry['stored']
            if ($storedValue -isnot [bool]) { $bad.Add("$path`: stored is not a JSON boolean"); continue }
            $stored = [bool]$storedValue
        } elseif ($entry -is [System.Management.Automation.PSCustomObject] -and
            $entry.PSObject.Properties.Name -contains 'stored') {
            $storedValue = $entry.stored
            if ($storedValue -isnot [bool]) { $bad.Add("$path`: stored is not a JSON boolean"); continue }
            $stored = [bool]$storedValue
        }
        if (-not $stored) { $hashOnly++; continue }

        $file = Join-Path (Join-Path $SnapshotDir 'files') $path
        if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { $bad.Add("$path`: missing"); continue }
        $checked++
        if ((Get-FileHashHex -Path $file) -cne $hash) { $bad.Add("$path`: hash mismatch") }
    }
    return [pscustomobject]@{ ok = ($bad.Count -eq 0); checked = $checked; hashOnly = $hashOnly; mismatches = $bad.ToArray() }
}

function ConvertTo-MarkdownTableCell {
    <# .SYNOPSIS Keep a dynamic value inside one GFM table cell. #>
    param([AllowNull()][string]$Text)
    return ([string]$Text -replace "`r`n|`r|`n", ' ').Replace('|', '\|')
}

function Write-ScanReport {
    <#
    .SYNOPSIS  Render the scan result as Markdown (three sections, always).
    #>
    param(
        [Parameter(Mandatory = $true)]$Result,
        [Parameter(Mandatory = $true)][string]$Path,
        [string]$DshHome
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
        $unknownDeps = @($profile['dependencies'] | Where-Object { $_['gate'] -eq 'unknown' })
        $undeclared = @($unknownDeps | Where-Object { $_['unknownKind'] -eq 'no-declaration' }).Count
        $needsEvidence = @($unknownDeps | Where-Object { $_['unknownKind'] -ne 'no-declaration' })
        $lines.Add("闸门：dump-default exit=$($profile.gate.exitCode)，timedOut=$($profile.gate.timedOut)，耗时 $($profile.gate.durationMs) ms，警告 $($profile.gate.warnings) 条；快照 ``$snapshotId``")
        if ($profile.gate.Contains('note') -and $profile.gate['note']) {
            $lines.Add("闸门说明：$($profile.gate['note'])")
        }
        if ($undeclared -gt 0) {
            $lines.Add("未声明兼容范围：$undeclared 项（无 engines/peer 声明，仅记录，不单独构成风险）")
        }
        if ($needsEvidence.Count -gt 0) {
            $kinds = ($needsEvidence | Group-Object { $_['unknownKind'] } | ForEach-Object { "$($_.Name)=$($_.Count)" }) -join '，'
            $lines.Add("兼容性未知、需要证据：$($needsEvidence.Count) 项（$kinds）")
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
            $nameCell = ConvertTo-MarkdownTableCell -Text $dep.name
            $kindCell = ConvertTo-MarkdownTableCell -Text $dep.kind
            $versionCell = ConvertTo-MarkdownTableCell -Text $version
            $specCell = ConvertTo-MarkdownTableCell -Text $dep.spec
            $gateCell = ConvertTo-MarkdownTableCell -Text $dep.gate
            $decisionCell = ConvertTo-MarkdownTableCell -Text $dep.decision
            $lines.Add("| ``$nameCell`` | $kindCell | $versionCell | ``$specCell`` | $gateCell | $decisionCell |")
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
            $reasonKind = $null
            if ($item -is [System.Collections.IDictionary]) {
                if ($item.Contains('reasonKind')) { $reasonKind = [string]$item['reasonKind'] }
            } elseif ($item.PSObject.Properties.Name -contains 'reasonKind') {
                $reasonKind = [string]$item.reasonKind
            }
            $kindLabel = if (-not [string]::IsNullOrWhiteSpace($reasonKind)) { " [$reasonKind]" } else { '' }
            $lines.Add("- **$($item.item)**$kindLabel：$($item.why)")
            foreach ($note in $item.options) { $lines.Add("  - 可选：$note") }
        }
    }
    $lines.Add('')
    $lines.Add("---")
    $lines.Add("证据：``$($Result.evidenceRoot)`` · 扫描耗时 $($Result.durationMs) ms")

    $text = ConvertTo-AutoUpgradeSafeText -Text (($lines -join "`n") + "`n") -DshHome $DshHome
    Write-TextAtomic -Path $Path -Text $text
}

function Format-AutoUpgradeCommand {
    <#
    .SYNOPSIS  Build a copy-pasteable recovery command without expanding $env:DSH_HOME.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Script,
        [string[]]$Arguments = @()
    )
    $command = 'pwsh -File "$env:DSH_HOME/auto-upgrade/scripts/' + $Script + '"'
    if ($Arguments.Count -gt 0) {
        $quoted = foreach ($argument in $Arguments) {
            "'" + ([string]$argument).Replace("'", "''") + "'"
        }
        $command += ' ' + ($quoted -join ' ')
    }
    return $command
}

function Format-AutoUpgradeEntryText {
    <# .SYNOPSIS Pure renderer for the four-question root entry file. #>
    param(
        [Parameter(Mandatory = $true)][string]$Phase,
        [Parameter(Mandatory = $true)][string]$Summary,
        [Parameter(Mandatory = $true)][string]$ProductionState,
        [Parameter(Mandatory = $true)][string]$RecoveryCommand,
        [Parameter(Mandatory = $true)][string]$Evidence,
        [Parameter(Mandatory = $true)][string]$Now
    )
    return @"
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
}

function Get-AutoUpgradeEntryOwner {
    <# .SYNOPSIS Recover entry ownership from tx records when state.json is missing. #>
    param(
        [Parameter(Mandatory = $true)][string]$DshHome,
        [switch]$IncludeTerminal
    )
    $state = Get-AutoUpgradeState -DshHome $DshHome
    $stateOwner = if ($state.Contains('activeTransaction')) { [string]$state['activeTransaction'] } else { $null }
    $inventory = Get-AutoUpgradeTransactionInventory -DataDir (Join-Path $DshHome 'auto-upgrade')
    $corruptPaths = @($inventory.corruptPaths)
    if (-not [string]::IsNullOrWhiteSpace($stateOwner)) {
        return [pscustomobject]@{ owner = $stateOwner; stateOwner = $stateOwner; corruptPaths = $corruptPaths }
    }
    $candidates = @($inventory.records |
            Where-Object { $IncludeTerminal -or [string]$_.phase -notin @('committed', 'rolled-back', 'aborted') } |
            Sort-Object -Property @{ Expression = { Get-AutoUpgradeUtcSortTicks -Value $_.createdAt } } -Descending)
    $owner = if ($candidates.Count -gt 0) { [string]$candidates[0].txnId } else { $null }
    return [pscustomobject]@{ owner = $owner; stateOwner = $null; corruptPaths = $corruptPaths }
}

function Get-AutoUpgradeRepairOwnerDecision {
    <#
    .SYNOPSIS  Decide whether one terminal transaction still owns a health/metadata repair.
    .DESCRIPTION  state.json is only a cache. A terminal repair is allowed only when no
                  corrupt record, no foreign active transaction and no newer terminal owner
                  exists. Equal newest terminal timestamps are ambiguous, not a tie-break.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$DshHome,
        [Parameter(Mandatory = $true)][string]$TxnId
    )
    $dataDir = Join-Path $DshHome 'auto-upgrade'
    $state = Get-AutoUpgradeState -DshHome $DshHome
    $stateOwner = if ($state.Contains('activeTransaction')) { [string]$state['activeTransaction'] } else { $null }
    if ([string]::IsNullOrWhiteSpace($stateOwner)) { $stateOwner = $null }
    $inventory = Get-AutoUpgradeTransactionInventory -DataDir $dataDir
    $corrupt = @($inventory.corruptPaths)
    if ($corrupt.Count -gt 0) {
        return [pscustomobject]@{
            ok = $false; owner = $null; stateOwner = $stateOwner; reasonCode = 'OWNER_CONFLICT'
            reason = "corrupt transaction record(s) prevent ownership proof: $(($corrupt | ForEach-Object { Split-Path -Leaf $_ }) -join ', ')"
        }
    }
    if ($null -ne $stateOwner -and $stateOwner -cne $TxnId) {
        return [pscustomobject]@{
            ok = $false; owner = $stateOwner; stateOwner = $stateOwner; reasonCode = 'OWNER_CONFLICT'
            reason = "transaction '$TxnId' does not own activeTransaction '$stateOwner'"
        }
    }
    $terminal = @('committed', 'rolled-back', 'aborted')
    $active = @($inventory.records | Where-Object { [string]$_.phase -notin $terminal })
    if ($active.Count -gt 0) {
        $activeIds = @($active | ForEach-Object { [string]$_.txnId })
        return [pscustomobject]@{
            ok = $false; owner = if ($active.Count -eq 1) { $activeIds[0] } else { $null }
            stateOwner = $stateOwner; reasonCode = 'OWNER_CONFLICT'
            reason = "non-terminal transaction ownership is still present: $($activeIds -join ', ')"
        }
    }
    $terminals = @($inventory.records |
            Where-Object { [string]$_.phase -in $terminal } |
            Sort-Object -Property @{ Expression = { Get-AutoUpgradeUtcSortTicks -Value $_.createdAt } } -Descending)
    if ($terminals.Count -eq 0) {
        return [pscustomobject]@{
            ok = $false; owner = $null; stateOwner = $stateOwner; reasonCode = 'OWNER_CONFLICT'
            reason = "transaction '$TxnId' is not present in the terminal inventory"
        }
    }
    $latestTicks = Get-AutoUpgradeUtcSortTicks -Value $terminals[0].createdAt
    $latest = @($terminals | Where-Object { (Get-AutoUpgradeUtcSortTicks -Value $_.createdAt) -eq $latestTicks })
    if ($latest.Count -ne 1) {
        return [pscustomobject]@{
            ok = $false; owner = $null; stateOwner = $stateOwner; reasonCode = 'OWNER_CONFLICT'
            reason = "newest terminal ownership is ambiguous at the same timestamp: $(($latest | ForEach-Object { [string]$_.txnId }) -join ', ')"
        }
    }
    $latestOwner = [string]$latest[0].txnId
    if ($latestOwner -cne $TxnId) {
        return [pscustomobject]@{
            ok = $false; owner = $latestOwner; stateOwner = $stateOwner; reasonCode = 'OWNER_CONFLICT'
            reason = "transaction '$TxnId' is not the newest terminal owner '$latestOwner'"
        }
    }
    return [pscustomobject]@{
        ok = $true; owner = $latestOwner; stateOwner = $stateOwner; reasonCode = 'OK'; reason = $null
    }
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
        [Parameter(Mandatory = $true)][string]$Now,
        [string]$TxnId
    )

    $ownerInfo = Get-AutoUpgradeEntryOwner -DshHome $DshHome
    $active = [string]$ownerInfo.owner
    if (-not [string]::IsNullOrWhiteSpace($active) -and $active -ne $TxnId) {
        return [pscustomobject]@{ written = $false; skippedFor = $active; owner = $TxnId; corruptPaths = @($ownerInfo.corruptPaths) }
    }
    if ([string]::IsNullOrWhiteSpace($ownerInfo.stateOwner) -and @($ownerInfo.corruptPaths).Count -gt 0) {
        return [pscustomobject]@{
            written     = $false
            skippedFor  = $null
            owner       = $TxnId
            corruptPaths = @($ownerInfo.corruptPaths)
            reason      = 'corrupt-transaction-record'
        }
    }
    if ([string]::IsNullOrWhiteSpace($active) -and -not [string]::IsNullOrWhiteSpace($TxnId)) {
        $latestInfo = Get-AutoUpgradeEntryOwner -DshHome $DshHome -IncludeTerminal
        $latest = [string]$latestInfo.owner
        if (-not [string]::IsNullOrWhiteSpace($latest) -and $latest -ne $TxnId) {
            return [pscustomobject]@{ written = $false; skippedFor = $latest; owner = $TxnId; corruptPaths = @($latestInfo.corruptPaths) }
        }
    }

    $safePhase = ConvertTo-AutoUpgradeSafeText -Text $Phase -DshHome $DshHome
    $safeSummary = ConvertTo-AutoUpgradeSafeText -Text $Summary -DshHome $DshHome
    $safeProduction = ConvertTo-AutoUpgradeSafeText -Text $ProductionState -DshHome $DshHome
    $safeRecovery = ConvertTo-AutoUpgradeSafeText -Text $RecoveryCommand -DshHome $DshHome
    $safeEvidence = ConvertTo-AutoUpgradeSafeText -Text $Evidence -DshHome $DshHome
    $text = Format-AutoUpgradeEntryText -Phase $safePhase -Summary $safeSummary -ProductionState $safeProduction `
        -RecoveryCommand $safeRecovery -Evidence $safeEvidence -Now $Now
    Write-TextAtomic -Path (Join-Path $DshHome 'AUTO-UPGRADE-START-HERE.md') -Text $text
    return [pscustomobject]@{ written = $true; skippedFor = $null; owner = $TxnId; corruptPaths = @() }
}

function Complete-AutoUpgradeTerminalState {
    <# .SYNOPSIS Owner-aware entry rewrite plus active-pointer cleanup for a terminal txn. #>
    param(
        [Parameter(Mandatory = $true)][string]$DshHome,
        [Parameter(Mandatory = $true)][string]$TxnId,
        [Parameter(Mandatory = $true)][string]$Phase,
        [Parameter(Mandatory = $true)][string]$Summary,
        [Parameter(Mandatory = $true)][string]$ProductionState,
        [Parameter(Mandatory = $true)][string]$RecoveryCommand,
        [Parameter(Mandatory = $true)][string]$Evidence,
        [Parameter(Mandatory = $true)][string]$Now
    )
    $entry = Set-AutoUpgradeEntryFile -DshHome $DshHome -TxnId $TxnId -Phase $Phase `
        -Summary $Summary -ProductionState $ProductionState -RecoveryCommand $RecoveryCommand `
        -Evidence $Evidence -Now $Now
    $cleared = Clear-AutoUpgradeActiveTransaction -DshHome $DshHome -TxnId $TxnId
    return [pscustomobject]@{
        written = [bool]$entry.written
        skippedFor = $entry.skippedFor
        cleared = [bool]$cleared
        changed = ([bool]$entry.written -or [bool]$cleared)
    }
}

function Invoke-AutoUpgradeRetention {
    <#
    .SYNOPSIS  Keep the newest bounded evidence and journal every deletion.
    .DESCRIPTION  Runs only after a scan report is published and never while a transaction is
                  non-terminal or corrupt. Snapshots are grouped per profile; report JSON/MD
                  pairs, verification reports and scan baselines are bounded independently.
                  Unknown or malformed artifact names are left untouched.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$DshHome,
        [Parameter(Mandatory = $true)][string]$JournalPath,
        [ValidateRange(1, 1000)][int]$SnapshotLimit = 5,
        [ValidateRange(1, 10000)][int]$ReportLimit = 30,
        [ValidateRange(1, 10000)][int]$BaselineLimit = 30
    )

    $dataDir = Join-Path $DshHome 'auto-upgrade'
    $inventory = Get-AutoUpgradeTransactionInventory -DataDir $dataDir
    $terminal = @('committed', 'rolled-back', 'aborted')
    $active = @($inventory.records | Where-Object { [string]$_.phase -notin $terminal })
    if (@($inventory.corruptPaths).Count -gt 0 -or $active.Count -gt 0) {
        return [pscustomobject]@{
            ok = $true; skipped = 'active-or-corrupt-transaction'
            deleted = 0; malformedSkipped = 0; errors = @()
        }
    }

    $errors = [System.Collections.Generic.List[string]]::new()
    $malformedSkipped = 0
    $journalEntries = [System.Collections.Generic.List[object]]::new()
    $remove = {
        param([string]$Path, [string]$Root, [string]$Kind)
        try {
            $safePath = Assert-AutoUpgradePathWithin -Path $Path -Root $Root
            Remove-Item -LiteralPath $safePath -Force -Recurse -ErrorAction Stop
            $script:RetentionDeleted++
            $journalEntries.Add([ordered]@{
                    Phase = 'RETENTION'; Target = $Kind; Op = 'retention.delete'; Ok = $true; Detail = @{ path = $safePath }
                })
        } catch {
            $message = $_.Exception.Message
            $errors.Add("${Kind}: $message")
            $journalEntries.Add([ordered]@{
                    Phase = 'RETENTION'; Target = $Kind; Op = 'retention.delete'; Ok = $false
                    Detail = @{ path = $Path; error = $message }
                })
        }
    }
    $journalState = @{ Failed = $false }
    $flushJournal = {
        if ($journalEntries.Count -eq 0 -or $journalState.Failed) { return }
        try {
            $null = Add-JournalEntries -Path $JournalPath -Entries $journalEntries.ToArray()
            $journalEntries.Clear()
        } catch {
            $journalState.Failed = $true
            $errors.Add("journal: $($_.Exception.Message)")
        }
    }
    $script:RetentionDeleted = 0

    # Snapshot directories are grouped by the profile recorded inside manifest.json.
    $snapshotRoot = Join-Path $dataDir 'snapshots'
    if (Test-Path -LiteralPath $snapshotRoot -PathType Container) {
        $snapshots = [System.Collections.Generic.List[object]]::new()
        foreach ($dir in @(Get-ChildItem -LiteralPath $snapshotRoot -Directory)) {
            $manifestPath = Join-Path $dir.FullName 'manifest.json'
            if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) {
                $malformedSkipped++
                continue
            }
            try {
                $manifest = Get-JsonFile -Path $manifestPath
                $profileName = if ($null -ne $manifest -and $manifest.Contains('profile')) { [string]$manifest['profile'] } else { '' }
                $filesShapeOk = $null -ne $manifest -and $manifest.Contains('files') -and $manifest['files'] -is [System.Array]
                if ($null -eq $manifest -or -not $manifest.Contains('createdAt') -or
                    [string]::IsNullOrWhiteSpace($profileName) -or -not $filesShapeOk) {
                    $malformedSkipped++
                    continue
                }
                $ticks = Get-AutoUpgradeUtcSortTicks -Value $manifest['createdAt']
                if ($ticks -eq [long]::MinValue) {
                    $malformedSkipped++
                    continue
                }
                $snapshots.Add([pscustomobject]@{
                        Path = $dir.FullName; Profile = $profileName; Ticks = $ticks
                    })
            } catch { $malformedSkipped++ }
        }
        foreach ($profileGroup in @($snapshots | Group-Object Profile)) {
            foreach ($old in @($profileGroup.Group |
                        Sort-Object -Property Ticks -Descending |
                        Select-Object -Skip $SnapshotLimit)) {
                & $remove $old.Path $snapshotRoot 'snapshot'
            }
        }
    }
    & $flushJournal

    # A report event owns a JSON/Markdown pair. Group by filename stem so one half can never
    # outlive the other and a half-written event is ignored.
    $reportsDir = Join-Path $dataDir 'reports'
    if (Test-Path -LiteralPath $reportsDir -PathType Container) {
        $reportEvents = [System.Collections.Generic.List[object]]::new()
        foreach ($group in @(Get-ChildItem -LiteralPath $reportsDir -File |
                    Where-Object { $_.Name -match '^\d{8}-\d{6}(?:-\d{3})?(?:-\d{2})?-(?:scan|verify|revert)\.(?:json|md)$' } |
                    Group-Object { [System.IO.Path]::GetFileNameWithoutExtension($_.Name) } |
                    Where-Object {
                        $jsonCount = @($_.Group | Where-Object { $_.Extension -eq '.json' }).Count
                        $mdCount = @($_.Group | Where-Object { $_.Extension -eq '.md' }).Count
                        ($jsonCount -eq 1 -and $mdCount -eq 1)
                    })) {
            $jsonFile = @($group.Group | Where-Object { $_.Extension -eq '.json' })[0]
            try {
                $document = Get-JsonFile -Path $jsonFile.FullName
                if ($null -eq $document -or -not $document.Contains('generatedAt')) {
                    $malformedSkipped++
                    continue
                }
                $ticks = Get-AutoUpgradeUtcSortTicks -Value $document['generatedAt']
                if ($ticks -eq [long]::MinValue) {
                    $malformedSkipped++
                    continue
                }
                $reportEvents.Add([pscustomobject]@{ Group = $group.Group; Ticks = $ticks; Name = $group.Name })
            } catch { $malformedSkipped++ }
        }
        $orderedReports = @($reportEvents | Sort-Object -Property Ticks, Name -Descending)
        foreach ($event in @($orderedReports | Select-Object -Skip $ReportLimit)) {
            foreach ($file in $event.Group) { & $remove $file.FullName $reportsDir 'report' }
        }
    }
    & $flushJournal

    $baselineDir = Join-Path $dataDir 'baseline'
    if (Test-Path -LiteralPath $baselineDir -PathType Container) {
        $baselines = [System.Collections.Generic.List[object]]::new()
        foreach ($file in @(Get-ChildItem -LiteralPath $baselineDir -File -Filter '*.json')) {
            if ($file.Name -notmatch '^(?<profile>.+)-(?<stamp>\d{8}-\d{6}(?:-\d{3})?(?:-\d{2})?)\.json$') { continue }
            $nameProfile = $Matches['profile']
            try {
                $document = Get-JsonFile -Path $file.FullName
                if ($null -eq $document -or -not $document.Contains('generatedAt')) {
                    $malformedSkipped++
                    continue
                }
                $ticks = Get-AutoUpgradeUtcSortTicks -Value $document['generatedAt']
                if ($ticks -eq [long]::MinValue) {
                    $malformedSkipped++
                    continue
                }
                $profile = if ($document.Contains('profile') -and -not [string]::IsNullOrWhiteSpace([string]$document['profile'])) {
                    [string]$document['profile']
                } else {
                    $nameProfile
                }
                $baselines.Add([pscustomobject]@{ Path = $file.FullName; Profile = $profile; Ticks = $ticks; Name = $file.Name })
            } catch { $malformedSkipped++ }
        }
        foreach ($profileGroup in @($baselines | Group-Object Profile)) {
            $ordered = @($profileGroup.Group | Sort-Object -Property Ticks, Name -Descending)
            foreach ($old in @($ordered | Select-Object -Skip $BaselineLimit)) {
                & $remove $old.Path $baselineDir 'baseline'
            }
        }
    }
    & $flushJournal

    # Attestations belong to a transaction record. A directory whose record no longer
# exists is orphaned evidence and is removed only in this no-active/no-corrupt window.
    $attestationRoot = Join-Path $dataDir 'attestations'
    if (Test-Path -LiteralPath $attestationRoot -PathType Container) {
        # The embedded txnId is the ownership authority; a tx filename is only a storage
        # location. Using basenames here could delete evidence for tx/alias.json whose record
        # says txnId=victim. A genuine directory with neither name is still an orphan.
        $known = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($record in @($inventory.records)) {
            $knownId = [string]$record.txnId
            if (-not [string]::IsNullOrWhiteSpace($knownId)) { $null = $known.Add($knownId) }
        }
        foreach ($dir in @(Get-ChildItem -LiteralPath $attestationRoot -Directory)) {
            if ($known.Contains($dir.Name)) { continue }
            & $remove $dir.FullName $attestationRoot 'attestation'
        }
    }
    & $flushJournal
    $unjournaled = $journalEntries.Count
    if ($unjournaled -gt 0) {
        $errors.Add("journal: $unjournaled deletion event(s) were completed but could not be recorded")
    }

    return [pscustomobject]@{
        ok          = ($errors.Count -eq 0)
        skipped     = $null
        deleted     = [int]$script:RetentionDeleted
        malformedSkipped = [int]$malformedSkipped
        unjournaled = [int]$unjournaled
        errors      = $errors.ToArray()
    }
}

Export-ModuleMember -Function @(
    'Get-ProfileManifestFileNames'
    'Copy-AutoUpgradeProfileState'
    'Mount-AutoUpgradeProfileDependencies'
    'Set-AutoUpgradePnpmVirtualStore'
    'New-AutoUpgradeSilentOverlay'
    'Get-AutoUpgradeState'
    'Set-AutoUpgradeStateValues'
    'Set-AutoUpgradeActiveTransaction'
    'Clear-AutoUpgradeActiveTransaction'
    'New-ProfileSnapshot'
    'New-AutoUpgradeArtifactId'
    'Test-SnapshotIntegrity'
    'Write-ScanReport'
    'Format-AutoUpgradeCommand'
    'Format-AutoUpgradeEntryText'
    'Get-AutoUpgradeRepairOwnerDecision'
    'Set-AutoUpgradeEntryFile'
    'Complete-AutoUpgradeTerminalState'
    'Invoke-AutoUpgradeRetention'
)
