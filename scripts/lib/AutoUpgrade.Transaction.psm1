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
Import-Module (Join-Path $PSScriptRoot 'AutoUpgrade.Evidence.psm1')

$script:PromotablePhases = @('verified')
$script:TerminalPhases = @('committed', 'rolled-back', 'aborted')
$script:RecoveryPhases = @(
    'created', 'staged', 'rehearsed', 'verified', 'promoting', 'promoted',
    'rolling-back', 'failed', 'committed', 'rolled-back', 'aborted'
)
$script:SupportedRecoverySchemas = @(4, 5)
$script:CurrentSchemaVersion = 5
$script:CurrentReportSchemaVersion = 3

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

function Get-RecordField {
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

function Test-AutoUpgradeClosedUnverified {
    <#
    .SYNOPSIS  Does this record carry a durable CloseFailed terminal decision?
    .DESCRIPTION  New records persist terminalOutcome atomically with phase=aborted. A record
                  written by the legacy CloseFailed path has only the close-failed step; that
                  step is a sufficient fallback because the only writer is the explicit close.
    #>
    param([Parameter(Mandatory = $true)]$Record)
    $outcome = [string](Get-RecordField -Record $Record -Name 'terminalOutcome')
    if ($outcome -ceq 'closed-unverified') { return $true }
    foreach ($step in @(Get-RecordField -Record $Record -Name 'steps')) {
        if ($null -eq $step) { continue }
        if ([string](Get-RecordField -Record $step -Name 'step') -ceq 'close-failed') { return $true }
    }
    return $false
}

function Set-AutoUpgradeClosedUnverifiedOutcome {
    <#
    .SYNOPSIS  Persist the close outcome, terminal phase and step in one atomic record save.
    #>
    param([Parameter(Mandatory = $true)]$Record)
    $Record.phase = 'aborted'
    if ($Record -is [System.Collections.IDictionary]) {
        $Record['terminalOutcome'] = 'closed-unverified'
    } else {
        $Record | Add-Member -NotePropertyName terminalOutcome -NotePropertyValue 'closed-unverified' -Force
    }
    $hasStep = $false
    foreach ($step in @(Get-RecordField -Record $Record -Name 'steps')) {
        if ([string](Get-RecordField -Record $step -Name 'step') -ceq 'close-failed') { $hasStep = $true; break }
    }
    if (-not $hasStep) {
        Add-Step -Record $Record -Name 'close-failed' -Fields @{ live = [string]$Record.livePath }
    }
}

function Get-AutoUpgradeCloseFailedProblems {
    <#
    .SYNOPSIS  Shared domain preflight for explicit CloseFailed, including its retry form.
    #>
    param([Parameter(Mandatory = $true)]$Record)
    $problems = [System.Collections.Generic.List[string]]::new()
    foreach ($problem in @(Get-AutoUpgradeRecoverySchemaProblems -Record $Record)) { $problems.Add($problem) }
    if ($problems.Count -gt 0) { return $problems.ToArray() }
    if (Test-AutoUpgradeClosedUnverified -Record $Record) {
        if ([string]$Record.phase -cne 'aborted') {
            $problems.Add("close-failed retry: terminal outcome is closed-unverified but phase is '$($Record.phase)'")
        }
        return $problems.ToArray()
    }
    if ([string]$Record.phase -cne 'failed') {
        $problems.Add("close-failed: phase '$($Record.phase)' is not failed")
        return $problems.ToArray()
    }
    $plan = Get-AutoUpgradeRecoveryPlan -Record $Record
    if ($plan.action -ne 'manual') { $problems.Add("close-failed: recovery action '$($plan.action)' is not manual") }
    if (Test-Path -LiteralPath $Record.candidatePath -PathType Container) {
        $problems.Add('close-failed: a candidate directory still exists; use normal Restore')
    }
    if (-not (Test-Path -LiteralPath $Record.livePath -PathType Container)) {
        $problems.Add('close-failed: live is missing; manual recovery is required')
    }
    return $problems.ToArray()
}

function Get-AutoUpgradeRecoverySchemaProblems {
    <#
    .SYNOPSIS  Fail closed before recovery when the record schema is not explicitly supported.
    .DESCRIPTION  The versioned reader must remain permissive for inventory and human inspection,
                  but only v4/v5 have a defined recovery action table. Future or unparsable
                  schemas may still be shaped like a valid site and must never drive a rename.
    #>
    param([Parameter(Mandatory = $true)]$Record)
    $raw = Get-RecordField -Record $Record -Name 'schemaVersion'
    $schema = 0
    if (-not [int]::TryParse([string]$raw, [ref]$schema)) {
        return @("transaction schemaVersion '$raw' is missing or non-numeric")
    }
    if ($script:SupportedRecoverySchemas -notcontains $schema) {
        return @("transaction schemaVersion '$schema' is not supported for recovery (expected v4 or v5)")
    }
    try {
        $null = Get-AutoUpgradeTargetKind -TargetKind ([string](Get-RecordField -Record $Record -Name 'targetKind'))
    } catch {
        return @($_.Exception.Message)
    }
    return @()
}

function Get-AutoUpgradeVerificationEvidenceProblems {
    <#
    .SYNOPSIS  One validator shared by the finalizer and the promotion planner.
    .DESCRIPTION  A matching file hash proves integrity, not ownership. The report must also
                  name the same schema, transaction and profile before it can authorize this
                  promotion.
    #>
    param(
        [Parameter(Mandatory = $true)]$Record,
        [AllowNull()]$Report,
        [switch]$BindOnly,
        [switch]$AllowMissingToolMatrix
    )
    $problems = [System.Collections.Generic.List[string]]::new()
    if ($null -eq $Report) {
        $problems.Add('verification report is empty or unparsable')
        return $problems.ToArray()
    }
    $reportSchema = [string](Get-RecordField -Record $Report -Name 'schemaVersion')
    if ($reportSchema -cne [string]$script:CurrentReportSchemaVersion) {
        $problems.Add("verification report schema '$reportSchema' is not current")
    }
    foreach ($field in @('txnId', 'profile')) {
        $actual = [string](Get-RecordField -Record $Report -Name $field)
        $expected = [string](Get-RecordField -Record $Record -Name $field)
        if ($actual -cne $expected) {
            $problems.Add("verification report $field '$actual' does not match transaction '$expected'")
        }
    }
    try {
        $recordTargetKind = Get-AutoUpgradeRecordTargetKind -Record $Record
        $reportTargetKind = Get-AutoUpgradeTargetKind -TargetKind ([string](Get-RecordField -Record $Report -Name 'targetKind'))
        if ($reportTargetKind -cne $recordTargetKind) {
            $problems.Add("verification report targetKind '$reportTargetKind' does not match transaction '$recordTargetKind'")
        }
        if ($recordTargetKind -eq 'core') {
            $reportRoot = [string](Get-RecordField -Record $Report -Name 'targetPackageRoot')
            $recordRoot = [string](Get-RecordField -Record $Record -Name 'targetPackageRoot')
            $recordDataRoot = Get-AutoUpgradeRecordDataRoot -Record $Record
            $recordHome = Split-Path -Parent $recordDataRoot
            $safeRecordRoot = [string](ConvertTo-AutoUpgradeSafeValue -Value $recordRoot -DshHome $recordHome)
            if ([string]::IsNullOrWhiteSpace($reportRoot) -or
                ($reportRoot -ne $recordRoot -and $reportRoot -ne $safeRecordRoot)) {
                $problems.Add('verification report targetPackageRoot does not match the core transaction')
            }
        }
    } catch {
        $problems.Add($_.Exception.Message)
    }
    $gatePassed = Get-RecordField -Record $Report -Name 'gatePassed'
    if (-not (Test-AutoUpgradeJsonBoolean -Value $gatePassed)) {
        $problems.Add('verification report gatePassed is not a JSON boolean')
    } elseif (-not [bool]$gatePassed) {
        $problems.Add('verification report gatePassed is not true')
    }
    $recordHostIdentity = Get-RecordField -Record $Record -Name 'verificationHostIdentity'
    $recordHostDigest = [string](Get-RecordField -Record $Record -Name 'verificationHostIdentityDigest')
    $reportHostIdentity = Get-RecordField -Record $Report -Name 'hostIdentity'
    $reportHostDigest = [string](Get-RecordField -Record $Report -Name 'hostIdentityDigest')
    $recordHostBinding = $null -ne $recordHostIdentity -or -not [string]::IsNullOrWhiteSpace($recordHostDigest)
    $reportHostBinding = $null -ne $reportHostIdentity -or -not [string]::IsNullOrWhiteSpace($reportHostDigest)
    if ($reportHostBinding) {
        if ($null -eq $reportHostIdentity -or $reportHostDigest -notmatch '^[0-9a-f]{64}$') {
            $problems.Add('verification report host identity is missing or malformed')
        } elseif ((Get-AutoUpgradeHostIdentityDigest -HostDescriptor $reportHostIdentity) -cne $reportHostDigest) {
            $problems.Add('verification report host identity does not match its digest')
        }
    }
    if (-not $BindOnly) {
        if ($recordHostBinding -ne $reportHostBinding) {
            $problems.Add('verification host identity is present on only one of report/transaction')
        } elseif ($recordHostBinding) {
            if ($null -eq $recordHostIdentity -or $recordHostDigest -notmatch '^[0-9a-f]{64}$') {
                $problems.Add('transaction host identity is missing or malformed')
            } elseif ((Get-AutoUpgradeHostIdentityDigest -HostDescriptor $recordHostIdentity) -cne $recordHostDigest) {
                $problems.Add('transaction host identity does not match its digest')
            } elseif ($recordHostDigest -cne $reportHostDigest) {
                $problems.Add('verification report host identity does not match the transaction')
            }
        }
    }
    $promotionIdentity = Get-RecordField -Record $Record -Name 'promotionHostIdentity'
    $promotionDigest = [string](Get-RecordField -Record $Record -Name 'promotionHostIdentityDigest')
    if ($null -ne $promotionIdentity -or -not [string]::IsNullOrWhiteSpace($promotionDigest)) {
        if ($null -eq $promotionIdentity -or $promotionDigest -notmatch '^[0-9a-f]{64}$') {
            $problems.Add('transaction promotion host identity is missing or malformed')
        } elseif ((Get-AutoUpgradeHostIdentityDigest -HostDescriptor $promotionIdentity) -cne $promotionDigest) {
            $problems.Add('transaction promotion host identity does not match its digest')
        }
    }
    if ($BindOnly) {
        # The initial finalizer binds identity and integrity; Update-... verifies the final
        # readiness against the now-current transaction phase before promotion can proceed.
        return $problems.ToArray()
    }
    foreach ($field in @('finalized', 'evidenceComplete')) {
        $value = Get-RecordField -Record $Report -Name $field
        if (-not (Test-AutoUpgradeJsonBoolean -Value $value)) {
            $problems.Add("verification report $field is not a JSON boolean")
        } elseif (-not [bool]$value) {
            $problems.Add("verification report $field is not true")
        }
    }
    $reportReady = Get-RecordField -Record $Report -Name 'readyToPromote'
    $recordReady = Get-RecordField -Record $Record -Name 'readyToPromote'
    if (-not (Test-AutoUpgradeJsonBoolean -Value $reportReady)) {
        $problems.Add('verification report readyToPromote is not a JSON boolean')
    }
    if (-not (Test-AutoUpgradeJsonBoolean -Value $recordReady)) {
        $problems.Add('transaction readyToPromote is not a JSON boolean')
    }
    if ((Test-AutoUpgradeJsonBoolean -Value $reportReady) -and (Test-AutoUpgradeJsonBoolean -Value $recordReady) -and
        [bool]$reportReady -ne [bool]$recordReady) {
        $problems.Add('verification report readyToPromote disagrees with the transaction')
    }
    $reportLevel = [string](Get-RecordField -Record $Report -Name 'verificationLevel')
    $recordLevel = [string](Get-RecordField -Record $Record -Name 'verificationLevel')
    if ([string]::IsNullOrWhiteSpace($recordLevel)) { $recordLevel = [string]$Record.phase }
    if ($reportLevel -cne $recordLevel) {
        $problems.Add("verification report level '$reportLevel' does not match '$recordLevel'")
    }
    # A *verified* report is promotable only when it carries the pre-change tool A/B matrix
    # that was frozen before the switch and that names this transaction's candidate. A
    # rehearsal (fresh-install path, whose candidate bytes did not exist when the matrix was
    # produced) is explicitly not promotable, so it is not failed for lacking the matrix.
    if ($reportLevel -eq 'verified' -and -not $AllowMissingToolMatrix) {
        foreach ($toolProblem in @(Get-AutoUpgradeToolAbCommitProblems -Record $Record -Report $Report)) {
            $problems.Add([string]$toolProblem)
        }
    }

    $kind = [string](Get-RecordField -Record $Record -Name 'kind')
    if ([string]::IsNullOrWhiteSpace($kind)) { $kind = 'upgrade' }
    if ($kind -eq 'revert') {
        $revertOf = [string](Get-RecordField -Record $Record -Name 'revertOf')
        $revertSource = Get-RecordField -Record $Record -Name 'revertSource'
        $sourceTxnId = if ($null -ne $revertSource) { [string](Get-RecordField -Record $revertSource -Name 'sourceTxnId') } else { '' }
        if ([string]::IsNullOrWhiteSpace($revertOf)) {
            $problems.Add('revert transaction does not name revertOf')
        } elseif ([string]::IsNullOrWhiteSpace($sourceTxnId)) {
            $problems.Add('revert transaction has no revertSource.sourceTxnId')
        } elseif ($sourceTxnId -cne $revertOf) {
            $problems.Add("revert transaction revertSource.sourceTxnId '$sourceTxnId' does not match revertOf '$revertOf'")
        }
        $reportMode = [string](Get-RecordField -Record $Report -Name 'mode')
        if ($reportMode -cne 'revert') {
            $problems.Add("verification report mode '$reportMode' is not 'revert' for a revert transaction")
        }
        foreach ($field in @('sourceTxnId', 'revertOf')) {
            $value = [string](Get-RecordField -Record $Report -Name $field)
            if ($value -cne $revertOf) {
                $problems.Add("verification report $field '$value' does not match revertOf '$revertOf'")
            }
        }
    }
    return $problems.ToArray()
}

function Get-AutoUpgradeTransactionContextProblems {
    <#
    .SYNOPSIS  Reject a record whose absolute paths belong to another DSH home or data dir.
    .DESCRIPTION  Copying or restoring a home keeps old absolute paths inside transaction JSON.
                  Renaming those paths could roll back the wrong installation. All checks are
                  lexical and make no filesystem change.
    #>
    param(
        [Parameter(Mandatory = $true)]$Record,
        [Parameter(Mandatory = $true)][string]$DshHome,
        [Parameter(Mandatory = $true)][string]$DataDir
    )
    $problems = [System.Collections.Generic.List[string]]::new()
    $profile = [string](Get-RecordField -Record $Record -Name 'profile')
    $txnId = [string](Get-RecordField -Record $Record -Name 'txnId')
    try { $null = Assert-AutoUpgradeProfileName -Profile $profile } catch { return @($_.Exception.Message) }
    try { $null = Assert-AutoUpgradeTransactionId -Value $txnId } catch { return @($_.Exception.Message) }
    $kind = [string](Get-RecordField -Record $Record -Name 'kind')
    if ([string]::IsNullOrWhiteSpace($kind)) { $kind = 'upgrade' }
    if ($kind -notin @('upgrade', 'revert')) {
        return @("invalid transaction kind '$kind'")
    }
    $targetKind = $null
    try { $targetKind = Get-AutoUpgradeRecordTargetKind -Record $Record } catch { return @($_.Exception.Message) }
    if ($targetKind -eq 'core') {
        $targetRoot = [string](Get-RecordField -Record $Record -Name 'targetPackageRoot')
        if ([string]::IsNullOrWhiteSpace($targetRoot)) { return @('core transaction targetPackageRoot is missing') }
    }
    if ($kind -eq 'revert') {
        $revertOf = [string](Get-RecordField -Record $Record -Name 'revertOf')
        try { $null = Assert-AutoUpgradeTransactionId -Value $revertOf } catch { return @("revert transaction source id: $($_.Exception.Message)") }
    }
    $expected = Get-AutoUpgradeExpectedArtifactPaths -Record $Record -DshHome $DshHome -DataDir $DataDir
    $comparison = if ($IsWindows) { [System.StringComparison]::OrdinalIgnoreCase } else { [System.StringComparison]::Ordinal }
    foreach ($key in @('livePath', 'candidatePath', 'quarantinePath', 'discardedPath', 'recordPath')) {
        $actual = [string](Get-RecordField -Record $Record -Name $key)
        if ([string]::IsNullOrWhiteSpace($actual)) {
            $problems.Add("transaction $key is missing")
            continue
        }
        $actualFull = [System.IO.Path]::GetFullPath($actual).TrimEnd('\', '/')
        $expectedFull = [System.IO.Path]::GetFullPath([string]$expected.$key).TrimEnd('\', '/')
        if (-not [string]::Equals($actualFull, $expectedFull, $comparison)) {
            $problems.Add("transaction $key belongs to another home: $actualFull")
        }
    }
    return $problems.ToArray()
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

function Get-AutoUpgradeRecordTargetKind {
    <# .SYNOPSIS Read and validate the target kind; legacy records are profiles. #>
    param([Parameter(Mandatory = $true)]$Record)
    return Get-AutoUpgradeTargetKind -TargetKind ([string](Get-RecordField -Record $Record -Name 'targetKind'))
}

function Get-AutoUpgradeExpectedArtifactPaths {
    <#
    .SYNOPSIS  Lexical path policy shared by context validation and new records.
    .DESCRIPTION  Profile transactions keep their historical profile-root layout. Core
                  transactions move the DSH packageRoot itself into a fixed shadow slot, so
                  the surviving global shim and the npm prefix are never renamed.
    #>
    param(
        [Parameter(Mandatory = $true)]$Record,
        [Parameter(Mandatory = $true)][string]$DshHome,
        [Parameter(Mandatory = $true)][string]$DataDir
    )
    $profile = [string](Get-RecordField -Record $Record -Name 'profile')
    $txnId = [string](Get-RecordField -Record $Record -Name 'txnId')
    $targetKind = Get-AutoUpgradeRecordTargetKind -Record $Record
    $kind = [string](Get-RecordField -Record $Record -Name 'kind')
    if ([string]::IsNullOrWhiteSpace($kind)) { $kind = 'upgrade' }
    $homeFull = [System.IO.Path]::GetFullPath($DshHome).TrimEnd('\', '/')
    $dataFull = [System.IO.Path]::GetFullPath($DataDir).TrimEnd('\', '/')
    $live = if ($targetKind -eq 'core') {
        [string](Get-RecordField -Record $Record -Name 'targetPackageRoot')
    } else {
        Join-Path $homeFull (Join-Path 'profiles' $profile)
    }
    $candidate = if ($kind -eq 'revert') {
        $revertOf = [string](Get-RecordField -Record $Record -Name 'revertOf')
        Join-Path $dataFull "quarantine\$revertOf\original"
    } elseif ($targetKind -eq 'core') {
        Join-Path $dataFull "shadow\$txnId\core\packageRoot"
    } else {
        Join-Path $dataFull "shadow\$txnId\home\profiles\$profile"
    }
    return [pscustomobject][ordered]@{
        targetKind     = $targetKind
        livePath       = $live
        candidatePath  = $candidate
        quarantinePath = Join-Path $dataFull "quarantine\$txnId\original"
        discardedPath  = Join-Path $dataFull "quarantine\$txnId\discarded"
        recordPath     = Join-Path $dataFull "tx\$txnId.json"
    }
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

function Get-AutoUpgradeFingerprintOwnership {
    <#
    .SYNOPSIS  Compare the live/candidate/quarantine manifests with this transaction's proof.
    .DESCRIPTION  A state pointer is never sufficient: only these raw-byte fingerprints can
                  prove that a directory still belongs to the transaction about to touch it.
    #>
    param(
        [Parameter(Mandatory = $true)]$Record,
        [switch]$IncludeCandidateContent
    )

    $base = [string](Get-RecordField -Record $Record -Name 'baseManifestFingerprint')
    $candidate = [string](Get-RecordField -Record $Record -Name 'candidateManifestFingerprint')
    $baseOwnership = [string](Get-RecordField -Record $Record -Name 'baseOwnershipFingerprint')
    $candidateOwnership = [string](Get-RecordField -Record $Record -Name 'candidateOwnershipFingerprint')
    $candidateContent = [string](Get-RecordField -Record $Record -Name 'candidateContentFingerprint')
    $fullPresent = -not [string]::IsNullOrWhiteSpace($base) -and -not [string]::IsNullOrWhiteSpace($candidate)
    $ownershipPresent = -not [string]::IsNullOrWhiteSpace($baseOwnership) -and -not [string]::IsNullOrWhiteSpace($candidateOwnership)
    $contentPresent = -not [string]::IsNullOrWhiteSpace($candidateContent)
    $present = $fullPresent -and $ownershipPresent
    $liveFp = $null
    $candidateFp = $null
    $quarantineFp = $null
    $liveOwnership = $null
    $candidateOwnershipFp = $null
    $quarantineOwnership = $null
    $candidateContentFp = $null
    $candidateContentFileCount = $null
    $candidateContentBytes = $null
    $targetKind = Get-AutoUpgradeRecordTargetKind -Record $Record
    if (Test-Path -LiteralPath $Record.livePath -PathType Container) {
        $liveIdentity = Get-AutoUpgradeArtifactIdentitySnapshot -Path $Record.livePath -TargetKind $targetKind
        $liveFp = $liveIdentity.manifest
        $liveOwnership = $liveIdentity.ownership
    }
    if (Test-Path -LiteralPath $Record.candidatePath -PathType Container) {
        $candidateIdentity = Get-AutoUpgradeArtifactIdentitySnapshot -Path $Record.candidatePath -TargetKind $targetKind
        $candidateFp = $candidateIdentity.manifest
        $candidateOwnershipFp = $candidateIdentity.ownership
        if ($IncludeCandidateContent) {
            $content = Get-ProfileContentFingerprint -ProfilePath $Record.candidatePath
            $candidateContentFp = [string]$content.hash
            $candidateContentFileCount = [int]$content.fileCount
            $candidateContentBytes = [long]$content.totalBytes
        }
    }
    if (Test-Path -LiteralPath $Record.quarantinePath -PathType Container) {
        $quarantineIdentity = Get-AutoUpgradeArtifactIdentitySnapshot -Path $Record.quarantinePath -TargetKind $targetKind
        $quarantineFp = $quarantineIdentity.manifest
        $quarantineOwnership = $quarantineIdentity.ownership
    }
    return [pscustomobject]@{
        fingerprintsPresent          = $present
        fullFingerprintsPresent      = $fullPresent
        ownershipFingerprintsPresent = $ownershipPresent
        contentFingerprintPresent    = $contentPresent
        base                         = $base
        candidate                    = $candidate
        baseOwnership                = $baseOwnership
        candidateOwnership           = $candidateOwnership
        candidateContent             = $candidateContent
        candidateContentFileCount    = $candidateContentFileCount
        candidateContentBytes        = $candidateContentBytes
        live                         = $liveFp
        liveOwnership                = $liveOwnership
        quarantine                   = $quarantineFp
        quarantineOwnership          = $quarantineOwnership
        liveMatchesBase              = ($fullPresent -and $null -ne $liveFp -and $liveFp -eq $base)
        liveMatchesCandidate         = ($fullPresent -and $null -ne $liveFp -and $liveFp -eq $candidate)
        candidateMatchesVerified     = ($fullPresent -and $null -ne $candidateFp -and $candidateFp -eq $candidate)
        quarantineMatchesBase        = ($fullPresent -and $null -ne $quarantineFp -and $quarantineFp -eq $base)
        liveMatchesBaseOwnership     = ($ownershipPresent -and $null -ne $liveOwnership -and $liveOwnership -eq $baseOwnership)
        liveMatchesCandidateOwnership = ($ownershipPresent -and $null -ne $liveOwnership -and $liveOwnership -eq $candidateOwnership)
        candidateMatchesOwnership    = ($ownershipPresent -and $null -ne $candidateOwnershipFp -and $candidateOwnershipFp -eq $candidateOwnership)
        candidateContentMatchesVerified = ($contentPresent -and $null -ne $candidateContentFp -and $candidateContentFp -eq $candidateContent)
        quarantineMatchesBaseOwnership = ($ownershipPresent -and $null -ne $quarantineOwnership -and $quarantineOwnership -eq $baseOwnership)
        distinctFingerprints         = ($fullPresent -and $base -ne $candidate)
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
        [string]$TxnId,
        [ValidateSet('upgrade', 'revert')][string]$Kind = 'upgrade',
        [string]$RevertOf,
        [ValidateSet('profile', 'core')][string]$TargetKind = 'profile',
        [AllowNull()][string]$TargetPackageRoot
    )

    $null = Assert-AutoUpgradeProfileName -Profile $Profile
    $targetKind = Get-AutoUpgradeTargetKind -TargetKind $TargetKind
    if ([string]::IsNullOrWhiteSpace($TxnId)) {
        $TxnId = New-AutoUpgradeTransactionId -Profile $Profile -LivePath $LivePath -Now $Now
    }
    $null = Assert-AutoUpgradeTransactionId -Value $TxnId
    if ($Kind -eq 'revert' -and [string]::IsNullOrWhiteSpace($RevertOf)) {
        throw 'revert transaction requires RevertOf'
    }
    if (-not [string]::IsNullOrWhiteSpace($RevertOf)) {
        $null = Assert-AutoUpgradeTransactionId -Value $RevertOf
    }
    if ($targetKind -eq 'core') {
        if ([string]::IsNullOrWhiteSpace($TargetPackageRoot)) { throw 'core transaction requires TargetPackageRoot' }
        if ([System.IO.Path]::GetFullPath($LivePath) -ne [System.IO.Path]::GetFullPath($TargetPackageRoot)) {
            throw 'core transaction LivePath must equal TargetPackageRoot'
        }
    } elseif (-not [string]::IsNullOrWhiteSpace($TargetPackageRoot)) {
        throw 'profile transaction cannot declare TargetPackageRoot'
    }

    $txDir = [System.IO.Path]::GetFullPath((Join-Path $DataDir 'tx'))
    $recordPath = Assert-AutoUpgradePathWithin -Path (Join-Path $txDir "$TxnId.json") -Root $txDir
    New-Item -ItemType Directory -Force -Path $txDir | Out-Null
    $baseIdentity = Get-AutoUpgradeArtifactIdentitySnapshot -Path $LivePath -TargetKind $targetKind

    $record = [ordered]@{
        schemaVersion              = $script:CurrentSchemaVersion
        fingerprintVersion         = if ($targetKind -eq 'core') { 'core-package-v1+core-ownership-v1+candidate-content-v2' } else { 'manifest-v1+ownership-v1+candidate-content-v2' }
        targetKind                 = $targetKind
        targetPackageRoot          = if ($targetKind -eq 'core') { [System.IO.Path]::GetFullPath($TargetPackageRoot) } else { $null }
        txnId                      = $TxnId
        kind                       = $Kind
        revertOf                   = if ([string]::IsNullOrWhiteSpace($RevertOf)) { $null } else { $RevertOf }
        profile                    = $Profile
        phase                      = 'created'
        terminalOutcome            = $null
        createdAt                  = $Now
        livePath                   = ([System.IO.Path]::GetFullPath($LivePath))
        candidatePath              = ([System.IO.Path]::GetFullPath($CandidatePath))
        quarantinePath             = ([System.IO.Path]::GetFullPath((Join-Path $DataDir "quarantine\$TxnId\original")))
        discardedPath              = ([System.IO.Path]::GetFullPath((Join-Path $DataDir "quarantine\$TxnId\discarded")))
        recordPath                 = $recordPath
        baseManifestFingerprint    = $baseIdentity.manifest
        baseOwnershipFingerprint   = $baseIdentity.ownership
        candidateManifestFingerprint = $null
        candidateOwnershipFingerprint = $null
        candidateContentFingerprint = $null
        candidateContentFileCount  = 0
        candidateContentBytes      = [long]0
        evidenceComplete           = $false
        readyToPromote             = $false
        verificationLevel          = 'pending'
        reportPath                 = $null
        reportHash                 = $null
        target                     = $null
        attestations               = @()
        revertSource               = $null
        steps                      = @()
    }
    Add-Step -Record $record -Name 'create'
    Save-Record -Record $record
    return $record
}

function Get-AutoUpgradeRevertSourceProblems {
    <#
    .SYNOPSIS  Prove that a committed source still owns current live and its quarantine holds the old version.
    #>
    param(
        [Parameter(Mandatory = $true)]$SourceRecord,
        [Parameter(Mandatory = $true)][string]$DshHome,
        [Parameter(Mandatory = $true)][string]$DataDir,
        [AllowNull()][string]$StateOwner
    )
    $problems = [System.Collections.Generic.List[string]]::new()
    foreach ($problem in @(Get-AutoUpgradeRecoverySchemaProblems -Record $SourceRecord)) {
        $problems.Add("source schema: $problem")
    }
    if ([string]$SourceRecord.phase -cne 'committed') {
        $problems.Add("source transaction '$($SourceRecord.txnId)' is not committed")
    }
    foreach ($problem in @(Get-AutoUpgradeTransactionContextProblems -Record $SourceRecord -DshHome $DshHome -DataDir $DataDir)) {
        $problems.Add("source context: $problem")
    }
    $lifecycle = Get-AutoUpgradeLifecycleProblems -DataDir $DataDir -StateOwner $StateOwner
    if (@($lifecycle.problems).Count -gt 0) {
        foreach ($problem in @($lifecycle.problems)) { $problems.Add("source lifecycle: $problem") }
    }
    if (-not (Test-Path -LiteralPath ([string]$SourceRecord.livePath) -PathType Container)) {
        $problems.Add('source live profile is missing')
    }
    if (-not (Test-Path -LiteralPath ([string]$SourceRecord.quarantinePath) -PathType Container)) {
        $problems.Add('source original quarantine is missing or already consumed')
    }
    if ($problems.Count -eq 0) {
        $ownership = Get-AutoUpgradeFingerprintOwnership -Record $SourceRecord
        if (-not $ownership.ownershipFingerprintsPresent) {
            $problems.Add('source transaction has no complete ownership fingerprints')
        } else {
            if (-not $ownership.liveMatchesCandidateOwnership) {
                $problems.Add('current live no longer matches the source candidate ownership')
            }
            if (-not $ownership.quarantineMatchesBaseOwnership) {
                $problems.Add('source quarantine no longer matches the source base ownership')
            }
        }
    }
    return $problems.ToArray()
}

function New-AutoUpgradeRevertTransaction {
    <#
    .SYNOPSIS  Create T2 from a committed source without mutating the source record.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$DataDir,
        [Parameter(Mandatory = $true)][string]$DshHome,
        [Parameter(Mandatory = $true)]$SourceRecord,
        [Parameter(Mandatory = $true)][string]$Now,
        [AllowNull()][string]$StateOwner,
        [string]$TxnId
    )
    $problems = @(Get-AutoUpgradeRevertSourceProblems -SourceRecord $SourceRecord -DshHome $DshHome -DataDir $DataDir -StateOwner $StateOwner)
    if ($problems.Count -gt 0) {
        throw "revert source is not valid: $($problems -join '; ')"
    }
    $targetKind = Get-AutoUpgradeRecordTargetKind -Record $SourceRecord
    $record = New-AutoUpgradeTransaction -DataDir $DataDir -Profile ([string]$SourceRecord.profile) `
        -LivePath ([string]$SourceRecord.livePath) -CandidatePath ([string]$SourceRecord.quarantinePath) `
        -Now $Now -Kind 'revert' -RevertOf ([string]$SourceRecord.txnId) -TxnId $TxnId `
        -TargetKind $targetKind -TargetPackageRoot ([string](Get-RecordField -Record $SourceRecord -Name 'targetPackageRoot'))
    try {
        $sourceCandidateOwnership = [string](Get-RecordField -Record $SourceRecord -Name 'candidateOwnershipFingerprint')
        $sourceBaseOwnership = [string](Get-RecordField -Record $SourceRecord -Name 'baseOwnershipFingerprint')
        if ([string]::IsNullOrWhiteSpace($sourceCandidateOwnership) -or [string]::IsNullOrWhiteSpace($sourceBaseOwnership)) {
            throw 'revert source continuity is missing ownership fingerprints'
        }
        if ([string](Get-RecordField -Record $record -Name 'baseOwnershipFingerprint') -cne $sourceCandidateOwnership) {
            throw 'revert source continuity changed: live base ownership no longer matches the proven source candidate'
        }
        $record = Set-AutoUpgradeCandidateFingerprint -Record $record
        if ([string](Get-RecordField -Record $record -Name 'candidateOwnershipFingerprint') -cne $sourceBaseOwnership) {
            throw 'revert source continuity changed: quarantine candidate ownership no longer matches the proven source base'
        }
        $record.revertSource = [ordered]@{
            sourceTxnId                       = [string]$SourceRecord.txnId
            sourceRecordPath                  = [string]$SourceRecord.recordPath
            sourceBaseManifestFingerprint     = [string]$SourceRecord.baseManifestFingerprint
            sourceBaseOwnershipFingerprint    = [string]$SourceRecord.baseOwnershipFingerprint
            sourceCandidateManifestFingerprint = [string]$SourceRecord.candidateManifestFingerprint
            sourceCandidateOwnershipFingerprint = [string]$SourceRecord.candidateOwnershipFingerprint
            sourceContentFingerprint          = [string]$record.candidateContentFingerprint
            sourceFileCount                   = [int]$record.candidateContentFileCount
            sourceBytes                       = [long]$record.candidateContentBytes
            sourceQuarantinePath              = [string]$SourceRecord.quarantinePath
            sourceLivePath                     = [string]$SourceRecord.livePath
            validatedAt                        = $Now
        }
        $record.target = $SourceRecord.target
        if ($targetKind -eq 'core') {
            # A revert's post-switch host is the base core the source verified, not the
            # candidate that source promoted. Bind that identity so the revert Postcheck
            # and Commit compare against the artifact actually restored.
            $baseIdentity = Get-RecordField -Record $SourceRecord -Name 'verificationHostIdentity'
            $baseDigest = [string](Get-RecordField -Record $SourceRecord -Name 'verificationHostIdentityDigest')
            if ($null -eq $baseIdentity -or [string]::IsNullOrWhiteSpace($baseDigest)) {
                throw 'revert source has no verified base host identity; re-run Verify on the source transaction'
            }
            $record.promotionHostIdentity = $baseIdentity
            $record.promotionHostIdentityDigest = $baseDigest
        }
        Add-Step -Record $record -Name 'revert-source'
        Save-Record -Record $record
        return $record
    } catch {
        # The record was already persisted by New-AutoUpgradeTransaction. Never leave a
        # half-built revert record active: close it as aborted before surfacing the error.
        try {
            $record.phase = 'aborted'
            $record.error = "revert transaction construction failed: $($_.Exception.Message)"
            Add-Step -Record $record -Name 'revert-construction-failed'
            Save-Record -Record $record
        } catch { }
        throw "revert transaction '$($record.txnId)' construction failed and was aborted: $($_.Exception.Message)"
    }
}

function Set-AutoUpgradePhase {
    param(
        [Parameter(Mandatory = $true)]$Record,
        [Parameter(Mandatory = $true)][ValidateSet('created', 'staged', 'rehearsed', 'aborted')][string]$Phase,
        [Parameter(Mandatory = $true)][string]$JournalPath
    )
    $Record.phase = $Phase
    Add-Step -Record $Record -Name "phase:$Phase"
    Save-Record -Record $Record
    Add-JournalEntry -Path $JournalPath -Phase $Phase -Target $Record.txnId -Op "phase.$Phase" -Ok $true
    return $Record
}

function Set-AutoUpgradeCandidateFingerprint {
    <# .SYNOPSIS Freeze the staged candidate identity after installation finishes. #>
    param([Parameter(Mandatory = $true)]$Record)
    $targetKind = Get-AutoUpgradeRecordTargetKind -Record $Record
    $candidateIdentity = Get-AutoUpgradeArtifactIdentitySnapshot -Path $Record.candidatePath -TargetKind $targetKind
    $Record.candidateManifestFingerprint = $candidateIdentity.manifest
    $Record.candidateOwnershipFingerprint = $candidateIdentity.ownership
    $content = Get-ProfileContentFingerprint -ProfilePath $Record.candidatePath
    $Record.candidateContentFingerprint = [string]$content.hash
    $Record.candidateContentFileCount = [int]$content.fileCount
    $Record.candidateContentBytes = [long]$content.totalBytes
    Add-Step -Record $Record -Name 'candidate-fingerprint'
    Save-Record -Record $Record
    return $Record
}

function Complete-AutoUpgradeVerification {
    <#
    .SYNOPSIS  The only transition into verified/rehearsed, after report and entry exist.
    #>
    param(
        [Parameter(Mandatory = $true)]$Record,
        [Parameter(Mandatory = $true)][string]$JournalPath,
        [Parameter(Mandatory = $true)][bool]$ReadyToPromote,
        [Parameter(Mandatory = $true)][string]$ReportPath,
        [Parameter(Mandatory = $true)][ValidatePattern('^[0-9a-f]{64}$')][string]$ReportHash,
        [ValidateSet('verified', 'rehearsed', 'degraded')][string]$VerificationLevel = 'verified',
        [AllowNull()]$HostDescriptor,
        [AllowNull()]$PromotionHostDescriptor
    )
    if ([int](Get-RecordField -Record $Record -Name 'schemaVersion') -ne $script:CurrentSchemaVersion) {
        throw 'verification: transaction schema is not current'
    }
    if ($Record.phase -notin @('staged', 'rehearsed')) {
        throw "verification: phase '$($Record.phase)' cannot be finalised"
    }
    foreach ($field in @('baseManifestFingerprint', 'baseOwnershipFingerprint', 'candidateManifestFingerprint', 'candidateOwnershipFingerprint', 'candidateContentFingerprint')) {
        if ([string]::IsNullOrWhiteSpace([string](Get-RecordField -Record $Record -Name $field))) {
            throw "verification: transaction fingerprint '$field' is incomplete"
        }
    }
    $fingerprintVersion = [string](Get-RecordField -Record $Record -Name 'fingerprintVersion')
    if ($fingerprintVersion -notmatch '(^|\+)candidate-content-v2($|\+)') {
        throw 'verification: legacy candidate-content-v1 fingerprint cannot be finalized; re-run Verify to create a v2 candidate'
    }
    $targetKind = Get-AutoUpgradeRecordTargetKind -Record $Record
    $currentIdentity = Get-AutoUpgradeArtifactIdentitySnapshot -Path $Record.candidatePath -TargetKind $targetKind
    if ($currentIdentity.manifest -cne [string](Get-RecordField -Record $Record -Name 'candidateManifestFingerprint')) {
        throw 'verification: candidate manifest changed after its fingerprint was frozen'
    }
    if ($currentIdentity.ownership -cne [string](Get-RecordField -Record $Record -Name 'candidateOwnershipFingerprint')) {
        throw 'verification: candidate ownership changed after its fingerprint was frozen'
    }
    $currentContent = Get-ProfileContentFingerprint -ProfilePath $Record.candidatePath
    if ([string]$currentContent.hash -cne [string](Get-RecordField -Record $Record -Name 'candidateContentFingerprint')) {
        throw 'verification: candidate content changed after its fingerprint was frozen'
    }
    if ($ReadyToPromote -and $VerificationLevel -ne 'verified') {
        throw 'verification: only a verified transaction can be ready to promote'
    }
    if (-not (Test-Path -LiteralPath $ReportPath -PathType Leaf)) {
        throw 'verification: evidence report does not exist'
    }
    $actualReportHash = Get-FileHashHex -Path $ReportPath
    if ($actualReportHash -cne $ReportHash) {
        throw 'verification: evidence report hash does not match'
    }
    $report = Get-JsonFile -Path $ReportPath
    $reportProblems = @(Get-AutoUpgradeVerificationEvidenceProblems -Record $Record -Report $report -BindOnly)
    if ($reportProblems.Count -gt 0) {
        throw "verification: evidence report is not valid for this transaction: $($reportProblems -join '; ')"
    }
    $reportHostIdentity = Get-RecordField -Record $report -Name 'hostIdentity'
    $dataRoot = Get-AutoUpgradeRecordDataRoot -Record $Record
    $dshHome = Split-Path -Parent $dataRoot
    if ($null -ne $HostDescriptor) {
        if ($null -eq $reportHostIdentity) {
            throw 'verification: report does not bind the host that ran dump/boot'
        }
        $safeIdentity = ConvertTo-AutoUpgradeSafeValue -Value (Get-AutoUpgradeHostIdentity -HostDescriptor $HostDescriptor) -DshHome $dshHome
        $safeDigest = Get-AutoUpgradeHostIdentityDigest -HostDescriptor $safeIdentity
        $reportDigest = [string](Get-RecordField -Record $report -Name 'hostIdentityDigest')
        if ($safeDigest -cne $reportDigest) {
            throw 'verification: host identity changed between dump/boot and evidence finalization'
        }
        $Record.verificationHostIdentity = $safeIdentity
        $Record.verificationHostIdentityDigest = $safeDigest
    } elseif ($null -ne $reportHostIdentity) {
        throw 'verification: host descriptor is required to finalize a host-bound report'
    }
    if ($null -ne $PromotionHostDescriptor) {
        if ($targetKind -ne 'core') {
            throw 'verification: only core transactions bind a distinct promotion host identity'
        }
        $safePromotionIdentity = ConvertTo-AutoUpgradeSafeValue -Value (Get-AutoUpgradeHostIdentity -HostDescriptor $PromotionHostDescriptor) -DshHome $dshHome
        $Record.promotionHostIdentity = $safePromotionIdentity
        $Record.promotionHostIdentityDigest = Get-AutoUpgradeHostIdentityDigest -HostDescriptor $safePromotionIdentity
    }
    if ($ReadyToPromote -and [string](Get-RecordField -Record $Record -Name 'kind') -ne 'revert' -and
        [string](Get-RecordField -Record $Record -Name 'baseManifestFingerprint') -eq [string](Get-RecordField -Record $Record -Name 'candidateManifestFingerprint')) {
        throw 'verification: base and candidate manifest fingerprints are identical'
    }
    # `degraded` is a completed verification with a non-fatal host-skip observation. It
    # remains phase `verified` so ordinary recovery understands the transaction, while
    # readyToPromote stays false and the quality level remains explicit.
    $Record.phase = if ($VerificationLevel -eq 'degraded') { 'verified' } else { $VerificationLevel }
    $Record.verificationLevel = $VerificationLevel
    $Record.evidenceComplete = $true
    $Record.readyToPromote = [bool]$ReadyToPromote
    $Record.reportPath = $ReportPath
    $Record.reportHash = $ReportHash
    Add-Step -Record $Record -Name 'verify-finalize'
    Save-Record -Record $Record
    Add-JournalEntry -Path $JournalPath -Phase $VerificationLevel -Target $Record.txnId -Op 'verify.finalize' -Ok $true -Detail @{
        readyToPromote = [bool]$ReadyToPromote
        reportHash     = $ReportHash
    }
    return $Record
}

function Update-AutoUpgradeVerificationEvidence {
    <#
    .SYNOPSIS  Bind the final report hash after the finalizer has made the tx authoritative.
    .DESCRIPTION  The initial report is deliberately pending. Only this transition may
                  replace its hash, and it refuses a report that does not describe the same
                  finalized transaction. A crash therefore leaves pending/hash-mismatch
                  evidence rather than a report that says ready while the tx is not.
    #>
    param(
        [Parameter(Mandatory = $true)]$Record,
        [Parameter(Mandatory = $true)][string]$JournalPath,
        [Parameter(Mandatory = $true)][string]$ReportPath,
        [Parameter(Mandatory = $true)][ValidatePattern('^[0-9a-f]{64}$')][string]$ReportHash,
        [switch]$DeferToolMatrix
    )
    if ([int](Get-RecordField -Record $Record -Name 'schemaVersion') -ne $script:CurrentSchemaVersion) {
        throw 'verification: transaction schema is not current'
    }
    if ($Record.phase -notin @('verified', 'rehearsed') -or -not [bool]$Record.evidenceComplete) {
        throw "verification: phase '$($Record.phase)' is not prepared for final evidence"
    }
    if (-not (Test-Path -LiteralPath $ReportPath -PathType Leaf)) {
        throw 'verification: final evidence report does not exist'
    }
    if ((Get-FileHashHex -Path $ReportPath) -cne $ReportHash) {
        throw 'verification: final evidence report hash does not match'
    }
    $report = Get-JsonFile -Path $ReportPath
    $reportProblems = @(Get-AutoUpgradeVerificationEvidenceProblems -Record $Record -Report $report -AllowMissingToolMatrix:([bool]$DeferToolMatrix))
    if ($reportProblems.Count -gt 0) {
        throw "verification: final evidence report disagrees with the finalized transaction: $($reportProblems -join '; ')"
    }
    $Record.reportPath = $ReportPath
    $Record.reportHash = $ReportHash
    Add-Step -Record $Record -Name 'verify-evidence-final'
    Save-Record -Record $Record
    Add-JournalEntry -Path $JournalPath -Phase $Record.phase -Target $Record.txnId -Op 'verify.evidence-final' -Ok $true -Detail @{
        reportHash = $ReportHash
    }
    return $Record
}

function Set-AutoUpgradeStagedToolEvidence {
    <#
    .SYNOPSIS  Attach the pre-change tool A/B matrix to a rehearsed (fresh-install) verification.
    .DESCRIPTION  A fresh install cannot freeze a candidate matrix before the package exists.
                  The install path therefore ends `rehearsed`; the matrix is produced once the
                  staged candidate is on disk and attached here, immediately before the first
                  rename. Scene A must name the current live profile, scene B the staged
                  candidate, so the promotion still compares the same two artifacts.
    #>
    param(
        [Parameter(Mandatory = $true)]$Record,
        [Parameter(Mandatory = $true)][string]$JournalPath,
        [Parameter(Mandatory = $true)][string]$ToolProbePath
    )
    if ([string]$Record.phase -cne 'rehearsed') {
        throw "verification: phase '$($Record.phase)' cannot accept staged tool evidence"
    }
    if (-not (Test-Path -LiteralPath $ToolProbePath -PathType Leaf)) {
        throw "verification: tool A/B report '$ToolProbePath' is missing"
    }
    $reportPath = [string](Get-RecordField -Record $Record -Name 'reportPath')
    $reportHash = [string](Get-RecordField -Record $Record -Name 'reportHash')
    if ([string]::IsNullOrWhiteSpace($reportPath) -or -not (Test-Path -LiteralPath $reportPath -PathType Leaf)) {
        throw 'verification: rehearsed transaction has no verification report to extend'
    }
    if ([string]::IsNullOrWhiteSpace($reportHash) -or (Get-FileHashHex -Path $reportPath) -cne $reportHash) {
        throw 'verification: rehearsed verification report hash does not match the transaction'
    }
    $raw = Get-JsonFile -Path $ToolProbePath
    if ($null -eq $raw) { throw 'verification: tool A/B report is empty' }
    $evidence = ConvertTo-ToolProbeEvidence -Report $raw
    $liveHash = [string](Get-ProfileInstallGraphFingerprint -ProfilePath ([string]$Record.livePath)).hash
    if ([string]$evidence.sceneA.candidateHash -cne $liveHash) {
        throw 'verification: tool A/B scene A candidateHash does not match the live install graph'
    }
    if ([string]$evidence.sceneB.candidateHash -cne [string]$Record.candidateContentFingerprint) {
        throw 'verification: tool A/B scene B candidateHash does not match the staged candidate'
    }
    $report = Get-JsonFile -Path $reportPath
    $report['toolProbe'] = $evidence
    $report['toolProbeHash'] = Get-FileHashHex -Path $ToolProbePath
    $report['candidateSourceContentHash'] = [string]$Record.candidateContentFingerprint
    $report['verificationLevel'] = 'verified'
    $report['readyToPromote'] = $true
    $report['evidenceComplete'] = $true
    Write-TextAtomic -Path $reportPath -Text ((ConvertTo-CanonicalJson -Value $report) + "`n")
    $finalHash = Get-FileHashHex -Path $reportPath
    $Record.verificationLevel = 'verified'
    $Record.readyToPromote = $true
    $Record.evidenceComplete = $true
    $Record.phase = 'verified'
    $Record = Update-AutoUpgradeVerificationEvidence -Record $Record -JournalPath $JournalPath -ReportPath $reportPath -ReportHash $finalHash
    Add-JournalEntry -Path $JournalPath -Phase $Record.phase -Target $Record.txnId -Op 'verify.staged-tool-evidence' -Ok $true -Detail @{ toolProbeHash = [string]$report['toolProbeHash'] }
    return $Record
}
function Test-AutoUpgradeDurableFinalization {
    <#
    .SYNOPSIS  Decide finalization from the persisted record and report, not a caller-local flag.
    .DESCRIPTION  A journal append can fail after the authoritative record/report save. Catch
                  paths must preserve that verified evidence; the opposite (pending report or
                  a hash mismatch) must converge to failed rather than claim readiness.
    #>
    param([Parameter(Mandatory = $true)]$Record)

    try {
        if ([string]$Record.phase -notin @('verified', 'rehearsed')) { return $false }
        if (-not (Test-AutoUpgradeJsonBoolean -Value (Get-RecordField -Record $Record -Name 'evidenceComplete')) -or
            -not [bool](Get-RecordField -Record $Record -Name 'evidenceComplete')) {
            return $false
        }
        $reportPath = [string](Get-RecordField -Record $Record -Name 'reportPath')
        $reportHash = [string](Get-RecordField -Record $Record -Name 'reportHash')
        if ([string]::IsNullOrWhiteSpace($reportPath) -or [string]::IsNullOrWhiteSpace($reportHash)) { return $false }
        if (-not (Test-Path -LiteralPath $reportPath -PathType Leaf)) { return $false }
        if ((Get-FileHashHex -Path $reportPath) -cne $reportHash) { return $false }
        $report = Get-JsonFile -Path $reportPath
        # A revert is created with its tool matrix deferred until the operator attaches the
        # pre-change A/B run; that deferred state is still durable, trustworthy evidence.
        $defer = [string](Get-RecordField -Record $Record -Name 'kind') -eq 'revert'
        return (@(Get-AutoUpgradeVerificationEvidenceProblems -Record $Record -Report $report -AllowMissingToolMatrix:$defer).Count -eq 0)
    } catch {
        return $false
    }
}

function New-AutoUpgradeTransactionId {
    <# .SYNOPSIS Deterministic transaction id shared by CLI callers and the constructor. #>
    param(
        [Parameter(Mandatory = $true)][string]$Profile,
        [Parameter(Mandatory = $true)][string]$LivePath,
        [Parameter(Mandatory = $true)][string]$Now
    )
    $stamp = ([datetimeoffset]::Parse($Now)).ToString('yyyyMMddHHmmss')
    return "$Profile-$stamp-" + (Get-ShortHash -Text "$Profile|$LivePath|$Now" -Length 6)
}

function Add-AutoUpgradeAttestationReference {
    <#
    .SYNOPSIS  Append an immutable evidence reference to the transaction manifest.
    #>
    param(
        [Parameter(Mandatory = $true)]$Record,
        [Parameter(Mandatory = $true)]$Reference,
        [Parameter(Mandatory = $true)][string]$JournalPath
    )
    $Record.attestations = @(@($Record.attestations) + @($Reference))
    Add-Step -Record $Record -Name 'attestation' -Fields @{
        type = [string]$Reference.type; status = [string]$Reference.status; sha256 = [string]$Reference.sha256
        attemptId = [string](Get-RecordField -Record $Reference -Name 'attemptId')
    }
    Save-Record -Record $Record
    Add-JournalEntry -Path $JournalPath -Phase $Record.phase -Target $Record.txnId -Op 'evidence.attestation' -Ok $true -Detail @{
        type = [string]$Reference.type; status = [string]$Reference.status
        path = [string]$Reference.path; sha256 = [string]$Reference.sha256
    }
    return $Record
}

function Get-AutoUpgradeActiveTransactions {
    <# .SYNOPSIS Read non-terminal transaction records; state.json is only a cache. #>
    param([Parameter(Mandatory = $true)][string]$DataDir)
    $inventory = Get-AutoUpgradeTransactionInventory -DataDir $DataDir
    return @($inventory.records | Where-Object { [string]$_.phase -notin $script:TerminalPhases })
}

function Close-AutoUpgradeSupersededTransaction {
    <#
    .SYNOPSIS  Close a rehearsed transaction that a re-verification of the same frozen candidate replaces.
    .DESCRIPTION  The tool A/B chain rehearses a candidate, then re-verifies the *same bytes* with the
                  matrix to reach verified. Without this, the rehearsed record stays non-terminal and
                  the lifecycle guard rejects the second Verify, forcing operators to copy the candidate
                  and run Restore by hand. Aborting is safe because a rehearsed transaction never
                  touched live; the terminal outcome records why, so the history stays honest.
    #>
    param(
        [Parameter(Mandatory = $true)]$Record,
        [Parameter(Mandatory = $true)][string]$Reason
    )
    $Record.phase = 'aborted'
    if ($Record -is [System.Collections.IDictionary]) {
        $Record['terminalOutcome'] = 'superseded'
    } else {
        $Record | Add-Member -NotePropertyName terminalOutcome -NotePropertyValue 'superseded' -Force
    }
    $Record.error = $Reason
    Add-Step -Record $Record -Name 'superseded' -Fields @{ live = [string]$Record.livePath }
    Save-Record -Record $Record
    return $Record
}
function Resolve-AutoUpgradeSupersededRehearsal {
    <#
    .SYNOPSIS  Close the rehearsed transaction a matrix re-verification of the same bytes replaces.
    .DESCRIPTION  Only a single active transaction qualifies: same profile, same plugin and spec,
                  phase 'rehearsed', and candidate bytes identical to the re-verify candidate. Any
                  mismatch leaves the record untouched and the caller's lifecycle guard decides.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$DataDir,
        [Parameter(Mandatory = $true)][string]$Profile,
        [Parameter(Mandatory = $true)][string]$Plugin,
        [Parameter(Mandatory = $true)][string]$Spec,
        [AllowEmptyString()][string]$CandidatePath,
        [AllowNull()][string]$StateOwner,
        [ValidateSet('plugin', 'core')][string]$TargetKind = 'plugin'
    )
    $lifecycle = Get-AutoUpgradeLifecycleProblems -DataDir $DataDir -StateOwner $StateOwner
    $result = [pscustomobject]@{ superseded = $false; txnId = $null; lifecycle = $lifecycle }
    $active = @($lifecycle.activeTransactions)
    if ($active.Count -ne 1 -or @($lifecycle.corruptPaths).Count -gt 0) { return $result }
    $prior = $active[0]
    if ([string]$prior.phase -cne 'rehearsed' -or [string]$prior.profile -cne $Profile) { return $result }
    $priorPath = [string]$prior.candidatePath
    if (-not (Test-Path -LiteralPath $priorPath -PathType Container)) { return $result }
    if ($TargetKind -eq 'core') {
        # A core rehearsal only ever booted a shadow home; the candidate identity is the core
        # version it installed, and the boot gate is its evidence. No byte comparison is needed
        # (and a package root is far too large to fingerprint on every retry).
        if ([string]$prior.target.kind -cne 'core') { return $result }
        $priorSpec = [string]$prior.target.spec
        if ([string]::IsNullOrWhiteSpace($priorSpec)) { $priorSpec = [string]$prior.target.requestedSpec }
        if ($priorSpec -cne $Spec) { return $result }
        $priorPackageJson = Join-Path $priorPath 'package.json'
        if (-not (Test-Path -LiteralPath $priorPackageJson -PathType Leaf)) { return $result }
        $priorVersion = [string](Get-JsonFile -Path $priorPackageJson | ForEach-Object { $_['version'] })
        if ($priorVersion -cne $Spec) { return $result }
        $closedCore = Close-AutoUpgradeSupersededTransaction -Record $prior -Reason "superseded by a re-verification of core $Spec (transaction '$([string]$prior.txnId)')"
        $result.superseded = $true
        $result.txnId = [string]$closedCore.txnId
        $result.lifecycle = Get-AutoUpgradeLifecycleProblems -DataDir $DataDir -StateOwner $StateOwner
        return $result
    }
    if ([string]$prior.target.plugin -cne $Plugin -or [string]$prior.target.requestedSpec -cne $Spec) { return $result }
    if (-not (Test-Path -LiteralPath $CandidatePath -PathType Container)) { return $result }
    $priorHash = [string](Get-ProfileContentFingerprint -ProfilePath $priorPath).hash
    $candidateHash = [string](Get-ProfileContentFingerprint -ProfilePath $CandidatePath).hash
    if ([string]::IsNullOrWhiteSpace($priorHash) -or $priorHash -cne $candidateHash) { return $result }
    $reason = "superseded by re-verification of the same frozen candidate with tool A/B evidence (transaction '$([string]$prior.txnId)')"
    $closed = Close-AutoUpgradeSupersededTransaction -Record $prior -Reason $reason
    $result.superseded = $true
    $result.txnId = [string]$closed.txnId
    $result.lifecycle = Get-AutoUpgradeLifecycleProblems -DataDir $DataDir -StateOwner $StateOwner
    return $result
}
function Get-AutoUpgradeLifecycleProblems {
    <#
    .SYNOPSIS  M1 single-active lifecycle guard shared by Verify and every live-touching command.
    .DESCRIPTION  The lock serializes commands, not transaction lifetimes. A new transaction may not
                  start while any non-terminal/corrupt record exists, and a mutation may not target an
                  older transaction once another owner is present. State.json is compared when supplied
                  but the transaction inventory remains the record authority.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$DataDir,
        [string]$TxnId,
        [AllowNull()][string]$StateOwner
    )
    $inventory = Get-AutoUpgradeTransactionInventory -DataDir $DataDir
    $problems = [System.Collections.Generic.List[string]]::new()
    $corrupt = @($inventory.corruptPaths)
    if ($corrupt.Count -gt 0) {
        $problems.Add("corrupt transaction record(s): $(($corrupt | ForEach-Object { Split-Path -Leaf $_ }) -join ', ')")
    }
    $active = @($inventory.records | Where-Object { [string]$_.phase -notin $script:TerminalPhases } |
            Sort-Object -Property @{ Expression = { Get-AutoUpgradeUtcSortTicks -Value $_.createdAt } })
    if ($active.Count -gt 1) {
        $problems.Add("multiple non-terminal transactions: $(($active | ForEach-Object { [string]$_.txnId }) -join ', ')")
    }
    if (-not [string]::IsNullOrWhiteSpace($TxnId)) {
        if ($active.Count -eq 1 -and [string]$active[0].txnId -cne $TxnId) {
            $problems.Add("transaction '$TxnId' is not the current active transaction '$([string]$active[0].txnId)'")
        }
        if (-not [string]::IsNullOrWhiteSpace($StateOwner) -and $StateOwner -cne $TxnId) {
            $problems.Add("transaction '$TxnId' does not own activeTransaction '$StateOwner'")
        }
    } elseif ($active.Count -gt 0) {
        $problems.Add("an upgrade transaction is already active: $([string]$active[0].txnId) ($([string]$active[0].phase))")
    }
    return [pscustomobject]@{
        problems           = $problems.ToArray()
        activeTransactions = $active
        activeTxnIds       = @($active | ForEach-Object { [string]$_.txnId })
        activeOwner        = if ($active.Count -eq 1) { [string]$active[0].txnId } else { $null }
        corruptPaths       = $corrupt
    }
}

function Get-AutoUpgradeVerificationHostProblems {
    <#
    .SYNOPSIS  Compare the live host with the host identity bound into verification.
    .DESCRIPTION  Legacy records carry no identity and remain promotable. A host-bound record
                  fails closed when the current descriptor is unavailable or different.
                  After a core promotion the live packageRoot is the candidate, so Commit must
                  compare against the promotion identity rather than the base-verify identity.
    #>
    param(
        [Parameter(Mandatory = $true)]$Record,
        [AllowNull()]$HostDescriptor,
        [switch]$UsePromotionIdentity
    )
    $digestName = 'verificationHostIdentityDigest'
    if ($UsePromotionIdentity -and (Get-AutoUpgradeRecordTargetKind -Record $Record) -eq 'core') {
        $digestName = 'promotionHostIdentityDigest'
    }
    $verifiedDigest = [string](Get-RecordField -Record $Record -Name $digestName)
    if ([string]::IsNullOrWhiteSpace($verifiedDigest)) {
        if ($UsePromotionIdentity -and (Get-AutoUpgradeRecordTargetKind -Record $Record) -eq 'core') {
            return @('transaction has no promotion host identity; re-run Verify before Commit')
        }
        return @()
    }
    if ($null -eq $HostDescriptor) {
        return @('current host descriptor is required to continue a host-bound verification')
    }
    try {
        $dataRoot = Get-AutoUpgradeRecordDataRoot -Record $Record
        $dshHome = Split-Path -Parent $dataRoot
        $currentIdentity = ConvertTo-AutoUpgradeSafeValue -Value (Get-AutoUpgradeHostIdentity -HostDescriptor $HostDescriptor) -DshHome $dshHome
        if ((Get-AutoUpgradeHostIdentityDigest -HostDescriptor $currentIdentity) -cne $verifiedDigest) {
            return @('current host does not match the host that verified the candidate; re-run Verify on this host')
        }
    } catch {
        return @("host identity could not be evaluated: $($_.Exception.Message)")
    }
    return @()
}

function Get-AutoUpgradeProfileNamesFromCommandLine {
    <#
    .SYNOPSIS  Extract every DSH profile a process command line names.
    .DESCRIPTION  `dsh web` expands to `--profile web` inside the CLI, so the original
                  command line often has no `--profile` token. Accept both, plus the
                  Desktop layout `<profiles>/<name>/...`; ignore package-manager commands.
    #>
    param([AllowNull()][string]$CommandLine)
    if ([string]::IsNullOrWhiteSpace($CommandLine)) { return @() }
    $line = [string]$CommandLine
    $isDsh = $line -match '(?i)(@deepseek-ai[\\/]dsh|(?:^|[\\/\s"])dsh(?:\.cmd|\.ps1|\.exe)?(?:\s|"|$)|[\\/]bin\.js(?:\s|"|$)|DeepSeek Harness\.exe)'
    if (-not $isDsh) { return @() }
    if ($line -match '(?i)(?:[\\/]bin\.js|(?:^|\s)dsh(?:\.cmd|\.ps1)?)"?\s+plugin(?:\s|$)') { return @() }
    $names = [System.Collections.Generic.List[string]]::new()
    foreach ($match in [regex]::Matches($line, '(?i)--profile(?:=|\s+)(?:"([^"]+)"|''([^'']+)''|(\S+))')) {
        $value = @($match.Groups[1].Value, $match.Groups[2].Value, $match.Groups[3].Value) |
            Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -First 1
        if (-not [string]::IsNullOrWhiteSpace([string]$value)) { $names.Add([string]$value) }
    }
    if ($names.Count -eq 0) {
        foreach ($match in [regex]::Matches($line, '(?i)(?:[\\/]bin\.js|[\\/]dsh(?:\.cmd|\.ps1)?|(?:^|\s)dsh(?:\.cmd|\.ps1)?)"?\s+"?([A-Za-z0-9_.-]+)"?')) {
            $candidate = [string]$match.Groups[1].Value
            if ($candidate -notin @('plugin', '--help', '--version') -and -not $candidate.StartsWith('-')) {
                $names.Add($candidate)
                break
            }
        }
    }
    foreach ($match in [regex]::Matches($line, '(?i)[\\/]profiles[\\/]([^\\/"\s]+)')) {
        $names.Add([string]$match.Groups[1].Value)
    }
    return @($names | Select-Object -Unique)
}

function Test-AutoUpgradeHostProcessCandidate {
    param([AllowNull()][string]$Name, [AllowNull()][string]$CommandLine)
    if ([string]::IsNullOrWhiteSpace($Name)) { return $true }
    if ($Name -eq 'cmd.exe') { return $false }
    if ($Name -eq 'DeepSeek Harness.exe') {
        # The Electron executor wraps shell commands; its command line can quote a
        # `dsh web` invocation it is not itself running. Only the desktop-host
        # bootstrap (no -Command wrapper) owns the profile.
        if ($CommandLine -match '(?i)dsh-subprocess-local[\\/]lib[\\/]runner\.js') { return $false }
        if ($CommandLine -match '(?i)\s-Command(?:\s|$)') { return $false }
        return $true
    }
    return $Name -eq 'node.exe'
}

function Get-AutoUpgradeProfileTargetProcessProblems {
    <#
    .SYNOPSIS  Refuse a profile swap while a host is still using that profile.
    .DESCRIPTION  The postcheck boots a separate port-0 host, which cannot prove that a
                  normally running host picked up the renamed tree. Stop the production
                  host for the rename window, then start it again for live evidence.
    #>
    param(
        [Parameter(Mandatory = $true)]$Record,
        [AllowNull()][object[]]$Processes
    )
    $problems = [System.Collections.Generic.List[string]]::new()
    if ((Get-AutoUpgradeRecordTargetKind -Record $Record) -ne 'profile') { return $problems.ToArray() }
    $profileName = [string]$Record.profile
    if ([string]::IsNullOrWhiteSpace($profileName)) { return $problems.ToArray() }
    if ($null -eq $Processes) {
        try {
            $Processes = @(Get-CimInstance Win32_Process -ErrorAction Stop | Where-Object {
                    $_.ProcessId -ne $PID -and
                    $_.Name -in @('node.exe', 'DeepSeek Harness.exe') -and
                    -not [string]::IsNullOrWhiteSpace([string]$_.CommandLine)
                })
        } catch {
            $problems.Add("cannot prove the profile '$profileName' is idle: $($_.Exception.Message)")
            return $problems.ToArray()
        }
    }
    foreach ($process in @($Processes)) {
        $processId = [int](Get-RecordField -Record $process -Name 'ProcessId')
        if ($processId -eq $PID) { continue }
        $processName = [string](Get-RecordField -Record $process -Name 'Name')
        $commandLine = [string](Get-RecordField -Record $process -Name 'CommandLine')
        if (-not (Test-AutoUpgradeHostProcessCandidate -Name $processName -CommandLine $commandLine)) { continue }
        $names = @(Get-AutoUpgradeProfileNamesFromCommandLine -CommandLine $commandLine)
        if ($names -contains $profileName) {
            $problems.Add("profile '$profileName' is in use by PID $processId; stop that host before promoting the profile")
        }
    }
    return $problems.ToArray()
}

function Get-AutoUpgradeCoreTargetProcessProblems {
    <#
    .SYNOPSIS  Refuse a core swap while a host is still executing that packageRoot.
    .DESCRIPTION  Plugin profiles can be swapped while a host runs because the host has
                  already loaded its modules. A core packageRoot is the executable itself:
                  replacing it under a live process leaves that process running against
                  deleted files and makes the next restart ambiguous.

                  Command lines are not canonical paths: npm shims commonly emit doubled
                  separators (`npm\\node_modules`), so the match normalizes both sides
                  before comparing. A raw IndexOf lets a live host through.
    #>
    param(
        [Parameter(Mandatory = $true)]$Record,
        [AllowNull()][object[]]$Processes
    )

    $problems = [System.Collections.Generic.List[string]]::new()
    if ((Get-AutoUpgradeRecordTargetKind -Record $Record) -ne 'core') { return $problems.ToArray() }
    $target = [System.IO.Path]::GetFullPath([string]$Record.livePath).TrimEnd('\').Replace('/', '\')
    $needle = [System.Text.RegularExpressions.Regex]::Replace($target, '\\{2,}', '\').ToLowerInvariant()
    try {
        $inventory = if ($PSBoundParameters.ContainsKey('Processes')) {
            @($Processes)
        } else {
            @(Get-CimInstance Win32_Process -ErrorAction Stop)
        }
        $processes = @($inventory | Where-Object {
                $_.ProcessId -ne $PID -and
                $_.Name -in @('node.exe', 'DeepSeek Harness.exe') -and
                -not [string]::IsNullOrWhiteSpace([string]$_.CommandLine) -and
                (Test-AutoUpgradeHostProcessCandidate -Name ([string]$_.Name) -CommandLine ([string]$_.CommandLine)) -and
                ([System.Text.RegularExpressions.Regex]::Replace(([string]$_.CommandLine).Replace('/', '\'), '\\{2,}', '\')).ToLowerInvariant().Contains($needle)
            })
    } catch {
        $problems.Add("cannot prove the core packageRoot is idle: $($_.Exception.Message)")
        return $problems.ToArray()
    }
    foreach ($process in $processes) {
        $problems.Add("core packageRoot is in use by PID $($process.ProcessId) ($($process.Name)); stop that host before promoting core")
    }
    return $problems.ToArray()
}

function Get-AutoUpgradePromotePlan {
    <#
    .SYNOPSIS  Pure preflight shared by DryRun and the real promotion.
    #>
    param(
        [Parameter(Mandatory = $true)]$Record,
        [AllowNull()]$HostDescriptor
    )

    $errors = [System.Collections.Generic.List[string]]::new()
    $phase = [string]$Record.phase
    $phaseOk = $script:PromotablePhases -contains $phase
    $schemaVersion = [int](Get-RecordField -Record $Record -Name 'schemaVersion')
    $fingerprintVersion = [string](Get-RecordField -Record $Record -Name 'fingerprintVersion')
    $legacyContentFingerprint = $fingerprintVersion -notmatch '(^|\+)candidate-content-v2($|\+)'
    $evidenceValue = Get-RecordField -Record $Record -Name 'evidenceComplete'
    $readyValue = Get-RecordField -Record $Record -Name 'readyToPromote'
    $evidenceCompleteValid = Test-AutoUpgradeJsonBoolean -Value $evidenceValue
    $readyToPromoteValid = Test-AutoUpgradeJsonBoolean -Value $readyValue
    $evidenceComplete = $evidenceCompleteValid -and [bool]$evidenceValue
    $readyToPromote = $readyToPromoteValid -and [bool]$readyValue
    $reportPath = [string](Get-RecordField -Record $Record -Name 'reportPath')
    $reportHash = [string](Get-RecordField -Record $Record -Name 'reportHash')
    $liveExists = Test-Path -LiteralPath $Record.livePath -PathType Container
    $candidateExists = Test-Path -LiteralPath $Record.candidatePath -PathType Container
    $quarantineExists = Test-Path -LiteralPath $Record.quarantinePath -PathType Container
    $sameVolume = $false
    if ($phaseOk -and $liveExists -and $candidateExists) {
        try { $sameVolume = Test-SameVolume -PathA $Record.livePath -PathB $Record.candidatePath }
        catch { $errors.Add("volume: $($_.Exception.Message)") }
    }
    if ($schemaVersion -ne $script:CurrentSchemaVersion) { $errors.Add("schemaVersion '$schemaVersion' is not current") }
    if (-not $phaseOk) { $errors.Add("phase '$phase' is not promotable (need 'verified')") }
    if (-not $evidenceCompleteValid) { $errors.Add('transaction evidenceComplete is not a JSON boolean') }
    elseif (-not $evidenceComplete) { $errors.Add('verification evidence has not been finalized (evidenceComplete)') }
    if (-not $readyToPromoteValid) { $errors.Add('transaction readyToPromote is not a JSON boolean') }
    elseif (-not $readyToPromote) { $errors.Add('verification is not ready to promote (readyToPromote)') }
    if ([string]::IsNullOrWhiteSpace($reportPath)) {
        $errors.Add('verification report path is missing')
    } elseif (-not (Test-Path -LiteralPath $reportPath -PathType Leaf)) {
        $errors.Add("verification report is missing at $reportPath")
    } elseif ([string]::IsNullOrWhiteSpace($reportHash)) {
        $errors.Add('verification report hash is missing')
    } else {
        try {
            if ((Get-FileHashHex -Path $reportPath) -cne $reportHash) {
                $errors.Add('verification report hash does not match')
            } else {
                $report = Get-JsonFile -Path $reportPath
                foreach ($problem in @(Get-AutoUpgradeVerificationEvidenceProblems -Record $Record -Report $report)) {
                    $errors.Add($problem)
                }
            }
        } catch {
            $errors.Add("verification report cannot be read: $($_.Exception.Message)")
        }
    }
    if (-not $liveExists) { $errors.Add("live profile directory is missing at $($Record.livePath)") }
    foreach ($hostProblem in @(Get-AutoUpgradeVerificationHostProblems -Record $Record -HostDescriptor $HostDescriptor)) {
        $errors.Add([string]$hostProblem)
    }
    if ($phaseOk) {
        foreach ($processProblem in @(Get-AutoUpgradeCoreTargetProcessProblems -Record $Record)) {
            $errors.Add([string]$processProblem)
        }
        foreach ($processProblem in @(Get-AutoUpgradeProfileTargetProcessProblems -Record $Record)) {
            $errors.Add([string]$processProblem)
        }
    }
    if (-not $candidateExists) { $errors.Add("candidate directory is missing at $($Record.candidatePath)") }
    if ($quarantineExists) { $errors.Add("quarantine target already exists at $($Record.quarantinePath)") }
    if ($liveExists -and $candidateExists -and $phaseOk) {
        try {
            $ownership = Get-AutoUpgradeFingerprintOwnership -Record $Record -IncludeCandidateContent
            if (-not $ownership.fullFingerprintsPresent) {
                $errors.Add('transaction manifest fingerprints are missing; re-run Verify instead of promoting')
            } elseif (-not $ownership.ownershipFingerprintsPresent) {
                $errors.Add('transaction ownership fingerprints are missing; re-run Verify instead of promoting')
            } elseif (-not $ownership.contentFingerprintPresent) {
                $errors.Add('transaction candidate content fingerprint is missing; re-run Verify instead of promoting')
            } else {
                if (-not $ownership.distinctFingerprints) {
                    $errors.Add('candidate and live manifest fingerprints are identical; transaction identity is ambiguous')
                }
                if (-not $ownership.liveMatchesBase) {
                    $errors.Add('stale transaction: live manifest no longer matches the verified base')
                }
                if (-not $ownership.liveMatchesBaseOwnership) {
                    $errors.Add('stale transaction: live ownership no longer matches the verified base ownership')
                }
                if (-not $ownership.candidateMatchesVerified) {
                    $errors.Add('candidate manifest changed after verification')
                }
                if (-not $ownership.candidateMatchesOwnership) {
                    $errors.Add('candidate ownership changed after verification')
                }
                if ($legacyContentFingerprint) {
                    $errors.Add('candidate content uses legacy candidate-content-v1; re-run Verify instead of promoting this record')
                } elseif (-not $ownership.candidateContentMatchesVerified) {
                    $errors.Add('candidate content changed after verification')
                }
            }
        } catch {
            $errors.Add("fingerprint: $($_.Exception.Message)")
        }
    }
    if ($liveExists -and $candidateExists -and -not $sameVolume -and $errors.Count -eq 0) {
        $errors.Add('candidate and live profile are on different volumes; refusing a non-atomic swap')
    }
    return [pscustomobject]@{
        canExecute       = ($errors.Count -eq 0)
        errors           = $errors.ToArray()
        phase            = $phase
        liveExists       = $liveExists
        candidateExists  = $candidateExists
        quarantineExists = $quarantineExists
        sameVolume       = $sameVolume
        evidenceComplete = $evidenceComplete
        readyToPromote   = $readyToPromote
        schemaVersion    = $schemaVersion
        steps            = @(
            "rename $($Record.livePath) -> $($Record.quarantinePath)"
            "rename $($Record.candidatePath) -> $($Record.livePath)"
        )
    }
}

function Get-AutoUpgradePromoteIdentityProblems {
    <#
    .SYNOPSIS  Re-prove the identity expected immediately before one promotion rename.
    .DESCRIPTION  PromotePlan is intentionally phase-bound to `verified` and cannot be rerun
                  after the durable `promoting` intent. These guards check the physical
                  resources that the next rename will consume without mutating the record.
    #>
    param(
        [Parameter(Mandatory = $true)]$Record,
        [Parameter(Mandatory = $true)][ValidateSet('before-first', 'before-second')][string]$Stage
    )
    $problems = [System.Collections.Generic.List[string]]::new()
    $liveExists = Test-Path -LiteralPath $Record.livePath -PathType Container
    $candidateExists = Test-Path -LiteralPath $Record.candidatePath -PathType Container
    $quarantineExists = Test-Path -LiteralPath $Record.quarantinePath -PathType Container

    if ($Stage -eq 'before-first') {
        if (-not $liveExists) { $problems.Add("live profile is missing at $($Record.livePath)") }
        if (-not $candidateExists) { $problems.Add("candidate is missing at $($Record.candidatePath)") }
        if ($quarantineExists) { $problems.Add("quarantine already exists at $($Record.quarantinePath)") }
    } else {
        if ($liveExists) { $problems.Add("live path was recreated during promotion at $($Record.livePath)") }
        if (-not $candidateExists) { $problems.Add("candidate is missing at $($Record.candidatePath)") }
        if (-not $quarantineExists) { $problems.Add("quarantine is missing at $($Record.quarantinePath)") }
    }

    if ($problems.Count -gt 0) { return $problems.ToArray() }

    try {
        $ownership = Get-AutoUpgradeFingerprintOwnership -Record $Record -IncludeCandidateContent
    } catch {
        return @("promotion fingerprint check failed: $($_.Exception.Message)")
    }
    if (-not $ownership.fullFingerprintsPresent) {
        $problems.Add('transaction manifest fingerprints are missing')
    }
    if (-not $ownership.ownershipFingerprintsPresent) {
        $problems.Add('transaction ownership fingerprints are missing')
    }
    if (-not $ownership.contentFingerprintPresent) {
        $problems.Add('candidate content fingerprint is missing')
    }
    if (-not $ownership.candidateMatchesVerified) {
        $problems.Add('candidate manifest no longer matches the verified candidate')
    }
    if (-not $ownership.candidateMatchesOwnership) {
        $problems.Add('candidate ownership no longer matches the verified candidate')
    }
    if (-not $ownership.candidateContentMatchesVerified) {
        $problems.Add('candidate content no longer matches the verified candidate')
    }

    if ($Stage -eq 'before-first') {
        if (-not $ownership.liveMatchesBase) {
            $problems.Add('live manifest no longer matches the verified base')
        }
        if (-not $ownership.liveMatchesBaseOwnership) {
            $problems.Add('live ownership no longer matches the verified base')
        }
    } else {
        if (-not $ownership.quarantineMatchesBase) {
            $problems.Add('quarantine manifest no longer matches the verified base')
        }
        if (-not $ownership.quarantineMatchesBaseOwnership) {
            $problems.Add('quarantine ownership no longer matches the verified base')
        }
    }
    return $problems.ToArray()
}

function Assert-AutoUpgradePromoteIdentity {
    param(
        [Parameter(Mandatory = $true)]$Record,
        [Parameter(Mandatory = $true)][ValidateSet('before-first', 'before-second')][string]$Stage
    )
    $problems = @(Get-AutoUpgradePromoteIdentityProblems -Record $Record -Stage $Stage)
    if ($problems.Count -gt 0) {
        throw "promote $Stage identity guard failed: $($problems -join '; ')"
    }
}

function Test-AutoUpgradeQuarantineMatchesBase {
    <#
    .SYNOPSIS  True only when compensation would restore the verified original.
    .DESCRIPTION  This guard runs after the second rename failed. The candidate (and live) may
                  be unreadable or already displaced; only quarantine is being consumed to
                  restore production. Read that one directory and prove both base vectors
                  without letting an unrelated candidate read block compensation.
    #>
    param([Parameter(Mandatory = $true)]$Record)
    if (-not (Test-Path -LiteralPath $Record.quarantinePath -PathType Container)) { return $false }
    $baseManifest = [string](Get-RecordField -Record $Record -Name 'baseManifestFingerprint')
    $baseOwnership = [string](Get-RecordField -Record $Record -Name 'baseOwnershipFingerprint')
    if ([string]::IsNullOrWhiteSpace($baseManifest) -or [string]::IsNullOrWhiteSpace($baseOwnership)) {
        return $false
    }
    try {
        $identity = Get-AutoUpgradeArtifactIdentitySnapshot -Path $Record.quarantinePath -TargetKind (Get-AutoUpgradeRecordTargetKind -Record $Record)
        return [bool](
            [string]$identity.manifest -eq $baseManifest -and
            [string]$identity.ownership -eq $baseOwnership
        )
    } catch {
        return $false
    }
}

function Invoke-Promote {
    <#
    .SYNOPSIS  Swap candidate into the live profile location; compensate on failure.
    #>
    param(
        [Parameter(Mandatory = $true)]$Record,
        [Parameter(Mandatory = $true)][string]$JournalPath,
        [AllowNull()]$HostDescriptor
    )

    $plan = Get-AutoUpgradePromotePlan -Record $Record -HostDescriptor $HostDescriptor
    if (-not $plan.canExecute) {
        $planError = ($plan.errors -join '; ')
        if ($plan.phase -eq 'verified' -and -not $plan.candidateExists) {
            # A missing candidate proves no promotion happened; it does not prove production
            # is healthy. Only close as aborted when the planner can also prove live is the
            # verified base and no quarantine/discard evidence exists.
            $recovery = Get-AutoUpgradeRecoveryPlan -Record $Record
            $abortable = $recovery.action -eq 'close-aborted'
            $Record.phase = if ($abortable) { 'aborted' } else { 'failed' }
            $Record.error = "candidate missing at $($Record.candidatePath); recovery=$($recovery.action): $($recovery.reason); plan=$planError"
            Add-Step -Record $Record -Name 'promote-precondition-failed' -Fields @{
                candidateExists = $false
                recoveryAction  = $recovery.action
            }
            Save-Record -Record $Record
            $op = if ($abortable) { 'promote.precondition-aborted' } else { 'promote.precondition-failed' }
            Add-JournalEntry -Path $JournalPath -Phase $Record.phase -Target $Record.txnId -Op $op -Ok $false -Detail @{ error = $Record.error }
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
        # Side-effect boundary #1: live must still be the verified base and the candidate
        # must still carry its verified manifest, ownership and full content.
        Assert-AutoUpgradePromoteIdentity -Record $Record -Stage 'before-first'
        Move-Directory -From $Record.livePath -To $Record.quarantinePath
        $originalQuarantined = $true

        # Persist the first rename before touching the candidate. If this write fails we
        # can still put the original back without losing the candidate.
        Add-Step -Record $Record -Name 'promote-quarantine'
        Save-Record -Record $Record
        Add-JournalEntry -Path $JournalPath -Phase 'promoting' -Target $Record.txnId -Op 'promote.quarantine' -Ok $true

        # Side-effect boundary #2: the candidate may have changed since boundary #1, and the
        # quarantine must still be the verified base before it becomes the only recovery copy.
        Assert-AutoUpgradePromoteIdentity -Record $Record -Stage 'before-second'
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
        $quarantineProven = $false
        if ($originalQuarantined -and
            -not (Test-Path -LiteralPath $Record.livePath -PathType Container) -and
            (Test-Path -LiteralPath $Record.quarantinePath -PathType Container)) {
            # Never restore bytes whose identity is not proven to be the original base. A
            # shape-only compensation would turn a drifted quarantine into a false rollback.
            $quarantineProven = Test-AutoUpgradeQuarantineMatchesBase -Record $Record
            if ($quarantineProven) {
                try {
                    Move-Directory -From $Record.quarantinePath -To $Record.livePath
                    $compensated = $true
                } catch {
                    $compensationError = $_.Exception.Message
                }
            }
        }

        # rolled-back is a claim about the production path, not about which catch branch
        # ran. Only write it when compensation actually restored the proven base and the
        # quarantine slot is gone. Every other shape needs a human or Restore.
        $liveExists = Test-Path -LiteralPath $Record.livePath -PathType Container
        $quarantineExists = Test-Path -LiteralPath $Record.quarantinePath -PathType Container
        if ($compensated -and $liveExists -and -not $quarantineExists) {
            $Record.phase = 'rolled-back'
            $Record.error = $promoteError
            Add-Step -Record $Record -Name 'promote-compensated' -Fields @{ compensated = $compensated }
            $persistenceError = $null
            try {
                Save-Record -Record $Record
                Add-JournalEntry -Path $JournalPath -Phase 'rolled-back' -Target $Record.txnId -Op 'promote.failed' -Ok $false -Detail @{ error = $promoteError; compensated = $compensated }
            } catch {
                $persistenceError = $_.Exception.Message
            }
            $suffix = if ($persistenceError) { " / state persistence failed: $persistenceError" } else { '' }
            throw "promote failed: $promoteError$suffix"
        }

        $Record.phase = 'failed'
        $detail = if ($compensationError) { " / compensation failed: $compensationError" } else { '' }
        $Record.error = "$promoteError$detail / live=$liveExists quarantine=$quarantineExists; recovery required"
        Add-Step -Record $Record -Name 'promote-manual-recovery' -Fields @{
            compensated       = $compensated
            liveExists        = $liveExists
            quarantineExists  = $quarantineExists
            originalError     = $promoteError
            compensationError = $compensationError
        }
        $persistenceError = $null
        try {
            Save-Record -Record $Record
            Add-JournalEntry -Path $JournalPath -Phase 'failed' -Target $Record.txnId -Op 'promote.failed' -Ok $false -Detail @{ error = $Record.error; compensated = $compensated }
        } catch {
            $persistenceError = $_.Exception.Message
        }
        $suffix = if ($persistenceError) { " / state persistence failed: $persistenceError" } else { '' }
        throw "promote failed and did not return production to a known state: $($Record.error)$suffix"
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
    $schemaProblems = @(Get-AutoUpgradeRecoverySchemaProblems -Record $Record)
    if ($schemaProblems.Count -gt 0) {
        return [pscustomobject]@{ action = 'manual'; reason = "unsupported recovery schema: $($schemaProblems -join '; ')" }
    }
    if ($phase -notin $script:RecoveryPhases) {
        return [pscustomobject]@{ action = 'manual'; reason = "unknown transaction phase '$phase'; refusing to infer a recovery action" }
    }
    if ($phase -eq 'committed') {
        return [pscustomobject]@{ action = 'committed'; reason = 'transaction is committed' }
    }

    $liveExists = Test-Path -LiteralPath $Record.livePath -PathType Container
    $candidateExists = Test-Path -LiteralPath $Record.candidatePath -PathType Container
    $quarantineExists = Test-Path -LiteralPath $Record.quarantinePath -PathType Container
    $discarded = Get-DiscardedEvidence -Record $Record
    $ownership = $null
    $ownershipError = $null
    if ($liveExists -or $quarantineExists) {
        try { $ownership = Get-AutoUpgradeFingerprintOwnership -Record $Record }
        catch { $ownershipError = $_.Exception.Message }
    }
    if ($ownershipError) {
        return [pscustomobject]@{ action = 'manual'; reason = "fingerprint check failed: $ownershipError" }
    }

    if ($phase -in @('rolled-back', 'aborted')) {
        if (-not $liveExists) {
            return [pscustomobject]@{ action = 'manual'; reason = "$phase is recorded but live is missing" }
        }
        if ($quarantineExists) {
            return [pscustomobject]@{ action = 'manual'; reason = "$phase is recorded but quarantine still exists" }
        }
        if ($candidateExists -and $discarded.exists) {
            # restore-original leaves the candidate in place on purpose. A candidate that
            # reappears next to discarded rollback evidence is a different, unexplained site.
            return [pscustomobject]@{ action = 'manual'; reason = "$phase is recorded with both a retained candidate and discarded rollback evidence; the site is ambiguous"; reasonCode = 'RECOVERY_AMBIGUOUS' }
        }
        return [pscustomobject]@{ action = 'noop'; reason = "transaction is already $phase and live is present" }
    }

    if ($phase -eq 'rolling-back') {
        if ($discarded.ambiguous) {
            return [pscustomobject]@{ action = 'manual'; reason = 'multiple discarded candidates exist; refusing to guess' }
        }
        # restore-original writes its intent before moving the original back. If the terminal
        # save then fails, this is the only shape that proves both renames are unnecessary:
        # original live, candidate still isolated, and no quarantine/discarded residue.
        if (-not $quarantineExists -and -not $discarded.exists -and $liveExists -and $candidateExists) {
            if ($null -eq $ownership -or -not $ownership.fingerprintsPresent) {
                return [pscustomobject]@{ action = 'manual'; reason = 'restore-original intent has no complete ownership proof; manual recovery required' }
            }
            if (-not $ownership.liveMatchesBaseOwnership) {
                return [pscustomobject]@{ action = 'manual'; reason = 'restore-original intent is stale: live no longer matches the verified base ownership' }
            }
            return [pscustomobject]@{ action = 'close-rolled-back'; reason = 'restore-original completed before its terminal save; live is the proven base' }
        }
        if ($quarantineExists) {
            if ($null -eq $ownership -or -not $ownership.fingerprintsPresent) {
                return [pscustomobject]@{ action = 'manual'; reason = 'rollback intent has no complete manifest/ownership fingerprints; manual recovery required' }
            }
            if (-not $ownership.quarantineMatchesBaseOwnership) {
                return [pscustomobject]@{ action = 'manual'; reason = 'stale rollback: quarantine no longer matches the verified base ownership fingerprint' }
            }
            if (-not $liveExists) {
                return [pscustomobject]@{ action = 'restore-original'; reason = 'rollback was interrupted after discarding the candidate; verified quarantine holds the original' }
            }
            if ($discarded.exists) {
                return [pscustomobject]@{ action = 'manual'; reason = 'rollback left live, quarantine and discarded evidence all present' }
            }
            if (-not $ownership.liveMatchesCandidateOwnership) {
                return [pscustomobject]@{ action = 'manual'; reason = 'stale rollback: live no longer matches the verified candidate ownership fingerprint' }
            }
            return [pscustomobject]@{ action = 'rollback-activated'; reason = 'rollback intent exists; retry the interrupted rollback' }
        }
        if ($liveExists -and $discarded.exists) {
            if ($null -eq $ownership -or -not $ownership.fingerprintsPresent) {
                return [pscustomobject]@{ action = 'manual'; reason = 'discarded rollback evidence has no complete ownership proof; manual recovery required' }
            }
            if (-not $ownership.liveMatchesBaseOwnership) {
                return [pscustomobject]@{ action = 'manual'; reason = 'stale rollback evidence: live no longer matches the verified base ownership fingerprint' }
            }
            return [pscustomobject]@{ action = 'close-rolled-back'; reason = 'original is live and discarded candidate proves rollback completed before the record was updated' }
        }
        return [pscustomobject]@{ action = 'manual'; reason = 'rollback intent has no quarantine and no complete discarded evidence' }
    }

    if ($quarantineExists) {
        if ($null -eq $ownership -or -not $ownership.fingerprintsPresent) {
            return [pscustomobject]@{ action = 'manual'; reason = 'legacy transaction has no complete manifest/ownership fingerprints; manual recovery required' }
        }
        if (-not $ownership.quarantineMatchesBaseOwnership) {
            return [pscustomobject]@{ action = 'manual'; reason = 'stale transaction: quarantine no longer matches the verified base ownership fingerprint' }
        }
        if (-not $liveExists) {
            return [pscustomobject]@{ action = 'restore-original'; reason = 'live is missing; verified quarantine holds the original' }
        }
        if (-not $candidateExists) {
            if (-not $ownership.liveMatchesCandidateOwnership) {
                return [pscustomobject]@{ action = 'manual'; reason = 'stale transaction: live no longer matches the verified candidate ownership fingerprint' }
            }
            return [pscustomobject]@{ action = 'rollback-activated'; reason = 'candidate is live; quarantine holds the original' }
        }
        return [pscustomobject]@{ action = 'manual'; reason = 'live, candidate and quarantine all exist; refusing to guess' }
    }

    if (-not $liveExists) {
        return [pscustomobject]@{ action = 'manual'; reason = 'live is missing and no quarantine exists' }
    }
    # A phase that claims activation cannot be downgraded to "never displaced" just because
    # a candidate-shaped directory reappeared. Production may still be the promoted candidate
    # and the original may have been lost; that is a human decision, never a silent abort.
    if ($phase -eq 'promoted' -and -not $quarantineExists) {
        return [pscustomobject]@{ action = 'manual'; reason = 'transaction claims promoted but quarantine is missing; refusing to classify production as never displaced' }
    }
    if ($phase -eq 'promoting' -and -not $quarantineExists -and $candidateExists) {
        $baseOwnershipRecorded = -not [string]::IsNullOrWhiteSpace([string](Get-RecordField -Record $Record -Name 'baseOwnershipFingerprint'))
        if ($null -eq $ownership -or -not $ownership.fullFingerprintsPresent -or
            -not $ownership.liveMatchesBase -or -not $baseOwnershipRecorded -or
            -not $ownership.liveMatchesBaseOwnership) {
            return [pscustomobject]@{ action = 'manual'; reason = 'promoting without quarantine has no complete proof that live is still the verified base' }
        }
    }
    if ($candidateExists) {
        return [pscustomobject]@{ action = 'abort'; reason = 'candidate exists but production was never displaced' }
    }
    if ($discarded.exists) {
        if ($null -eq $ownership -or -not $ownership.fingerprintsPresent) {
            return [pscustomobject]@{ action = 'manual'; reason = 'discarded rollback evidence has no complete manifest/ownership proof; manual recovery required' }
        }
        if (-not $ownership.liveMatchesBase) {
            return [pscustomobject]@{ action = 'manual'; reason = 'stale rollback evidence: live no longer matches the verified base fingerprint' }
        }
        return [pscustomobject]@{ action = 'close-rolled-back'; reason = 'live is present and discarded evidence proves an interrupted rollback completed' }
    }
    if ($null -eq $ownership -or -not $ownership.fingerprintsPresent) {
        return [pscustomobject]@{ action = 'manual'; reason = 'candidate is missing and live has no complete ownership proof' }
    }
    if (-not $ownership.liveMatchesBase) {
        return [pscustomobject]@{ action = 'manual'; reason = 'candidate is missing and live no longer matches the verified base' }
    }
    return [pscustomobject]@{ action = 'close-aborted'; reason = 'nothing was promoted, no candidate remains, and live is the verified base' }
}

function Save-RollbackRecord {
    # Persistence failures are infrastructure failures, not a domain refusal to roll back.
    # Attach a stable reason so the CLI catch does not have to infer it from message text.
    param([Parameter(Mandatory = $true)]$Record)
    try {
        Save-Record -Record $Record
    } catch {
        $exception = [System.InvalidOperationException]::new("rollback state persistence failed: $($_.Exception.Message)")
        $exception.Data['reasonCode'] = 'PERSISTENCE_FAILED'
        throw $exception
    }
}

function Invoke-RollbackTransaction {
    <#
    .SYNOPSIS  Undo a promotion, or discard a candidate that never went live.
    #>
    param(
        [Parameter(Mandatory = $true)]$Record,
        [Parameter(Mandatory = $true)][string]$JournalPath,
        [switch]$CloseFailed
    )

    $schemaProblems = @(Get-AutoUpgradeRecoverySchemaProblems -Record $Record)
    if ($CloseFailed -and $schemaProblems.Count -gt 0) {
        throw "close-failed: $($schemaProblems -join '; ')"
    }
    $plan = Get-AutoUpgradeRecoveryPlan -Record $Record
    if ($CloseFailed) {
        # Explicit human escape hatch for a failed transaction whose live directory cannot be
        # proven equal to the base. It never touches live; it only records the terminal decision.
        # Retrying an already-closed record is the same idempotent repair: only the durable
        # terminal decision is rewritten, never entry/state and never live.
        $closeProblems = @(Get-AutoUpgradeCloseFailedProblems -Record $Record)
        if ($closeProblems.Count -gt 0) { throw ($closeProblems -join '; ') }
        $priorError = [string](Get-RecordField -Record $Record -Name 'error')
        if (-not (Test-AutoUpgradeClosedUnverified -Record $Record)) {
            $Record.error = (@($priorError, 'closed as aborted after explicit -CloseFailed; live was neither verified nor modified') |
                    Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) -join '; '
        }
        Set-AutoUpgradeClosedUnverifiedOutcome -Record $Record
        Save-RollbackRecord -Record $Record
        Add-JournalEntry -Path $JournalPath -Phase 'aborted' -Target $Record.txnId -Op 'rollback.close-failed' -Ok $false -Detail @{ reason = $plan.reason }
        return
    }
    switch ($plan.action) {
        'committed' { throw 'rollback: transaction is committed; use Invoke-AutoUpgradeRevert.ps1 for an independent reverse transaction' }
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
            Save-RollbackRecord -Record $Record
            Add-JournalEntry -Path $JournalPath -Phase 'aborted' -Target $Record.txnId -Op 'abort.discard' -Ok $true
            return
        }
        'close-aborted' {
            $Record.phase = 'aborted'
            Add-Step -Record $Record -Name 'abort'
            Save-RollbackRecord -Record $Record
            Add-JournalEntry -Path $JournalPath -Phase 'aborted' -Target $Record.txnId -Op 'abort.no-candidate' -Ok $true
            return
        }
        'restore-original' {
            if ($Record.phase -ne 'rolling-back') {
                # Persist the recovery intent before the only rename. If the terminal save
                # fails afterwards, a retry can prove live is the base and converge instead
                # of misclassifying the restored production path as "never displaced".
                $Record.phase = 'rolling-back'
                Add-Step -Record $Record -Name 'rollback-restore-intent'
                Save-RollbackRecord -Record $Record
                Add-JournalEntry -Path $JournalPath -Phase 'rolling-back' -Target $Record.txnId -Op 'rollback.restore-intent' -Ok $true
            }
            Move-Directory -From $Record.quarantinePath -To $Record.livePath
            $Record.phase = 'rolled-back'
            Add-Step -Record $Record -Name 'rollback-restore-original'
            Save-RollbackRecord -Record $Record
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
                Save-RollbackRecord -Record $Record
                Add-JournalEntry -Path $JournalPath -Phase 'rolling-back' -Target $Record.txnId -Op 'rollback.intent' -Ok $true -Detail @{ discarded = $discarded }
            } else {
                # Older records may carry only a legacy timestamped discard path. Pin the
                # path we are actually about to use so recovery does not have to guess.
                if ($Record -is [System.Collections.IDictionary] -and -not $Record.Contains('discardedPath')) {
                    $Record['discardedPath'] = $discarded
                    Save-RollbackRecord -Record $Record
                }
            }

            Move-Directory -From $Record.livePath -To $discarded

            try {
                # The planner proved these identities before touching live. Re-read the
                # quarantine after the first rename: another writer may have replaced it
                # with foreign content in that window. Never promote bytes that this
                # transaction did not itself quarantine. The discarded directory is the
                # live tree we just moved and may since contain runtime-only writes; it is
                # evidence, not a source, so it is deliberately not compared to the frozen
                # candidate fingerprint here.
                $targetKind = Get-AutoUpgradeRecordTargetKind -Record $Record
                $baseFp = [string](Get-RecordField -Record $Record -Name 'baseManifestFingerprint')
                $baseOwnershipFp = [string](Get-RecordField -Record $Record -Name 'baseOwnershipFingerprint')
                $quarantineIdentity = Get-AutoUpgradeArtifactIdentitySnapshot -Path $Record.quarantinePath -TargetKind $targetKind
                if ([string]::IsNullOrWhiteSpace($baseFp) -or
                    [string]::IsNullOrWhiteSpace($baseOwnershipFp) -or
                    [string]$quarantineIdentity.manifest -cne $baseFp -or
                    [string]$quarantineIdentity.ownership -cne $baseOwnershipFp) {
                    throw 'rollback identity recheck failed before the second rename; live, quarantine and discarded evidence were left for review'
                }
                Move-Directory -From $Record.quarantinePath -To $Record.livePath
            } catch {
                $originalError = $_.Exception.Message
                $compensationError = $null
                $restored = $false
                try {
                    # Put the promoted candidate back so the profile is never missing.
                    Move-Directory -From $discarded -To $Record.livePath
                    $restored = $true
                } catch {
                    $compensationError = $_.Exception.Message
                }

                $Record.phase = 'failed'
                $detail = if ($compensationError) { " / candidate restore failed: $compensationError" } else { '' }
                $Record.error = "rollback failed: $originalError / candidate-restored=$restored$detail; recovery required"
                Add-Step -Record $Record -Name 'rollback-failed' -Fields @{
                    candidateRestored = $restored
                    originalError     = $originalError
                    compensationError = $compensationError
                }
                $persistenceError = $null
                try {
                    Save-RollbackRecord -Record $Record
                    Add-JournalEntry -Path $JournalPath -Phase 'failed' -Target $Record.txnId -Op 'rollback.failed' -Ok $false -Detail @{ error = $Record.error }
                } catch {
                    $persistenceError = $_.Exception.Message
                }
                $suffix = if ($persistenceError) { " / state persistence failed: $persistenceError" } else { '' }
                throw ($Record.error + $suffix)
            }

            # Both renames are complete, so production is back on the original. Persist
            # after the safety-critical restore; a write failure must not widen the window
            # in which live is missing.
            $Record.phase = 'rolled-back'
            Add-Step -Record $Record -Name 'rollback-discard' -Fields @{ discarded = $discarded }
            Add-Step -Record $Record -Name 'rollback-restore'
            try {
                Save-RollbackRecord -Record $Record
                Add-JournalEntry -Path $JournalPath -Phase 'rolling-back' -Target $Record.txnId -Op 'rollback.discard' -Ok $true
                Add-JournalEntry -Path $JournalPath -Phase 'rolled-back' -Target $Record.txnId -Op 'rollback.restore' -Ok $true
            } catch {
                if ($null -ne $_.Exception.Data['reasonCode']) { throw }
                throw "rollback restored production but state persistence failed: $($_.Exception.Message)"
            }
            return
        }
        'close-rolled-back' {
            # The previous rollback completed both renames but died before persisting the
            # terminal phase. No directory moves are needed.
            $Record.phase = 'rolled-back'
            $Record.error = $null
            Add-Step -Record $Record -Name 'rollback-close-interrupted'
            Save-RollbackRecord -Record $Record
            Add-JournalEntry -Path $JournalPath -Phase 'rolled-back' -Target $Record.txnId -Op 'rollback.close-interrupted' -Ok $true
            return
        }
        default { throw "rollback: unknown recovery action '$($plan.action)'" }
    }
}

function Get-AutoUpgradeToolAbCommitProblems {
    <#
    .SYNOPSIS  Prove the verification report itself carries the pre-change tool A/B matrix.
    .DESCRIPTION  A tool-attested postcheck (suite v5) says the live host was probed after the
                  switch; it does not say the matrix was frozen before the switch. Commit
                  additionally requires the verification report to name a complete tool A/B
                  report whose scene B candidate hash is this transaction's candidate.
    #>
    param(
        [Parameter(Mandatory = $true)]$Record,
        [AllowNull()]$Report
    )
    $problems = [System.Collections.Generic.List[string]]::new()
    # A core target has no tool surface: its evidence is the real boot gate. The A/B matrix only
    # constrains plugin/profile targets (CORE_EVIDENCE_IS_BOOT), so asking a core record for one
    # would block finalize, Switch and self-promotion on every machine.
    $coreKind = [string](Get-RecordField -Record $Record -Name 'targetKind')
    $coreTarget = Get-RecordField -Record $Record -Name 'target'
    $isCoreTarget = ($coreKind -ceq 'core' -or
        ($null -ne $coreTarget -and [string](Get-RecordField -Record $coreTarget -Name 'kind') -ceq 'core'))
    $kind = [string](Get-RecordField -Record $Record -Name 'kind')
    if ([string]::IsNullOrWhiteSpace($kind)) { $kind = 'upgrade' }
    # A revert restores a previously verified base artifact, but the upgrade must still prove
    # the tool surface it is about to promote; the revert matrix names the restored candidate.
    if ($null -eq $Report) {
        $problems.Add('verification report is empty or unparsable')
        return $problems.ToArray()
    }
    $tool = Get-RecordField -Record $Report -Name 'toolProbe'
    if ($null -eq $tool) { $tool = Get-RecordField -Record $Report -Name 'toolAB' }
    if ($null -eq $tool -or $tool -is [string]) {
        # A core transaction's evidence is the boot gate; it never carries a tool A/B matrix,
        # so absence is not a problem for core. A matrix that IS present is still validated.
        if ($isCoreTarget) { return @() }
        $problems.Add('verification report has no pre-change tool A/B matrix (tool-ab-v1)')
        return $problems.ToArray()
    }
    try {
        $requireV2 = if ($isCoreTarget) {
            $false
        } else {
            Test-AutoUpgradeToolAbV2Required `
                -TargetKind ([string](Get-RecordField -Record $Record -Name 'targetKind')) `
                -Target (Get-RecordField -Record $Record -Name 'target')
        }
        $safe = ConvertTo-ToolProbeEvidence -Report $tool -RequireV2:$requireV2
    } catch {
        $problems.Add("verification report tool A/B matrix is invalid: $($_.Exception.Message)")
        return $problems.ToArray()
    }
    # The matrix is produced before Verify boots the candidate, so it names the staged bytes.
    # Verify records that identity separately when a boot writes runtime files into the profile;
    # records without the field (manual evidence, reverts) bind to the frozen candidate.
    $expected = [string](Get-RecordField -Record $Report -Name 'candidateSourceContentHash')
    if ([string]::IsNullOrWhiteSpace($expected)) {
        $expected = [string](Get-RecordField -Record $Record -Name 'candidateContentFingerprint')
    }
    if ([string]::IsNullOrWhiteSpace($expected)) {
        $problems.Add('transaction candidate content fingerprint is missing; tool A/B matrix cannot bind the candidate')
    } elseif ([string]$safe.sceneB.candidateHash -cne $expected) {
        $problems.Add('verification report tool A/B scene B candidateHash does not match the transaction candidate')
    }
    return $problems.ToArray()
}

function Get-AutoUpgradeCommitPreflight {
    <#
    .SYNOPSIS  Shared first-Commit proof used by readiness and the executor.
    .DESCRIPTION  An attestation alone cannot authorize Commit. The activated shape and both
                  ownership vectors must describe the promoted site; only then is the current
                  live-candidate evidence evaluated. Committed retries do not call this helper.
    #>
    param(
        [Parameter(Mandatory = $true)]$Record,
        [AllowNull()]$HostDescriptor
    )
    $problems = [System.Collections.Generic.List[string]]::new()
    $identityOk = $true
    $evidenceOk = $true
    $evaluationOk = $true
    $evidenceProblems = [System.Collections.Generic.List[string]]::new()
    $kind = [string]$Record.kind
    if ([string]::IsNullOrWhiteSpace($kind)) { $kind = 'upgrade' }

    $phase = [string]$Record.phase
    if ($phase -ne 'promoted') {
        $identityOk = $false
        $problems.Add("phase '$phase' is not promoted")
    }
    $shape = Test-ActivatedShape -Record $Record
    if (-not $shape.ok) {
        $identityOk = $false
        $problems.Add("live/quarantine/candidate shape is not an activated transaction (live=$($shape.liveExists) quarantine=$($shape.quarantineExists) candidate=$($shape.candidateExists))")
    }
    if ($identityOk) {
        try {
            $ownership = Get-AutoUpgradeFingerprintOwnership -Record $Record
            if (-not $ownership.fingerprintsPresent) {
                $identityOk = $false
                $problems.Add('transaction manifest/ownership fingerprints are missing; manual recovery required')
            } elseif (-not $ownership.liveMatchesCandidateOwnership -or -not $ownership.quarantineMatchesBaseOwnership) {
                $identityOk = $false
                $problems.Add('stale transaction: live/quarantine no longer match this transaction ownership fingerprint')
            }
        } catch {
            $identityOk = $false
            $problems.Add("commit identity could not be evaluated: $($_.Exception.Message)")
        }
    }

    if ($identityOk) {
        try {
            $targetKind = Get-AutoUpgradeRecordTargetKind -Record $Record
            $usePromotionIdentity = $targetKind -eq 'core' -and [string]$Record.kind -ne 'revert'
            $hostProblems = @(Get-AutoUpgradeVerificationHostProblems -Record $Record -HostDescriptor $HostDescriptor -UsePromotionIdentity:$usePromotionIdentity)
            if ($hostProblems.Count -gt 0) {
                $evidenceOk = $false
                foreach ($problem in $hostProblems) { $evidenceProblems.Add([string]$problem); $problems.Add([string]$problem) }
            }
            $health = Test-AutoUpgradePostcheckEvidence -Record $Record -HostDescriptor $HostDescriptor
            if (-not $health.ok) {
                $evidenceOk = $false
                foreach ($problem in @($health.problems)) { $evidenceProblems.Add([string]$problem); $problems.Add([string]$problem) }
            } else {
                $latestSuite = [string](Get-RecordField -Record $health.reference -Name 'suiteId')
                # A core target has no tool A/B matrix: its postcheck is the boot suite and its
                # live gate is the separate live-activation evidence checked below. Demanding a
                # tool suite here blocked every core commit after a successful promotion.
                $requiredSuite = $null
                if ($targetKind -ne 'core') {
                    $requiredSuite = if (Test-AutoUpgradeToolAbV2Required -TargetKind $targetKind `
                            -Target (Get-RecordField -Record $Record -Name 'target')) {
                        'tool-ab-v2'
                    } else {
                        'tool-ab-v1'
                    }
                }
                if ($null -ne $requiredSuite -and $latestSuite -cne $requiredSuite) {
                    $evidenceOk = $false
                    $problem = "commit requires $requiredSuite pre-change A/B evidence; latest live-candidate attestation is '$latestSuite'"
                    $evidenceProblems.Add($problem); $problems.Add($problem)
                }
                $reportPath = [string](Get-RecordField -Record $Record -Name 'reportPath')
                $verificationReport = $null
                if (-not [string]::IsNullOrWhiteSpace($reportPath) -and (Test-Path -LiteralPath $reportPath -PathType Leaf)) {
                    try { $verificationReport = Get-JsonFile -Path $reportPath } catch {
                        $evidenceOk = $false
                        $problem = "verification report cannot be read: $($_.Exception.Message)"
                        $evidenceProblems.Add($problem); $problems.Add($problem)
                    }
                }
                foreach ($toolProblem in @(Get-AutoUpgradeToolAbCommitProblems -Record $Record -Report $verificationReport)) {
                    $evidenceOk = $false
                    $evidenceProblems.Add([string]$toolProblem); $problems.Add([string]$toolProblem)
                }
            }
            $liveActivation = Test-AutoUpgradeLiveActivationEvidence -Record $Record -HostDescriptor $HostDescriptor
            if (-not $liveActivation.ok) {
                $evidenceOk = $false
                foreach ($liveProblem in @($liveActivation.problems)) {
                    $evidenceProblems.Add([string]$liveProblem); $problems.Add([string]$liveProblem)
                }
            }
        } catch {
            $evidenceOk = $false
            $evaluationOk = $false
            $problems.Add("commit evidence could not be evaluated: $($_.Exception.Message)")
        }
    } else {
        $evidenceOk = $false
    }

    return [pscustomobject]@{
        ok               = ($identityOk -and $evidenceOk -and $evaluationOk)
        identityOk       = $identityOk
        evidenceOk       = $evidenceOk
        evaluationOk     = $evaluationOk
        problems         = $problems.ToArray()
        evidenceProblems = $evidenceProblems.ToArray()
    }
}

function Complete-Transaction {
    param(
        [Parameter(Mandatory = $true)]$Record,
        [Parameter(Mandatory = $true)][string]$JournalPath,
        [AllowNull()]$HostDescriptor
    )
    if ($Record.phase -eq 'committed') {
        # Idempotent retry is a journal/entry repair only. The live profile may already
        # belong to a later transaction, so no fingerprint or shape claim is made here.
        try { Add-JournalEntry -Path $JournalPath -Phase 'committed' -Target $Record.txnId -Op 'commit.retry' -Ok $true } catch { }
        return [pscustomobject]@{ alreadyCommitted = $true; phase = 'committed' }
    }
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

    $preflight = Get-AutoUpgradeCommitPreflight -Record $Record -HostDescriptor $HostDescriptor
    if (-not $preflight.ok) {
        if (-not $preflight.identityOk) {
            throw "commit: activated identity is not valid: $(@($preflight.problems) -join '; ')"
        }
        if (-not $preflight.evaluationOk) {
            throw "commit: postcheck evidence could not be evaluated: $(@($preflight.problems) -join '; ')"
        }
        $exception = [System.InvalidOperationException]::new("commit: postcheck health evidence is not valid: $(@($preflight.evidenceProblems) -join '; ')")
        $exception.Data['dshAutoUpgradeStatus'] = 'postcheck-required'
        throw $exception
    }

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
    # Versioned reader: v4 has no kind/revert/attestation fields. Defaulting them in
    # memory keeps recovery compatible without silently rewriting the persisted schema.
    if (-not $obj.Contains('kind') -or [string]::IsNullOrWhiteSpace([string]$obj['kind'])) {
        $obj['kind'] = 'upgrade'
    }
    if (-not $obj.Contains('revertOf')) { $obj['revertOf'] = $null }
    if (-not $obj.Contains('revertSource')) { $obj['revertSource'] = $null }
    if (-not $obj.Contains('attestations') -or $null -eq $obj['attestations']) {
        $obj['attestations'] = @()
    } else {
        $obj['attestations'] = @($obj['attestations'])
    }
    return $obj
}

Export-ModuleMember -Function @(
    'Test-SameVolume'
    'Get-AutoUpgradeRecordTargetKind'
    'Get-AutoUpgradeExpectedArtifactPaths'
    'New-AutoUpgradeTransaction'
    'Get-AutoUpgradeRevertSourceProblems'
    'New-AutoUpgradeRevertTransaction'
    'Set-AutoUpgradePhase'
    'Set-AutoUpgradeCandidateFingerprint'
    'Close-AutoUpgradeSupersededTransaction'
    'Resolve-AutoUpgradeSupersededRehearsal'
    'Complete-AutoUpgradeVerification'
    'Update-AutoUpgradeVerificationEvidence'
    'Test-AutoUpgradeDurableFinalization'
    'New-AutoUpgradeTransactionId'
    'Add-AutoUpgradeAttestationReference'
    'Get-AutoUpgradeActiveTransactions'
    'Get-AutoUpgradeLifecycleProblems'
    'Get-AutoUpgradeFingerprintOwnership'
    'Get-AutoUpgradeVerificationEvidenceProblems'
    'Get-AutoUpgradeVerificationHostProblems'
    'Get-AutoUpgradeTransactionContextProblems'
    'Get-AutoUpgradePromotePlan'
    'Get-AutoUpgradeProfileNamesFromCommandLine'
    'Get-AutoUpgradeProfileTargetProcessProblems'
    'Get-AutoUpgradeCoreTargetProcessProblems'
    'Invoke-Promote'
    'Get-AutoUpgradeRecoveryPlan'
    'Get-AutoUpgradeRecoverySchemaProblems'
    'Test-AutoUpgradeClosedUnverified'
    'Get-AutoUpgradeCloseFailedProblems'
    'Invoke-RollbackTransaction'
    'Get-AutoUpgradeCommitPreflight'
    'Complete-Transaction'
    'Read-TransactionRecord'
    'Set-AutoUpgradeStagedToolEvidence'
)
