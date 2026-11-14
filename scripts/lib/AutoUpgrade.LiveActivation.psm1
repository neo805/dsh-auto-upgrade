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
    if (@($KnownGoodBundles).Count -gt 0) {
        return [pscustomobject]@{
            phase                   = 'final'
            action                  = 'commit-known-good-subset'
            reasonCode              = 'FINAL_COMBINATION_FAILED'
            terminal                = 'committed-degraded'
            rollbackCore            = $false
            failedBundles           = @($failed.ToArray())
            committedEnabledBundles = @($KnownGoodBundles)
            error                   = [string](Get-LiveOptional -Object $ProbeResult -Name 'error')
        }
    }
    return [pscustomobject]@{
        phase                   = 'final'
        action                  = 'attention'
        reasonCode              = 'NO_SAFE_ACTIVE_SUBSET'
        terminal                = 'attention'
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

    try {
        $events.Add('stop')
        $null = & $stop 'baseline' @()
        & $commit 'baseline' @()
        $null = & $start 'baseline' @()
        $baselineProbe = & $probe 'baseline' @()
        $probes.Add($baselineProbe)
        if ([bool](Get-LiveOptional -Object $baselineProbe -Name 'ok') -ne $true) {
            $failure = Resolve-AutoUpgradeActivationFailure -Phase baseline -ProbeResult $baselineProbe
            $null = & $RollbackCore @{ phase = 'baseline'; reason = $failure.reasonCode }
            return [pscustomobject]@{
                ok = $false; terminal = $failure.terminal; reasonCode = $failure.reasonCode
                committedEnabledBundles = @(); failedBundles = @(); probes = @($baselineProbe)
                events = @($events); intervention = $false
            }
        }

        $batches = New-AutoUpgradeIsolationBatches -Bundles $active -BatchSize $BatchSize
        if ($selfBundles.Count -gt 0) {
            $batches = @($batches) + ,@($selfBundles)
        }
        $batchNumber = 0
        foreach ($batch in @($batches)) {
            $batchNumber++
            $trial = @($knownGood) + @($batch)
            try {
                $events.Add('stop')
                $null = & $stop "batch-$batchNumber" $trial
                & $commit "batch-$batchNumber" $trial
                $null = & $start "batch-$batchNumber" $trial
                $batchProbe = & $probe "batch-$batchNumber" $trial
                $probes.Add($batchProbe)
            } catch {
                return [pscustomobject]@{
                    ok = $false; terminal = 'attention'; reasonCode = 'LIVE_COMMIT_FAILED'
                    committedEnabledBundles = @($knownGood); failedBundles = @($failed)
                    probes = @($probes); events = @($events); intervention = $true; error = $_.Exception.Message
                }
            }
            if ([bool](Get-LiveOptional -Object $batchProbe -Name 'ok') -eq $true) {
                foreach ($name in @($batch)) { if (-not $knownGood.Contains([string]$name)) { $knownGood.Add([string]$name) } }
                continue
            }

            # Attribute the failure down to individual bundles, preserving every
            # bundle that can run with the already-known-good set.
            $singleFailures = [System.Collections.Generic.List[string]]::new()
            foreach ($name in @($batch)) {
                $singleTrial = @($knownGood) + @($name)
                try {
                    $events.Add('stop')
                    $null = & $stop "batch-$batchNumber-single-$name" $singleTrial
                    & $commit "batch-$batchNumber-single-$name" $singleTrial
                    $null = & $start "batch-$batchNumber-single-$name" $singleTrial
                    $singleProbe = & $probe "batch-$batchNumber-single-$name" $singleTrial
                    $probes.Add($singleProbe)
                    if ([bool](Get-LiveOptional -Object $singleProbe -Name 'ok') -eq $true) {
                        $knownGood.Add([string]$name)
                    } else {
                        $singleFailures.Add([string]$name)
                    }
                } catch {
                    $singleFailures.Add([string]$name)
                }
            }
            $batchFailure = Resolve-AutoUpgradeActivationFailure -Phase batch -ProbeResult @{
                ok = $false
                failedBundles = @($batch)
                singleFailures = @($singleFailures)
                batchConfirmed = ($singleFailures.Count -eq @($batch).Count)
                interactionFailure = ($singleFailures.Count -lt @($batch).Count)
                error = [string](Get-LiveOptional -Object $batchProbe -Name 'error')
            } -KnownGoodBundles @($knownGood) -FailedBundles @($failed)
            foreach ($name in @($batchFailure.failedBundles)) {
                if (-not $failed.Contains([string]$name)) { $failed.Add([string]$name) }
            }
        }

        try {
            $events.Add('stop')
            $null = & $stop 'final' @($knownGood)
            & $commit 'final' @($knownGood)
            $null = & $start 'final' @($knownGood)
            $finalProbe = & $probe 'final' @($knownGood)
            $probes.Add($finalProbe)
        } catch {
            return [pscustomobject]@{
                ok = $false; terminal = 'attention'; reasonCode = 'LIVE_COMMIT_FAILED'
                committedEnabledBundles = @($knownGood); failedBundles = @($failed)
                probes = @($probes); events = @($events); intervention = $true; error = $_.Exception.Message
            }
        }
        if ([bool](Get-LiveOptional -Object $finalProbe -Name 'ok') -ne $true) {
            $failure = Resolve-AutoUpgradeActivationFailure -Phase final -ProbeResult $finalProbe -KnownGoodBundles @($knownGood) -FailedBundles @($failed)
            foreach ($name in @($failure.failedBundles)) {
                if (-not $failed.Contains([string]$name)) { $failed.Add([string]$name) }
            }
            return [pscustomobject]@{
                ok = ($failure.terminal -eq 'committed-degraded')
                terminal = $failure.terminal; reasonCode = $failure.reasonCode
                committedEnabledBundles = @($failure.committedEnabledBundles); failedBundles = @($failed)
                probes = @($probes); events = @($events); intervention = ($failure.terminal -eq 'attention')
            }
        }
        return [pscustomobject]@{
            ok = $true; terminal = 'committed'; reasonCode = 'LIVE_ACTIVATION_COMMITTED'
            committedEnabledBundles = @($knownGood); failedBundles = @($failed)
            probes = @($probes); events = @($events); intervention = $false
        }
    } catch {
        return [pscustomobject]@{
            ok = $false; terminal = 'attention'; reasonCode = 'LIVE_ACTIVATION_ATTENTION'
            committedEnabledBundles = @($knownGood); failedBundles = @($failed)
            probes = @($probes); events = @($events); intervention = $true; error = $_.Exception.Message
        }
    }
}

Export-ModuleMember -Function @(
    'Invoke-AutoUpgradeLiveStagedActivation'
    'Resolve-AutoUpgradeActivationFailure'
    'Get-AutoUpgradeConcurrentHostDecision'
)
