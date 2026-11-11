#requires -Version 7.0
<#
.SYNOPSIS
    Build a candidate profile and verify it without touching production.

.DESCRIPTION
    Copies the live profile's manifest files into an isolated candidate home, installs
    the requested spec there, validates the candidate shape, then runs the bundle-layer
    dump gate and the isolated boot gate. The transaction reaches `verified` only after
    both gates pass *and* the report/entry evidence is finalised.

    `-NoBoot` is rehearsal-only: it produces phase `rehearsed`, which Switch refuses to
    promote. A real candidate must include boot evidence.

.PARAMETER Plugin
    Package name to stage, e.g. `dsh-lit-search`.

.PARAMETER Spec
    Version or source spec to install, e.g. `0.1.4`, `file:C:/x/y.tgz`, `github:a/b#sha`.

.PARAMETER SkipInstall
    Rehearsal mode: use `-CandidatePath` as-is instead of running the plugin install.
    The candidate must still have a parseable manifest and all declared dependencies.

.PARAMETER InstallTimeoutMs
    Hard ceiling for the candidate install. On timeout the whole process tree is killed,
    the transaction becomes failed, and the lock is released.
#>
[CmdletBinding()]
param(
    [string]$DshHome,
    [string]$Profile = 'web',
    [string]$Plugin,
    [string]$Spec,
    [switch]$SkipInstall,
    [string]$CandidatePath,
    [switch]$NoBoot,
    [string]$DshCommand,
    [string]$PnpmCommand,
    [ValidateRange(100, 1800000)][int]$InstallTimeoutMs = 900000,
    [ValidateRange(100, 600000)][int]$BootTimeoutMs = 60000,
    [ValidateRange(1, 120)][int]$BootProbeTimeoutSeconds = 10,
    [ValidateRange(0, 120)][int]$BootSettleSeconds = 15,
    [string]$OutputPath
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib\AutoUpgrade.Core.psm1')
Import-Module (Join-Path $PSScriptRoot 'lib\AutoUpgrade.Artifacts.psm1')
Import-Module (Join-Path $PSScriptRoot 'lib\AutoUpgrade.Transaction.psm1')
Import-Module (Join-Path $PSScriptRoot 'lib\AutoUpgrade.Gates.psm1')

$started = Get-Date
$now = $started.ToString('o')
$homeResolution = Resolve-AutoUpgradeCliHome -Override $DshHome -Explicit:$PSBoundParameters.ContainsKey('DshHome')
if (-not $homeResolution.ok) {
    $failed = Write-AutoUpgradeCliJson -Value ([ordered]@{
            ok = $false; phase = 'VERIFY'; status = 'invalid-home'; error = $homeResolution.error
        }) -OutputPath $OutputPath -Code 1
    Write-Output $failed.Json
    exit $failed.Code
}
$resolvedHome = $homeResolution.path
$dataDir = Join-Path $resolvedHome 'auto-upgrade'
$liveProfile = Join-Path $resolvedHome (Join-Path 'profiles' $Profile)
$journalPath = Join-Path $dataDir 'journal.jsonl'
$reportsDir = Join-Path $dataDir 'reports'
$txn = $null
$txnId = $null
$snapshot = $null
$lock = $null
$verificationFinalized = $false
$expectedFailureCode = 1
$report = $null
$jsonPath = $null

function Write-Result {
    param([Parameter(Mandatory = $true)]$Value, [int]$Code = 0)
    $result = Write-AutoUpgradeCliJson -Value $Value -DshHome $resolvedHome -OutputPath $OutputPath -Code $Code
    Write-Output $result.Json
    exit $result.Code
}

function Save-RecordObject {
    param([Parameter(Mandatory = $true)]$Record)
    Write-TextAtomic -Path $Record.recordPath -Text ((ConvertTo-CanonicalJson -Value $Record) + "`n")
}

function Write-VerifyMarkdown {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)]$Snapshot,
        [Parameter(Mandatory = $true)]$DumpGate,
        [Parameter(Mandatory = $true)][string]$BootLine,
        [Parameter(Mandatory = $true)][string]$Conclusion,
        [Parameter(Mandatory = $true)][string]$NextLine
    )
    $md = @"
# 候选验证 · $Profile · $Plugin@$Spec

- 事务：``$txnId``
- 结论：$Conclusion
- 验证级别：$achievedLevel
- 快照：``$($Snapshot.id)``

## 闸门
- dump-default：exit=$($DumpGate.exitCode)，timedOut=$($DumpGate.timedOut)，warnings=$($DumpGate.warnings)$(if ($DumpGate.error) { "，error=$($DumpGate.error)" })
$BootLine

## 下一步
$NextLine
"@
    Write-TextAtomic -Path $Path -Text (ConvertTo-AutoUpgradeSafeText -Text $md -DshHome $resolvedHome)
}

function Resolve-PnpmInvocation {
    param([string]$Override)

    $command = $Override
    if ([string]::IsNullOrWhiteSpace($command)) {
        $portable = Join-Path $resolvedHome 'dsh-runtimes\dsh-primary-runtime\dependencies\pnpm\bin\pnpm.mjs'
        if (Test-Path -LiteralPath $portable -PathType Leaf) {
            $command = $portable
        } else {
            $found = Get-Command pnpm -ErrorAction SilentlyContinue
            if ($null -eq $found -or -not $found.Source) {
                throw 'candidate build needs pnpm (neither the runtime pnpm.mjs nor pnpm on PATH was found)'
            }
            $command = $found.Source
        }
    }
    if (-not (Test-Path -LiteralPath $command -PathType Leaf)) { throw "pnpm command not found: $command" }
    $command = (Resolve-Path -LiteralPath $command).Path

    if ($command -match '\.ps1$') {
        $shim = $null
        foreach ($ext in @('.cmd', '.exe', '.bat')) {
            $candidate = [System.IO.Path]::ChangeExtension($command, $ext)
            if (Test-Path -LiteralPath $candidate -PathType Leaf) { $shim = $candidate; break }
        }
        if (-not $shim) { throw "pnpm resolved to a PowerShell script with no executable shim: $command" }
        $command = $shim
    }

    if ($command -match '\.mjs$') {
        $node = $null
        $nodeCandidates = @(
            (Join-Path $resolvedHome 'dsh-runtimes\dsh-primary-runtime\dependencies\node\node.exe')
            (Join-Path $resolvedHome 'dsh-runtimes\dsh-primary-runtime\dependencies\node\node')
        )
        foreach ($candidate in $nodeCandidates) {
            if (Test-Path -LiteralPath $candidate -PathType Leaf) { $node = $candidate; break }
        }
        if (-not $node) {
            $foundNode = Get-Command node -ErrorAction SilentlyContinue
            if ($foundNode -and $foundNode.Source) { $node = $foundNode.Source }
        }
        if (-not $node) { throw 'candidate build needs node to run the pnpm .mjs entrypoint' }
        return [pscustomobject]@{ FilePath = $node; Arguments = @($command, 'install', '--ignore-scripts', '--prefer-offline') }
    }

    return [pscustomobject]@{ FilePath = $command; Arguments = @('install', '--ignore-scripts', '--prefer-offline') }
}

function Assert-CandidateShape {
    param(
        [Parameter(Mandatory = $true)][string]$CandidateHome,
        [Parameter(Mandatory = $true)][string]$ProfileName,
        [Parameter(Mandatory = $true)][string]$ExpectedPlugin,
        [Parameter(Mandatory = $true)][string]$ExpectedSpec
    )

    $profileDir = Join-Path $CandidateHome (Join-Path 'profiles' $ProfileName)
    if (-not (Test-Path -LiteralPath $profileDir -PathType Container)) {
        throw 'candidate profile directory is missing'
    }
    $manifestPath = Join-Path $profileDir 'package.json'
    if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) {
        throw 'candidate profile has no package.json'
    }
    $manifestObj = $null
    try { $manifestObj = Get-JsonFile -Path $manifestPath } catch { throw "candidate package.json is not parseable: $($_.Exception.Message)" }
    $deps = @(Get-ProfileDependencies -DshHome $CandidateHome -Profile $ProfileName)
    $missing = @($deps | Where-Object { -not $_.present })
    if ($missing.Count -gt 0) {
        $names = ($missing | ForEach-Object { $_.name }) -join ', '
        throw "candidate is missing declared dependencies: $names"
    }

    if (-not $manifestObj.Contains('dependencies') -or -not $manifestObj['dependencies'] -or
        -not $manifestObj['dependencies'].Contains($ExpectedPlugin)) {
        throw "candidate manifest does not declare $ExpectedPlugin"
    }
    $declaredSpec = [string]$manifestObj['dependencies'][$ExpectedPlugin]
    if ($declaredSpec -cne $ExpectedSpec) {
        throw "candidate manifest asks for '$declaredSpec', not the requested '$ExpectedSpec'"
    }

    $installedManifest = Join-Path (Join-Path (Join-Path $profileDir 'node_modules') $ExpectedPlugin) 'package.json'
    if (-not (Test-Path -LiteralPath $installedManifest -PathType Leaf)) {
        throw "candidate install finished but $ExpectedPlugin is missing from node_modules"
    }
    $installedPkg = Get-JsonFile -Path $installedManifest
    $installedName = if ($installedPkg -and $installedPkg.Contains('name')) { [string]$installedPkg['name'] } else { '' }
    if ($installedName -cne $ExpectedPlugin) {
        throw "candidate package name mismatch: expected '$ExpectedPlugin', found '$installedName'"
    }
    $installedVersion = if ($installedPkg.Contains('version')) { [string]$installedPkg['version'] } else { '' }
    if ($null -eq (ConvertTo-SemVer -Version $installedVersion)) {
        throw "candidate package has an invalid installed version: '$installedVersion'"
    }

    $kind = Get-PluginSpecKind -Spec $ExpectedSpec
    $resolution = if ($kind -eq 'npm') {
        if ($ExpectedSpec -in @('latest', 'next', 'beta', 'alpha', 'canary')) {
            throw "candidate spec '$ExpectedSpec' is a moving dist-tag; request an exact version or range"
        }
        if (-not (Test-SemVerRange -Version $installedVersion -Range $ExpectedSpec)) {
            throw "installed $ExpectedPlugin@$installedVersion does not satisfy requested '$ExpectedSpec'"
        }
        'semver-satisfied'
    } elseif ($kind -in @('file', 'link', 'git', 'workspace')) {
        'declared-source-spec'
    } else {
        throw "candidate spec '$ExpectedSpec' has unsupported source kind '$kind'"
    }

    return [pscustomobject]@{
        dependencies = $deps
        target       = [ordered]@{
            plugin           = $ExpectedPlugin
            requestedSpec    = $ExpectedSpec
            sourceKind       = $kind
            installedVersion = $installedVersion
            resolution       = $resolution
        }
    }
}

try { $null = Assert-AutoUpgradeProfileName -Profile $Profile } catch {
    Write-Result ([ordered]@{ ok = $false; phase = 'VERIFY'; error = $_.Exception.Message }) 1
}
if (-not (Test-Path -LiteralPath (Join-Path $liveProfile 'package.json') -PathType Leaf)) {
    Write-Result ([ordered]@{ ok = $false; phase = 'VERIFY'; error = "profile '$Profile' not found at live home" }) 1
}
if ([string]::IsNullOrWhiteSpace($Plugin) -or [string]::IsNullOrWhiteSpace($Spec)) {
    Write-Result ([ordered]@{ ok = $false; phase = 'VERIFY'; error = 'Plugin and Spec are required for every candidate verification' }) 1
}
try { $null = Assert-AutoUpgradePackageName -Package $Plugin } catch {
    Write-Result ([ordered]@{ ok = $false; phase = 'VERIFY'; error = $_.Exception.Message }) 1
}

# Resolve an explicit host before acquiring the lock or creating a transaction. A command
# without its own installation must fail closed, never borrow the ambient DSH identity.
$hostDescriptor = $null
try {
    $hostDescriptor = Resolve-AutoUpgradeHostDescriptor -DshHome $resolvedHome -DshCommand $DshCommand
} catch {
    if (-not [string]::IsNullOrWhiteSpace($DshCommand)) {
        Write-Result ([ordered]@{
                ok = $false; phase = 'VERIFY'; status = 'host-descriptor-invalid'
                reasonCode = 'HOST_BINDING_INVALID'; error = $_.Exception.Message
            }) 2
    }
}

try {
    New-Item -ItemType Directory -Force -Path $reportsDir | Out-Null
    $lock = Enter-AutoUpgradeLock -Path (Join-Path $dataDir 'locks\upgrade.lock')
    if ($null -eq $lock) {
        Write-Result ([ordered]@{ ok = $false; phase = 'VERIFY'; status = 'locked'; hint = 'another transaction holds locks/upgrade.lock' }) 3
    }
    $knownState = Get-AutoUpgradeState -DshHome $resolvedHome
    $knownOwner = if ($knownState.Contains('activeTransaction')) { [string]$knownState['activeTransaction'] } else { $null }
    $lifecycle = Get-AutoUpgradeLifecycleProblems -DataDir $dataDir -StateOwner $knownOwner
    if (@($lifecycle.problems).Count -gt 0) {
        Write-Result ([ordered]@{
                ok = $false; phase = 'VERIFY'; status = 'transaction-active'
                activeTransaction = $lifecycle.activeOwner
                activeTransactions = @($lifecycle.activeTxnIds)
                error = ($lifecycle.problems -join '; ')
            }) 3
    }
    Add-JournalEntry -Path $journalPath -Phase 'CANDIDATE' -Target $Profile -Op 'verify.start' -Ok $true

    $stamp = New-AutoUpgradeArtifactId -Now $now -PathTemplates @(
        (Join-Path $reportsDir '{id}-verify.json')
        (Join-Path $reportsDir '{id}-verify.md')
    )

    # Snapshot before anything else, so a bad candidate always has a rollback point.
    $hostVersion = if ($null -ne $hostDescriptor) { $hostDescriptor.version } else { (Get-DshVersion -DshHome $resolvedHome).version }
    $snapshot = New-ProfileSnapshot -DshHome $resolvedHome -Profile $Profile -SnapshotRoot (Join-Path $dataDir 'snapshots') -Now $now -DshVersion $hostVersion

    $txnId = "$Profile-" + $started.ToString('yyyyMMddHHmmss') + '-' + (Get-ShortHash -Text "$Profile|$Plugin|$Spec|$now" -Length 6)
    $candidateHome = Join-Path $dataDir "shadow\$txnId\home"
    $candidateProfile = Join-Path $candidateHome (Join-Path 'profiles' $Profile)
    $txn = New-AutoUpgradeTransaction -DataDir $dataDir -Profile $Profile -LivePath $liveProfile -CandidatePath $candidateProfile -Now $now -TxnId $txnId
    $null = Set-AutoUpgradeActiveTransaction -DshHome $resolvedHome -TxnId $txnId

    $null = Set-AutoUpgradeEntryFile -DshHome $resolvedHome -TxnId $txnId -Phase "CANDIDATE（$txnId）" `
        -Summary '正在隔离 home 中构建并验证候选；生产 profile 未改动。' `
        -ProductionState '未动。候选安装只发生在 shadow/ 下。' `
        -RecoveryCommand (Format-AutoUpgradeCommand -Script 'Restore-AutoUpgrade.ps1' -Arguments @('-TxnId', $txnId)) `
        -Evidence ("- 事务记录：`$DSH_HOME/auto-upgrade/tx/$txnId.json`n- 日志：`$DSH_HOME/auto-upgrade/journal.jsonl") `
        -Now $now

    if ($SkipInstall) {
        if ([string]::IsNullOrWhiteSpace($CandidatePath) -or -not (Test-Path -LiteralPath $CandidatePath -PathType Container)) {
            throw '-SkipInstall requires an existing -CandidatePath directory'
        }
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $candidateProfile) | Out-Null
        Copy-Item -LiteralPath $CandidatePath -Destination $candidateProfile -Recurse -Force
    } else {
        # Candidate profile starts as a copy of the live manifest files only.
        New-Item -ItemType Directory -Force -Path $candidateProfile | Out-Null
        foreach ($name in (Get-ProfileManifestFileNames)) {
            $src = Join-Path $liveProfile $name
            if (Test-Path -LiteralPath $src -PathType Leaf) { Copy-Item -LiteralPath $src -Destination (Join-Path $candidateProfile $name) -Force }
        }

        # Install with pnpm directly instead of `dsh plugin add`: the plugin command
        # enforces the host compatibility gate and refuses the whole install when an
        # unrelated dependency is incompatible. The candidate is judged by gates afterwards.
        $manifest = Join-Path $candidateProfile 'package.json'
        $manifestObj = Get-Content -LiteralPath $manifest -Raw | ConvertFrom-Json -AsHashtable
        if (-not $manifestObj.Contains('dependencies') -or $null -eq $manifestObj['dependencies']) {
            $manifestObj['dependencies'] = @{}
        }
        $manifestObj['dependencies'][$Plugin] = $Spec
        Write-TextAtomic -Path $manifest -Text ((ConvertTo-Json -InputObject $manifestObj -Depth 20) + "`n")

        $expectedFailureCode = 2
        $pnpm = Resolve-PnpmInvocation -Override $PnpmCommand
        try {
            $installRun = Invoke-ProcessWithTimeout -FilePath $pnpm.FilePath -Arguments $pnpm.Arguments `
                -TimeoutMs $InstallTimeoutMs -WorkingDirectory $candidateProfile
        } catch {
            Add-JournalEntry -Path $journalPath -Phase 'CANDIDATE' -Target $txnId -Op 'verify.install-failed' -Ok $false -Detail @{ error = $_.Exception.Message }
            throw "candidate install could not start: $($_.Exception.Message)"
        }
        $installOutput = ([string]$installRun.stdout + "`n" + [string]$installRun.stderr).Trim()
        if ($installRun.timedOut) {
            Add-JournalEntry -Path $journalPath -Phase 'CANDIDATE' -Target $txnId -Op 'verify.install-timeout' -Ok $false -Detail @{ timeoutMs = $InstallTimeoutMs }
            throw "candidate install timed out after $InstallTimeoutMs ms"
        }
        if ($installRun.captureError) {
            Add-JournalEntry -Path $journalPath -Phase 'CANDIDATE' -Target $txnId -Op 'verify.install-capture-failed' -Ok $false -Detail @{ error = [string]$installRun.captureError }
            throw "candidate install capture failed: $($installRun.captureError)"
        }
        if ($installRun.cleanupTimedOut) {
            Add-JournalEntry -Path $journalPath -Phase 'CANDIDATE' -Target $txnId -Op 'verify.install-cleanup-failed' -Ok $false
            throw 'candidate install output cleanup timed out'
        }
        if ($installRun.exitCode -ne 0) {
            Add-JournalEntry -Path $journalPath -Phase 'CANDIDATE' -Target $txnId -Op 'verify.install-failed' -Ok $false -Detail @{ code = $installRun.exitCode }
            $tail = ($installOutput -split "`n" | Select-Object -Last 3) -join ' '
            throw "candidate install failed (exit $($installRun.exitCode)): $tail"
        }
    }

    $expectedFailureCode = 2
    $shape = Assert-CandidateShape -CandidateHome $candidateHome -ProfileName $Profile `
        -ExpectedPlugin $Plugin -ExpectedSpec $Spec
    $txn.target = $shape.target
    $txn = Set-AutoUpgradePhase -Record $txn -Phase 'staged' -JournalPath $journalPath
    $expectedFailureCode = 1

    $dumpGate = Invoke-DumpGate -DshCommand $DshCommand -Profile $Profile -DshHome $candidateHome -TargetBundle $Plugin
    $bootGate = $null
    if (-not $NoBoot -and $dumpGate.ok) {
        $bootGate = Invoke-BootGate -DshCommand $DshCommand -Profile $Profile -DshHome $candidateHome `
            -TimeoutMs $BootTimeoutMs -ProbeTimeoutSeconds $BootProbeTimeoutSeconds -SettleSeconds $BootSettleSeconds
    }

    $gatePassed = $dumpGate.ok -and ($NoBoot -or ($null -ne $bootGate -and $bootGate.ok))
    $gateDegraded = [bool]$dumpGate.degraded -or ($null -ne $bootGate -and [bool]$bootGate.degraded)
    $achievedLevel = if (-not $gatePassed) { 'failed' } elseif ($NoBoot) { 'rehearsed' } elseif ($gateDegraded) { 'degraded' } else { 'verified' }
    $readyToPromote = $achievedLevel -eq 'verified'

    # Gates execute the candidate's own plugin code. Validate the target *after* those
    # processes have stopped and drained: a manifest rewritten during boot must not inherit
    # the pre-gate target metadata and be frozen as a valid candidate.
    if ($gatePassed) {
        $expectedFailureCode = 2
        $postGateShape = Assert-CandidateShape -CandidateHome $candidateHome -ProfileName $Profile `
            -ExpectedPlugin $Plugin -ExpectedSpec $Spec
        $txn.target = $postGateShape.target
        $expectedFailureCode = 1
    }

    # Gates may let the candidate host write settings/lock manifests during boot.
    # Freeze identity only after every gate has settled, then finalize against this value.
    $txn = Set-AutoUpgradeCandidateFingerprint -Record $txn

    if (-not $gatePassed) {
        $txn.phase = 'failed'
        $txn.error = if (-not $dumpGate.ok) { "dump gate: $($dumpGate.error)" } else { "boot gate: $($bootGate.error)" }
        $txn.evidenceComplete = $false
        $txn.readyToPromote = $false
        $txn.verificationLevel = 'failed'
        Save-RecordObject -Record $txn
        Add-JournalEntry -Path $journalPath -Phase 'failed' -Target $txnId -Op 'verify.failed' -Ok $false -Detail @{ error = $txn.error }
    }

    $report = [ordered]@{
        schemaVersion     = 3
        generatedAt       = $now
        mode              = 'verify'
        txnId             = $txnId
        profile           = $Profile
        plugin            = $Plugin
        spec              = $Spec
        target            = $txn.target
        ok                = $gatePassed
        gatePassed        = $gatePassed
        finalized         = $false
        verificationLevel = if ($gatePassed) { 'pending' } else { 'failed' }
        readyToPromote    = $false
        evidenceComplete  = $false
        snapshot          = [ordered]@{ id = $snapshot.id; path = $snapshot.path }
        candidate         = [ordered]@{
            path              = $candidateProfile
            contentFingerprint = [string]$txn.candidateContentFingerprint
            fileCount         = [int]$txn.candidateContentFileCount
            totalBytes        = [long]$txn.candidateContentBytes
        }
        gates             = [ordered]@{
            dump = ConvertTo-GateEvidence -Gate $dumpGate
            boot = if ($bootGate) { ConvertTo-GateEvidence -Gate $bootGate } else {
                [ordered]@{
                    gate = 'start'; ok = $false; exitCode = $null; timedOut = $false; warnings = 0
                    note = $null; url = $null; status = 'skipped'; marker = $false; durationMs = 0
                    error = $null; reason = if ($NoBoot) { 'NoBoot rehearsal' } else { 'dump gate failed' }
                }
            }
        }
        evidence          = '$DSH_HOME/auto-upgrade'
    }
    if (-not $gatePassed) { $report['error'] = $txn.error }
    $jsonPath = Join-Path $reportsDir "$stamp-verify.json"
    $mdPath = Join-Path $reportsDir "$stamp-verify.md"
    $safeReport = ConvertTo-AutoUpgradeSafeValue -Value $report -DshHome $resolvedHome
    Write-TextAtomic -Path $jsonPath -Text ((ConvertTo-CanonicalJson -Value $safeReport) + "`n")

    $bootLine = if ($NoBoot) { '- boot：skipped（rehearsal，不产生可提升候选）' } elseif ($bootGate) { "- boot：$(if ($bootGate.ok) { 'ok' } else { 'failed' })，HTTP $($bootGate.status)，marker=$($bootGate.marker)，$($bootGate.durationMs) ms" } else { '- boot：not run（dump gate failed）' }
    $nextLine = if ($gatePassed) {
        '- 证据最终化中；完成后本文件会被更新。'
    } else {
        '修复后重跑 verify；生产面未改动。'
    }
    $conclusion = if ($gatePassed) { '闸门已通过，等待证据最终化' } else { '未通过，生产未动' }
    Write-VerifyMarkdown -Path $mdPath -Snapshot $snapshot -DumpGate $dumpGate -BootLine $bootLine `
        -Conclusion $conclusion -NextLine $nextLine

    $pendingPhase = if ($gatePassed) { 'FINALIZING' } else { 'FAILED' }
    $entryResult = Set-AutoUpgradeEntryFile -DshHome $resolvedHome -TxnId $txnId -Phase "$pendingPhase（$txnId）" `
        -Summary $(if ($gatePassed) { '候选已通过 dump+boot 闸门，正在最终化证据；生产 profile 未改动。' } else { "候选未通过闸门，生产 profile 未改动：$($txn.error)" }) `
        -ProductionState '未动。候选文件位于 shadow/ 下，可安全重试或回滚。' `
        -RecoveryCommand (Format-AutoUpgradeCommand -Script 'Restore-AutoUpgrade.ps1' -Arguments @('-TxnId', $txnId)) `
        -Evidence ("- 报告：`$DSH_HOME/auto-upgrade/reports/$stamp-verify.md`n- 事务记录：`$DSH_HOME/auto-upgrade/tx/$txnId.json") `
        -Now $now
    if (-not $entryResult.written) { throw "verify entry ownership moved to '$($entryResult.skippedFor)'" }

    if ($gatePassed) {
        $pendingHash = Get-FileHashHex -Path $jsonPath
        $txn = Complete-AutoUpgradeVerification -Record $txn -JournalPath $journalPath -ReadyToPromote $readyToPromote `
            -ReportPath $jsonPath -ReportHash $pendingHash -VerificationLevel $achievedLevel

        $report['finalized'] = $true
        $report['verificationLevel'] = $achievedLevel
        $report['readyToPromote'] = [bool]$readyToPromote
        $report['evidenceComplete'] = $true
        $safeFinalReport = ConvertTo-AutoUpgradeSafeValue -Value $report -DshHome $resolvedHome
        Write-TextAtomic -Path $jsonPath -Text ((ConvertTo-CanonicalJson -Value $safeFinalReport) + "`n")
        $finalHash = Get-FileHashHex -Path $jsonPath
        $txn = Update-AutoUpgradeVerificationEvidence -Record $txn -JournalPath $journalPath `
            -ReportPath $jsonPath -ReportHash $finalHash
        $verificationFinalized = $true

        $nextLine = if ($readyToPromote) {
            Format-AutoUpgradeCommand -Script 'Invoke-AutoUpgradeSwitch.ps1' -Arguments @('-TxnId', $txnId, '-DryRun')
        } else {
            '本次是 rehearsal；去掉 -NoBoot 重新 verify 后才能进入可提升状态。'
        }
        $conclusion = if ($readyToPromote) { '通过，可预演切换' } else { '仅排练，不可提升' }
        Write-VerifyMarkdown -Path $mdPath -Snapshot $snapshot -DumpGate $dumpGate -BootLine $bootLine `
            -Conclusion $conclusion -NextLine $nextLine

        $phaseLabel = if ($readyToPromote) { 'VERIFIED' } else { 'REHEARSED' }
        $finalEntry = Set-AutoUpgradeEntryFile -DshHome $resolvedHome -TxnId $txnId -Phase "$phaseLabel（$txnId）" `
            -Summary $(if ($readyToPromote) { '候选已通过 dump+boot 闸门，等待人工预演/切换；生产 profile 仍未改动。' } else { '候选只完成 rehearsal（未启动宿主），不可提升；生产未改动。' }) `
            -ProductionState '未动。候选文件位于 shadow/ 下，可安全重试或回滚。' `
            -RecoveryCommand (Format-AutoUpgradeCommand -Script 'Restore-AutoUpgrade.ps1' -Arguments @('-TxnId', $txnId)) `
            -Evidence ("- 报告：`$DSH_HOME/auto-upgrade/reports/$stamp-verify.md`n- 事务记录：`$DSH_HOME/auto-upgrade/tx/$txnId.json") `
            -Now (Get-Date).ToString('o')
        if (-not $finalEntry.written) { throw "final verify entry ownership moved to '$($finalEntry.skippedFor)'" }
    }

    $summaryHash = if (-not [string]::IsNullOrWhiteSpace([string]$txn.reportHash)) {
        [string]$txn.reportHash
    } else {
        Get-FileHashHex -Path $jsonPath
    }
    $summary = [ordered]@{
        ok                = $gatePassed
        phase             = $txn.phase
        txnId             = $txnId
        profile           = $Profile
        report            = $mdPath
        reportJson        = $jsonPath
        reportHash        = $summaryHash
        snapshot          = $snapshot.id
        verificationLevel = $txn.verificationLevel
        evidenceComplete  = [bool]$txn.evidenceComplete
        readyToPromote    = [bool]$txn.readyToPromote
        gate              = [ordered]@{ dump = $dumpGate.ok; boot = if ($bootGate) { $bootGate.ok } else { $null } }
    }
    Write-Result $summary $(if ($gatePassed) { 0 } else { 2 })
} catch {
    $message = $_.Exception.Message
    if ($_.ScriptStackTrace) {
        $frame = ($_.ScriptStackTrace -split "`n" | Where-Object { $_ -match 'line \d+' } | Select-Object -First 1)
        if ($frame) { $message = "$message | $($frame.Trim())" }
    }
    $actualPhase = 'VERIFY'
    $entryError = $null
    if ($txnId) {
        try {
            $persisted = Get-JsonFile -Path (Join-Path $dataDir "tx\$txnId.json")
            if ($persisted) {
                $txn = $persisted
                if (-not $verificationFinalized) {
                    $verificationFinalized = Test-AutoUpgradeDurableFinalization -Record $txn
                }
                if (-not $verificationFinalized -and $txn.phase -notin @('committed', 'rolled-back', 'aborted', 'promoted')) {
                    $txn.phase = 'failed'
                    $txn.error = $message
                    $txn.evidenceComplete = $false
                    $txn.readyToPromote = $false
                    $txn.verificationLevel = 'failed'
                    Save-RecordObject -Record $txn
                }
                $actualPhase = [string]$txn.phase
            }
        } catch { }
        if (-not $verificationFinalized -and $null -ne $report -and -not [string]::IsNullOrWhiteSpace($jsonPath) -and
            (Test-Path -LiteralPath $jsonPath -PathType Leaf)) {
            try {
                $report['ok'] = $false
                $report['finalized'] = $false
                $report['evidenceComplete'] = $false
                $report['readyToPromote'] = $false
                $report['verificationLevel'] = 'failed'
                $report['error'] = (ConvertTo-AutoUpgradeSafeText -Text $message -DshHome $resolvedHome)
                $safeFailureReport = ConvertTo-AutoUpgradeSafeValue -Value $report -DshHome $resolvedHome
                Write-TextAtomic -Path $jsonPath -Text ((ConvertTo-CanonicalJson -Value $safeFailureReport) + "`n")
            } catch { }
        }
        if (-not $verificationFinalized) {
            try {
                $null = Set-AutoUpgradeEntryFile -DshHome $resolvedHome -TxnId $txnId -Phase "FAILED（$txnId · $actualPhase）" `
                    -Summary "候选验证异常终止：$message" `
                    -ProductionState '未动或候选已隔离；先运行恢复命令清理/保留候选，再重试。' `
                    -RecoveryCommand (Format-AutoUpgradeCommand -Script 'Restore-AutoUpgrade.ps1' -Arguments @('-TxnId', $txnId)) `
                    -Evidence ("- 事务记录：`$DSH_HOME/auto-upgrade/tx/$txnId.json`n- 日志：`$DSH_HOME/auto-upgrade/journal.jsonl") `
                    -Now (Get-Date).ToString('o')
            } catch { $entryError = $_.Exception.Message }
        } else {
            $durableLevel = if ($actualPhase -eq 'rehearsed') { 'rehearsed' } else { 'verified' }
            $durableNext = if ($durableLevel -eq 'verified') {
                Format-AutoUpgradeCommand -Script 'Invoke-AutoUpgradeSwitch.ps1' -Arguments @('-TxnId', $txnId, '-DryRun')
            } else {
                Format-AutoUpgradeCommand -Script 'Restore-AutoUpgrade.ps1' -Arguments @('-TxnId', $txnId)
            }
            if ($null -ne $snapshot -and $null -ne $dumpGate -and -not [string]::IsNullOrWhiteSpace($mdPath)) {
                try {
                    $repairBoot = if ($NoBoot) { '- boot：skipped（rehearsal，不产生可提升候选）' } elseif ($bootGate) { "- boot：$(if ($bootGate.ok) { 'ok' } else { 'failed' })，HTTP $($bootGate.status)，marker=$($bootGate.marker)，$($bootGate.durationMs) ms" } else { '- boot：not run（dump gate failed）' }
                    Write-VerifyMarkdown -Path $mdPath -Snapshot $snapshot -DumpGate $dumpGate -BootLine $repairBoot `
                        -Conclusion "证据已最终化（$durableLevel），但收尾操作失败" -NextLine $durableNext
                } catch { $entryError = "evidence was finalized and entry repair is pending: $($_.Exception.Message)" }
            }
            try {
                $phaseLabel = if ($durableLevel -eq 'verified') { 'VERIFIED' } else { 'REHEARSED' }
                $repairEntry = Set-AutoUpgradeEntryFile -DshHome $resolvedHome -TxnId $txnId -Phase "$phaseLabel（$txnId · 收尾失败）" `
                    -Summary "证据已最终化，但收尾操作失败：$message" `
                    -ProductionState '未动。候选位于 shadow/ 下；事务证据已最终化，可先 DryRun 复核再决定后续。' `
                    -RecoveryCommand $durableNext `
                    -Evidence ("- 报告：`$DSH_HOME/auto-upgrade/reports/$stamp-verify.md`n- 事务记录：`$DSH_HOME/auto-upgrade/tx/$txnId.json") `
                    -Now (Get-Date).ToString('o')
                if (-not $repairEntry.written) { $entryError = "evidence was finalized, but entry ownership moved to '$($repairEntry.skippedFor)'" }
            } catch { $entryError = "evidence was finalized, but entry repair failed: $($_.Exception.Message)" }
        }
    }
    try {
        Add-JournalEntry -Path $journalPath -Phase 'CANDIDATE' -Target $Profile -Op 'verify.error' -Ok $false -Detail @{ error = $message; txnId = $txnId }
    } catch { }
    $failure = [ordered]@{
        ok    = $false
        phase = $actualPhase
        txnId = $txnId
        error = ConvertTo-AutoUpgradeSafeText -Text $message -DshHome $resolvedHome
    }
    if ($actualPhase -eq 'verified') {
        $failure.next = Format-AutoUpgradeCommand -Script 'Invoke-AutoUpgradeSwitch.ps1' -Arguments @('-TxnId', $txnId, '-DryRun')
    } elseif ($actualPhase -eq 'rehearsed') {
        $failure.next = Format-AutoUpgradeCommand -Script 'Restore-AutoUpgrade.ps1' -Arguments @('-TxnId', $txnId)
    }
    if ($entryError) { $failure.entryError = $entryError }
    Write-Result $failure $(if ($txnId) { $expectedFailureCode } else { 1 })
} finally {
    Exit-AutoUpgradeLock -Lock $lock
}
