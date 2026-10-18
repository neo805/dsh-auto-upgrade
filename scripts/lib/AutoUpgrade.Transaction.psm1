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
$script:PrePromotePhases = @('created', 'staged', 'verified')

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

function Get-RootOf {
    param([string]$Path)
    $full = [System.IO.Path]::GetFullPath($Path)
    return [System.IO.Path]::GetPathRoot($full)
}

function Test-SameVolume {
    <#
    .SYNOPSIS  True when both paths live on the same root, so Directory.Move is atomic.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$PathA,
        [Parameter(Mandatory = $true)][string]$PathB
    )
    $rootA = Get-RootOf $PathA
    $rootB = Get-RootOf $PathB
    return [string]::Equals($rootA, $rootB, [System.StringComparison]::OrdinalIgnoreCase)
}

function Move-Directory {
    param([string]$From, [string]$To)
    if (-not (Test-Path -LiteralPath $From)) { throw "move: source missing: $From" }
    $parent = Split-Path -Parent $To
    if ($parent -and -not (Test-Path -LiteralPath $parent)) {
        New-Item -ItemType Directory -Force -Path $parent | Out-Null
    }
    [System.IO.Directory]::Move($From, $To)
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
        [Parameter(Mandatory = $true)][ValidateSet('created', 'staged', 'verified', 'aborted')][string]$Phase,
        [Parameter(Mandatory = $true)][string]$JournalPath
    )
    $Record.phase = $Phase
    Add-Step -Record $Record -Name "phase:$Phase"
    Save-Record -Record $Record
    Add-JournalEntry -Path $JournalPath -Phase $Phase -Target $Record.txnId -Op "phase.$Phase" -Ok $true
    return $Record
}

function Invoke-Promote {
    <#
    .SYNOPSIS  Swap candidate into the live profile location; compensate on failure.
    #>
    param(
        [Parameter(Mandatory = $true)]$Record,
        [Parameter(Mandatory = $true)][string]$JournalPath
    )

    if ($script:PromotablePhases -notcontains $Record.phase) {
        throw "promote: phase '$($Record.phase)' is not promotable (need 'verified')"
    }
    if (-not (Test-SameVolume -PathA $Record.livePath -PathB $Record.candidatePath)) {
        throw 'promote: candidate and live profile are on different volumes; refusing a non-atomic swap'
    }
    if (-not (Test-Path -LiteralPath $Record.candidatePath)) {
        # Nothing was moved: close the transaction as rolled-back so the record never
        # stays "verified" when there is no candidate left to promote.
        $Record.phase = 'rolled-back'
        $Record.error = "candidate missing at $($Record.candidatePath)"
        Add-Step -Record $Record -Name 'promote-precondition-failed'
        Save-Record -Record $Record
        Add-JournalEntry -Path $JournalPath -Phase 'rolled-back' -Target $Record.txnId -Op 'promote.precondition-failed' -Ok $false -Detail @{ error = $Record.error }
        throw "promote: $($Record.error)"
    }

    # Durable recovery intent, written before the first rename.
    $Record.phase = 'promoting'
    Add-Step -Record $Record -Name 'intent'
    Save-Record -Record $Record
    Add-JournalEntry -Path $JournalPath -Phase 'promoting' -Target $Record.txnId -Op 'promote.intent' -Ok $true -Detail @{ live = $Record.livePath; candidate = $Record.candidatePath }

    $originalQuarantined = $false
    try {
        Move-Directory -From $Record.livePath -To $Record.quarantinePath
        $originalQuarantined = $true
        Add-Step -Record $Record -Name 'promote-quarantine'
        Add-JournalEntry -Path $JournalPath -Phase 'promoting' -Target $Record.txnId -Op 'promote.quarantine' -Ok $true

        Move-Directory -From $Record.candidatePath -To $Record.livePath
        $Record.phase = 'promoted'
        Add-Step -Record $Record -Name 'promote-activate'
        Save-Record -Record $Record
        Add-JournalEntry -Path $JournalPath -Phase 'promoted' -Target $Record.txnId -Op 'promote.activate' -Ok $true
    } catch {
        $promoteError = $_.Exception.Message
        $compensated = $false
        if ($originalQuarantined -and -not (Test-Path -LiteralPath $Record.livePath) -and (Test-Path -LiteralPath $Record.quarantinePath)) {
            try {
                Move-Directory -From $Record.quarantinePath -To $Record.livePath
                $compensated = $true
            } catch {
                $Record.phase = 'failed'
                $Record.error = "$promoteError / compensation failed: $($_.Exception.Message)"
                Save-Record -Record $Record
                Add-JournalEntry -Path $JournalPath -Phase 'failed' -Target $Record.txnId -Op 'promote.failed' -Ok $false -Detail @{ error = $Record.error }
                throw $Record.error
            }
        }
        $Record.phase = 'rolled-back'
        $Record.error = $promoteError
        Add-Step -Record $Record -Name 'promote-compensated' -Fields @{ compensated = $compensated }
        Save-Record -Record $Record
        Add-JournalEntry -Path $JournalPath -Phase 'rolled-back' -Target $Record.txnId -Op 'promote.failed' -Ok $false -Detail @{ error = $promoteError; compensated = $compensated }
        throw "promote failed: $promoteError"
    }
}

function Invoke-RollbackTransaction {
    <#
    .SYNOPSIS  Undo a promotion, or discard a candidate that never went live.
    #>
    param(
        [Parameter(Mandatory = $true)]$Record,
        [Parameter(Mandatory = $true)][string]$JournalPath
    )

    if ($Record.phase -in @('rolled-back', 'aborted')) { return }
    if ($Record.phase -eq 'committed') { throw 'rollback: transaction is committed; restore from the snapshot instead' }

    if ($script:PrePromotePhases -contains $Record.phase) {
        $aside = Join-Path (Split-Path -Parent $Record.quarantinePath) 'aborted'
        if (Test-Path -LiteralPath $Record.candidatePath) {
            Move-Directory -From $Record.candidatePath -To $aside
        }
        $Record.phase = 'aborted'
        Add-Step -Record $Record -Name 'abort'
        Save-Record -Record $Record
        Add-JournalEntry -Path $JournalPath -Phase 'aborted' -Target $Record.txnId -Op 'abort.discard' -Ok $true
        return
    }

    if ($Record.phase -ne 'promoted') { throw "rollback: phase '$($Record.phase)' cannot be rolled back" }
    if (-not (Test-Path -LiteralPath $Record.quarantinePath)) {
        throw "rollback: quarantine missing at $($Record.quarantinePath); live profile left untouched"
    }

    $discarded = Join-Path (Split-Path -Parent $Record.quarantinePath) ('discarded-' + (Get-Date).ToString('yyyyMMddHHmmss'))
    Move-Directory -From $Record.livePath -To $discarded
    try {
        Move-Directory -From $Record.quarantinePath -To $Record.livePath
    } catch {
        # Put the promoted candidate back so the profile is never missing.
        try { Move-Directory -From $discarded -To $Record.livePath } catch { }
        $Record.phase = 'failed'
        $Record.error = "rollback failed: $($_.Exception.Message)"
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

function Complete-Transaction {
    param(
        [Parameter(Mandatory = $true)]$Record,
        [Parameter(Mandatory = $true)][string]$JournalPath
    )
    if ($Record.phase -ne 'promoted') { throw "commit: phase '$($Record.phase)' is not promotable" }
    $Record.phase = 'committed'
    Add-Step -Record $Record -Name 'commit'
    Save-Record -Record $Record
    Add-JournalEntry -Path $JournalPath -Phase 'committed' -Target $Record.txnId -Op 'commit' -Ok $true -Detail @{ quarantine = $Record.quarantinePath }
    return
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
    'Invoke-Promote'
    'Invoke-RollbackTransaction'
    'Complete-Transaction'
    'Read-TransactionRecord'
)
