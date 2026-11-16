#requires -Version 7.0
<#
.SYNOPSIS
    Promote a verified candidate, or roll back / commit an existing transaction.

.DESCRIPTION
    The switch is two directory renames and nothing else. The live profile is moved
    into `quarantine/<txnId>/original` before the candidate takes its place, so a
    failure always has somewhere to go back to.

    Exactly one action is accepted: -DryRun, -Confirm, -Rollback or -Commit. Every
    mutation (confirm, rollback, commit) holds `locks/upgrade.lock`, then re-reads the
    transaction record inside the lock. -DryRun calls the same pure preflight as a real
    promotion but never acquires the lock and never writes. A running host keeps its
    files open; stop it first.

    Exit codes: 0 success/no-op, 2 execution or precondition failure, 3 confirmation
    required, conflicting arguments, or a busy lock.
#>
[CmdletBinding()]
param(
    [string]$DshHome,
    [Parameter(Mandatory = $true)][string]$TxnId,
    [switch]$DryRun,
    [switch]$Confirm,
    [switch]$Rollback,
    [switch]$Commit,
    [switch]$Postcheck,
    [switch]$StagedActivation,
    [string]$DshCommand,
    [string]$ToolProbePath
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib\AutoUpgrade.Core.psm1')
Import-Module (Join-Path $PSScriptRoot 'lib\AutoUpgrade.Artifacts.psm1')
Import-Module (Join-Path $PSScriptRoot 'lib\AutoUpgrade.Transaction.psm1')
Import-Module (Join-Path $PSScriptRoot 'lib\AutoUpgrade.Evidence.psm1')
Import-Module (Join-Path $PSScriptRoot 'lib\AutoUpgrade.Gates.psm1')
Import-Module (Join-Path $PSScriptRoot 'lib\AutoUpgrade.Health.psm1')
Import-Module (Join-Path $PSScriptRoot 'lib\AutoUpgrade.Isolation.psm1')

$homeResolution = Resolve-AutoUpgradeCliHome -Override $DshHome -Explicit:$PSBoundParameters.ContainsKey('DshHome')
if (-not $homeResolution.ok) {
    $failed = Write-AutoUpgradeCliJson -Value ([ordered]@{
            ok = $false; phase = 'SWITCH'; status = 'invalid-home'; error = $homeResolution.error
        }) -Code 1
    Write-Output $failed.Json
    exit $failed.Code
}
$resolvedHome = $homeResolution.path
$dataDir = Join-Path $resolvedHome 'auto-upgrade'
$journalPath = Join-Path $dataDir 'journal.jsonl'
$record = $null
$lock = $null
$actionStartPhase = $null
$stateChanged = $false
$recordHashAtStart = $null
$terminalPhases = @('committed', 'rolled-back', 'aborted')
$expectedFailureCode = 1

function Write-Result {
    param([Parameter(Mandatory = $true)]$Value, [int]$Code = 0)
    $result = Write-AutoUpgradeCliJson -Value $Value -DshHome $resolvedHome -Code $Code
    Write-Output $result.Json
    exit $result.Code
}

function Set-FailureEntry {
    param(
        [string]$Phase,
        [string]$Summary,
        [string]$ProductionState,
        [string[]]$Evidence = @(),
        [string]$RecoveryCommand
    )
    if ($null -eq $record) { return $false }
    if ([string]::IsNullOrWhiteSpace($RecoveryCommand)) {
        $RecoveryCommand = Format-AutoUpgradeCommand -Script 'Restore-AutoUpgrade.ps1' -Arguments @('-TxnId', $TxnId)
    }
    $entry = Set-AutoUpgradeEntryFile -DshHome $resolvedHome -TxnId $TxnId -Phase $Phase `
        -Summary $Summary `
        -ProductionState $ProductionState `
        -RecoveryCommand $RecoveryCommand `
        -Evidence (($Evidence -join "`n") + "`n- 日志：`$DSH_HOME/auto-upgrade/journal.jsonl") `
        -Now (Get-Date).ToString('o')
    return [bool]$entry.written
}

function Resolve-SwitchHostDescriptor {
    <#
    .SYNOPSIS  One host identity for Postcheck and Commit.
    .DESCRIPTION  An explicit -DshCommand must resolve or fail; it is never rescued by the
                  ambient installation. Without an explicit command a resolution failure is
                  tolerated only for the legacy version/source evidence path.
    #>
    if (-not [string]::IsNullOrWhiteSpace($DshCommand)) {
        return (Resolve-AutoUpgradeHostDescriptor -DshHome $resolvedHome -DshCommand $DshCommand)
    }
    try { return (Resolve-AutoUpgradeHostDescriptor -DshHome $resolvedHome) } catch { return $null }
}

function Add-SwitchStep {
    <# .SYNOPSIS Append one durable record step before a side effect starts. #>
    param($Record, [Parameter(Mandatory = $true)][string]$Name, [hashtable]$Fields = @{})
    $step = [ordered]@{ step = $Name; at = (Get-Date).ToString('o') }
    foreach ($key in $Fields.Keys) { $step[$key] = $Fields[$key] }
    $Record.steps = @(@($Record.steps) + @($step))
    Write-TextAtomic -Path $Record.recordPath -Text ((ConvertTo-CanonicalJson -Value $Record) + "`n")
    return $Record
}

function Set-AttentionEntry {
    <# .SYNOPSIS Record a stopped site without claiming success or silently rolling back. #>
    param($Record, [string]$Message)
    $entry = Set-AutoUpgradeEntryFile -DshHome $resolvedHome -TxnId $TxnId `
        -Phase "ATTENTION（$TxnId）" `
        -Summary "$Message；脚本已停止新的标准副作用。" `
        -ProductionState '现役目录未再改动；请按 model-required 人工/模型核验，不要凭旧计划自动回退 foreign live。' `
        -RecoveryCommand (Format-AutoUpgradeCommand -Script 'Restore-AutoUpgrade.ps1' -Arguments @('-TxnId', $TxnId, '-DryRun')) `
        -Evidence ("- 事务记录：`$DSH_HOME/auto-upgrade/tx/$TxnId.json`n- 日志：`$DSH_HOME/auto-upgrade/journal.jsonl") `
        -Now (Get-Date).ToString('o')
    return [bool]$entry.written
}

function Invoke-SwitchStagedActivation {
    <#
    .SYNOPSIS  Prove the promoted core profile can be enabled in bounded batches.
    .DESCRIPTION  Runs after the two renames and before the normal Postcheck boot. Every
                  isolatable profile bundle starts disabled through a native --patch overlay;
                  batches of at most five are then enabled. The host is always stopped between
                  probes. This is runtime evidence for the promoted profile, not a rename step.
    #>
    param(
        [Parameter(Mandatory = $true)]$Record
    )
    $manifestPath = Join-Path ([string]$Record.livePath) 'package.json'
    if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) {
        throw "staged activation: live package.json not found: $manifestPath"
    }
    $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
    $bundles = @($manifest.dsh.profile.bundles)
    if ($bundles.Count -eq 0) {
        throw 'staged activation: live profile declares no bundles'
    }
    $configText = Get-AutoUpgradeConfigText -DshCommand $DshCommand -Profile $profileName `
        -DshHome $resolvedHome -TimeoutMs 60000
    $stagedDir = Join-Path $dataDir "shadow\$TxnId\staged"
    New-Item -ItemType Directory -Force -Path $stagedDir | Out-Null
    $state = @{ count = 0; lastGate = $null }
    $writer = {
        param([string[]]$entryIds)
        $state.count++
        $path = Join-Path $stagedDir ('overlay-{0:D2}.yml' -f $state.count)
        return (New-AutoUpgradeSilentOverlay -Path $path -EntryIds $entryIds)
    }
    $boot = {
        param([string[]]$patchPaths)
        $gate = Invoke-BootGate -DshCommand $DshCommand -Profile $profileName -DshHome $resolvedHome `
            -TimeoutMs 60000 -SettleSeconds 5 -PatchPaths @($patchPaths) `
            -SandboxRoot (Join-Path $resolvedHome (Join-Path 'auto-upgrade' (Join-Path 'sandbox' "$TxnId-gate"))) -RequireDaemonIsolation
        $state.lastGate = $gate
        return [bool]$gate.ok
    }
    $result = Invoke-AutoUpgradeStagedActivation -ConfigText $configText -Bundles $bundles `
        -BatchSize 5 -OverlayWriter $writer -BootProbe $boot
    $evidence = [ordered]@{
        schemaVersion = 1
        kind          = 'staged-activation'
        txnId         = [string]$Record.txnId
        profile       = [string]$Record.profile
        bundles       = @($bundles)
        enabled       = @($result.enabled)
        failed        = @($result.failed)
        kept          = @($result.kept)
        inactive      = @($result.inactive)
        probes        = @($result.probes)
        snapshot      = [ordered]@{
            before = [ordered]@{
                declared = @($result.declared)
                active   = @($result.active)
                kept     = @($result.kept)
                inactive = @($result.inactive)
            }
            after  = [ordered]@{
                enabled  = @($result.enabled)
                failed   = @($result.failed)
                kept     = @($result.kept)
                inactive = @($result.inactive)
            }
        }
        lastBootError = if ($null -ne $state.lastGate) { $state.lastGate.error } else { $null }
    }
    $evidencePath = Join-Path $stagedDir 'staged-activation.json'
    Write-TextAtomic -Path $evidencePath -Text ((ConvertTo-CanonicalJson -Value $evidence) + "`n")
    return [pscustomobject]@{
        Result       = $result
        EvidencePath = $evidencePath
        Evidence     = $evidence
    }
}

function Invoke-PostcheckEvidence {
    param(
        [Parameter(Mandatory = $true)]$Record,
        [Parameter(Mandatory = $true)][string]$JournalPath,
        [switch]$StagedActivation,
        [string]$ToolProbePath
    )
    $descriptor = Resolve-SwitchHostDescriptor
    $kind = [string]$Record.kind
    if ([string]::IsNullOrWhiteSpace($kind)) { $kind = 'upgrade' }
    # Pre-change tool A/B evidence is bound to this transaction's candidate. A postcheck
    # without it would produce a boot-only attestation that can never authorize Commit,
    # so refuse before starting any probe process. Revert transactions carry the matrix
    # for the restored base artifact on the same terms as an upgrade.
    $toolProbe = $null
    if (-not [string]::IsNullOrWhiteSpace($ToolProbePath)) {
        if (-not (Test-Path -LiteralPath $ToolProbePath -PathType Leaf)) {
            throw "pre-change tool A/B evidence '$ToolProbePath' was not found"
        }
        $toolProbeReport = Get-JsonFile -Path $ToolProbePath
        if ($null -eq $toolProbeReport) { throw "pre-change tool A/B evidence '$ToolProbePath' is empty" }
        $toolProbe = ConvertTo-ToolProbeEvidence -Report $toolProbeReport
    } else {
        # Standalone postcheck on an N1 transaction reuses the exact matrix frozen into
        # the verified report; the pre-N1 record schema cannot prove it ever had one.
        $schema = 0
        [void][int]::TryParse([string]$Record.schemaVersion, [ref]$schema)
        if ($schema -lt 5) {
            throw 'postcheck requires pre-change tool A/B evidence (re-run with -ToolProbePath)'
        }
        $reportPath = [string]$Record.reportPath
        if ([string]::IsNullOrWhiteSpace($reportPath) -or -not (Test-Path -LiteralPath $reportPath -PathType Leaf)) {
            throw "postcheck requires pre-change tool A/B evidence: verification report '$reportPath' was not found"
        }
        $verifiedReport = Get-JsonFile -Path $reportPath
        $frozen = if ($verifiedReport.Contains('toolProbe')) { $verifiedReport['toolProbe'] } elseif ($verifiedReport.Contains('toolAB')) { $verifiedReport['toolAB'] } else { $null }
        if ($null -eq $frozen -or $frozen -is [string]) {
            throw 'postcheck requires pre-change tool A/B evidence: the verification report has no tool matrix'
        }
        $toolProbe = ConvertTo-ToolProbeEvidence -Report $frozen
    }
    if ($null -ne $toolProbe) {
        # The matrix names the staged candidate bytes captured before Verify boots it. A boot
        # may write runtime files (settings.yaml) into the profile, so the frozen record
        # fingerprint can legitimately differ; the report records the staged identity.
        $expectedCandidateHash = [string]$Record.candidateContentFingerprint
        $recordReportPath = [string]$Record.reportPath
        if (-not [string]::IsNullOrWhiteSpace($recordReportPath) -and (Test-Path -LiteralPath $recordReportPath -PathType Leaf)) {
            $recordReport = Get-JsonFile -Path $recordReportPath
            $stagedHash = if ($recordReport.Contains('candidateSourceContentHash')) { [string]$recordReport['candidateSourceContentHash'] } else { '' }
            if (-not [string]::IsNullOrWhiteSpace($stagedHash)) { $expectedCandidateHash = $stagedHash }
        }
        if ([string]$toolProbe.sceneB.candidateHash -cne $expectedCandidateHash) {
            throw 'pre-change tool A/B scene B candidateHash does not match this transaction candidate'
        }
    }
    $attemptId = 'pc-' + (Get-ShortHash -Text ("$($Record.txnId)|$([guid]::NewGuid())|$((Get-Date).ToString('o'))") -Length 16)
    # Intent is durable before the probe side effect: a crash cannot leave an unexplained attempt.
    $Record = Add-SwitchStep -Record $Record -Name 'postcheck-intent' -Fields @{
        attemptId = $attemptId; scene = 'live-candidate'
    }
    # The all-disabled baseline must run before the ordinary fully-enabled boot: AC-6
    # is about what happens to the promoted profile, not about proving the final state
    # first. The ordinary boot still supplies the host-RPC attestation afterwards.
    $staged = $null
    $stagedError = $null
    if ($StagedActivation) {
        $targetKind = Get-AutoUpgradeTargetKind -TargetKind ([string]$Record.targetKind)
        if ($targetKind -ne 'core') {
            throw 'staged activation is only supported for core transactions'
        }
        try {
            $staged = Invoke-SwitchStagedActivation -Record $Record
        } catch {
            $stagedError = $_.Exception.Message
        }
        if ($null -ne $staged) {
            $Record = Add-SwitchStep -Record $Record -Name 'staged-activation' -Fields @{
                attemptId = $attemptId
                evidence  = $staged.EvidencePath
                failed    = @($staged.Result.failed)
                enabled   = @($staged.Result.enabled)
            }
        }
    }
    $gate = Invoke-BootGate -DshCommand $DshCommand -Profile $profileName -DshHome $resolvedHome -TimeoutMs 120000 -SettleSeconds 20 -HostProbe `
        -SandboxRoot (Join-Path $resolvedHome (Join-Path 'auto-upgrade' (Join-Path 'sandbox' "$TxnId-postcheck"))) -RequireDaemonIsolation
    if ($stagedError) {
        $gate.ok = $false
        $gate.error = "staged activation failed: $stagedError"
    } elseif ($null -ne $staged -and @($staged.Result.failed).Count -gt 0) {
        $gate.ok = $false
        $gate.error = "staged activation failed bundles: $(@($staged.Result.failed) -join ', ')"
    }
    if ($null -ne $descriptor -and -not [string]::IsNullOrWhiteSpace([string]$descriptor.executable)) {
        $attestationParams = @{
            Record = $Record; DshHome = $resolvedHome; Gate = $gate; HostDescriptor = $descriptor
            AttemptId = $attemptId; Scene = 'live-candidate'; RequireHostProbe = $true
        }
        if ($null -ne $toolProbe) {
            $attestationParams['RequireToolProbe'] = $true
            $attestationParams['ToolProbe'] = $toolProbe
        }
        $reference = Write-AutoUpgradePostcheckAttestation @attestationParams
    } else {
        $dshInfo = Get-DshVersion -DshHome $resolvedHome
        $attestationParams = @{
            Record = $Record; DshHome = $resolvedHome; Gate = $gate
            HostVersion = $dshInfo.version; HostSource = $dshInfo.source
            AttemptId = $attemptId; Scene = 'live-candidate'; RequireHostProbe = $true
        }
        if ($null -ne $toolProbe) {
            $attestationParams['RequireToolProbe'] = $true
            $attestationParams['ToolProbe'] = $toolProbe
        }
        $reference = Write-AutoUpgradePostcheckAttestation @attestationParams
    }
    $updated = Add-AutoUpgradeAttestationReference -Record $Record -Reference $reference -JournalPath $JournalPath
    # Raw + main + tx reference + fresh validator all describe one attempt. The probe result
    # alone is not the success criterion: identity/ownership drift after the probe must fail.
    $fresh = Test-AutoUpgradePostcheckEvidence -Record $updated -Scene 'live-candidate' -HostDescriptor $descriptor
    $ok = [bool]$gate.ok -and [bool]$fresh.ok
    return [pscustomobject]@{
        Record = $updated; Gate = $gate; Reference = $reference
        Ok = $ok; Problems = @($fresh.problems); AttemptId = $attemptId
    }
}

function Complete-RollbackOutcome {
    <#
    .SYNOPSIS  Persist a rollback terminal entry only after a live-base health decision.
    #>
    param(
        [Parameter(Mandatory = $true)]$Record,
        [Parameter(Mandatory = $true)][int]$PhysicalMs,
        [Parameter(Mandatory = $true)][string]$Context,
        [AllowNull()]$HostDescriptor
    )
    if ($null -eq $HostDescriptor) { $HostDescriptor = Resolve-SwitchHostDescriptor }
    $healthStatus = 'not-run'
    $healthMs = 0
    $healthError = $null
    $healthRef = $null
    $probed = $false
    $healthWatch = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        if ([string]$Record.phase -eq 'rolled-back') {
            $existing = Test-AutoUpgradeLiveBaseHealth -Record $Record -HostDescriptor $HostDescriptor
            if ($existing.ok) {
                $healthStatus = 'passed'
                $healthRef = $existing.reference
            } else {
                try {
                    $probed = $true
                    $health = Invoke-AutoUpgradeLiveBaseHealth -Record $Record -DshHome $resolvedHome `
                        -JournalPath $journalPath -DshCommand $DshCommand
                    $Record = $health.Record
                    $healthStatus = [string]$health.Status
                    $healthRef = $health.Reference
                } catch {
                    $healthStatus = 'unknown'
                    $healthError = $_.Exception.Message
                }
            }
        }
    } finally {
        $healthWatch.Stop()
        # An exception still consumed real health work; measuring only the success path
        # reported healthMs=0 and made totalMs lie about where the time went.
        if ($probed) { $healthMs = [int]$healthWatch.ElapsedMilliseconds }
    }
    $isAbort = [string]$Record.phase -eq 'aborted'
    if ($healthStatus -eq 'failed' -or $healthStatus -eq 'unknown') {
        $phase = "ATTENTION（已物理回滚，健康复验失败 $TxnId）"
        $summary = "$Context；两次 rename 已恢复原版本，但恢复后健康复验未通过。"
        $production = '已物理恢复；生产健康未知。不要再次自动提升候选，先读 attestation 与 journal。'
    } elseif ($healthStatus -eq 'passed') {
        $phase = "IDLE（已回滚并复验 $TxnId）"
        $summary = "$Context；原版本已恢复，并通过 live-base 健康复验。"
        $production = '已恢复：现役目录为原版本，且恢复后健康探针通过。'
    } else {
        $phase = "IDLE（$(if ($isAbort) { '已终止' } else { '已回滚' }) $TxnId）"
        $summary = "$Context；$(if ($isAbort) { '候选已丢弃，生产未动' } else { '生产已恢复为切换前版本' })。"
        $production = '生产面已恢复；候选/原版证据保留在 auto-upgrade 下。'
    }
    $entry = Complete-AutoUpgradeTerminalState -DshHome $resolvedHome -TxnId $TxnId `
        -Phase $phase -Summary $summary -ProductionState $production `
        -RecoveryCommand $recoveryScan `
        -Evidence ($txEvidence + "`n- 日志：`$DSH_HOME/auto-upgrade/journal.jsonl") `
        -Now (Get-Date).ToString('o')
    if (-not $entry.written) { throw "rollback entry ownership moved to '$($entry.skippedFor)'" }
    $rollback = $null
    if ([string]$Record.phase -eq 'rolled-back') {
        $rollback = [ordered]@{
            physicalMs   = $PhysicalMs
            healthMs     = $healthMs
            totalMs      = $PhysicalMs + $healthMs
            healthStatus = $healthStatus
            attestation  = if ($healthRef) { [ordered]@{ status = $healthRef.status; sha256 = $healthRef.sha256 } } else { $null }
        }
        if ($healthError) { $rollback['healthError'] = $healthError }
    }
    return [pscustomobject]@{
        Record        = $Record
        Entry         = $entry
        HealthStatus  = $healthStatus
        HealthError   = $healthError
        Rollback      = $rollback
        Success       = ($healthStatus -ne 'failed' -and $healthStatus -ne 'unknown')
    }
}

# Reject path traversal before deriving any file path from the id.
if ([string]::IsNullOrWhiteSpace($TxnId) -or $TxnId -match '[\\/]' -or $TxnId -in @('.', '..')) {
    Write-Result ([ordered]@{ ok = $false; phase = 'SWITCH'; error = 'invalid transaction id' }) 1
}

$actions = @()
if ($DryRun) { $actions += 'DryRun' }
if ($Confirm) { $actions += 'Confirm' }
if ($Rollback) { $actions += 'Rollback' }
if ($Commit) { $actions += 'Commit' }
if ($actions.Count -gt 1) {
    Write-Result ([ordered]@{
            ok = $false; phase = 'SWITCH'; status = 'conflicting-actions'; exit = 'confirmation-required'
            error = "exactly one action is allowed; got: $($actions -join ', ')"
        }) 3
}
if ($actions.Count -eq 0 -and -not $Postcheck) {
    Write-Result ([ordered]@{
            ok = $false; phase = 'SWITCH'; status = 'confirmation-required'; exit = 'confirmation-required'
            error = 'choose exactly one of -DryRun, -Confirm, -Postcheck, -Rollback or -Commit'
        }) 3
}
$mode = if ($actions.Count -eq 0) { 'Postcheck' } else { $actions[0] }
if ($Postcheck -and $mode -notin @('Confirm', 'Postcheck')) {
    Write-Result ([ordered]@{
            ok = $false; phase = 'SWITCH'; status = 'invalid-arguments'
            error = '-Postcheck is only valid alone or with -Confirm'
        }) 3
}
if ($StagedActivation -and -not $Postcheck) {
    Write-Result ([ordered]@{
            ok = $false; phase = 'SWITCH'; status = 'invalid-arguments'
            error = '-StagedActivation requires -Postcheck'
        }) 3
}

$isMutation = $mode -ne 'DryRun'
$recordPath = Join-Path $dataDir "tx\$TxnId.json"

try {
    if ($isMutation) {
        $lock = Enter-AutoUpgradeLock -Path (Join-Path $dataDir 'locks\upgrade.lock')
        if ($null -eq $lock) {
            Write-Result ([ordered]@{
                    ok = $false; phase = 'SWITCH'; txnId = $TxnId; status = 'locked'
                    hint = 'another transaction holds locks/upgrade.lock'
                }) 3
        }
    }
    if (-not (Test-Path -LiteralPath $recordPath -PathType Leaf)) {
        Write-Result ([ordered]@{ ok = $false; phase = 'SWITCH'; txnId = $TxnId; error = "transaction '$TxnId' not found" }) 1
    }

    # Re-read after acquiring the lock: the phase we saw before waiting may be stale.
    $record = Read-TransactionRecord -Path $recordPath
    $actionStartPhase = [string]$record.phase
    try { $recordHashAtStart = Get-FileHashHex -Path $recordPath } catch { }
    $profileName = [string]$record.profile
    $null = Assert-AutoUpgradeProfileName -Profile $profileName
    if ($StagedActivation -and (Get-AutoUpgradeTargetKind -TargetKind ([string]$record.targetKind)) -ne 'core') {
        Write-Result ([ordered]@{
                ok = $false; phase = 'SWITCH'; txnId = $TxnId; status = 'invalid-arguments'
                error = '-StagedActivation is only supported for core transactions'
            }) 3
    }
    $expectedFailureCode = 2
    $contextProblems = @(Get-AutoUpgradeTransactionContextProblems -Record $record -DshHome $resolvedHome -DataDir $dataDir)
    if ($contextProblems.Count -gt 0) {
        throw "transaction path context is invalid: $($contextProblems -join '; ')"
    }
    $expectedFailureCode = 1
    $recoveryScan = Format-AutoUpgradeCommand -Script 'Invoke-AutoUpgradeScan.ps1' -Arguments @('-Profiles', $profileName)
    $txEvidence = "- 事务记录：`$DSH_HOME/auto-upgrade/tx/$TxnId.json"

    # A terminal record may still need an idempotent entry/metadata repair, but a
    # non-terminal target must own the current lifecycle before any record or rename
    # write. Doing this inside the lock and before every branch keeps a newer owner safe.
    if ([string]$record.phase -notin $terminalPhases) {
        $authorityState = Get-AutoUpgradeState -DshHome $resolvedHome
        $authorityOwner = if ($authorityState.Contains('activeTransaction')) { [string]$authorityState['activeTransaction'] } else { $null }
        $lifecycle = Get-AutoUpgradeLifecycleProblems -DataDir $dataDir -TxnId $TxnId -StateOwner $authorityOwner
        if (@($lifecycle.problems).Count -gt 0) {
            Write-Result ([ordered]@{
                    ok = $false; changed = $false; phase = $record.phase; txnId = $TxnId
                    status = 'transaction-authority'; activeTransaction = $lifecycle.activeOwner
                    error = ($lifecycle.problems -join '; ')
                }) 3
        }
    }

    # A committed retry publishes entry/state only while this transaction still owns the
    # repair. A foreign active owner makes the retry a true no-op; a stale self-owner beside
    # another nonterminal transaction is an authority conflict.
    if ($mode -eq 'Commit' -and [string]$record.phase -eq 'committed') {
        $commitState = Get-AutoUpgradeState -DshHome $resolvedHome
        $commitStateOwner = if ($commitState.Contains('activeTransaction')) { [string]$commitState['activeTransaction'] } else { $null }
        if (-not [string]::IsNullOrWhiteSpace($commitStateOwner) -and $commitStateOwner -ne $TxnId) {
            Write-Result ([ordered]@{
                    ok = $true; changed = $false; phase = 'committed'; txnId = $TxnId
                    alreadyCommitted = $true; entryUpdated = $false
                    message = "committed retry left the newer owner '$commitStateOwner' untouched"
                }) 0
        }
        $commitLifecycle = Get-AutoUpgradeLifecycleProblems -DataDir $dataDir -TxnId $TxnId -StateOwner $commitStateOwner
        $otherNonterminal = @($commitLifecycle.activeTxnIds | Where-Object { [string]$_ -ne $TxnId })
        if (@($commitLifecycle.problems).Count -gt 0 -or $otherNonterminal.Count -gt 0) {
            $commitProblem = if (@($commitLifecycle.problems).Count -gt 0) {
                @($commitLifecycle.problems) -join '; '
            } else {
                'another nonterminal transaction exists'
            }
            Write-Result ([ordered]@{
                    ok = $false; changed = $false; phase = [string]$record.phase; txnId = $TxnId
                    status = 'transaction-authority'; reasonCode = 'OWNER_CONFLICT'
                    error = $commitProblem
                }) 3
        }
    }

    # Every non-read-only entry point gets its own schema gate. Old but valid evidence must
    # never authorize writes for an unknown record schema, and a precheck refusal must not
    # fall into the generic catch that rewrites the entry.
    if ($mode -in @('Commit', 'Postcheck', 'Confirm')) {
        $schemaProblems = @(Get-AutoUpgradeRecoverySchemaProblems -Record $record)
        if ($schemaProblems.Count -gt 0) {
            Write-Result ([ordered]@{
                    ok = $false; changed = $false; phase = $record.phase; txnId = $TxnId
                    status = 'schema-unsupported'; reasonCode = 'SCHEMA_UNSUPPORTED'
                    error = ($schemaProblems -join '; ')
                }) 2
        }
    }

    $switchHostDescriptor = $null
    if ($mode -in @('DryRun', 'Confirm')) {
        $switchHostDescriptor = Resolve-SwitchHostDescriptor
    }

    if ($mode -eq 'DryRun') {
        $plan = Get-AutoUpgradePromotePlan -Record $record -HostDescriptor $switchHostDescriptor
        $result = [ordered]@{
            ok         = [bool]$plan.canExecute
            dryRun     = $true
            changed    = $false
            txnId      = $TxnId
            phase      = $record.phase
            canExecute = [bool]$plan.canExecute
            errors     = @($plan.errors)
            steps      = @($plan.steps)
        }
        if ([string]$record.phase -eq 'verified' -and [string]$record.verificationLevel -eq 'degraded') {
            $result.status = 'degraded'
            $result.message = 'verification is degraded; this transaction is not promotable'
        }
        Write-Result $result $(if ($plan.canExecute) { 0 } else { 2 })
    }

    if ($mode -eq 'Rollback') {
        # Resolve before any rename: an explicit command that cannot identify its own
        # installation is a precondition failure, not an ambient fallback.
        $rollbackDescriptor = Resolve-SwitchHostDescriptor
        $plan = Get-AutoUpgradeRecoveryPlan -Record $record
        if ($plan.action -eq 'noop') {
            $state = Get-AutoUpgradeState -DshHome $resolvedHome
            $owner = if ($state.Contains('activeTransaction')) { [string]$state['activeTransaction'] } else { $null }
            if ([string]::IsNullOrWhiteSpace($owner)) { $owner = $null }
            $healthNeedsRepair = $false
            if ([string]$record.phase -eq 'rolled-back') {
                $existingHealth = Test-AutoUpgradeLiveBaseHealth -Record $record -HostDescriptor $rollbackDescriptor
                $healthNeedsRepair = -not [bool]$existingHealth.ok
            }
            if ($healthNeedsRepair) {
                # Reject an older terminal record before its health probe or evidence write.
                # A foreign-owner no-op without health work remains read-only and successful.
                $repairOwner = Get-AutoUpgradeRepairOwnerDecision -DshHome $resolvedHome -TxnId $TxnId
                if (-not $repairOwner.ok) {
                    Write-Result ([ordered]@{
                            ok = $false; changed = $false; phase = [string]$record.phase; txnId = $TxnId
                            status = 'transaction-authority'; reasonCode = [string]$repairOwner.reasonCode
                            error = [string]$repairOwner.reason
                        }) 3
                }
            }
            if ($owner -ne $TxnId -and -not ($null -eq $owner -and $healthNeedsRepair)) {
                Write-Result ([ordered]@{
                        ok = $true; changed = $false; phase = $record.phase; txnId = $TxnId
                        message = 'nothing to roll back; entry file left untouched'
                    }) 0
            }
            $outcome = Complete-RollbackOutcome -Record $record -PhysicalMs 0 -Context '终态回滚重试' `
                -HostDescriptor $rollbackDescriptor
            $stateChanged = [bool]$outcome.Entry.changed
            Write-Result ([ordered]@{
                    ok = [bool]$outcome.Success; changed = [bool]$stateChanged; phase = [string]$outcome.Record.phase; txnId = $TxnId
                    message = 'terminal rollback entry, active owner and live-base health repaired'
                    rollback = $outcome.Rollback
                }) $(if ($outcome.Success) { 0 } else { 2 })
        }
        $physicalWatch = [System.Diagnostics.Stopwatch]::StartNew()
        $expectedFailureCode = 2
        Invoke-RollbackTransaction -Record $record -JournalPath $journalPath
        $expectedFailureCode = 1
        $physicalMs = [int]$physicalWatch.ElapsedMilliseconds
        $stateChanged = $true
        $outcome = Complete-RollbackOutcome -Record $record -PhysicalMs $physicalMs -Context "事务 $TxnId 已执行物理回滚" `
            -HostDescriptor $rollbackDescriptor
        $record = $outcome.Record
        Write-Result ([ordered]@{
                ok = [bool]$outcome.Success; changed = $true; phase = [string]$record.phase; txnId = $TxnId
                rollback = $outcome.Rollback
            }) $(if ($outcome.Success) { 0 } else { 2 })
    }

    if ($mode -eq 'Commit') {
        $expectedFailureCode = 2
        $commitDescriptor = Resolve-SwitchHostDescriptor
        $completion = Complete-Transaction -Record $record -JournalPath $journalPath -HostDescriptor $commitDescriptor
        $expectedFailureCode = 1
        $stateChanged = -not [bool]$completion.alreadyCommitted
        $entryResult = Complete-AutoUpgradeTerminalState -DshHome $resolvedHome -TxnId $TxnId `
            -Phase "IDLE（已提交 $TxnId）" `
            -Summary "事务 $TxnId 已提交；现役 profile 保持候选版本。" `
            -ProductionState '已提交：现役目录为已验收版本；原版仍保留在 quarantine/ 下。' `
            -RecoveryCommand $recoveryScan `
            -Evidence ($txEvidence + "`n- 原版：`$DSH_HOME/auto-upgrade/quarantine/$TxnId/original`n- 日志：`$DSH_HOME/auto-upgrade/journal.jsonl") `
            -Now (Get-Date).ToString('o')
        if (-not $completion.alreadyCommitted -and -not $entryResult.written) {
            throw "commit entry ownership moved to '$($entryResult.skippedFor)'"
        }
        $stateChanged = $stateChanged -or [bool]$entryResult.changed
        Write-Result ([ordered]@{
                ok = $true
                changed = [bool]$stateChanged
                phase = 'committed'; txnId = $TxnId
                alreadyCommitted = [bool]$completion.alreadyCommitted
                entryUpdated = [bool]$entryResult.written
            }) 0
    }

    if ($mode -eq 'Postcheck') {
        if ([string]$record.phase -ne 'promoted') {
            Write-Result ([ordered]@{
                    ok = $false; changed = $false; phase = $record.phase; txnId = $TxnId
                    status = 'postcheck-invalid-phase'
                    error = "standalone Postcheck requires phase 'promoted'; current phase is '$($record.phase)'"
                }) 2
        }
        $expectedFailureCode = 2
        $post = Invoke-PostcheckEvidence -Record $record -JournalPath $journalPath -StagedActivation:$StagedActivation -ToolProbePath $ToolProbePath
        $expectedFailureCode = 1
        $stateChanged = $true
        $record = $post.Record
        if (-not $post.Ok) {
            if (-not [bool]$post.Gate.ok) {
                $physicalWatch = [System.Diagnostics.Stopwatch]::StartNew()
                Invoke-RollbackTransaction -Record $record -JournalPath $journalPath
                $physicalMs = [int]$physicalWatch.ElapsedMilliseconds
                $outcome = Complete-RollbackOutcome -Record $record -PhysicalMs $physicalMs -Context '独立 Postcheck 失败'
                $record = $outcome.Record
                Write-Result ([ordered]@{
                        ok = $false; changed = $true; phase = $record.phase; txnId = $TxnId
                        postcheck = ConvertTo-GateEvidence -Gate $post.Gate
                        attestation = [ordered]@{ status = $post.Reference.status; sha256 = $post.Reference.sha256 }
                        rollback = $outcome.Rollback
                        error = 'postcheck failed; rolled back'
                    }) 2
            }
            # Probe said ok but the write-after validator disagrees (identity/ownership drift).
            # Do not roll back a now-foreign live; stop and hand the site to the model.
            $null = Set-AttentionEntry -Record $record -Message "Postcheck 写后证据校验失败：$(@($post.Problems) -join '; ')"
            Write-Result ([ordered]@{
                    ok = $false; changed = $true; phase = [string]$record.phase; txnId = $TxnId
                    status = 'postcheck-evidence-invalid'; reasonCode = 'EVIDENCE_INVALID'
                    postcheck = ConvertTo-GateEvidence -Gate $post.Gate
                    attestation = [ordered]@{ status = $post.Reference.status; sha256 = $post.Reference.sha256 }
                    evidenceProblems = @($post.Problems)
                    error = 'postcheck evidence invalid; live left untouched'
                    next = (Format-AutoUpgradeCommand -Script 'Restore-AutoUpgrade.ps1' -Arguments @('-TxnId', $TxnId, '-DryRun'))
                }) 2
        }
        $postEntry = Set-AutoUpgradeEntryFile -DshHome $resolvedHome -TxnId $TxnId -Phase "IDLE（已复验 $TxnId，待提交）" `
            -Summary "事务 $TxnId 已通过独立 Postcheck；现役 profile 仍是候选版本，等待 Commit。" `
            -ProductionState '已动：现役目录已替换且通过健康复验；原版保留在 quarantine/。' `
            -RecoveryCommand $recoveryScan `
            -Evidence ($txEvidence + "`n- 日志：`$DSH_HOME/auto-upgrade/journal.jsonl") `
            -Now (Get-Date).ToString('o')
        if (-not $postEntry.written) { throw "postcheck entry ownership moved to '$($postEntry.skippedFor)'" }
        $stateChanged = $true
        Write-Result ([ordered]@{
                ok = $true; changed = [bool]$stateChanged; phase = $record.phase; txnId = $TxnId
                postcheck = ConvertTo-GateEvidence -Gate $post.Gate
                attestation = [ordered]@{ status = $post.Reference.status; sha256 = $post.Reference.sha256 }
                next = (Format-AutoUpgradeCommand -Script 'Invoke-AutoUpgradeSwitch.ps1' -Arguments @('-TxnId', $TxnId, '-Commit'))
            }) 0
    }

    # A fresh install ends `rehearsed`: the candidate did not exist before Verify, so its
    # pre-change tool matrix can only be captured once the staged bytes exist. Accept it
    # here, immediately before the first rename, then promote normally.
    if ([string]$record.phase -eq 'rehearsed') {
        if ([string]::IsNullOrWhiteSpace($ToolProbePath)) {
            Write-Result ([ordered]@{
                    ok = $false; phase = [string]$record.phase; txnId = $TxnId
                    status = 'tool-probe-required'; reasonCode = 'TOOL_PROBE_REQUIRED'
                    error = 'promotion requires pre-change tool A/B evidence (Invoke-AutoUpgradeSwitch.ps1 -Confirm -ToolProbePath)'
                }) 2
        }
        $record = Set-AutoUpgradeStagedToolEvidence -Record $record -JournalPath $journalPath -ToolProbePath $ToolProbePath
        $record = Read-TransactionRecord -Path $record.recordPath
    }
    # -Confirm: promote, optionally postcheck, roll back automatically on failure.
    $switchEntry = Set-AutoUpgradeEntryFile -DshHome $resolvedHome -TxnId $TxnId -Phase "SWITCHING（$TxnId）" `
        -Summary "即将执行两次 rename 提升事务 $TxnId。若本文件之后进程中断，生产目录可能停在 rename 之间。" `
        -ProductionState '切换进行中：先不要删除 tx/、shadow/ 或 quarantine/。运行恢复命令判定现场并回退。' `
        -RecoveryCommand (Format-AutoUpgradeCommand -Script 'Restore-AutoUpgrade.ps1' -Arguments @('-TxnId', $TxnId)) `
        -Evidence ($txEvidence + "`n- 日志：`$DSH_HOME/auto-upgrade/journal.jsonl") `
        -Now (Get-Date).ToString('o')
    if (-not $switchEntry.written) {
        throw "switch entry ownership moved to '$($switchEntry.skippedFor)'"
    }
    $stateChanged = $true

    $expectedFailureCode = 2
    Invoke-Promote -Record $record -JournalPath $journalPath -HostDescriptor $switchHostDescriptor
    $expectedFailureCode = 1
    $stateChanged = $true

    $postcheckEvidence = $null
    if ($Postcheck) {
        $expectedFailureCode = 2
        $postcheckEvidence = Invoke-PostcheckEvidence -Record $record -JournalPath $journalPath -StagedActivation:$StagedActivation -ToolProbePath $ToolProbePath
        $expectedFailureCode = 1
        $stateChanged = $true
        $record = $postcheckEvidence.Record
        if (-not $postcheckEvidence.Ok) {
            if (-not [bool]$postcheckEvidence.Gate.ok) {
                $physicalWatch = [System.Diagnostics.Stopwatch]::StartNew()
                Invoke-RollbackTransaction -Record $record -JournalPath $journalPath
                $physicalMs = [int]$physicalWatch.ElapsedMilliseconds
                $outcome = Complete-RollbackOutcome -Record $record -PhysicalMs $physicalMs -Context '切换后 Postcheck 失败'
                $record = $outcome.Record
                Write-Result ([ordered]@{
                        ok = $false; changed = $true; phase = $record.phase; txnId = $TxnId
                        postcheck = ConvertTo-GateEvidence -Gate $postcheckEvidence.Gate
                        attestation = [ordered]@{ status = $postcheckEvidence.Reference.status; sha256 = $postcheckEvidence.Reference.sha256 }
                        rollback = $outcome.Rollback
                        error = 'postcheck failed; rolled back'
                    }) 2
            }
            $null = Set-AttentionEntry -Record $record -Message "切换后 Postcheck 写后证据校验失败：$(@($postcheckEvidence.Problems) -join '; ')"
            Write-Result ([ordered]@{
                    ok = $false; changed = $true; phase = [string]$record.phase; txnId = $TxnId
                    status = 'postcheck-evidence-invalid'; reasonCode = 'EVIDENCE_INVALID'
                    postcheck = ConvertTo-GateEvidence -Gate $postcheckEvidence.Gate
                    attestation = [ordered]@{ status = $postcheckEvidence.Reference.status; sha256 = $postcheckEvidence.Reference.sha256 }
                    evidenceProblems = @($postcheckEvidence.Problems)
                    error = 'postcheck evidence invalid; live left untouched'
                    next = (Format-AutoUpgradeCommand -Script 'Restore-AutoUpgrade.ps1' -Arguments @('-TxnId', $TxnId, '-DryRun'))
                }) 2
        }
    }

    $entryPhase = if ($null -ne $postcheckEvidence) { "IDLE（已复验 $TxnId，待提交）" } else { "IDLE（已切换 $TxnId，待复验/提交）" }
    $entrySummary = if ($null -ne $postcheckEvidence) {
        "事务 $TxnId 已提升并通过 Postcheck；现役 profile 是候选版本，等待 Commit。"
    } else {
        "事务 $TxnId 已提升；现役 profile 已是候选版本。先单独运行 -Postcheck 复验，通过后才能 Commit。"
    }
    $nextCommand = if ($null -ne $postcheckEvidence) {
        Format-AutoUpgradeCommand -Script 'Invoke-AutoUpgradeSwitch.ps1' -Arguments @('-TxnId', $TxnId, '-Commit')
    } else {
        Format-AutoUpgradeCommand -Script 'Invoke-AutoUpgradeSwitch.ps1' -Arguments @('-TxnId', $TxnId, '-Postcheck')
    }
    $promotedEntry = Set-AutoUpgradeEntryFile -DshHome $resolvedHome -TxnId $TxnId -Phase $entryPhase `
        -Summary $entrySummary `
        -ProductionState '已动：现役目录已替换，原版在 quarantine/ 下保留。' `
        -RecoveryCommand (Format-AutoUpgradeCommand -Script 'Restore-AutoUpgrade.ps1' -Arguments @('-TxnId', $TxnId)) `
        -Evidence ($txEvidence + "`n- 原版：`$DSH_HOME/auto-upgrade/quarantine/$TxnId/original`n- 日志：`$DSH_HOME/auto-upgrade/journal.jsonl") `
        -Now (Get-Date).ToString('o')
    if (-not $promotedEntry.written) { throw "promoted entry ownership moved to '$($promotedEntry.skippedFor)'" }
    $stateChanged = $true

    Write-Result ([ordered]@{
            ok        = $true
            changed   = [bool]$stateChanged
            phase     = $record.phase
            txnId     = $TxnId
            postcheck = if ($null -ne $postcheckEvidence) { ConvertTo-GateEvidence -Gate $postcheckEvidence.Gate } else { $null }
            attestation = if ($null -ne $postcheckEvidence) { [ordered]@{ status = $postcheckEvidence.Reference.status; sha256 = $postcheckEvidence.Reference.sha256 } } else { $null }
            next      = $nextCommand
        }) 0
} catch {
    $message = $_.Exception.Message
    $failureStatus = $null
    if ($null -ne $_.Exception.Data -and $_.Exception.Data.Contains('dshAutoUpgradeStatus')) {
        $failureStatus = [string]$_.Exception.Data['dshAutoUpgradeStatus']
    }
    if ($_.ScriptStackTrace) {
        $frame = ($_.ScriptStackTrace -split "`n" | Where-Object { $_ -match 'line \d+' } | Select-Object -First 1)
        if ($frame) { $message = "$message | $($frame.Trim())" }
    }
    $actualPhase = if ($null -ne $record) { [string]$record.phase } else { 'SWITCH' }
    try {
        $persisted = Read-TransactionRecord -Path $recordPath
        $record = $persisted
        $actualPhase = [string]$persisted.phase
    } catch { }
    $entryError = $null
    $nextCommand = Format-AutoUpgradeCommand -Script 'Restore-AutoUpgrade.ps1' -Arguments @('-TxnId', $TxnId)
    if ($failureStatus -eq 'postcheck-required' -and $actualPhase -eq 'promoted') {
        $nextCommand = Format-AutoUpgradeCommand -Script 'Invoke-AutoUpgradeSwitch.ps1' -Arguments @('-TxnId', $TxnId, '-Postcheck')
    } elseif ($actualPhase -eq 'committed') {
        $nextCommand = Format-AutoUpgradeCommand -Script 'Invoke-AutoUpgradeSwitch.ps1' -Arguments @('-TxnId', $TxnId, '-Commit')
    } elseif ($actualPhase -eq 'failed' -and $null -ne $record -and
        (Test-Path -LiteralPath $record.livePath -PathType Container) -and
        -not (Test-Path -LiteralPath $record.candidatePath -PathType Container)) {
        $nextCommand = Format-AutoUpgradeCommand -Script 'Restore-AutoUpgrade.ps1' -Arguments @('-TxnId', $TxnId, '-CloseFailed')
    }
    $failureEntryWritten = $false
    $productionHint = "事务实际阶段为 $actualPhase；先读 entry/journal，不要手工删除目录。"
    if ($actualPhase -eq 'failed') {
        $productionHint += ' 人工核验 live 现场后，可用 Restore-AutoUpgrade.ps1 -CloseFailed 显式关闭失败事务（该动作不会修改 live）。'
    }
    if ($isMutation -and $null -ne $record) {
        try {
            $failureEntryWritten = Set-FailureEntry -Phase "FAILED（$TxnId · $actualPhase）" `
                -Summary "切换操作失败：$message" `
                -ProductionState $productionHint `
                -Evidence @($txEvidence) -RecoveryCommand $nextCommand
        } catch { $entryError = $_.Exception.Message }
    }
    $phaseChanged = $null -ne $actionStartPhase -and $actualPhase -ne $actionStartPhase
    $recordChanged = $false
    if (-not [string]::IsNullOrWhiteSpace([string]$recordHashAtStart)) {
        try { $recordChanged = (Get-FileHashHex -Path $recordPath) -cne [string]$recordHashAtStart } catch { }
    }
    $failure = [ordered]@{
        ok = $false; changed = [bool]($stateChanged -or $failureEntryWritten -or $phaseChanged -or $recordChanged)
        phase = $actualPhase; txnId = $TxnId; error = $message
        next = $nextCommand
    }
    if ($entryError) { $failure.entryError = $entryError }
    if ($failureStatus) { $failure.status = $failureStatus; $expectedFailureCode = 2 }
    Write-Result $failure $expectedFailureCode
} finally {
    Exit-AutoUpgradeLock -Lock $lock
}
