# Recovery decision matrix and transaction-id write-boundary tests.
# Run: pwsh -File test/ps/RecoveryMatrix.Tests.ps1

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

$moduleRoot = Join-Path $PSScriptRoot '..\..\scripts\lib'
$restoreScript = Join-Path $PSScriptRoot '..\..\scripts\Restore-AutoUpgrade.ps1'
Import-Module (Join-Path $moduleRoot 'AutoUpgrade.Core.psm1') -Force
Import-Module (Join-Path $moduleRoot 'AutoUpgrade.Evidence.psm1') -Force
Import-Module (Join-Path $moduleRoot 'AutoUpgrade.Transaction.psm1') -Force
$txnModule = Get-Module AutoUpgrade.Transaction

function Save-RecoveryRecord {
    param($Record)
    Write-TextAtomic -Path $Record.recordPath -Text ((ConvertTo-CanonicalJson -Value $Record) + "`n")
}

function New-RecoveryFixture {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [ValidateSet('base', 'candidate', 'foreign')][string]$LiveState = 'base'
    )
    $root = Join-Path $tmp $Name
    $homeDir = Join-Path $root 'home'
    $data = Join-Path $homeDir 'auto-upgrade'
    $live = Join-Path $homeDir 'profiles\demo'
    $txnId = "demo-$Name"
    $candidate = Join-Path $data "shadow\$txnId\home\profiles\demo"
    $journal = Join-Path $data 'journal.jsonl'
    New-Item -ItemType Directory -Force -Path $live, $candidate | Out-Null
    Set-Content -LiteralPath (Join-Path $live 'package.json') -Value '{"name":"demo","version":"1.0.0"}' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $candidate 'package.json') -Value '{"name":"demo","version":"1.1.0"}' -Encoding utf8

    $record = New-AutoUpgradeTransaction -DataDir $data -Profile demo -LivePath $live `
        -CandidatePath $candidate -Now '2026-10-26T12:00:00+08:00' -TxnId $txnId
    $record = Set-AutoUpgradePhase -Record $record -Phase 'staged' -JournalPath $journal
    $record = Set-AutoUpgradeCandidateFingerprint -Record $record

    if ($LiveState -eq 'candidate') {
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $record.quarantinePath) | Out-Null
        [System.IO.Directory]::Move($live, $record.quarantinePath)
        [System.IO.Directory]::Move($candidate, $live)
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $candidate) | Out-Null
        Copy-Item -LiteralPath $live -Destination $candidate -Recurse
        Remove-Item -LiteralPath $record.quarantinePath -Recurse -Force
    } elseif ($LiveState -eq 'foreign') {
        Set-Content -LiteralPath (Join-Path $live 'package.json') -Value '{"name":"demo","version":"9.9.9"}' -Encoding utf8
    }

    return [pscustomobject]@{
        Root = $root; HomeDir = $homeDir; Data = $data; Live = $live
        Candidate = $candidate; Journal = $journal; Record = $record
    }
}

function New-DiscardedEvidence {
    param($Fixture, [switch]$WithFingerprints)
    Remove-Item -LiteralPath $Fixture.Candidate -Recurse -Force
    New-Item -ItemType Directory -Force -Path $Fixture.Record.discardedPath | Out-Null
    Set-Content -LiteralPath (Join-Path $Fixture.Record.discardedPath 'package.json') `
        -Value '{"name":"demo","version":"1.1.0"}' -Encoding utf8
    if (-not $WithFingerprints) {
        $Fixture.Record['baseOwnershipFingerprint'] = $null
        $Fixture.Record['candidateOwnershipFingerprint'] = $null
    }
}

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-recovery-' + [guid]::NewGuid().ToString('n'))
New-Item -ItemType Directory -Force -Path $tmp | Out-Null

try {
    # ------------------------------------------------------------ invalid ids never reach a write
    $boundary = New-RecoveryFixture -Name 'boundary'
    $recordFilesBefore = @(Get-ChildItem -LiteralPath (Join-Path $boundary.Data 'tx') -File).Count
    foreach ($badId in @('..\escape', 'C:\escape', 'bad:name', '  x  ')) {
        $errorText = $null
        try {
            $null = New-AutoUpgradeTransaction -DataDir $boundary.Data -Profile demo -LivePath $boundary.Live `
                -CandidatePath $boundary.Candidate -Now '2026-10-26T12:00:00+08:00' -TxnId $badId
        } catch { $errorText = $_.Exception.Message }
        Assert-True ($null -ne $errorText) "txn-id: invalid '$badId' is rejected"
    }
    $badRevertOf = $null
    try {
        $null = New-AutoUpgradeTransaction -DataDir $boundary.Data -Profile demo -LivePath $boundary.Live `
            -CandidatePath $boundary.Candidate -Now '2026-10-26T12:00:00+08:00' -TxnId 'demo-safe' `
            -Kind revert -RevertOf '..\source'
    } catch { $badRevertOf = $_.Exception.Message }
    Assert-True ($null -ne $badRevertOf) 'txn-id: invalid revertOf is rejected'
    Assert-Equal $recordFilesBefore @(Get-ChildItem -LiteralPath (Join-Path $boundary.Data 'tx') -File).Count 'txn-id: invalid ids cause zero record writes'

    # ------------------------------------------------------------ legacy content identity is an explicit migration path
    $legacy = New-RecoveryFixture -Name 'legacy-content'
    $legacy.Record.phase = 'verified'
    $legacy.Record.evidenceComplete = $true
    $legacy.Record.readyToPromote = $true
    $legacy.Record.fingerprintVersion = 'manifest-v1+ownership-v1+candidate-content-v1'
    Save-RecoveryRecord -Record $legacy.Record
    $legacyPlan = Get-AutoUpgradePromotePlan -Record $legacy.Record
    Assert-Match (@($legacyPlan.errors) -join ';') 'legacy.*candidate-content-v1|re-run Verify' 'fingerprint-migration: a v1 in-flight record is told to re-verify, not accused of tampering'

    # ------------------------------------------------------------ promoted claims cannot fall through to abort
    foreach ($liveState in @('base', 'candidate')) {
        $fixture = New-RecoveryFixture -Name "promoted-$liveState" -LiveState $liveState
        $fixture.Record.phase = 'promoted'
        Save-RecoveryRecord -Record $fixture.Record
        $before = Get-Content -LiteralPath $fixture.Record.recordPath -Raw
        $plan = Get-AutoUpgradeRecoveryPlan -Record $fixture.Record
        Assert-Equal 'manual' $plan.action "recovery-promoted-$liveState`: planner refuses contradictory shape"
        $errorText = $null
        try { Invoke-RollbackTransaction -Record $fixture.Record -JournalPath $fixture.Journal } catch { $errorText = $_.Exception.Message }
        Assert-True ($null -ne $errorText) "recovery-promoted-$liveState`: executor refuses contradictory shape"
        Assert-Equal 'promoted' (Read-TransactionRecord -Path $fixture.Record.recordPath).phase "recovery-promoted-$liveState`: phase is unchanged"
        Assert-Equal $before (Get-Content -LiteralPath $fixture.Record.recordPath -Raw) "recovery-promoted-$liveState`: record bytes are unchanged"
        Assert-True (Test-Path -LiteralPath $fixture.Candidate) "recovery-promoted-$liveState`: candidate is not moved"
        Assert-Equal 0 @(Get-ChildItem -LiteralPath (Split-Path -Parent $fixture.Record.quarantinePath) -Directory -Filter 'aborted-*' -ErrorAction SilentlyContinue).Count "recovery-promoted-$liveState`: no abort evidence is invented"
    }

    # ------------------------------------------------------------ discarded evidence alone cannot close a rollback
    foreach ($case in @(
            @{ Name = 'discarded-partial'; Phase = 'rolling-back'; WithFingerprints = $false; LiveState = 'base' },
            @{ Name = 'discarded-legacy'; Phase = 'promoting'; WithFingerprints = $false; LiveState = 'base' },
            @{ Name = 'discarded-live-foreign'; Phase = 'rolling-back'; WithFingerprints = $true; LiveState = 'foreign' }
        )) {
        $fixture = New-RecoveryFixture -Name $case.Name -LiveState $case.LiveState
        New-DiscardedEvidence -Fixture $fixture -WithFingerprints:$case.WithFingerprints
        $fixture.Record.phase = $case.Phase
        Save-RecoveryRecord -Record $fixture.Record
        $plan = Get-AutoUpgradeRecoveryPlan -Record $fixture.Record
        Assert-Equal 'manual' $plan.action "recovery-$($case.Name): incomplete or stale proof is manual"
        $errorText = $null
        try { Invoke-RollbackTransaction -Record $fixture.Record -JournalPath $fixture.Journal } catch { $errorText = $_.Exception.Message }
        Assert-True ($null -ne $errorText) "recovery-$($case.Name): executor refuses terminal close"
        Assert-Equal $case.Phase (Read-TransactionRecord -Path $fixture.Record.recordPath).phase "recovery-$($case.Name): phase is unchanged"
    }

    # ------------------------------------------------------------ complete proof still closes the interrupted rollback
    $positive = New-RecoveryFixture -Name 'discarded-positive'
    New-DiscardedEvidence -Fixture $positive -WithFingerprints
    $positive.Record.phase = 'rolling-back'
    Save-RecoveryRecord -Record $positive.Record
    $positivePlan = Get-AutoUpgradeRecoveryPlan -Record $positive.Record
    Assert-Equal 'close-rolled-back' $positivePlan.action 'recovery-positive: complete base proof closes the interrupted rollback'
    Invoke-RollbackTransaction -Record $positive.Record -JournalPath $positive.Journal
    Assert-Equal 'rolled-back' (Read-TransactionRecord -Path $positive.Record.recordPath).phase 'recovery-positive: terminal phase is rolled-back'

    # ------------------------------------------------------------ restore-original survives its terminal-save failure
    $restore = New-RecoveryFixture -Name 'restore-save-failure'
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $restore.Record.quarantinePath) | Out-Null
    [System.IO.Directory]::Move($restore.Live, $restore.Record.quarantinePath)
    $restore.Record.phase = 'promoting'
    Save-RecoveryRecord -Record $restore.Record

    & $txnModule {
        $script:OriginalSaveRecord = (Get-Command Save-Record).ScriptBlock
        function script:Save-Record {
            param($Record)
            if ($Record.phase -eq 'rolled-back') { throw 'injected restore terminal-save failure' }
            & $script:OriginalSaveRecord $Record
        }
    }
    $saveFailure = $null
    try {
        Invoke-RollbackTransaction -Record $restore.Record -JournalPath $restore.Journal
    } catch { $saveFailure = $_.Exception.Message } finally {
        & $txnModule {
            Set-Item function:Save-Record -Value $script:OriginalSaveRecord
            Remove-Variable OriginalSaveRecord -Scope Script -ErrorAction SilentlyContinue
        }
    }
    Assert-True ($null -ne $saveFailure) 'restore-save-failure: the injected failure is surfaced'
    Assert-Equal '{"name":"demo","version":"1.0.0"}' ((Get-Content -LiteralPath (Join-Path $restore.Live 'package.json') -Raw).Trim()) 'restore-save-failure: original is back at live'
    Assert-Equal 'rolling-back' (Read-TransactionRecord -Path $restore.Record.recordPath).phase 'restore-save-failure: durable rollback intent survives the failed terminal write'

    $reloaded = Read-TransactionRecord -Path $restore.Record.recordPath
    $retryPlan = Get-AutoUpgradeRecoveryPlan -Record $reloaded
    Assert-Equal 'close-rolled-back' $retryPlan.action 'restore-save-failure: retry converges instead of aborting a restored production path'
    Invoke-RollbackTransaction -Record $reloaded -JournalPath $restore.Journal
    Assert-Equal 'rolled-back' (Read-TransactionRecord -Path $restore.Record.recordPath).phase 'restore-save-failure: retry records rolled-back'

    # ------------------------------------------------------------ unknown future schema never drives a rename
    $futureRestore = New-RecoveryFixture -Name 'future-restore'
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $futureRestore.Record.quarantinePath) | Out-Null
    [System.IO.Directory]::Move($futureRestore.Live, $futureRestore.Record.quarantinePath)
    $futureRestore.Record.phase = 'promoting'
    $futureRestore.Record.schemaVersion = 6
    Save-RecoveryRecord -Record $futureRestore.Record
    $futureBytes = Get-Content -LiteralPath $futureRestore.Record.recordPath -Raw
    $futurePlan = Get-AutoUpgradeRecoveryPlan -Record $futureRestore.Record
    Assert-Equal 'manual' $futurePlan.action 'schema-future: restore-original is refused'
    Assert-Match $futurePlan.reason 'schema' 'schema-future: unsupported version is named'
    $futureError = $null
    try { Invoke-RollbackTransaction -Record $futureRestore.Record -JournalPath $futureRestore.Journal } catch { $futureError = $_.Exception.Message }
    Assert-True ($null -ne $futureError) 'schema-future: executor refuses the unsupported record'
    Assert-True (-not (Test-Path -LiteralPath $futureRestore.Live)) 'schema-future: no live directory is fabricated'
    Assert-True (Test-Path -LiteralPath $futureRestore.Record.quarantinePath) 'schema-future: quarantine evidence stays in place'
    Assert-Equal $futureBytes (Get-Content -LiteralPath $futureRestore.Record.recordPath -Raw) 'schema-future: record bytes are unchanged'

    $futureCommitted = New-RecoveryFixture -Name 'future-committed'
    $futureCommitted.Record.phase = 'committed'
    $futureCommitted.Record.schemaVersion = 6
    Save-RecoveryRecord -Record $futureCommitted.Record
    $futureCommittedBytes = Get-Content -LiteralPath $futureCommitted.Record.recordPath -Raw
    $futureCommittedPlan = Get-AutoUpgradeRecoveryPlan -Record $futureCommitted.Record
    Assert-Equal 'manual' $futureCommittedPlan.action 'schema-future: committed is classified before the terminal shortcut'
    Assert-Match $futureCommittedPlan.reason 'schema' 'schema-future: committed names the unsupported schema'
    $futureCommittedRun = Invoke-Script @($restoreScript, '-DshHome', $futureCommitted.HomeDir, '-TxnId', $futureCommitted.Record.txnId)
    Assert-Equal 2 $futureCommittedRun.code 'schema-future: committed restore remains human-gated'
    $futureCommittedJson = $futureCommittedRun.json | ConvertFrom-Json
    Assert-Equal 'manual-recovery' $futureCommittedJson.status 'schema-future: committed is not routed to Revert'
    Assert-True ([string]$futureCommittedJson.next -notmatch 'Revert') 'schema-future: committed next does not name the doomed Revert path'
    Assert-Equal $futureCommittedBytes (Get-Content -LiteralPath $futureCommitted.Record.recordPath -Raw) 'schema-future: committed record bytes are unchanged'

    $futureActivated = New-RecoveryFixture -Name 'future-activated'
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $futureActivated.Record.quarantinePath) | Out-Null
    [System.IO.Directory]::Move($futureActivated.Live, $futureActivated.Record.quarantinePath)
    [System.IO.Directory]::Move($futureActivated.Candidate, $futureActivated.Live)
    $futureActivated.Record.phase = 'promoted'
    $futureActivated.Record.schemaVersion = 6
    Save-RecoveryRecord -Record $futureActivated.Record
    $futureActivatedPlan = Get-AutoUpgradeRecoveryPlan -Record $futureActivated.Record
    Assert-Equal 'manual' $futureActivatedPlan.action 'schema-future: rollback-activated is refused'
    $futureActivatedError = $null
    try { Invoke-RollbackTransaction -Record $futureActivated.Record -JournalPath $futureActivated.Journal } catch { $futureActivatedError = $_.Exception.Message }
    Assert-True ($null -ne $futureActivatedError) 'schema-future: activated executor refuses unknown schema'
    Assert-True (-not (Test-Path -LiteralPath $futureActivated.Record.discardedPath)) 'schema-future: no discarded directory is fabricated'
    Assert-True (Test-Path -LiteralPath $futureActivated.Record.quarantinePath) 'schema-future: activated original stays quarantined'

    $v4Restore = New-RecoveryFixture -Name 'v4-restore'
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $v4Restore.Record.quarantinePath) | Out-Null
    [System.IO.Directory]::Move($v4Restore.Live, $v4Restore.Record.quarantinePath)
    $v4Restore.Record.phase = 'promoting'
    $v4Restore.Record.schemaVersion = 4
    Save-RecoveryRecord -Record $v4Restore.Record
    $v4Plan = Get-AutoUpgradeRecoveryPlan -Record $v4Restore.Record
    Assert-Equal 'restore-original' $v4Plan.action 'schema-v4: supported recovery remains available'
    Invoke-RollbackTransaction -Record $v4Restore.Record -JournalPath $v4Restore.Journal
    Assert-Equal 'rolled-back' (Read-TransactionRecord -Path $v4Restore.Record.recordPath).phase 'schema-v4: recovery completes'

    # ------------------------------------------------------------ promoting cannot be aborted without base proof
    foreach ($case in @(
            @{ Name = 'promoting-base'; LiveState = 'base'; Expected = 'abort' },
            @{ Name = 'promoting-candidate'; LiveState = 'candidate'; Expected = 'manual' },
            @{ Name = 'promoting-foreign'; LiveState = 'foreign'; Expected = 'manual' }
        )) {
        $fixture = New-RecoveryFixture -Name $case.Name -LiveState $case.LiveState
        $fixture.Record.phase = 'promoting'
        Save-RecoveryRecord -Record $fixture.Record
        $plan = Get-AutoUpgradeRecoveryPlan -Record $fixture.Record
        Assert-Equal $case.Expected $plan.action "promoting/$($case.Name): recovery shape is classified correctly"
        $before = Get-Content -LiteralPath $fixture.Record.recordPath -Raw
        $errorText = $null
        try { Invoke-RollbackTransaction -Record $fixture.Record -JournalPath $fixture.Journal } catch { $errorText = $_.Exception.Message }
        if ($case.Expected -eq 'manual') {
            Assert-True ($null -ne $errorText) "promoting/$($case.Name): executor refuses an ambiguous abort"
            Assert-Equal $before (Get-Content -LiteralPath $fixture.Record.recordPath -Raw) "promoting/$($case.Name): record bytes are unchanged"
            Assert-Equal 0 @(Get-ChildItem -LiteralPath (Split-Path -Parent $fixture.Record.quarantinePath) -Directory -Filter 'aborted-*' -ErrorAction SilentlyContinue).Count "promoting/$($case.Name): no abort evidence is invented"
        } else {
            Assert-Equal $null $errorText "promoting/$($case.Name): proved base can still abort"
        }
    }

    # ------------------------------------------------------------ unknown phases are explicit manual, never no-op
    $unknown = New-RecoveryFixture -Name 'unknown-phase'
    $unknown.Record.phase = 'quantum'
    Save-RecoveryRecord -Record $unknown.Record
    $unknownBytes = Get-Content -LiteralPath $unknown.Record.recordPath -Raw
    $unknownPlan = Get-AutoUpgradeRecoveryPlan -Record $unknown.Record
    Assert-Equal 'manual' $unknownPlan.action 'phase-unknown: planner refuses to infer an action'
    Assert-Match $unknownPlan.reason 'phase' 'phase-unknown: unknown phase is named'
    $noIdRestore = Invoke-Script @($restoreScript, '-DshHome', $unknown.HomeDir)
    $noIdJson = $noIdRestore.json | ConvertFrom-Json
    Assert-Equal 2 $noIdRestore.code 'phase-unknown: no-id Restore does not report nothing to do'
    Assert-Equal 'manual-recovery' $noIdJson.status 'phase-unknown: no-id Restore returns manual recovery'
    Assert-Equal 'quantum' $noIdJson.phase 'phase-unknown: no-id Restore reports the real phase'
    Assert-True (-not [bool]$noIdJson.changed) 'phase-unknown: no-id Restore reports no persisted change'
    $namedRestore = Invoke-Script @($restoreScript, '-DshHome', $unknown.HomeDir, '-TxnId', $unknown.Record.txnId)
    Assert-Equal 2 $namedRestore.code 'phase-unknown: named Restore also refuses'
    Assert-Equal $unknownBytes (Get-Content -LiteralPath $unknown.Record.recordPath -Raw) 'phase-unknown: neither route writes the record'
    Assert-True (Test-Path -LiteralPath $unknown.Candidate) 'phase-unknown: candidate stays in place'
    Assert-Equal 0 @(Get-ChildItem -LiteralPath (Split-Path -Parent $unknown.Record.quarantinePath) -Directory -Filter 'aborted-*' -ErrorAction SilentlyContinue).Count 'phase-unknown: no abort evidence is fabricated'

    $futureClose = New-RecoveryFixture -Name 'future-close-failed' -LiveState 'foreign'
    Remove-Item -LiteralPath $futureClose.Candidate -Recurse -Force
    $futureClose.Record.phase = 'failed'
    $futureClose.Record.schemaVersion = 6
    Save-RecoveryRecord -Record $futureClose.Record
    $closeBytes = Get-Content -LiteralPath $futureClose.Record.recordPath -Raw
    $futureCloseRun = Invoke-Script @($restoreScript, '-DshHome', $futureClose.HomeDir, '-TxnId', $futureClose.Record.txnId, '-CloseFailed')
    Assert-Equal 2 $futureCloseRun.code 'schema-future: CloseFailed refuses an unsupported schema'
    Assert-Equal $closeBytes (Get-Content -LiteralPath $futureClose.Record.recordPath -Raw) 'schema-future: CloseFailed leaves the record untouched'
} finally {
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL recovery-matrix: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS recovery-matrix: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
