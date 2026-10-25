#requires -Version 7.0
<#
.SYNOPSIS
    Candidate transaction: stage, promote, roll back, commit.

.DESCRIPTION
    A profile swap is two renames and a durable recovery-intent record. Nothing here
    deletes: every displaced directory is moved aside under `quarantine/<txnId>/`, so
    an interrupted or failed promotion always leaves evidence instead of a hole.

    Phases: created -> staged -> verified -> promoting -> promoted -> committed
                                     \-> rolled-back / failed / aborted

    `promoting` is written to disk *before* the first rename. That record is the crash
    boundary: any later reader can tell exactly how far a promotion got.

    Semantics follow `@linxin666/dsh-doctor`'s candidate transaction (BSD-3-Clause);
    this is a PowerShell re-implementation, not a copy.
#>

Set-StrictMode -Version Latest

Import-Module (Join-Path $PSScriptRoot 'AutoUpgrade.Core.psm1')

$script:PromotablePhases = @('verified')

function Add-Step {
    param($Record, [string]$Name, [hashtable]$Fields = @{})
    $step = [ordered]@{ step = $Name; at = (Get-Date).ToString('o') }
    foreach ($key in $Fields.Keys) { $step[$key] = $Fields[$key] }
    $Record.steps = @($Record.steps) + @($step)
}

function Save-Record {
    param($Record)
    Write-TextAtomic -Path $Record.recordPath -Text ((ConvertTo-CanonicalJson -Value $Record) + "`n")
}

function Get-VolumeIdentity {
    <#
    .SYNOPSIS  Best available volume/mount identity for a path.
    .DESCRIPTION  Unix mount points all sit below "/", so GetPathRoot alone would call two
                  filesystems the same volume. Prefer the longest DriveInfo mount prefix.
    #>
    param([Parameter(Mandatory = $true)][string]$Path)

    $full = [System.IO.Path]::GetFullPath($Path)
    $comparison = if ($IsWindows) { [System.StringComparison]::OrdinalIgnoreCase } else { [System.StringComparison]::Ordinal }
    try {
        $drive = [System.IO.DriveInfo]::GetDrives() |
            Where-Object { $full.StartsWith($_.RootDirectory.FullName, $comparison) } |
            Sort-Object { $_.RootDirectory.FullName.Length } -Descending |
            Select-Object -First 1
        if ($null -ne $drive) {
            return "$($drive.RootDirectory.FullName)|$($drive.DriveType)"
        }
    } catch {
        # DriveInfo can be unavailable for virtual paths; fall back to the root below.
    }
    return [System.IO.Path]::GetPathRoot($full)
}

function Test-SameVolume {
    <#
    .SYNOPSIS  True when both paths report the same filesystem root, so Directory.Move can be atomic.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$PathA,
        [Parameter(Mandatory = $true)][string]$PathB
    )
    $rootA = Get-VolumeIdentity -Path $PathA
    $rootB = Get-VolumeIdentity -Path $PathB
    $comparison = if ($IsWindows) { [System.StringComparison]::OrdinalIgnoreCase } else { [System.StringComparison]::Ordinal }
    return [string]::Equals($rootA, $rootB, $comparison)
}

function Move-Directory {
    param([string]$From, [string]$To)
    if (-not (Test-Path -LiteralPath $From -PathType Container)) { throw "move: source directory missing: $From" }
    $parent = Split-Path -Parent $To
    if ($parent -and -not (Test-Path -LiteralPath $parent)) {
        New-Item -ItemType Directory -Force -Path $parent | Out-Null
    }
    [System.IO.Directory]::Move($From, $To)
}

function Get-DiscardedPath {
    <#
    .SYNOPSIS  Stable evidence path for the candidate displaced by a rollback.
    #>
    param([Parameter(Mandatory = $true)]$Record)

    if ($Record -is [System.Collections.IDictionary] -and $Record.Contains('discardedPath')) {
        $recorded = [string]$Record['discardedPath']
        if (-not [string]::IsNullOrWhiteSpace($recorded)) { return $recorded }
    }
    return [System.IO.Path]::GetFullPath((Join-Path (Split-Path -Parent $Record.quarantinePath) 'discarded'))
}

function Get-DiscardedEvidence {
    <# .SYNOPSIS Locate stable or legacy interrupted-rollback evidence. #>
    param([Parameter(Mandatory = $true)]$Record)

    $stable = Get-DiscardedPath -Record $Record
    if (Test-Path -LiteralPath $stable -PathType Container) {
        return [pscustomobject]@{ exists = $true; ambiguous = $false; path = $stable }
    }
    $parent = Split-Path -Parent $Record.quarantinePath
    if ($parent -and (Test-Path -LiteralPath $parent -PathType Container)) {
        $legacy = @(Get-ChildItem -LiteralPath $parent -Directory -Filter 'discarded-*')
        if ($legacy.Count -eq 1) {
            return [pscustomobject]@{ exists = $true; ambiguous = $false; path = $legacy[0].FullName }
        }
        if ($legacy.Count -gt 1) {
            return [pscustomobject]@{ exists = $true; ambiguous = $true; path = $null }
        }
    }
    return [pscustomobject]@{ exists = $false; ambiguous = $false; path = $null }
}

function Test-ActivatedShape {
    <# .SYNOPSIS True only when the candidate is live and the original is quarantined. #>
    param([Parameter(Mandatory = $true)]$Record)

    $live = Test-Path -LiteralPath $Record.livePath -PathType Container
    $candidate = Test-Path -LiteralPath $Record.candidatePath -PathType Container
    $quarantine = Test-Path -LiteralPath $Record.quarantinePath -PathType Container
    return [pscustomobject]@{
        ok              = ($live -and -not $candidate -and $quarantine)
        liveExists      = $live
        candidateExists = $candidate
        quarantineExists = $quarantine
    }
}

function New-AutoUpgradeTransaction {
    <#
    .SYNOPSIS  Create and persist a transaction record in phase `created`.
    .PARAMETER CandidatePath  The candidate *profile* directory (not its home).
    #>
    param(
        [Parameter(Mandatory = $true)][string]$DataDir,
        [Parameter(Mandatory = $true)][string]$Profile,
        [Parameter(Mandatory = $true)][string]$LivePath,
        [Parameter(Mandatory = $true)][string]$CandidatePath,
        [Parameter(Mandatory = $true)][string]$Now,
        [string]$TxnId
    )

    $stamp = ([datetimeoffset]::Parse($Now)).ToString('yyyyMMddHHmmss')
    $seed = "$Profile|$LivePath|$Now"
    if ([string]::IsNullOrWhiteSpace($TxnId)) {
        $TxnId = "$Profile-$stamp-" + (Get-ShortHash -Text $seed -Length 6)
    }

    $txDir = Join-Path $DataDir 'tx'
    New-Item -ItemType Directory -Force -Path $txDir | Out-Null

    $record = [ordered]@{
        schemaVersion  = 1
        txnId          = $TxnId
        profile        = $Profile
        phase          = 'created'
        createdAt      = $Now
        livePath       = ([System.IO.Path]::GetFullPath($LivePath))
        candidatePath  = ([System.IO.Path]::GetFullPath($CandidatePath))
        quarantinePath = ([System.IO.Path]::GetFullPath((Join-Path $DataDir "quarantine\$TxnId\original")))
        discardedPath  = ([System.IO.Path]::GetFullPath((Join-Path $DataDir "quarantine\$TxnId\discarded")))
        recordPath     = ([System.IO.Path]::GetFullPath((Join-Path $txDir "$TxnId.json")))
        steps          = @()
    }
    Add-Step -Record $record -Name 'create'
    Save-Record -Record $record
    return $record
}

function Set-AutoUpgradePhase {
    param(
        [Parameter(Mandatory = $true)]$Record,
        [Parameter(Mandatory = $true)][ValidateSet('created', 'staged', 'rehearsed', 'verified', 'aborted')][string]$Phase,
        [Parameter(Mandatory = $true)][string]$JournalPath
    )
    $Record.phase = $Phase
    Add-Step -Record $Record -Name "phase:$Phase"
    Save-Record -Record $Record
    Add-JournalEntry -Path $JournalPath -Phase $Phase -Target $Record.txnId -Op "phase.$Phase" -Ok $true
    return $Record
}

function Get-AutoUpgradePromotePlan {
    <#
    .SYNOPSIS  Pure preflight shared by DryRun and the real promotion.
    #>
    param([Parameter(Mandatory = $true)]$Record)

    $errors = [System.Collections.Generic.List[string]]::new()
    $phase = [string]$Record.phase
    $phaseOk = $script:PromotablePhases -contains $phase
    $evidenceComplete = $true
    if ($Record -is [System.Collections.IDictionary] -and $Record.Contains('evidenceComplete')) {
        $evidenceComplete = [bool]$Record['evidenceComplete']
    }
    $liveExists = Test-Path -LiteralPath $Record.livePath -PathType Container
    $candidateExists = Test-Path -LiteralPath $Record.candidatePath -PathType Container
    $sameVolume = $false
    if ($phaseOk -and $liveExists -and $candidateExists) {
        try { $sameVolume = Test-SameVolume -PathA $Record.livePath -PathB $Record.candidatePath }
        catch { $errors.Add("volume: $($_.Exception.Message)") }
    }
    if (-not $phaseOk) { $errors.Add("phase '$phase' is not promotable (need 'verified')") }
    if (-not $evidenceComplete) { $errors.Add('verification evidence has not been finalized') }
    if (-not $liveExists) { $errors.Add("live profile directory is missing at $($Record.livePath)") }
    if (-not $candidateExists) { $errors.Add("candidate directory is missing at $($Record.candidatePath)") }
    if ($liveExists -and $candidateExists -and -not $sameVolume -and $errors.Count -eq 0) {
        $errors.Add('candidate and live profile are on different volumes; refusing a non-atomic swap')
    }
    return [pscustomobject]@{
        canExecute      = ($errors.Count -eq 0)
        errors          = $errors.ToArray()
        phase           = $phase
        liveExists      = $liveExists
        candidateExists = $candidateExists
        sameVolume      = $sameVolume
        evidenceComplete = $evidenceComplete
        steps           = @(
            "rename $($Record.livePath) -> $($Record.quarantinePath)"
            "rename $($Record.candidatePath) -> $($Record.livePath)"
        )
    }
}

function Invoke-Promote {
    <#
    .SYNOPSIS  Swap candidate into the live profile location; compensate on failure.
    #>
    param(
        [Parameter(Mandatory = $true)]$Record,
        [Parameter(Mandatory = $true)][string]$JournalPath
    )

    $plan = Get-AutoUpgradePromotePlan -Record $Record
    if (-not $plan.canExecute) {
        $planError = ($plan.errors -join '; ')
        if ($plan.phase -eq 'verified' -and -not $plan.candidateExists) {
            # Nothing was moved: close the transaction as rolled-back so the record never
            # stays "verified" when there is no candidate left to promote.
            $Record.phase = 'rolled-back'
            $Record.error = "candidate missing at $($Record.candidatePath)"
            Add-Step -Record $Record -Name 'promote-precondition-failed'
            Save-Record -Record $Record
            Add-JournalEntry -Path $JournalPath -Phase 'rolled-back' -Target $Record.txnId -Op 'promote.precondition-failed' -Ok $false -Detail @{ error = $Record.error }
            throw "promote: $($Record.error)"
        }
        if ($plan.phase -eq 'verified' -and -not $plan.liveExists) {
            $Record.phase = 'failed'
            $Record.error = $planError
            Add-Step -Record $Record -Name 'promote-precondition-failed'
            Save-Record -Record $Record
            Add-JournalEntry -Path $JournalPath -Phase 'failed' -Target $Record.txnId -Op 'promote.precondition-failed' -Ok $false -Detail @{ error = $planError }
            throw "promote: $planError"
        }
        throw "promote: $planError"
    }

    # Durable recovery intent, written before the first rename.
    $Record.phase = 'promoting'
    Add-Step -Record $Record -Name 'intent'
    Save-Record -Record $Record
    Add-JournalEntry -Path $JournalPath -Phase 'promoting' -Target $Record.txnId -Op 'promote.intent' -Ok $true -Detail @{ live = $Record.livePath; candidate = $Record.candidatePath }

    $originalQuarantined = $false
    $candidateActivated = $false
    try {
        Move-Directory -From $Record.livePath -To $Record.quarantinePath
        $originalQuarantined = $true

        # Persist the first rename before touching the candidate. If this write fails we
        # can still put the original back without losing the candidate.
        Add-Step -Record $Record -Name 'promote-quarantine'
        Save-Record -Record $Record
        Add-JournalEntry -Path $JournalPath -Phase 'promoting' -Target $Record.txnId -Op 'promote.quarantine' -Ok $true

        Move-Directory -From $Record.candidatePath -To $Record.livePath
        $candidateActivated = $true

        $Record.phase = 'promoted'
        Add-Step -Record $Record -Name 'promote-activate'
        Save-Record -Record $Record
        Add-JournalEntry -Path $JournalPath -Phase 'promoted' -Target $Record.txnId -Op 'promote.activate' -Ok $true
    } catch {
        $promoteError = $_.Exception.Message

        if ($candidateActivated) {
            # The candidate is already serving. Never label this rolled-back: converge the
            # record on the physical truth and leave the original in quarantine for Restore.
            $Record.phase = 'promoted'
            $Record.error = "activated but post-activation persistence failed: $promoteError"
            Add-Step -Record $Record -Name 'activate-persist-failed'
            try { Save-Record -Record $Record } catch { }
            try {
                Add-JournalEntry -Path $JournalPath -Phase 'promoted' -Target $Record.txnId -Op 'promote.activate-persist-failed' -Ok $false -Detail @{ error = $promoteError }
            } catch { }
            throw "promote activated but state persistence failed: $promoteError"
        }

        $compensated = $false
        $compensationError = $null
        if ($originalQuarantined -and
            -not (Test-Path -LiteralPath $Record.livePath -PathType Container) -and
            (Test-Path -LiteralPath $Record.quarantinePath -PathType Container)) {
            try {
                Move-Directory -From $Record.quarantinePath -To $Record.livePath
                $compensated = $true
            } catch {
                $compensationError = $_.Exception.Message
            }
        }

        # rolled-back is a claim about the production path, not about which catch branch
        # ran. Only write it when the original is actually back at live and the quarantine
        # slot is gone. Every other shape needs a human or Restore.
        $liveExists = Test-Path -LiteralPath $Record.livePath -PathType Container
        $quarantineExists = Test-Path -LiteralPath $Record.quarantinePath -PathType Container
        if ($liveExists -and -not $quarantineExists) {
            $Record.phase = 'rolled-back'
            $Record.error = $promoteError
            Add-Step -Record $Record -Name 'promote-compensated' -Fields @{ compensated = $compensated }
            Save-Record -Record $Record
            Add-JournalEntry -Path $JournalPath -Phase 'rolled-back' -Target $Record.txnId -Op 'promote.failed' -Ok $false -Detail @{ error = $promoteError; compensated = $compensated }
            throw "promote failed: $promoteError"
        }

        $Record.phase = 'failed'
        $detail = if ($compensationError) { " / compensation failed: $compensationError" } else { '' }
        $Record.error = "$promoteError$detail / live=$liveExists quarantine=$quarantineExists; recovery required"
        Add-Step -Record $Record -Name 'promote-manual-recovery' -Fields @{
            compensated       = $compensated
            liveExists        = $liveExists
            quarantineExists  = $quarantineExists
        }
        Save-Record -Record $Record
        Add-JournalEntry -Path $JournalPath -Phase 'failed' -Target $Record.txnId -Op 'promote.failed' -Ok $false -Detail @{ error = $Record.error; compensated = $compensated }
        throw "promote failed and did not return production to a known state: $($Record.error)"
    }
}

function Get-AutoUpgradeRecoveryPlan {
    <#
    .SYNOPSIS  Decide recovery from the on-disk paths, not just the recorded phase.
    .DESCRIPTION  A kill can land after either rename and before the record is updated. The
                  filesystem is the authority: live/candidate/quarantine presence determines
                  whether to abort, restore the original, or roll back an activated candidate.
    #>
    param([Parameter(Mandatory = $true)]$Record)

    $phase = [string]$Record.phase
    if ($phase -eq 'committed') {
        return [pscustomobject]@{ action = 'committed'; reason = 'transaction is committed' }
    }

    $liveExists = Test-Path -LiteralPath $Record.livePath -PathType Container
    $candidateExists = Test-Path -LiteralPath $Record.candidatePath -PathType Container
    $quarantineExists = Test-Path -LiteralPath $Record.quarantinePath -PathType Container
    $discarded = Get-DiscardedEvidence -Record $Record

    if ($phase -in @('rolled-back', 'aborted')) {
        if (-not $liveExists) {
            return [pscustomobject]@{ action = 'manual'; reason = "$phase is recorded but live is missing" }
        }
        if ($quarantineExists) {
            return [pscustomobject]@{ action = 'manual'; reason = "$phase is recorded but quarantine still exists" }
        }
        return [pscustomobject]@{ action = 'noop'; reason = "transaction is already $phase and live is present" }
    }

    if ($phase -eq 'rolling-back') {
        if ($discarded.ambiguous) {
            return [pscustomobject]@{ action = 'manual'; reason = 'multiple discarded candidates exist; refusing to guess' }
        }
        if ($quarantineExists) {
            if (-not $liveExists) {
                return [pscustomobject]@{ action = 'restore-original'; reason = 'rollback was interrupted after discarding the candidate; quarantine holds the original' }
            }
            if ($discarded.exists) {
                return [pscustomobject]@{ action = 'manual'; reason = 'rollback left live, quarantine and discarded evidence all present' }
            }
            return [pscustomobject]@{ action = 'rollback-activated'; reason = 'rollback intent exists; retry the interrupted rollback' }
        }
        if ($liveExists -and $discarded.exists) {
            return [pscustomobject]@{ action = 'close-rolled-back'; reason = 'original is live and discarded candidate proves rollback completed before the record was updated' }
        }
        return [pscustomobject]@{ action = 'manual'; reason = 'rollback intent has no quarantine and no complete discarded evidence' }
    }

    if ($quarantineExists) {
        if (-not $liveExists) {
            return [pscustomobject]@{ action = 'restore-original'; reason = 'live is missing; quarantine holds the original' }
        }
        if (-not $candidateExists) {
            return [pscustomobject]@{ action = 'rollback-activated'; reason = 'candidate is live; quarantine holds the original' }
        }
        return [pscustomobject]@{ action = 'manual'; reason = 'live, candidate and quarantine all exist; refusing to guess' }
    }

    if (-not $liveExists) {
        return [pscustomobject]@{ action = 'manual'; reason = 'live is missing and no quarantine exists' }
    }
    if ($candidateExists) {
        return [pscustomobject]@{ action = 'abort'; reason = 'candidate exists but production was never displaced' }
    }
    if ($discarded.exists) {
        return [pscustomobject]@{ action = 'close-rolled-back'; reason = 'live is present and discarded evidence proves an interrupted rollback completed' }
    }
    if ($phase -eq 'promoted') {
        return [pscustomobject]@{ action = 'manual'; reason = 'transaction claims promoted but quarantine is missing' }
    }
    return [pscustomobject]@{ action = 'close-aborted'; reason = 'nothing was promoted and no candidate remains' }
}

function Invoke-RollbackTransaction {
    <#
    .SYNOPSIS  Undo a promotion, or discard a candidate that never went live.
    #>
    param(
        [Parameter(Mandatory = $true)]$Record,
        [Parameter(Mandatory = $true)][string]$JournalPath
    )

    $plan = Get-AutoUpgradeRecoveryPlan -Record $Record
    switch ($plan.action) {
        'committed' { throw 'rollback: transaction is committed; restore from the snapshot instead' }
        'manual' { throw "rollback: $($plan.reason); live profile left untouched" }
        'noop' { return }
        'abort' {
            $aside = Join-Path (Split-Path -Parent $Record.quarantinePath) ('aborted-' + (Get-Date).ToString('yyyyMMddHHmmss') + '-' + (Get-ShortHash -Text "$($Record.txnId)|$($Record.phase)|abort" -Length 6))
            New-Item -ItemType Directory -Force -Path (Split-Path -Parent $aside) | Out-Null
            if (Test-Path -LiteralPath $Record.candidatePath) {
                Move-Directory -From $Record.candidatePath -To $aside
            }
            $Record.phase = 'aborted'
            Add-Step -Record $Record -Name 'abort'
            Save-Record -Record $Record
            Add-JournalEntry -Path $JournalPath -Phase 'aborted' -Target $Record.txnId -Op 'abort.discard' -Ok $true
            return
        }
        'close-aborted' {
            $Record.phase = 'aborted'
            Add-Step -Record $Record -Name 'abort'
            Save-Record -Record $Record
            Add-JournalEntry -Path $JournalPath -Phase 'aborted' -Target $Record.txnId -Op 'abort.no-candidate' -Ok $true
            return
        }
        'restore-original' {
            Move-Directory -From $Record.quarantinePath -To $Record.livePath
            $Record.phase = 'rolled-back'
            Add-Step -Record $Record -Name 'rollback-restore-original'
            Save-Record -Record $Record
            Add-JournalEntry -Path $JournalPath -Phase 'rolled-back' -Target $Record.txnId -Op 'rollback.restore-original' -Ok $true
            return
        }
        'rollback-activated' {
            $discarded = Get-DiscardedPath -Record $Record
            if ($Record.phase -ne 'rolling-back') {
                # Persist the intent and the eventual evidence path *before* touching live.
                # A kill after either rename can then be resolved from the filesystem.
                $Record.phase = 'rolling-back'
                if ($Record -is [System.Collections.IDictionary] -and -not $Record.Contains('discardedPath')) {
                    $Record['discardedPath'] = $discarded
                } else {
                    $Record.discardedPath = $discarded
                }
                Add-Step -Record $Record -Name 'rollback-intent' -Fields @{ discarded = $discarded }
                Save-Record -Record $Record
                Add-JournalEntry -Path $JournalPath -Phase 'rolling-back' -Target $Record.txnId -Op 'rollback.intent' -Ok $true -Detail @{ discarded = $discarded }
            } else {
                # Older records may carry only a legacy timestamped discard path. Pin the
                # path we are actually about to use so recovery does not have to guess.
                if ($Record -is [System.Collections.IDictionary] -and -not $Record.Contains('discardedPath')) {
                    $Record['discardedPath'] = $discarded
                    Save-Record -Record $Record
                }
            }

            Move-Directory -From $Record.livePath -To $discarded
            Add-Step -Record $Record -Name 'rollback-discard' -Fields @{ discarded = $discarded }
            Save-Record -Record $Record
            Add-JournalEntry -Path $JournalPath -Phase 'rolling-back' -Target $Record.txnId -Op 'rollback.discard' -Ok $true

            try {
                Move-Directory -From $Record.quarantinePath -To $Record.livePath
            } catch {
                $originalError = $_.Exception.Message
                $restored = $false
                try {
                    # Put the promoted candidate back so the profile is never missing.
                    Move-Directory -From $discarded -To $Record.livePath
                    $restored = $true
                } catch { }

                $Record.phase = 'failed'
                $Record.error = "rollback failed: $originalError / candidate-restored=$restored; recovery required"
                Add-Step -Record $Record -Name 'rollback-failed' -Fields @{ candidateRestored = $restored }
                Save-Record -Record $Record
                Add-JournalEntry -Path $JournalPath -Phase 'failed' -Target $Record.txnId -Op 'rollback.failed' -Ok $false -Detail @{ error = $Record.error }
                throw $Record.error
            }

            $Record.phase = 'rolled-back'
            Add-Step -Record $Record -Name 'rollback-restore'
            Save-Record -Record $Record
            Add-JournalEntry -Path $JournalPath -Phase 'rolled-back' -Target $Record.txnId -Op 'rollback.restore' -Ok $true
            return
        }
        'close-rolled-back' {
            # The previous rollback completed both renames but died before persisting the
            # terminal phase. No directory moves are needed.
            $Record.phase = 'rolled-back'
            $Record.error = $null
            Add-Step -Record $Record -Name 'rollback-close-interrupted'
            Save-Record -Record $Record
            Add-JournalEntry -Path $JournalPath -Phase 'rolled-back' -Target $Record.txnId -Op 'rollback.close-interrupted' -Ok $true
            return
        }
        default { throw "rollback: unknown recovery action '$($plan.action)'" }
    }
}

function Complete-Transaction {
    param(
        [Parameter(Mandatory = $true)]$Record,
        [Parameter(Mandatory = $true)][string]$JournalPath
    )
    if ($Record.phase -eq 'promoting') {
        $plan = Get-AutoUpgradeRecoveryPlan -Record $Record
        if ($plan.action -ne 'rollback-activated') {
            throw "commit: interrupted promotion has no activated candidate ($($plan.action): $($plan.reason))"
        }
        # The second rename landed but the record did not. Converge it before committing.
        $Record.phase = 'promoted'
        Add-Step -Record $Record -Name 'recover-activated'
        Save-Record -Record $Record
        Add-JournalEntry -Path $JournalPath -Phase 'promoted' -Target $Record.txnId -Op 'promote.recover-activated' -Ok $true
    }

    $shape = Test-ActivatedShape -Record $Record
    if (-not $shape.ok) {
        throw "commit: live/quarantine/candidate shape is not an activated transaction (live=$($shape.liveExists) quarantine=$($shape.quarantineExists) candidate=$($shape.candidateExists))"
    }

    if ($Record.phase -eq 'committed') {
        # A previous attempt persisted committed but may have died before journal/entry
        # convergence. It is safe to report success and let the caller rewrite the entry.
        try { Add-JournalEntry -Path $JournalPath -Phase 'committed' -Target $Record.txnId -Op 'commit.retry' -Ok $true } catch { }
        return [pscustomobject]@{ alreadyCommitted = $true; phase = 'committed' }
    }
    if ($Record.phase -ne 'promoted') { throw "commit: phase '$($Record.phase)' is not promotable" }

    $Record.phase = 'committed'
    Add-Step -Record $Record -Name 'commit'
    Save-Record -Record $Record
    Add-JournalEntry -Path $JournalPath -Phase 'committed' -Target $Record.txnId -Op 'commit' -Ok $true -Detail @{ quarantine = $Record.quarantinePath }
    return [pscustomobject]@{ alreadyCommitted = $false; phase = 'committed' }
}

function Read-TransactionRecord {
    param([Parameter(Mandatory = $true)][string]$Path)
    $obj = Get-JsonFile -Path $Path
    if ($null -eq $obj) { throw "record not found: $Path" }
    return $obj
}

Export-ModuleMember -Function @(
    'Test-SameVolume'
    'New-AutoUpgradeTransaction'
    'Set-AutoUpgradePhase'
    'Get-AutoUpgradePromotePlan'
    'Invoke-Promote'
    'Get-AutoUpgradeRecoveryPlan'
    'Invoke-RollbackTransaction'
    'Complete-Transaction'
    'Read-TransactionRecord'
)
