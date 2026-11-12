#requires -Version 7.0
<#
.SYNOPSIS
    AutoUpgradeReady(action): a closed, per-action execution-readiness projection.

.DESCRIPTION
    This module answers one question: "is the current on-disk site suitable for ONE
    bounded standard action?" It is not a global DSH health flag. It reuses the existing
    planners/validators (promotion plan, recovery plan, postcheck validator, lifecycle
    inventory) and performs no business write of its own.

    The action set, family mapping, decision set, reason codes, fact fields and missing
    evidence tokens are closed. Unknown actions, unsupported schemas, missing required
    facts and evaluation failures never return ready.
#>

Set-StrictMode -Version Latest

Import-Module (Join-Path $PSScriptRoot 'AutoUpgrade.Core.psm1')
Import-Module (Join-Path $PSScriptRoot 'AutoUpgrade.Artifacts.psm1')
Import-Module (Join-Path $PSScriptRoot 'AutoUpgrade.Evidence.psm1')
Import-Module (Join-Path $PSScriptRoot 'AutoUpgrade.Transaction.psm1')

$script:ReadinessActions = @(
    'SCAN', 'VERIFY', 'REVERT_CREATE', 'PROMOTE', 'POSTCHECK_LIVE_CANDIDATE',
    'COMMIT', 'RECOVER', 'CLOSE_FAILED', 'POSTCHECK_LIVE_BASE'
)
$script:ReadinessActionClasses = @{
    SCAN                     = 'SCAN_READY'
    VERIFY                   = 'VERIFY_READY'
    REVERT_CREATE            = 'VERIFY_READY'
    PROMOTE                  = 'PROMOTE_READY'
    POSTCHECK_LIVE_CANDIDATE = 'POSTCHECK_READY'
    COMMIT                   = 'COMMIT_READY'
    RECOVER                  = 'RECOVERABLE_READY'
    CLOSE_FAILED             = 'RECOVERABLE_READY'
    POSTCHECK_LIVE_BASE      = 'RECOVERABLE_READY'
}
$script:ReadinessReasonCodes = @(
    'OK', 'ALREADY_TERMINAL', 'INVALID_ACTION', 'INVALID_CONTEXT', 'LOCKED',
    'SCHEMA_UNSUPPORTED', 'PHASE_CONFLICT', 'OWNER_CONFLICT', 'APPLY_AUTHORIZATION_MISSING',
    'EVIDENCE_MISSING', 'EVIDENCE_INVALID', 'POSTCHECK_REQUIRED', 'IDENTITY_MISMATCH',
    'FOREIGN_DRIFT', 'RECOVERY_AMBIGUOUS', 'HOST_BINDING_INVALID', 'PROBE_PLAN_INVALID',
    'CLOSE_FAILED_NOT_APPLICABLE', 'LIVE_BASE_HEALTH_FAILED', 'EVALUATION_UNKNOWN'
)
$script:ReadinessMissingEvidence = @(
    'VERIFICATION_REPORT', 'CANDIDATE_IDENTITY', 'BASE_IDENTITY', 'LIVE_CANDIDATE_ATTESTATION',
    'LIVE_BASE_ATTESTATION', 'HOST_DESCRIPTOR', 'PROBE_PLAN', 'APPLY_AUTHORIZATION', 'RECOVERY_INTENT'
)
$script:ReadinessTerminalPhases = @('committed', 'rolled-back', 'aborted')
$script:ReadinessSupportedSchemas = @(4, 5)

function Get-ReadinessField {
    param($Record, [string]$Name)
    if ($null -eq $Record) { return $null }
    if ($Record -is [System.Collections.IDictionary]) {
        if ($Record.Contains($Name)) { return $Record[$Name] }
        return $null
    }
    $prop = $Record.PSObject.Properties[$Name]
    if ($null -ne $prop) { return $prop.Value }
    return $null
}

function New-ReadinessNextAction {
    param([Parameter(Mandatory = $true)][string]$Action, [bool]$Preview = $false)
    return [pscustomobject][ordered]@{ action = $Action; preview = $Preview }
}

function New-ReadinessFacts {
    param(
        [AllowNull()]$Record,
        [string]$DataDir,
        [AllowNull()]$HostDescriptor
    )
    $txnId = $null
    $phase = $null
    $activeOwner = $null
    $liveIdentity = 'unknown'
    $candidateIdentity = 'unknown'
    $hostBinding = 'invalid'
    $evidenceStatus = 'none'

    if ($null -ne $Record) {
        $txnId = [string](Get-ReadinessField -Record $Record -Name 'txnId')
        $phase = [string](Get-ReadinessField -Record $Record -Name 'phase')
        if ([string]::IsNullOrWhiteSpace($txnId)) { $txnId = $null }
        if ([string]::IsNullOrWhiteSpace($phase)) { $phase = $null }
    }

    if (-not [string]::IsNullOrWhiteSpace($DataDir)) {
        try {
            $inventory = Get-AutoUpgradeTransactionInventory -DataDir $DataDir
            $active = @($inventory.records | Where-Object {
                    [string]$_.phase -notin $script:ReadinessTerminalPhases
                })
            if ($active.Count -eq 1) { $activeOwner = [string]$active[0].txnId }
        } catch {
            $activeOwner = $null
        }
    }

    if ($null -ne $HostDescriptor) {
        $executable = [string]$HostDescriptor.executable
        $version = [string]$HostDescriptor.version
        $packageRoot = [string]$HostDescriptor.packageRoot
        if (-not [string]::IsNullOrWhiteSpace($executable) -and
            -not [string]::IsNullOrWhiteSpace($version) -and
            -not [string]::IsNullOrWhiteSpace($packageRoot)) {
            $hostBinding = 'ok'
        }
    }

    if ($null -ne $Record) {
        $targetKind = try { Get-AutoUpgradeTargetKind -TargetKind ([string](Get-ReadinessField -Record $Record -Name 'targetKind')) } catch { $null }
        $livePath = [string](Get-ReadinessField -Record $Record -Name 'livePath')
        $candidatePath = [string](Get-ReadinessField -Record $Record -Name 'candidatePath')
        $baseOwnership = [string](Get-ReadinessField -Record $Record -Name 'baseOwnershipFingerprint')
        $baseManifest = [string](Get-ReadinessField -Record $Record -Name 'baseManifestFingerprint')
        $candidateOwnership = [string](Get-ReadinessField -Record $Record -Name 'candidateOwnershipFingerprint')
        $candidateManifest = [string](Get-ReadinessField -Record $Record -Name 'candidateManifestFingerprint')

        if (-not [string]::IsNullOrWhiteSpace($livePath)) {
            if (-not (Test-Path -LiteralPath $livePath -PathType Container)) {
                $liveIdentity = 'missing'
            } else {
                try {
                    $snapshot = Get-AutoUpgradeArtifactIdentitySnapshot -Path $livePath -TargetKind $targetKind
                    $matchesCandidate = -not [string]::IsNullOrWhiteSpace($candidateOwnership) -and
                        [string]$snapshot.ownership -eq $candidateOwnership
                    $matchesBase = -not [string]::IsNullOrWhiteSpace($baseOwnership) -and
                        [string]$snapshot.ownership -eq $baseOwnership
                    if ($matchesCandidate -and $matchesBase) {
                        # ownership-v1 excludes runtime-only manifests, so a legal candidate can
                        # be indistinguishable from base by ownership alone. The action's phase
                        # supplies the expected scene; never guess candidate before this branch.
                        $liveIdentity = if ($phase -in @('rolled-back', 'aborted')) { 'base' } else { 'candidate' }
                    } elseif ($matchesCandidate) {
                        $liveIdentity = 'candidate'
                    } elseif ($matchesBase) {
                        $liveIdentity = 'base'
                    } elseif ([string]::IsNullOrWhiteSpace($baseOwnership) -and
                        [string]::IsNullOrWhiteSpace($candidateOwnership)) {
                        $liveIdentity = 'unknown'
                    } else {
                        $liveIdentity = 'foreign'
                    }
                } catch {
                    $liveIdentity = 'unknown'
                }
            }
        }

        if (-not [string]::IsNullOrWhiteSpace($candidatePath)) {
            if (-not (Test-Path -LiteralPath $candidatePath -PathType Container)) {
                $candidateIdentity = 'missing'
            } else {
                try {
                    $snapshot = Get-AutoUpgradeArtifactIdentitySnapshot -Path $candidatePath -TargetKind $targetKind
                    $manifestMatches = [string]::IsNullOrWhiteSpace($candidateManifest) -or
                        [string]$snapshot.manifest -eq $candidateManifest
                    $ownershipMatches = [string]::IsNullOrWhiteSpace($candidateOwnership) -or
                        [string]$snapshot.ownership -eq $candidateOwnership
                    if ([string]::IsNullOrWhiteSpace($candidateManifest) -and
                        [string]::IsNullOrWhiteSpace($candidateOwnership)) {
                        $candidateIdentity = 'unknown'
                    } elseif ($manifestMatches -and $ownershipMatches) {
                        $candidateIdentity = 'verified'
                    } else {
                        $candidateIdentity = 'changed'
                    }
                } catch {
                    $candidateIdentity = 'unknown'
                }
            }
        }

        if ($phase -eq 'committed') {
            $evidenceStatus = 'not-required'
        } elseif ($phase -eq 'promoted') {
            $scene = 'live-candidate'
            try {
                $evidence = Test-AutoUpgradePostcheckEvidence -Record $Record -Scene $scene -HostDescriptor $HostDescriptor
                $evidenceStatus = if ($evidence.ok) { 'passed' } else { 'failed' }
            } catch {
                $evidenceStatus = 'invalid'
            }
        } elseif ($phase -eq 'rolled-back') {
            try {
                $evidence = Test-AutoUpgradePostcheckEvidence -Record $Record -Scene 'live-base' -HostDescriptor $HostDescriptor
                $evidenceStatus = if ($evidence.ok) { 'passed' } else { 'failed' }
            } catch {
                $evidenceStatus = 'invalid'
            }
        }
        # Distinguish "never attempted" from "attempted and failed".
        if ($evidenceStatus -eq 'failed') {
            $refs = @(Get-ReadinessField -Record $Record -Name 'attestations' |
                Where-Object { [string]$_.type -eq 'postcheck' })
            if ($refs.Count -eq 0) { $evidenceStatus = 'missing' }
        }
    }

    return [pscustomobject][ordered]@{
        txnId             = $txnId
        phase             = $phase
        activeOwner       = $activeOwner
        liveIdentity      = $liveIdentity
        candidateIdentity = $candidateIdentity
        hostBinding       = $hostBinding
        evidenceStatus    = $evidenceStatus
    }
}

function Get-ReadinessExecutorPreflight {
    <#
    .SYNOPSIS  Reuse the executor's transaction context and single-owner preflight.
    .DESCRIPTION  Readiness is read-only, so this helper only inspects paths and records. It
                  does not acquire the lock; the executor still rechecks inside its own lock.
                  Record=null is valid only for VERIFY's new-transaction lifecycle check.
    #>
    param(
        [AllowNull()]$Record,
        [string]$DshHome,
        [switch]$CheckLifecycle
    )
    if ([string]::IsNullOrWhiteSpace($DshHome)) {
        return [pscustomobject]@{ ok = $false; reasonCode = 'INVALID_CONTEXT'; problems = @('DshHome is missing') }
    }
    $dataDir = Join-Path $DshHome 'auto-upgrade'
    $problems = [System.Collections.Generic.List[string]]::new()
    if ($null -ne $Record) {
        try {
            foreach ($problem in @(Get-AutoUpgradeTransactionContextProblems -Record $Record -DshHome $DshHome -DataDir $dataDir)) {
                $problems.Add($problem)
            }
        } catch {
            $problems.Add("transaction context could not be evaluated: $($_.Exception.Message)")
        }
        if ($problems.Count -gt 0) {
            return [pscustomobject]@{ ok = $false; reasonCode = 'INVALID_CONTEXT'; problems = $problems.ToArray() }
        }
    }
    if ($CheckLifecycle) {
        try {
            $state = Get-AutoUpgradeState -DshHome $DshHome
            $stateOwner = if ($state.Contains('activeTransaction')) { [string]$state['activeTransaction'] } else { $null }
            if ([string]::IsNullOrWhiteSpace($stateOwner)) { $stateOwner = $null }
            $txnId = if ($null -ne $Record) { [string](Get-ReadinessField -Record $Record -Name 'txnId') } else { $null }
            $parameters = @{ DataDir = $dataDir; StateOwner = $stateOwner }
            if (-not [string]::IsNullOrWhiteSpace($txnId)) { $parameters['TxnId'] = $txnId }
            $lifecycle = Get-AutoUpgradeLifecycleProblems @parameters
            foreach ($problem in @($lifecycle.problems)) { $problems.Add([string]$problem) }
        } catch {
            $problems.Add("transaction lifecycle could not be evaluated: $($_.Exception.Message)")
        }
        if ($problems.Count -gt 0) {
            return [pscustomobject]@{ ok = $false; reasonCode = 'OWNER_CONFLICT'; problems = $problems.ToArray() }
        }
    }
    return [pscustomobject]@{ ok = $true; reasonCode = 'OK'; problems = @() }
}

function Get-ReadinessLastDurableStep {
    param([AllowNull()]$Record)
    if ($null -eq $Record) { return $null }
    $steps = @(Get-ReadinessField -Record $Record -Name 'steps')
    if ($steps.Count -eq 0) { return $null }
    $step = $steps[$steps.Count - 1]
    $name = [string](Get-ReadinessField -Record $step -Name 'step')
    if ([string]::IsNullOrWhiteSpace($name)) { return $null }
    $token = ($name.ToLowerInvariant() -replace '[^a-z0-9-]', '-').Trim('-')
    if ($token -notmatch '^[a-z0-9][a-z0-9-]*$') { return $null }
    return $token
}

function Test-ReadinessAuthorized {
    <# .SYNOPSIS  Shared preview/apply rule for every mutating standard action. #>
    param([bool]$Preview, [bool]$ApplyAuthorized)
    return ($Preview -or $ApplyAuthorized)
}

function New-ReadinessUnknownEnvelope {
    param(
        [Parameter(Mandatory = $true)][string]$Action,
        [AllowNull()][string]$ReadyClass,
        [bool]$Preview,
        [AllowNull()]$HostDescriptor
    )
    return (New-ReadinessEnvelope -Action $Action -ReadyClass $ReadyClass -Preview $Preview `
            -Decision deny -ReasonCode EVALUATION_UNKNOWN `
            -Facts (New-ReadinessFacts -Record $null -DataDir $null -HostDescriptor $HostDescriptor) `
            -LastDurableStep $null)
}

function New-ReadinessEnvelope {
    param(
        [Parameter(Mandatory = $true)][string]$Action,
        [AllowNull()][string]$ReadyClass,
        [bool]$Preview,
        [Parameter(Mandatory = $true)][string]$Decision,
        [Parameter(Mandatory = $true)][string]$ReasonCode,
        [Parameter(Mandatory = $true)]$Facts,
        [AllowNull()][string]$LastDurableStep,
        [AllowEmptyCollection()][string[]]$MissingEvidence = @(),
        [AllowEmptyCollection()][object[]]$AllowedNextActions = @()
    )
    # An omitted or blank durable step is absence of evidence, not an empty token. Typed
    # [string] parameters turn $null into '', and reassigning the typed variable would coerce
    # it again; use an untyped local for the envelope field.
    $durableStep = if ([string]::IsNullOrWhiteSpace($LastDurableStep)) { $null } else { $LastDurableStep }
    if ($Decision -eq 'ready') {
        if ($ReasonCode -notin @('OK', 'ALREADY_TERMINAL')) {
            $Decision = 'deny'
            $ReasonCode = 'EVALUATION_UNKNOWN'
            $MissingEvidence = @()
            $AllowedNextActions = @()
        } elseif ($MissingEvidence.Count -gt 0) {
            $Decision = 'deny'
            $ReasonCode = 'EVIDENCE_MISSING'
            $AllowedNextActions = @()
        }
    }
    return [pscustomobject][ordered]@{
        schemaVersion      = 1
        action             = $Action
        readyClass         = $ReadyClass
        preview            = $Preview
        decision           = $Decision
        reasonCode         = $ReasonCode
        facts              = $Facts
        lastDurableStep    = $durableStep
        missingEvidence    = @($MissingEvidence)
        allowedNextActions = @($AllowedNextActions)
    }
}

function Get-AutoUpgradeReadiness {
    <#
    .SYNOPSIS  Evaluate one closed standard action against the current on-disk site.
    .DESCRIPTION  Never writes. Ready is the only authorizing state; it is always paired
                  with OK/ALREADY_TERMINAL and an empty missingEvidence set. Any unreadable
                  fact or rule evaluation failure fails closed.
    #>
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Action,
        [Parameter(Mandatory = $true)][string]$DshHome,
        [bool]$Preview = $false,
        [AllowNull()]$Record,
        [AllowNull()]$HostDescriptor,
        [bool]$ApplyAuthorized = $false
    )

    $requested = $Action
    if ($script:ReadinessActions -notcontains $Action) {
        return (New-ReadinessEnvelope -Action $requested -ReadyClass $null -Preview $Preview `
                -Decision deny -ReasonCode INVALID_ACTION -Facts (New-ReadinessFacts -Record $null -DataDir $null -HostDescriptor $HostDescriptor) `
                -LastDurableStep $null)
    }

    $class = $script:ReadinessActionClasses[$Action]

    # An explicit blank home is invalid input, not an invitation to fall back to the ambient
    # profile. This must outrank SCAN/VERIFY's empty-site readiness and never read a record.
    if ([string]::IsNullOrWhiteSpace($DshHome)) {
        return (New-ReadinessEnvelope -Action $requested -ReadyClass $class -Preview $Preview `
                -Decision deny -ReasonCode INVALID_CONTEXT -Facts (New-ReadinessFacts -Record $null -DataDir $null -HostDescriptor $HostDescriptor) `
                -LastDurableStep $null)
    }

    $dataDir = if ([string]::IsNullOrWhiteSpace($DshHome)) { $null } else { Join-Path $DshHome 'auto-upgrade' }

    # Re-read the record from disk when it carries a path: the caller's object may predate
    # the last durable save. A path that should exist but cannot be read never authorizes
    # from the stale object; the caller gets a closed deny envelope instead.
    $current = $Record
    $recordPath = [string](Get-ReadinessField -Record $Record -Name 'recordPath')
    if (-not [string]::IsNullOrWhiteSpace($recordPath)) {
        if (-not (Test-Path -LiteralPath $recordPath -PathType Leaf)) {
            return (New-ReadinessUnknownEnvelope -Action $Action -ReadyClass $class -Preview $Preview -HostDescriptor $HostDescriptor)
        }
        try {
            $current = Read-TransactionRecord -Path $recordPath
        } catch {
            return (New-ReadinessUnknownEnvelope -Action $Action -ReadyClass $class -Preview $Preview -HostDescriptor $HostDescriptor)
        }
    }

    $lastStep = $null
    $facts = $null
    try {
    $lastStep = Get-ReadinessLastDurableStep -Record $current
    $facts = New-ReadinessFacts -Record $current -DataDir $dataDir -HostDescriptor $HostDescriptor

    $emit = {
        param([string]$Decision, [string]$Reason, [string[]]$Missing = @(), [object[]]$Next = @(), [AllowNull()][string]$Step = $lastStep)
        return (New-ReadinessEnvelope -Action $Action -ReadyClass $class -Preview $Preview `
                -Decision $Decision -ReasonCode $Reason -Facts $facts -LastDurableStep $Step `
                -MissingEvidence $Missing -AllowedNextActions $Next)
    }

    if ($null -eq $current) {
        if ($Action -eq 'SCAN') {
            return (& $emit 'ready' 'OK')
        }
        if ($Action -eq 'VERIFY') {
            if ($null -ne $dataDir) {
                try {
                    $lifecycle = Get-AutoUpgradeLifecycleProblems -DataDir $dataDir
                    if (@($lifecycle.problems).Count -gt 0) {
                        return (& $emit 'deny' 'OWNER_CONFLICT')
                    }
                } catch {
                    return (& $emit 'deny' 'EVALUATION_UNKNOWN')
                }
            }
            return (& $emit 'ready' 'OK')
        }
        return (& $emit 'deny' 'INVALID_CONTEXT')
    }

    # Unsupported schema outranks every action-specific phase/evidence judgement.
    if ($Action -ne 'SCAN') {
        $schemaRaw = Get-ReadinessField -Record $current -Name 'schemaVersion'
        $schema = 0
        if (-not [int]::TryParse([string]$schemaRaw, [ref]$schema) -or
            $script:ReadinessSupportedSchemas -notcontains $schema) {
            return (& $emit 'deny' 'SCHEMA_UNSUPPORTED')
        }
    }

    $phase = [string](Get-ReadinessField -Record $current -Name 'phase')

    switch ($Action) {
        'SCAN' {
            return (& $emit 'ready' 'OK')
        }
        'VERIFY' {
            if ($phase -eq 'verified') {
                return (& $emit 'deny' 'PHASE_CONFLICT' @() @((New-ReadinessNextAction -Action 'PROMOTE' -Preview $true)))
            }
            # Verify has no resume CLI: every non-null existing transaction means the caller
            # is asking to reuse an active record that the executor would refuse.
            return (& $emit 'deny' 'OWNER_CONFLICT' @() @((New-ReadinessNextAction -Action 'RECOVER' -Preview $true)))
        }
        'REVERT_CREATE' {
            if ($phase -ne 'committed') {
                return (& $emit 'deny' 'PHASE_CONFLICT')
            }
            if (-not (Test-ReadinessAuthorized -Preview $Preview -ApplyAuthorized $ApplyAuthorized)) {
                return (& $emit 'deny' 'APPLY_AUTHORIZATION_MISSING' @('APPLY_AUTHORIZATION') @())
            }
            if ([string]::IsNullOrWhiteSpace($DshHome)) {
                return (& $emit 'deny' 'INVALID_CONTEXT')
            }
            $dataDir = Join-Path $DshHome 'auto-upgrade'
            $state = Get-AutoUpgradeState -DshHome $DshHome
            $stateOwner = if ($state.Contains('activeTransaction')) { [string]$state['activeTransaction'] } else { $null }
            if ([string]::IsNullOrWhiteSpace($stateOwner)) { $stateOwner = $null }
            try {
                $sourceProblems = @(Get-AutoUpgradeRevertSourceProblems -SourceRecord $current `
                        -DshHome $DshHome -DataDir $dataDir -StateOwner $stateOwner)
            } catch {
                return (& $emit 'deny' 'EVALUATION_UNKNOWN')
            }
            if ($sourceProblems.Count -gt 0) {
                if (@($sourceProblems | Where-Object { $_ -like 'source context:*' }).Count -gt 0) {
                    return (& $emit 'deny' 'INVALID_CONTEXT')
                }
                if (@($sourceProblems | Where-Object { $_ -like 'source lifecycle:*' }).Count -gt 0) {
                    return (& $emit 'deny' 'OWNER_CONFLICT' @() @())
                }
                return (& $emit 'deny' 'EVIDENCE_INVALID' @() @((New-ReadinessNextAction -Action 'RECOVER' -Preview $true)))
            }
            return (& $emit 'ready' 'OK')
        }
        'PROMOTE' {
            if ($phase -ne 'verified') {
                return (& $emit 'deny' 'PHASE_CONFLICT' @() @((New-ReadinessNextAction -Action 'VERIFY' -Preview $false)))
            }
            $preflight = Get-ReadinessExecutorPreflight -Record $current -DshHome $DshHome -CheckLifecycle
            if (-not $preflight.ok) {
                return (& $emit 'deny' ([string]$preflight.reasonCode) @() @())
            }
            try { $plan = Get-AutoUpgradePromotePlan -Record $current } catch { return (& $emit 'deny' 'EVALUATION_UNKNOWN') }
            if ($plan.canExecute) {
                if (-not (Test-ReadinessAuthorized -Preview $Preview -ApplyAuthorized $ApplyAuthorized)) {
                    return (& $emit 'deny' 'APPLY_AUTHORIZATION_MISSING' @('APPLY_AUTHORIZATION') @())
                }
                return (& $emit 'ready' 'OK')
            }
            $missing = [System.Collections.Generic.List[string]]::new()
            if (-not $plan.evidenceComplete -or -not $plan.readyToPromote) {
                $missing.Add('VERIFICATION_REPORT')
            }
            if ($facts.candidateIdentity -eq 'missing') { $missing.Add('CANDIDATE_IDENTITY') }
            if ($facts.liveIdentity -eq 'foreign' -or $facts.liveIdentity -eq 'unknown') { $missing.Add('BASE_IDENTITY') }
            $reason = if ($missing.Count -gt 0) { 'EVIDENCE_MISSING' } else { 'IDENTITY_MISMATCH' }
            if ($facts.liveIdentity -eq 'foreign') { $reason = 'FOREIGN_DRIFT' }
            return (& $emit 'deny' $reason @($missing.ToArray()) @((New-ReadinessNextAction -Action 'VERIFY' -Preview $false)))
        }
        'POSTCHECK_LIVE_CANDIDATE' {
            if ($phase -ne 'promoted') {
                return (& $emit 'deny' 'PHASE_CONFLICT')
            }
            if (-not (Test-ReadinessAuthorized -Preview $Preview -ApplyAuthorized $ApplyAuthorized)) {
                return (& $emit 'deny' 'APPLY_AUTHORIZATION_MISSING' @('APPLY_AUTHORIZATION') @())
            }
            $preflight = Get-ReadinessExecutorPreflight -Record $current -DshHome $DshHome -CheckLifecycle
            if (-not $preflight.ok) {
                return (& $emit 'deny' ([string]$preflight.reasonCode) @() @())
            }
            if ($facts.liveIdentity -ne 'candidate') {
                return (& $emit 'deny' 'IDENTITY_MISMATCH' @('LIVE_CANDIDATE_ATTESTATION') @())
            }
            if ($facts.hostBinding -ne 'ok') {
                return (& $emit 'deny' 'HOST_BINDING_INVALID' @('HOST_DESCRIPTOR') @())
            }
            return (& $emit 'ready' 'OK')
        }
        'COMMIT' {
            $preflight = Get-ReadinessExecutorPreflight -Record $current -DshHome $DshHome -CheckLifecycle:($phase -ne 'committed')
            if (-not $preflight.ok) {
                return (& $emit 'deny' ([string]$preflight.reasonCode) @() @())
            }
            if ($phase -eq 'committed') {
                if (-not (Test-ReadinessAuthorized -Preview $Preview -ApplyAuthorized $ApplyAuthorized)) {
                    return (& $emit 'deny' 'APPLY_AUTHORIZATION_MISSING' @('APPLY_AUTHORIZATION') @())
                }
                # Terminal repair writes entry/state. It may only run while this transaction is
                # still the newest terminal authority; a newer nonterminal owns the pointer.
                $repairOwner = Get-AutoUpgradeRepairOwnerDecision -DshHome $DshHome -TxnId ([string]$current.txnId)
                if (-not $repairOwner.ok) {
                    return (& $emit 'deny' 'OWNER_CONFLICT' @() @())
                }
                # Terminal repair only touches journal/entry/active; no fresh probe is required.
                return (& $emit 'ready' 'ALREADY_TERMINAL')
            }
            if ($phase -ne 'promoted') {
                return (& $emit 'deny' 'PHASE_CONFLICT')
            }
            if (-not (Test-ReadinessAuthorized -Preview $Preview -ApplyAuthorized $ApplyAuthorized)) {
                return (& $emit 'deny' 'APPLY_AUTHORIZATION_MISSING' @('APPLY_AUTHORIZATION') @())
            }
            if ($facts.liveIdentity -ne 'candidate') {
                return (& $emit 'deny' 'IDENTITY_MISMATCH' @() @())
            }
            if ($facts.hostBinding -ne 'ok') {
                return (& $emit 'deny' 'HOST_BINDING_INVALID' @('HOST_DESCRIPTOR') @())
            }
            # Reuse the executor's activated-shape/base-ownership/evidence proof. An
            # attestation that is still valid cannot authorize Commit after quarantine loss,
            # candidate reappearance or base drift.
            $commitPreflight = Get-AutoUpgradeCommitPreflight -Record $current -HostDescriptor $HostDescriptor
            if (-not $commitPreflight.identityOk) {
                return (& $emit 'deny' 'IDENTITY_MISMATCH' @() @())
            }
            if (-not $commitPreflight.evaluationOk) {
                return (& $emit 'deny' 'EVIDENCE_INVALID' @() @())
            }
            if (-not $commitPreflight.evidenceOk) {
                return (& $emit 'deny' 'POSTCHECK_REQUIRED' @('LIVE_CANDIDATE_ATTESTATION') @((New-ReadinessNextAction -Action 'POSTCHECK_LIVE_CANDIDATE' -Preview $false)))
            }
            return (& $emit 'ready' 'OK')
        }
        'RECOVER' {
            $preflight = Get-ReadinessExecutorPreflight -Record $current -DshHome $DshHome
            if (-not $preflight.ok) {
                return (& $emit 'deny' ([string]$preflight.reasonCode) @() @())
            }
            try { $plan = Get-AutoUpgradeRecoveryPlan -Record $current } catch { return (& $emit 'deny' 'EVALUATION_UNKNOWN') }
            switch ([string]$plan.action) {
                'manual' {
                    $lifecycle = Get-ReadinessExecutorPreflight -Record $current -DshHome $DshHome -CheckLifecycle
                    if (-not $lifecycle.ok) { return (& $emit 'deny' ([string]$lifecycle.reasonCode) @() @()) }
                    if ([string](Get-ReadinessField -Record $plan -Name 'reasonCode') -eq 'RECOVERY_AMBIGUOUS') {
                        return (& $emit 'model-required' 'RECOVERY_AMBIGUOUS' @('RECOVERY_INTENT') @())
                    }
                    return (& $emit 'model-required' 'RECOVERY_AMBIGUOUS' @('RECOVERY_INTENT') @((New-ReadinessNextAction -Action 'CLOSE_FAILED' -Preview $false)))
                }
                'committed' {
                    return (& $emit 'deny' 'PHASE_CONFLICT' @() @((New-ReadinessNextAction -Action 'REVERT_CREATE' -Preview $true)))
                }
                'noop' {
                    $repairOwner = Get-AutoUpgradeRepairOwnerDecision -DshHome $DshHome -TxnId ([string]$current.txnId)
                    if (-not $repairOwner.ok) {
                        return (& $emit 'deny' 'OWNER_CONFLICT' @() @())
                    }
                    return (& $emit 'ready' 'ALREADY_TERMINAL')
                }
                default {
                    $lifecycle = Get-ReadinessExecutorPreflight -Record $current -DshHome $DshHome -CheckLifecycle
                    if (-not $lifecycle.ok) { return (& $emit 'deny' ([string]$lifecycle.reasonCode) @() @()) }
                    # Every remaining planner action mutates entry/state or directories.
                    if (-not (Test-ReadinessAuthorized -Preview $Preview -ApplyAuthorized $ApplyAuthorized)) {
                        return (& $emit 'deny' 'APPLY_AUTHORIZATION_MISSING' @('APPLY_AUTHORIZATION') @())
                    }
                    return (& $emit 'ready' 'OK')
                }
            }
        }
        'CLOSE_FAILED' {
            if ($phase -ne 'failed') {
                return (& $emit 'deny' 'CLOSE_FAILED_NOT_APPLICABLE')
            }
            $preflight = Get-ReadinessExecutorPreflight -Record $current -DshHome $DshHome
            if (-not $preflight.ok) {
                return (& $emit 'deny' ([string]$preflight.reasonCode) @() @())
            }
            $candidatePath = [string](Get-ReadinessField -Record $current -Name 'candidatePath')
            $livePath = [string](Get-ReadinessField -Record $current -Name 'livePath')
            if ([string]::IsNullOrWhiteSpace($candidatePath) -or
                (Test-Path -LiteralPath $candidatePath -PathType Container)) {
                return (& $emit 'deny' 'CLOSE_FAILED_NOT_APPLICABLE')
            }
            if ([string]::IsNullOrWhiteSpace($livePath) -or
                -not (Test-Path -LiteralPath $livePath -PathType Container)) {
                return (& $emit 'deny' 'CLOSE_FAILED_NOT_APPLICABLE')
            }
            try { $plan = Get-AutoUpgradeRecoveryPlan -Record $current } catch { return (& $emit 'deny' 'EVALUATION_UNKNOWN') }
            if ([string]$plan.action -ne 'manual') {
                return (& $emit 'deny' 'CLOSE_FAILED_NOT_APPLICABLE')
            }
            $lifecycle = Get-ReadinessExecutorPreflight -Record $current -DshHome $DshHome -CheckLifecycle
            if (-not $lifecycle.ok) { return (& $emit 'deny' ([string]$lifecycle.reasonCode) @() @()) }
            if (-not (Test-ReadinessAuthorized -Preview $Preview -ApplyAuthorized $ApplyAuthorized)) {
                return (& $emit 'deny' 'APPLY_AUTHORIZATION_MISSING' @('APPLY_AUTHORIZATION') @())
            }
            # Deliberately does not compare live to base: a failed site may already carry a
            # foreign live, and CLOSE_FAILED must never modify it.
            return (& $emit 'ready' 'OK')
        }
        'POSTCHECK_LIVE_BASE' {
            if ($phase -ne 'rolled-back') {
                return (& $emit 'deny' 'PHASE_CONFLICT')
            }
            if (-not (Test-ReadinessAuthorized -Preview $Preview -ApplyAuthorized $ApplyAuthorized)) {
                return (& $emit 'deny' 'APPLY_AUTHORIZATION_MISSING' @('APPLY_AUTHORIZATION') @())
            }
            $preflight = Get-ReadinessExecutorPreflight -Record $current -DshHome $DshHome
            if (-not $preflight.ok) {
                return (& $emit 'deny' ([string]$preflight.reasonCode) @() @())
            }
            $repairOwner = Get-AutoUpgradeRepairOwnerDecision -DshHome $DshHome -TxnId ([string]$current.txnId)
            if (-not $repairOwner.ok) {
                return (& $emit 'deny' 'OWNER_CONFLICT' @() @())
            }
            if ($null -ne $facts.activeOwner -and $facts.activeOwner -ne [string](Get-ReadinessField -Record $current -Name 'txnId')) {
                return (& $emit 'deny' 'OWNER_CONFLICT' @() @())
            }
            if ($facts.liveIdentity -eq 'missing') {
                return (& $emit 'deny' 'EVIDENCE_MISSING' @('BASE_IDENTITY') @())
            }
            if ($facts.liveIdentity -ne 'base') {
                return (& $emit 'deny' 'IDENTITY_MISMATCH' @() @())
            }
            $candidatePath = [string](Get-ReadinessField -Record $current -Name 'candidatePath')
            $quarantinePath = [string](Get-ReadinessField -Record $current -Name 'quarantinePath')
            $discardedPath = [string](Get-ReadinessField -Record $current -Name 'discardedPath')
            $candidateExists = -not [string]::IsNullOrWhiteSpace($candidatePath) -and (Test-Path -LiteralPath $candidatePath -PathType Container)
            $quarantineExists = -not [string]::IsNullOrWhiteSpace($quarantinePath) -and (Test-Path -LiteralPath $quarantinePath -PathType Container)
            $discardedExists = -not [string]::IsNullOrWhiteSpace($discardedPath) -and (Test-Path -LiteralPath $discardedPath -PathType Container)
            if ($quarantineExists) {
                return (& $emit 'deny' 'PHASE_CONFLICT' @() @())
            }
            if ($candidateExists -and $discardedExists) {
                # A candidate retained by restore-original is inert evidence. A candidate that
                # reappears beside discarded rollback evidence cannot be explained by the record.
                return (& $emit 'model-required' 'RECOVERY_AMBIGUOUS' @('RECOVERY_INTENT') @())
            }
            if ($facts.hostBinding -ne 'ok') {
                return (& $emit 'deny' 'PROBE_PLAN_INVALID' @('PROBE_PLAN') @())
            }
            return (& $emit 'ready' 'OK')
        }
        default {
            return (& $emit 'deny' 'EVALUATION_UNKNOWN')
        }
    }
    } catch {
        $failureFacts = if ($null -ne $facts) {
            $facts
        } else {
            New-ReadinessFacts -Record $null -DataDir $null -HostDescriptor $HostDescriptor
        }
        return (New-ReadinessEnvelope -Action $Action -ReadyClass $class -Preview $Preview `
                -Decision deny -ReasonCode EVALUATION_UNKNOWN -Facts $failureFacts `
                -LastDurableStep $lastStep)
    }
}

Export-ModuleMember -Function @('Get-AutoUpgradeReadiness')
