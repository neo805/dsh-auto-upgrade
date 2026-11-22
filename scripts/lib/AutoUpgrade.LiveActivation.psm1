# T6-R2/R3 normal-host live activation.
#
# The normal host is stopped before its enabled set is committed, then started
# with that committed set. Every start is preceded by a durable CommitEnabledSet,
# so a user starting the host after a crash cannot enable a set that has not
# been probed.
Set-StrictMode -Version Latest
Import-Module (Join-Path $PSScriptRoot 'AutoUpgrade.Isolation.psm1') -Force

function Get-LiveOptional {
    param([object]$Object, [string]$Name)
    if ($null -eq $Object) { return $null }
    if ($Object -is [System.Collections.IDictionary]) {
        if ($Object.Contains($Name)) { return $Object[$Name] }
        return $null
    }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -ne $property) { return $property.Value }
    return $null
}

function Resolve-AutoUpgradeActivationFailure {
    <#
    .SYNOPSIS  Apply the approved baseline / batch / final failure policy.
    .DESCRIPTION  A failed baseline is the only phase that proves the new core
                  itself cannot run. Plugin failures preserve the core and disable
                  only the implicated bundles. A failed final set falls back to the
                  known-good subset; it never blames every plugin that passed alone.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][ValidateSet('baseline', 'batch', 'final')][string]$Phase,
        [Parameter(Mandatory = $true)][object]$ProbeResult,
        [AllowEmptyCollection()][string[]]$KnownGoodBundles = @(),
        [AllowEmptyCollection()][string[]]$FailedBundles = @()
    )

    $failed = [System.Collections.Generic.List[string]]::new()
    foreach ($name in @($FailedBundles)) {
        if (-not [string]::IsNullOrWhiteSpace([string]$name) -and -not $failed.Contains([string]$name)) { $failed.Add([string]$name) }
    }

    if ($Phase -eq 'baseline') {
        return [pscustomobject]@{
            phase                    = 'baseline'
            action                   = 'rollback-core'
            reasonCode               = 'BASELINE_FAILED'
            terminal                 = 'rolled-back'
            rollbackCore             = $true
            failedBundles            = @()
            committedEnabledBundles  = @()
            error                    = [string](Get-LiveOptional -Object $ProbeResult -Name 'error')
        }
    }

    if ($Phase -eq 'batch') {
        $single = @(Get-LiveOptional -Object $ProbeResult -Name 'singleFailures')
        $batchFailed = @(Get-LiveOptional -Object $ProbeResult -Name 'failedBundles')
        $batchConfirmed = Get-LiveOptional -Object $ProbeResult -Name 'batchConfirmed'
        $interaction = Get-LiveOptional -Object $ProbeResult -Name 'interactionFailure'
        $disable = if ($single.Count -gt 0 -and $batchConfirmed -ne $false -and -not [bool]$interaction) {
            @($single)
        } else {
            @($batchFailed)
        }
        foreach ($name in $disable) {
            if (-not $failed.Contains([string]$name)) { $failed.Add([string]$name) }
        }
        return [pscustomobject]@{
            phase                   = 'batch'
            action                  = 'disable-failed-continue'
            reasonCode              = if ([bool]$interaction -or $batchConfirmed -eq $false) { 'BATCH_INTERACTION_FAILED' } else { 'PLUGIN_FAILED' }
            terminal                = 'running'
            rollbackCore            = $false
            failedBundles           = @($failed.ToArray())
            committedEnabledBundles = @($KnownGoodBundles)
            error                   = [string](Get-LiveOptional -Object $ProbeResult -Name 'error')
        }
    }

    $probeFailed = @(Get-LiveOptional -Object $ProbeResult -Name 'failedBundles')
    foreach ($name in $probeFailed) {
        if (-not [string]::IsNullOrWhiteSpace([string]$name) -and -not $failed.Contains([string]$name)) { $failed.Add([string]$name) }
    }
    # A failed final combination proves only that this set does not work together. It does
    # not prove any single bundle bad, so committing a "known-good" subset here would ship a
    # set that has never passed as a set. Request one retry/retract cycle instead; only an
    # exhausted caller may shrink the candidate set, re-commit and re-probe, and only a set
    # that then passes may be committed. No subset -> still retry, never skip recovery.
    return [pscustomobject]@{
        phase                   = 'final'
        action                  = 'retry-final'
        reasonCode              = if (@($KnownGoodBundles).Count -gt 0) { 'FINAL_COMBINATION_FAILED' } else { 'NO_SAFE_ACTIVE_SUBSET' }
        terminal                = 'running'
        rollbackCore            = $false
        failedBundles           = @($failed.ToArray())
        committedEnabledBundles = @()
        error                   = [string](Get-LiveOptional -Object $ProbeResult -Name 'error')
    }
}

function Get-AutoUpgradeConcurrentHostDecision {
    <#
    .SYNOPSIS  Never kill or roll back a host the supervisor does not own.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][object]$Observation)

    $detected = [bool](Get-LiveOptional -Object $Observation -Name 'detected')
    $foreign = [bool](Get-LiveOptional -Object $Observation -Name 'foreign')
    $owned = [bool](Get-LiveOptional -Object $Observation -Name 'ownedByRollout')
    $expectedStart = Get-LiveOptional -Object $Observation -Name 'expectedStartTime'
    $expectedCommand = Get-LiveOptional -Object $Observation -Name 'expectedCommandLine'
    if ($expectedStart -and [string](Get-LiveOptional -Object $Observation -Name 'startTime') -ne [string]$expectedStart) {
        $foreign = $true
    }
    if ($expectedCommand -and [string](Get-LiveOptional -Object $Observation -Name 'commandLine') -ne [string]$expectedCommand) {
        $foreign = $true
    }
    if (-not $detected) {
        return [pscustomobject]@{
            reasonCode       = 'NO_CONCURRENT_HOST'
            terminal         = 'running'
            killHost         = $false
            rollbackCore     = $false
            allowPlannedStop = $false
            observation      = $Observation
        }
    }
    if ($foreign -or -not $owned) {
        return [pscustomobject]@{
            reasonCode       = 'CONCURRENT_HOST_DETECTED'
            terminal         = 'attention'
            killHost         = $false
            rollbackCore     = $false
            allowPlannedStop = $false
            observation      = $Observation
        }
    }
    return [pscustomobject]@{
        reasonCode       = 'planned-host'
        terminal         = 'running'
        killHost         = $false
        rollbackCore     = $false
        allowPlannedStop = $true
        observation      = $Observation
    }
}

function Invoke-AutoUpgradeLiveStagedActivation {
    <#
    .SYNOPSIS  Activate a promoted core on a normal Web host in bounded batches.
    .DESCRIPTION  All host operations are injected. The sequence is:
                  preflight concurrency check -> baseline commit/stop/start/probe ->
                  per-batch commit/stop/start/probe -> final commit/stop/start/probe.
                  A commit or ambiguous lifecycle failure becomes ATTENTION without a
                  blind core rollback; only a failed baseline rolls the core back.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$ConfigText,
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][string[]]$Bundles,
        [ValidateRange(1, 5)][int]$BatchSize = 5,
        [Parameter(Mandatory = $true)][scriptblock]$CommitEnabledSet,
        [Parameter(Mandatory = $true)][scriptblock]$StopHost,
        [Parameter(Mandatory = $true)][scriptblock]$StartHost,
        [Parameter(Mandatory = $true)][scriptblock]$ProbeHost,
        [Parameter(Mandatory = $true)][scriptblock]$RollbackCore,
        [Parameter(Mandatory = $true)][scriptblock]$DetectConcurrentHost
    )

    $entries = @(ConvertFrom-AutoUpgradeConfigText -Text $ConfigText)
    $isolatable = Get-AutoUpgradeIsolatableBundles -Bundles $Bundles
    $groups = Get-AutoUpgradeBundleEntryGroups -Entries $entries -Bundles @($isolatable.bundles)
    $selection = Split-AutoUpgradeIsolationBundles -Bundles @($isolatable.bundles) -MissingBundles @($groups.missing)
    $active = @($selection.active)
    # The upgrade tool itself is activated last: if it is disabled, no later batch
    # could be orchestrated by a model session that relies on this skill.
    $selfBundles = @($active | Where-Object { $_ -eq 'dsh-auto-upgrade' })
    $active = @($active | Where-Object { $_ -ne 'dsh-auto-upgrade' })
    $failed = [System.Collections.Generic.List[string]]::new()
    $knownGood = [System.Collections.Generic.List[string]]::new()
    $events = [System.Collections.Generic.List[object]]::new()
    $probes = [System.Collections.Generic.List[object]]::new()

    $observation = & $DetectConcurrentHost @{ phase = 'preflight' }
    $decision = Get-AutoUpgradeConcurrentHostDecision -Observation $observation
    if ($decision.reasonCode -eq 'CONCURRENT_HOST_DETECTED') {
        return [pscustomobject]@{
            ok                      = $false
            terminal                = 'attention'
            reasonCode              = 'CONCURRENT_HOST_DETECTED'
            committedEnabledBundles = @()
            failedBundles           = @()
            probes                  = @()
            events                  = @('detect:preflight')
            intervention            = $true
        }
    }

    $commit = {
        param([string]$Phase, [string[]]$EnabledBundles)
        $ids = Get-AutoUpgradeIsolationEntryIds -Groups $groups -EnabledBundles $EnabledBundles
        $payload = @{ phase = $Phase; enabledBundles = @($EnabledBundles); enabledEntryIds = @($ids) }
        $result = & $CommitEnabledSet $payload
        if ($null -eq $result -or [bool](Get-LiveOptional -Object $result -Name 'ok') -ne $true) {
            throw "live activation: commit for phase '$Phase' did not return ok=true"
        }
    }
    $stop = {
        param([string]$Phase, [string[]]$EnabledBundles)
        $result = & $StopHost @{ phase = $Phase; enabledBundles = @($EnabledBundles) }
        if ($null -eq $result -or [bool](Get-LiveOptional -Object $result -Name 'ok') -ne $true) {
            throw "live activation: stop for phase '$Phase' did not return ok=true"
        }
        return $result
    }
    $start = {
        param([string]$Phase, [string[]]$EnabledBundles)
        $result = & $StartHost @{ phase = $Phase; enabledBundles = @($EnabledBundles) }
        if ($null -eq $result -or [bool](Get-LiveOptional -Object $result -Name 'ok') -ne $true) {
            throw "live activation: start for phase '$Phase' did not return ok=true"
        }
        return $result
    }
    $probe = {
        param([string]$Phase, [string[]]$EnabledBundles)
        $ids = Get-AutoUpgradeIsolationEntryIds -Groups $groups -EnabledBundles $EnabledBundles
        $result = & $ProbeHost @{ phase = $Phase; enabledBundles = @($EnabledBundles); enabledEntryIds = @($ids) }
        return $result
    }

    $detect = {
        param([string]$Phase)
        $observation = & $DetectConcurrentHost @{ phase = $Phase }
        return (Get-AutoUpgradeConcurrentHostDecision -Observation $observation)
    }
    $attention = {
        param([string]$Reason, [AllowNull()][string]$Message, [string[]]$Committed = @(), [string[]]$FailedNow = @())
        $snapshot = [pscustomobject]@{
            ok = $false; terminal = 'attention'; reasonCode = $Reason
            committedEnabledBundles = @($Committed); failedBundles = @($FailedNow)
            probes = @($probes); events = @($events); intervention = $true; error = [string]$Message
        }
        return $snapshot    }
    function Invoke-LivePhase {
        param([string]$Phase, [string[]]$Set)
        # A user-owned host must freeze the rollout before any lifecycle mutation.
        $decision = & $detect $Phase
        if ($decision.reasonCode -eq 'CONCURRENT_HOST_DETECTED') {
            return [pscustomobject]@{ ok = $false; foreign = [string]$decision.reasonCode; lifecycleError = $null; failureReason = $null }
        }
        try {
            $events.Add('stop')
            $stopResult = & $stop $Phase $Set
            $stopOk = Get-LiveOptional -Object $stopResult -Name 'ok'
            if ($stopOk -eq $false) {
                return [pscustomobject]@{
                    ok = $false; foreign = $null; lifecycleError = $null; failureReason = $null
                    stopError = [string](Get-LiveOptional -Object $stopResult -Name 'error')
                }
            }
        } catch {
            return [pscustomobject]@{
                ok = $false; foreign = $null; stopError = $null
                lifecycleError = $_.Exception.Message; failureReason = 'LIVE_LIFECYCLE_FAILED'
            }
        }
        try {
            $events.Add('commit'); & $commit $Phase $Set
        } catch {
            # A commit exception leaves the on-disk enabled set unknown; it is
            # infrastructure, not plugin evidence, and must not trigger a blind core rollback.
            return [pscustomobject]@{
                ok = $false; foreign = $null; stopError = $null
                lifecycleError = $_.Exception.Message; failureReason = 'LIVE_COMMIT_FAILED'
            }
        }
        try {
            $events.Add('start'); $null = & $start $Phase $Set
        } catch {
            return [pscustomobject]@{
                ok = $false; foreign = $null; stopError = $null
                lifecycleError = $_.Exception.Message; failureReason = 'LIVE_LIFECYCLE_FAILED'
            }
        }
        return [pscustomobject]@{ ok = $true; foreign = $null; lifecycleError = $null; stopError = $null; failureReason = $null }
    }
    function Invoke-LiveRecoveryCommit {
        param([string]$Phase, [string[]]$Set)
        # The smaller set is never reported as verified until it is re-committed and re-probed.
        $run = Invoke-LivePhase -Phase $Phase -Set $Set
        if ($run.foreign) { return [pscustomobject]@{ ok = $false; foreign = [string]$run.foreign; lifecycleError = $null; stopError = $null; probeFailed = $false } }
        if ($run.stopError) { return [pscustomobject]@{ ok = $false; foreign = $null; lifecycleError = $null; stopError = [string]$run.stopError; probeFailed = $false } }
        if ($run.lifecycleError) { return [pscustomobject]@{ ok = $false; foreign = $null; lifecycleError = [string]$run.lifecycleError; stopError = $null; probeFailed = $false } }
        $events.Add('probe')
        $recoveryProbe = & $probe $Phase $Set
        $probes.Add($recoveryProbe)
        if ([bool](Get-LiveOptional -Object $recoveryProbe -Name 'ok') -ne $true) {
            return [pscustomobject]@{ ok = $false; foreign = $null; lifecycleError = $null; stopError = $null; probeFailed = $true; error = [string](Get-LiveOptional -Object $recoveryProbe -Name 'error') }
        }
        return [pscustomobject]@{ ok = $true; foreign = $null; lifecycleError = $null; stopError = $null; probeFailed = $false }
    }

    try {
        $preflight = & $detect 'preflight'
        if ($preflight.reasonCode -eq 'CONCURRENT_HOST_DETECTED') { return & $attention $preflight.reasonCode '' }
        $baselineRun = Invoke-LivePhase -Phase 'baseline' -Set @()
        if ($baselineRun.foreign) { return & $attention $baselineRun.foreign '' }
        if ($baselineRun.stopError) { return & $attention 'STOP_NOT_VERIFIED' $baselineRun.stopError }
        if ($baselineRun.lifecycleError) { return & $attention $baselineRun.failureReason $baselineRun.lifecycleError }
        $baselineProbe = & $probe 'baseline' @()
        $probes.Add($baselineProbe)
        if ([bool](Get-LiveOptional -Object $baselineProbe -Name 'ok') -ne $true) {
            $failure = Resolve-AutoUpgradeActivationFailure -Phase baseline -ProbeResult $baselineProbe
            $events.Add('rollback-core')
            $rollbackResult = $null
            $rollbackError = $null
            try {
                $rollbackResult = & $RollbackCore @{ phase = 'baseline'; reason = $failure.reasonCode }
            } catch {
                $rollbackError = $_.Exception.Message
            }
            $rollbackOk = ($null -ne $rollbackResult -and [bool](Get-LiveOptional -Object $rollbackResult -Name 'ok'))
            if (-not $rollbackOk) {
                $reason = if ($rollbackError) {
                    $rollbackError
                } else {
                    [string](Get-LiveOptional -Object $rollbackResult -Name 'error')
                }
                if ([string]::IsNullOrWhiteSpace($reason)) { $reason = 'RollbackCore did not report success' }
                return [pscustomobject]@{
                    ok = $false; terminal = 'rollback-failed'; reasonCode = 'BASELINE_ROLLBACK_FAILED'
                    committedEnabledBundles = @(); failedBundles = @(); probes = @($probes)
                    events = @($events); intervention = $true
                    error = "baseline rollback failed: $reason"
                }
            }
            # Restored bytes are not a restored service. RollbackCore only stops the candidate
            # and reinstates the journal-bound base; nothing has yet proved the base still boots.
            # Re-commit is deliberately skipped: RollbackCore is the sole writer of the restored
            # cordis.patch.yml, and re-committing would overwrite its atomic restoration.
            $events.Add('rollback-restart')
            $recoveryError = $null
            $recoveryProbeOk = $false
            try {
                $null = & $start 'rollback' @()
            } catch {
                $recoveryError = $_.Exception.Message
            }
            if ([string]::IsNullOrWhiteSpace($recoveryError)) {
                $events.Add('rollback-probe')
                $rollbackProbe = & $probe 'rollback' @()
                $probes.Add($rollbackProbe)
                $recoveryProbeOk = ([bool](Get-LiveOptional -Object $rollbackProbe -Name 'ok') -eq $true)
                if (-not $recoveryProbeOk) {
                    $recoveryError = [string](Get-LiveOptional -Object $rollbackProbe -Name 'error')
                    if ([string]::IsNullOrWhiteSpace($recoveryError)) { $recoveryError = 'the restored host did not answer its probe' }
                }
            }
            if (-not $recoveryProbeOk) {
                return [pscustomobject]@{
                    ok = $false; terminal = 'rollback-failed'; reasonCode = 'BASELINE_ROLLBACK_UNVERIFIED'
                    committedEnabledBundles = @(); failedBundles = @(); probes = @($probes)
                    events = @($events); intervention = $true
                    error = "baseline rollback restored the base bytes but not a verified host: $recoveryError"
                }
            }
            return [pscustomobject]@{
                ok = $false; terminal = $failure.terminal; reasonCode = $failure.reasonCode
                committedEnabledBundles = @(); failedBundles = @(); probes = @($probes)
                events = @($events); intervention = $false
            }
        }

        $batches = New-AutoUpgradeIsolationBatches -Bundles $active -BatchSize $BatchSize
        if ($selfBundles.Count -gt 0) { $batches = @($batches) + ,@($selfBundles) }
        $batchNumber = 0
        foreach ($batch in @($batches)) {
            $batchNumber++
            $trial = @($knownGood) + @($batch)
            $batchRun = Invoke-LivePhase -Phase "batch-$batchNumber" -Set $trial
            if ($batchRun.foreign) { return & $attention $batchRun.foreign '' @($knownGood) @($failed) }
            if ($batchRun.stopError) { return & $attention 'STOP_NOT_VERIFIED' $batchRun.stopError @() @() }
            if ($batchRun.lifecycleError) { return & $attention $batchRun.failureReason $batchRun.lifecycleError @() @() }
            $batchProbe = & $probe "batch-$batchNumber" $trial
            $probes.Add($batchProbe)
            if ([bool](Get-LiveOptional -Object $batchProbe -Name 'ok') -eq $true) {
                foreach ($name in @($batch)) { if (-not $knownGood.Contains([string]$name)) { $knownGood.Add([string]$name) } }
                continue
            }

            # Attribute only names that fail when probed alone with the already-known-good set.
            $singleFailures = [System.Collections.Generic.List[string]]::new()
            foreach ($name in @($batch)) {
                $singleSet = @($name)
                $singleRun = Invoke-LivePhase -Phase "batch-$batchNumber-single-$name" -Set $singleSet
                if ($singleRun.foreign) { return & $attention $singleRun.foreign '' @($knownGood) @($failed) }
                if ($singleRun.lifecycleError) { return & $attention $singleRun.failureReason $singleRun.lifecycleError @() @() }
                $singleProbe = & $probe "batch-$batchNumber-single-$name" $singleSet
                $probes.Add($singleProbe)
                if ([bool](Get-LiveOptional -Object $singleProbe -Name 'ok') -eq $true) {
                    if (-not $knownGood.Contains([string]$name)) { $knownGood.Add([string]$name) }
                } else {
                    $singleFailures.Add([string]$name)
                }
            }
            foreach ($name in $singleFailures) { if (-not $failed.Contains([string]$name)) { $failed.Add([string]$name) } }
            # Whatever the batch left enabled, return to the set that actually passed alone and
            # prove it before the rollout continues.
            $recovery = Invoke-LiveRecoveryCommit -Phase "recovery-batch-$batchNumber" -Set @($knownGood)
            if ($recovery.foreign) { return & $attention $recovery.foreign '' @($knownGood) @($failed) }
            if ($recovery.lifecycleError) { return & $attention $recovery.failureReason $recovery.lifecycleError @() @() }
            if ($recovery.probeFailed) {
                return & $attention 'BATCH_RECOVERY_FAILED' $recovery.error @($knownGood) @($failed)
            }
        }

        $finalSet = @($knownGood)
        $finalProbe = $null
        $finalRun = Invoke-LivePhase -Phase 'final' -Set $finalSet
        if ($finalRun.foreign) { return & $attention $finalRun.foreign '' @($knownGood) @($failed) }
        if ($finalRun.lifecycleError) { return & $attention $finalRun.failureReason $finalRun.lifecycleError @() @() }
        $finalProbe = & $probe 'final' $finalSet
        $probes.Add($finalProbe)
        if ([bool](Get-LiveOptional -Object $finalProbe -Name 'ok') -ne $true) {
            # One retry/retract cycle before any degradation decision.
            $retryRun = Invoke-LivePhase -Phase 'final-retry' -Set $finalSet
            if ($retryRun.foreign) { return & $attention $retryRun.foreign '' @($knownGood) @($failed) }
            if ($retryRun.lifecycleError) { return & $attention $retryRun.failureReason $retryRun.lifecycleError @() @() }
            $finalProbe = & $probe 'final-retry' $finalSet
            $probes.Add($finalProbe)
        }
        if ([bool](Get-LiveOptional -Object $finalProbe -Name 'ok') -eq $true) {
            $terminal = if ($failed.Count -gt 0) { 'committed-degraded' } else { 'committed' }
            return [pscustomobject]@{
                ok = $true; terminal = $terminal
                reasonCode = if ($terminal -eq 'committed-degraded') { 'LIVE_ACTIVATION_DEGRADED' } else { 'LIVE_ACTIVATION_COMMITTED' }
                committedEnabledBundles = @($knownGood); failedBundles = @($failed)
                probes = @($probes); events = @($events); intervention = $false
            }
        }

        # The final set failed twice. Retract only probe-attributed names; never commit a set
        # that has not itself passed a probe.
        $retracted = [System.Collections.Generic.List[string]]::new()
        foreach ($name in @(Get-LiveOptional -Object $finalProbe -Name 'failedBundles')) {
            if ($finalSet -contains [string]$name) { $retracted.Add([string]$name) }
        }
        if ($retracted.Count -eq 0) {
            return & $attention 'FINAL_ATTRIBUTION_MISSING' (Get-LiveOptional -Object $finalProbe -Name 'error') @($knownGood) @($failed)
        }
        $fallback = [System.Collections.Generic.List[string]]::new()
        foreach ($name in $finalSet) {
            if ($retracted.Contains([string]$name)) {
                if (-not $failed.Contains([string]$name)) { $failed.Add([string]$name) }
            } else {
                $fallback.Add([string]$name)
            }
        }
        if ($fallback.Count -eq 0) {
            return & $attention 'NO_SAFE_ACTIVE_SUBSET' (Get-LiveOptional -Object $finalProbe -Name 'error') @() @($failed)
        }
        $finalRecovery = Invoke-LiveRecoveryCommit -Phase 'recovery-final' -Set @($fallback)
        if ($finalRecovery.foreign) { return & $attention $finalRecovery.foreign '' @() @($failed) }
        if ($finalRecovery.lifecycleError) { return & $attention $finalRecovery.failureReason $finalRecovery.lifecycleError @() @() }
        if ($finalRecovery.probeFailed) {
            return & $attention 'FINAL_RECOVERY_FAILED' $finalRecovery.error @() @($failed)
        }
        return [pscustomobject]@{
            ok = $true; terminal = 'committed-degraded'; reasonCode = 'LIVE_ACTIVATION_DEGRADED'
            committedEnabledBundles = @($fallback); failedBundles = @($failed)
            probes = @($probes); events = @($events); intervention = $false
        }
    } catch {
        return [pscustomobject]@{
            ok = $false; terminal = 'attention'; reasonCode = 'LIVE_ACTIVATION_ATTENTION'
            committedEnabledBundles = @(); failedBundles = @()
            probes = @($probes); events = @($events); intervention = $true; error = $_.Exception.Message
        }
    }
}

Export-ModuleMember -Function @(
    'Invoke-AutoUpgradeLiveStagedActivation'
    'Resolve-AutoUpgradeActivationFailure'
    'Get-AutoUpgradeConcurrentHostDecision'
)


