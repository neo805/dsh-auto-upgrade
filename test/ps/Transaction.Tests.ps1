# Transaction tests for dsh-auto-upgrade (dependency-free harness).
# Run: pwsh -File test/ps/Transaction.Tests.ps1

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

$modulePath = Join-Path $PSScriptRoot '..\..\scripts\lib\AutoUpgrade.Transaction.psm1'
if (-not (Test-Path $modulePath)) { Write-Host "FAIL: module not found at $modulePath" -ForegroundColor Red; exit 1 }
Import-Module (Join-Path $PSScriptRoot '..\..\scripts\lib\AutoUpgrade.Core.psm1') -Force
Import-Module (Join-Path $PSScriptRoot '..\..\scripts\lib\AutoUpgrade.Evidence.psm1') -Force
Import-Module $modulePath -Force
$txnModule = Get-Module AutoUpgrade.Transaction

function Add-TestPostcheck {
    param($Record, [string]$DshHome)
    $gate = [pscustomobject]@{
        gate = 'start'; ok = $true; exitCode = 0; timedOut = $false; warnings = 0
        note = $null; url = 'http://127.0.0.1:1'; status = 200; marker = $true
        durationMs = 1; error = $null; stdoutTail = $null; stderrTail = $null
        hostExecutable = 'C:\fixture\dsh.cmd'
        hostProbe = [pscustomobject]@{
            schemaVersion = 1; kind = 'host-rpc'; ok = $true; status = 'passed'
            endpoint = 'pluginInventory/list'; durationMs = 1; entryCount = 1; activeCount = 1
            entries = @([pscustomobject]@{ entryId = 'demo'; moduleName = 'demo'; enabled = $true; fiberPhase = 'active' })
            error = $null
        }
    }
    $reference = Write-AutoUpgradePostcheckAttestation -Record $Record -DshHome $DshHome `
        -Gate $gate -HostVersion '0.2.1-rc.2' -HostSource 'test' -AttemptId 'pc-transaction' `
        -RequireToolProbe -ToolProbe (Get-TestReportToolProbe -Record $Record)
    return (Add-AutoUpgradeAttestationReference -Record $Record -Reference $reference -JournalPath $journal)
}

function Set-VerifiedFixture {
    param($Record, [switch]$Rehearsal)
    $Record = Set-AutoUpgradePhase -Record $Record -Phase 'staged' -JournalPath $journal
    $Record = Set-AutoUpgradeCandidateFingerprint -Record $Record
    $level = if ($Rehearsal) { 'rehearsed' } else { 'verified' }
    $ready = -not $Rehearsal
    $evidence = [ordered]@{
        schemaVersion = 3; txnId = $Record.txnId; profile = $Record.profile
        gatePassed = $true; finalized = $true; evidenceComplete = $true
        readyToPromote = $ready; verificationLevel = $level
        toolProbe = New-TestToolProbeMatrix -Record $Record -LivePath $live
    }
    Write-TextAtomic -Path $evidencePath -Text ((ConvertTo-CanonicalJson -Value $evidence) + "`n")
    return (Complete-AutoUpgradeVerification -Record $Record -JournalPath $journal `
            -ReadyToPromote $ready -ReportPath $evidencePath -ReportHash (Get-FileHashHex -Path $evidencePath) `
            -VerificationLevel $level)
}

function Invoke-WithPersistenceFailure {
    param(
        [Parameter(Mandatory = $true)][ValidateSet('save', 'journal')][string]$Kind,
        [Parameter(Mandatory = $true)][scriptblock]$Action
    )
    & $txnModule {
        param($FailureKind)
        $script:OriginalSaveRecord = (Get-Command Save-Record).ScriptBlock
        $script:OriginalJournalEntry = (Get-Command Add-JournalEntry).ScriptBlock
        if ($FailureKind -eq 'save') {
            function script:Save-Record {
                param($Record)
                if ($Record.phase -eq 'rolled-back') { throw 'injected rollback save failure' }
                & $script:OriginalSaveRecord $Record
            }
        } else {
            function script:Add-JournalEntry {
                param($Path, $Phase, $Target, $Op, [bool]$Ok = $true, $Detail = $null)
                if ($Op -eq 'rollback.discard') { throw 'injected rollback journal failure' }
                & $script:OriginalJournalEntry -Path $Path -Phase $Phase -Target $Target -Op $Op -Ok $Ok -Detail $Detail
            }
        }
    } $Kind
    try { & $Action } finally {
        & $txnModule {
            Set-Item function:Save-Record -Value $script:OriginalSaveRecord
            Set-Item function:Add-JournalEntry -Value $script:OriginalJournalEntry
            Remove-Variable OriginalSaveRecord, OriginalJournalEntry -Scope Script -ErrorAction SilentlyContinue
        }
    }
}

function Invoke-WithMoveFailure {
    param(
        [Parameter(Mandatory = $true)][int]$FailOn,
        [Parameter(Mandatory = $true)][scriptblock]$Action,
        [string]$CreateLiveBeforeFail
    )
    & $txnModule {
        param($FailOnCall, $CreateLive)
        $script:OriginalMoveDirectory = (Get-Command Move-Directory).ScriptBlock
        $script:MoveFailOnCall = $FailOnCall
        $script:MoveCreateLive = $CreateLive
        $script:MoveCallCount = 0
        function script:Move-Directory {
            param([string]$From, [string]$To)
            $script:MoveCallCount++
            if ($script:MoveCallCount -eq $script:MoveFailOnCall) {
                if ($script:MoveCreateLive) {
                    New-Item -ItemType Directory -Force -Path $script:MoveCreateLive | Out-Null
                }
                throw 'injected move failure'
            }
            & $script:OriginalMoveDirectory -From $From -To $To
        }
    } $FailOn $CreateLiveBeforeFail
    try { & $Action } finally {
        & $txnModule {
            Set-Item function:Move-Directory -Value $script:OriginalMoveDirectory
            Remove-Variable OriginalMoveDirectory, MoveFailOnCall, MoveCreateLive, MoveCallCount -Scope Script -ErrorAction SilentlyContinue
        }
    }
}

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-txn-' + [guid]::NewGuid().ToString('n'))
$data = Join-Path $tmp 'auto-upgrade'
$live = Join-Path $tmp 'home\profiles\demo'
$candidate = Join-Path $data 'shadow\demo-1\profiles\demo'
$journal = Join-Path $data 'journal.jsonl'
$evidencePath = Join-Path $tmp 'test-report.json'
New-Item -ItemType Directory -Force -Path $live, $candidate | Out-Null
Set-Content -Path (Join-Path $live 'package.json') -Value '{"v":"old"}' -Encoding utf8
Set-Content -Path (Join-Path $candidate 'package.json') -Value '{"v":"new"}' -Encoding utf8

try {
    # ------------------------------------------------------------ volume guard
    Assert-True (Test-SameVolume -PathA $live -PathB $candidate) 'volume: same temp volume'
    Assert-True (-not (Test-SameVolume -PathA $live -PathB 'Z:\nowhere\x')) 'volume: different root rejected'

    # ------------------------------------------------------------ create
    $txn = New-AutoUpgradeTransaction -DataDir $data -Profile 'demo' -LivePath $live -CandidatePath $candidate -Now '2026-10-18T23:00:00+08:00'
    Assert-True ($txn.txnId -match '^demo-\d{14}-[0-9a-f]{6}$') "txn: id shape ($($txn.txnId))"
    Assert-Equal 'created' $txn.phase 'txn: starts created'
    Assert-True (Test-Path (Join-Path $data "tx\$($txn.txnId).json")) 'txn: record persisted'

    # ------------------------------------------------------------ promote refuses before verified
    $threw = $false
    try { Invoke-Promote -Record $txn -JournalPath $journal } catch { $threw = $true }
    Assert-True $threw 'promote: refuses from created'
    Assert-File (Join-Path $live 'package.json') '{"v":"old"}' 'promote: live untouched after refusal'

    # ------------------------------------------------------------ stage -> verify -> promote
    $txn = Set-AutoUpgradePhase -Record $txn -Phase 'staged' -JournalPath $journal
    $txn = Set-AutoUpgradeCandidateFingerprint -Record $txn
    $txn['evidenceComplete'] = $false
    $txn['readyToPromote'] = $true
    $unsafePlan = Get-AutoUpgradePromotePlan -Record $txn
    Assert-True (-not $unsafePlan.canExecute) 'evidence: unfinalized verification is not promotable'
    $unsafeError = $null
    try { Invoke-Promote -Record $txn -JournalPath $journal } catch { $unsafeError = $_.Exception.Message }
    Assert-True ($null -ne $unsafeError) 'evidence: unfinalized promotion is refused'
    Assert-File (Join-Path $live 'package.json') '{"v":"old"}' 'evidence: refused promotion leaves live untouched'
    $mainEvidence = [ordered]@{
        schemaVersion = 3; txnId = $txn.txnId; profile = $txn.profile
        gatePassed = $true; finalized = $true; evidenceComplete = $true
        readyToPromote = $true; verificationLevel = 'verified'
        toolProbe = New-TestToolProbeMatrix -Record $txn -LivePath $live
    }
    Write-TextAtomic -Path $evidencePath -Text ((ConvertTo-CanonicalJson -Value $mainEvidence) + "`n")
    $txn = Complete-AutoUpgradeVerification -Record $txn -JournalPath $journal -ReadyToPromote $true `
        -ReportPath $evidencePath -ReportHash (Get-FileHashHex -Path $evidencePath)
    Invoke-Promote -Record $txn -JournalPath $journal
    Assert-Equal 'promoted' $txn.phase 'promote: phase'
    Assert-File (Join-Path $live 'package.json') '{"v":"new"}' 'promote: live replaced'
    Assert-File (Join-Path $txn.quarantinePath 'package.json') '{"v":"old"}' 'promote: original quarantined'
    Assert-True (-not (Test-Path $candidate)) 'promote: candidate consumed'

    # ------------------------------------------------------------ rollback ignores runtime-only writes
    Set-Content -Path (Join-Path $live 'settings.yaml') -Value 'runtime: promoted' -Encoding utf8
    Invoke-RollbackTransaction -Record $txn -JournalPath $journal
    Assert-Equal 'rolled-back' $txn.phase 'rollback: phase'
    Assert-File (Join-Path $live 'package.json') '{"v":"old"}' 'rollback: live restored'
    Assert-True (-not (Test-Path (Join-Path $live '.discarded'))) 'rollback: no stray discard in live'

    # ------------------------------------------------------------ failure compensation really enters the catch
    $live2 = Join-Path $tmp 'home2\profiles\demo2'
    $cand2 = Join-Path $data 'shadow\demo2-1\profiles\demo2'
    New-Item -ItemType Directory -Force -Path $live2, $cand2 | Out-Null
    Set-Content -Path (Join-Path $live2 'package.json') -Value '{"v":"orig"}' -Encoding utf8
    Set-Content -Path (Join-Path $cand2 'package.json') -Value '{"v":"candidate"}' -Encoding utf8
    $txn2 = New-AutoUpgradeTransaction -DataDir $data -Profile 'demo2' -LivePath $live2 -CandidatePath $cand2 -Now '2026-10-18T23:05:00+08:00'
    $txn2 = Set-VerifiedFixture -Record $txn2
    $failed = $null
    Invoke-WithMoveFailure -FailOn 2 -Action {
        try { Invoke-Promote -Record $txn2 -JournalPath $journal } catch { $script:txn2Error = $_.Exception.Message }
    }
    $failed = $script:txn2Error
    Assert-True ($null -ne $failed) 'compensation: second rename failure is reported'
    Assert-Equal 'rolled-back' $txn2.phase 'compensation: phase rolled-back after real compensation'
    Assert-File (Join-Path $live2 'package.json') '{"v":"orig"}' 'compensation: live restored by the catch path'
    Assert-True (-not (Test-Path -LiteralPath $txn2.quarantinePath)) 'compensation: quarantine consumed by the real compensation'
    Assert-File (Join-Path $cand2 'package.json') '{"v":"candidate"}' 'compensation: unconsumed candidate remains in shadow'
    Remove-Variable txn2Error -Scope Script -ErrorAction SilentlyContinue

    # ------------------------------------------------------------ missing live must not masquerade as rolled-back
    $live2b = Join-Path $tmp 'home2b\profiles\demo2b'
    $cand2b = Join-Path $data 'shadow\demo2b-1\profiles\demo2b'
    New-Item -ItemType Directory -Force -Path $live2b, $cand2b | Out-Null
    Set-Content -Path (Join-Path $live2b 'package.json') -Value '{"v":"orig2b"}' -Encoding utf8
    Set-Content -Path (Join-Path $cand2b 'package.json') -Value '{"v":"candidate2b"}' -Encoding utf8
    $txn2b = New-AutoUpgradeTransaction -DataDir $data -Profile 'demo2b' -LivePath $live2b -CandidatePath $cand2b -Now '2026-10-18T23:06:00+08:00'
    $txn2b = Set-VerifiedFixture -Record $txn2b
    Remove-Item -LiteralPath $live2b -Recurse -Force
    $firstRenameFailure = $null
    try { Invoke-Promote -Record $txn2b -JournalPath $journal } catch { $firstRenameFailure = $_.Exception.Message }
    Assert-True ($null -ne $firstRenameFailure) 'false-rollback: missing live causes a failure'
    Assert-Equal 'failed' $txn2b.phase 'false-rollback: missing live is not labelled rolled-back'
    Assert-True (-not (Test-Path -LiteralPath $live2b)) 'false-rollback: no live directory is invented'

    # ------------------------------------------------------------ external live recreation blocks false rollback
    $live2c = Join-Path $tmp 'home2c\profiles\demo2c'
    $cand2c = Join-Path $data 'shadow\demo2c-1\profiles\demo2c'
    New-Item -ItemType Directory -Force -Path $live2c, $cand2c | Out-Null
    Set-Content -Path (Join-Path $live2c 'package.json') -Value '{"v":"orig2c"}' -Encoding utf8
    Set-Content -Path (Join-Path $cand2c 'package.json') -Value '{"v":"candidate2c"}' -Encoding utf8
    $txn2c = New-AutoUpgradeTransaction -DataDir $data -Profile 'demo2c' -LivePath $live2c -CandidatePath $cand2c -Now '2026-10-18T23:07:00+08:00'
    $txn2c = Set-VerifiedFixture -Record $txn2c
    $externalLiveFailure = $null
    Invoke-WithMoveFailure -FailOn 2 -CreateLiveBeforeFail $live2c -Action {
        try { Invoke-Promote -Record $txn2c -JournalPath $journal } catch { $script:txn2cError = $_.Exception.Message }
    }
    $externalLiveFailure = $script:txn2cError
    Assert-True ($null -ne $externalLiveFailure) 'external-live: promote reports ambiguity'
    Assert-Equal 'failed' $txn2c.phase 'external-live: ambiguous production is not rolled-back'
    Assert-True (Test-Path -LiteralPath $txn2c.quarantinePath) 'external-live: original evidence remains in quarantine'
    Remove-Variable txn2cError -Scope Script -ErrorAction SilentlyContinue

    # ------------------------------------------------------------ missing candidate never claims a rollback
    $live2d = Join-Path $tmp 'home2d\profiles\demo2d'
    $cand2d = Join-Path $data 'shadow\demo2d-1\profiles\demo2d'
    New-Item -ItemType Directory -Force -Path $live2d, $cand2d | Out-Null
    Set-Content -Path (Join-Path $live2d 'package.json') -Value '{"v":"orig2d"}' -Encoding utf8
    Set-Content -Path (Join-Path $cand2d 'package.json') -Value '{"v":"candidate2d"}' -Encoding utf8
    $txn2d = New-AutoUpgradeTransaction -DataDir $data -Profile 'demo2d' -LivePath $live2d -CandidatePath $cand2d -Now '2026-10-18T23:07:30+08:00'
    $txn2d = Set-VerifiedFixture -Record $txn2d
    Remove-Item -LiteralPath $cand2d -Recurse -Force
    $missingCandidateError = $null
    try { Invoke-Promote -Record $txn2d -JournalPath $journal } catch { $missingCandidateError = $_.Exception.Message }
    Assert-True ($null -ne $missingCandidateError) 'missing-candidate: promotion is refused'
    Assert-Equal 'aborted' $txn2d.phase 'missing-candidate: untouched live is aborted, not rolled-back'
    Assert-File (Join-Path $live2d 'package.json') '{"v":"orig2d"}' 'missing-candidate: live is untouched'
    Assert-True (-not (Test-Path -LiteralPath $txn2d.quarantinePath)) 'missing-candidate: no quarantine is invented'

    $live2e = Join-Path $tmp 'home2e\profiles\demo2e'
    $cand2e = Join-Path $data 'shadow\demo2e-1\profiles\demo2e'
    New-Item -ItemType Directory -Force -Path $live2e, $cand2e | Out-Null
    Set-Content -Path (Join-Path $live2e 'package.json') -Value '{"v":"orig2e"}' -Encoding utf8
    Set-Content -Path (Join-Path $cand2e 'package.json') -Value '{"v":"candidate2e"}' -Encoding utf8
    $txn2e = New-AutoUpgradeTransaction -DataDir $data -Profile 'demo2e' -LivePath $live2e -CandidatePath $cand2e -Now '2026-10-18T23:07:40+08:00'
    $txn2e = Set-VerifiedFixture -Record $txn2e
    Remove-Item -LiteralPath $cand2e -Recurse -Force
    Remove-Item -LiteralPath $live2e -Recurse -Force
    $bothMissingError = $null
    try { Invoke-Promote -Record $txn2e -JournalPath $journal } catch { $bothMissingError = $_.Exception.Message }
    Assert-True ($null -ne $bothMissingError) 'both-missing: promotion is refused'
    Assert-Equal 'failed' $txn2e.phase 'both-missing: live absence is not a successful rollback'
    Assert-True (-not (Test-Path -LiteralPath $live2e)) 'both-missing: no live directory is invented'

    $live2f = Join-Path $tmp 'home2f\profiles\demo2f'
    $cand2f = Join-Path $data 'shadow\demo2f-1\profiles\demo2f'
    New-Item -ItemType Directory -Force -Path $live2f, $cand2f | Out-Null
    Set-Content -Path (Join-Path $live2f 'package.json') -Value '{"v":"orig2f"}' -Encoding utf8
    Set-Content -Path (Join-Path $cand2f 'package.json') -Value '{"v":"candidate2f"}' -Encoding utf8
    $txn2f = New-AutoUpgradeTransaction -DataDir $data -Profile 'demo2f' -LivePath $live2f -CandidatePath $cand2f -Now '2026-10-18T23:07:50+08:00'
    $txn2f = Set-VerifiedFixture -Record $txn2f
    Remove-Item -LiteralPath $cand2f -Recurse -Force
    New-Item -ItemType Directory -Force -Path $txn2f.quarantinePath | Out-Null
    $quarantineWithMissingCandidate = $null
    try { Invoke-Promote -Record $txn2f -JournalPath $journal } catch { $quarantineWithMissingCandidate = $_.Exception.Message }
    Assert-True ($null -ne $quarantineWithMissingCandidate) 'missing-candidate-quarantine: promotion is refused'
    Assert-Equal 'failed' $txn2f.phase 'missing-candidate-quarantine: ambiguous evidence stays failed'
    Assert-File (Join-Path $live2f 'package.json') '{"v":"orig2f"}' 'missing-candidate-quarantine: live is untouched'

    $live2g = Join-Path $tmp 'home2g\profiles\demo2g'
    $cand2g = Join-Path $data 'shadow\demo2g-1\profiles\demo2g'
    New-Item -ItemType Directory -Force -Path $live2g, $cand2g | Out-Null
    Set-Content -Path (Join-Path $live2g 'package.json') -Value '{"v":"orig2g"}' -Encoding utf8
    Set-Content -Path (Join-Path $cand2g 'package.json') -Value '{"v":"candidate2g"}' -Encoding utf8
    $txn2g = New-AutoUpgradeTransaction -DataDir $data -Profile 'demo2g' -LivePath $live2g -CandidatePath $cand2g -Now '2026-10-18T23:08:00+08:00'
    $txn2g = Set-VerifiedFixture -Record $txn2g
    Set-Content -Path (Join-Path $live2g 'package.json') -Value '{"v":"externally-replaced"}' -Encoding utf8
    Remove-Item -LiteralPath $cand2g -Recurse -Force
    $replacedLiveError = $null
    try { Invoke-Promote -Record $txn2g -JournalPath $journal } catch { $replacedLiveError = $_.Exception.Message }
    Assert-True ($null -ne $replacedLiveError) 'missing-candidate-stale-live: promotion is refused'
    Assert-Equal 'failed' $txn2g.phase 'missing-candidate-stale-live: replaced live is not rolled-back'
    Assert-File (Join-Path $live2g 'package.json') '{"v":"externally-replaced"}' 'missing-candidate-stale-live: external live is preserved'
    $closeFailedError = $null
    try { Invoke-RollbackTransaction -Record $txn2g -JournalPath $journal -CloseFailed } catch { $closeFailedError = $_.Exception.Message }
    Assert-Equal $null $closeFailedError 'failed-close: explicit close supports the failed candidate-missing scene'
    Assert-Equal 'aborted' $txn2g.phase 'failed-close: explicit close reaches a terminal phase'
    Assert-File (Join-Path $live2g 'package.json') '{"v":"externally-replaced"}' 'failed-close: explicit close never touches live'

    # ------------------------------------------------------------ abort before promote
    $live3 = Join-Path $tmp 'home3\profiles\demo3'
    $cand3 = Join-Path $data 'shadow\demo3-1\profiles\demo3'
    New-Item -ItemType Directory -Force -Path $live3, $cand3 | Out-Null
    Set-Content -Path (Join-Path $live3 'package.json') -Value '{"v":"a"}' -Encoding utf8
    $txn3 = New-AutoUpgradeTransaction -DataDir $data -Profile 'demo3' -LivePath $live3 -CandidatePath $cand3 -Now '2026-10-18T23:10:00+08:00'
    Invoke-RollbackTransaction -Record $txn3 -JournalPath $journal
    Assert-Equal 'aborted' $txn3.phase 'abort: phase'
    Assert-True (-not (Test-Path $cand3)) 'abort: candidate moved aside'
    Assert-File (Join-Path $live3 'package.json') '{"v":"a"}' 'abort: live untouched'

    # ------------------------------------------------------------ commit
    $live4 = Join-Path $tmp 'home4\profiles\demo4'
    $cand4 = Join-Path $data 'shadow\demo4-1\profiles\demo4'
    New-Item -ItemType Directory -Force -Path $live4, $cand4 | Out-Null
    Set-Content -Path (Join-Path $live4 'package.json') -Value '{"v":"old4"}' -Encoding utf8
    Set-Content -Path (Join-Path $cand4 'package.json') -Value '{"v":"new4"}' -Encoding utf8
    $txn4 = New-AutoUpgradeTransaction -DataDir $data -Profile 'demo4' -LivePath $live4 -CandidatePath $cand4 -Now '2026-10-18T23:15:00+08:00'
    $txn4 = Set-VerifiedFixture -Record $txn4
    Invoke-Promote -Record $txn4 -JournalPath $journal
    $txn4 = Add-TestPostcheck -Record $txn4 -DshHome $tmp
    Set-Content -Path (Join-Path $live4 'settings.yaml') -Value 'runtime: committed' -Encoding utf8
    Complete-Transaction -Record $txn4 -JournalPath $journal
    Assert-Equal 'committed' $txn4.phase 'commit: phase'
    Assert-True (Test-Path $txn4.quarantinePath) 'commit: quarantine kept as evidence'
    $commitRetryError = $null
    try { Complete-Transaction -Record $txn4 -JournalPath $journal } catch { $commitRetryError = $_.Exception.Message }
    Assert-Equal $null $commitRetryError 'commit: committed retry is idempotent'
    Assert-Equal 'committed' $txn4.phase 'commit: retry keeps committed phase'

    # ------------------------------------------------------------ commit validates the filesystem shape
    $live4b = Join-Path $tmp 'home4b\profiles\demo4b'
    $cand4b = Join-Path $data 'shadow\demo4b-1\profiles\demo4b'
    New-Item -ItemType Directory -Force -Path $live4b, $cand4b | Out-Null
    Set-Content -Path (Join-Path $live4b 'package.json') -Value '{"v":"old4b"}' -Encoding utf8
    Set-Content -Path (Join-Path $cand4b 'package.json') -Value '{"v":"new4b"}' -Encoding utf8
    $txn4b = New-AutoUpgradeTransaction -DataDir $data -Profile 'demo4b' -LivePath $live4b -CandidatePath $cand4b -Now '2026-10-18T23:16:00+08:00'
    $txn4b = Set-VerifiedFixture -Record $txn4b
    Invoke-Promote -Record $txn4b -JournalPath $journal
    $txn4b = Add-TestPostcheck -Record $txn4b -DshHome $tmp
    $savedQuarantine = "$($txn4b.quarantinePath)-saved"
    [System.IO.Directory]::Move($txn4b.quarantinePath, $savedQuarantine)
    $invalidCommitError = $null
    try { Complete-Transaction -Record $txn4b -JournalPath $journal } catch { $invalidCommitError = $_.Exception.Message }
    Assert-True ($null -ne $invalidCommitError) 'commit-shape: missing quarantine is refused'
    Assert-Equal 'promoted' $txn4b.phase 'commit-shape: refusal does not write committed'
    [System.IO.Directory]::Move($savedQuarantine, $txn4b.quarantinePath)

    # ------------------------------------------------------------ post-activation install changes stay fail-closed
    $live4c = Join-Path $tmp 'home4c\profiles\demo4c'
    $cand4c = Join-Path $data 'shadow\demo4c-1\profiles\demo4c'
    New-Item -ItemType Directory -Force -Path $live4c, $cand4c | Out-Null
    Set-Content -Path (Join-Path $live4c 'package.json') -Value '{"v":"old4c"}' -Encoding utf8
    Set-Content -Path (Join-Path $cand4c 'package.json') -Value '{"v":"new4c"}' -Encoding utf8
    $txn4c = New-AutoUpgradeTransaction -DataDir $data -Profile 'demo4c' -LivePath $live4c -CandidatePath $cand4c -Now '2026-10-18T23:17:00+08:00'
    $txn4c = Set-VerifiedFixture -Record $txn4c
    Invoke-Promote -Record $txn4c -JournalPath $journal
    $txn4c = Add-TestPostcheck -Record $txn4c -DshHome $tmp
    Set-Content -Path (Join-Path $live4c 'package.json') -Value '{"v":"external4c"}' -Encoding utf8
    $staleCommit = $null
    try { Complete-Transaction -Record $txn4c -JournalPath $journal } catch { $staleCommit = $_.Exception.Message }
    Assert-True ($null -ne $staleCommit) 'commit: post-activation package mutation is refused'
    Assert-Equal 'promoted' $txn4c.phase 'commit: stale refusal does not write committed'

    # ------------------------------------------------------------ failed candidate can be aborted
    $live5 = Join-Path $tmp 'home5\profiles\demo5'
    $cand5 = Join-Path $data 'shadow\demo5-1\profiles\demo5'
    New-Item -ItemType Directory -Force -Path $live5, $cand5 | Out-Null
    Set-Content -Path (Join-Path $live5 'package.json') -Value '{"v":"live5"}' -Encoding utf8
    Set-Content -Path (Join-Path $cand5 'package.json') -Value '{"v":"cand5"}' -Encoding utf8
    $txn5 = New-AutoUpgradeTransaction -DataDir $data -Profile 'demo5' -LivePath $live5 -CandidatePath $cand5 -Now '2026-10-18T23:20:00+08:00'
    $txn5 = Set-AutoUpgradePhase -Record $txn5 -Phase 'staged' -JournalPath $journal
    $txn5.phase = 'failed'
    $txn5.error = 'gate failed'
    $failedRecovery = $null
    try { Invoke-RollbackTransaction -Record $txn5 -JournalPath $journal } catch { $failedRecovery = $_.Exception.Message }
    Assert-Equal $null $failedRecovery 'recovery: failed candidate can be aborted'
    Assert-Equal 'aborted' $txn5.phase 'recovery: failed candidate phase'
    Assert-File (Join-Path $live5 'package.json') '{"v":"live5"}' 'recovery: failed candidate leaves live untouched'

    # ------------------------------------------------------------ interrupted after first rename
    $live6 = Join-Path $tmp 'home6\profiles\demo6'
    $cand6 = Join-Path $data 'shadow\demo6-1\profiles\demo6'
    New-Item -ItemType Directory -Force -Path $live6, $cand6 | Out-Null
    Set-Content -Path (Join-Path $live6 'package.json') -Value '{"v":"live6"}' -Encoding utf8
    Set-Content -Path (Join-Path $cand6 'package.json') -Value '{"v":"cand6"}' -Encoding utf8
    $txn6 = New-AutoUpgradeTransaction -DataDir $data -Profile 'demo6' -LivePath $live6 -CandidatePath $cand6 -Now '2026-10-18T23:25:00+08:00'
    $txn6 = Set-VerifiedFixture -Record $txn6
    $txn6.phase = 'promoting'
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $txn6.quarantinePath) | Out-Null
    [System.IO.Directory]::Move($live6, $txn6.quarantinePath)
    $firstRenameError = $null
    try { Invoke-RollbackTransaction -Record $txn6 -JournalPath $journal } catch { $firstRenameError = $_.Exception.Message }
    Assert-Equal $null $firstRenameError 'recovery: interrupted after first rename is recoverable'
    Assert-Equal 'rolled-back' $txn6.phase 'recovery: first-rename phase'
    Assert-File (Join-Path $live6 'package.json') '{"v":"live6"}' 'recovery: first-rename restores live'
    Assert-True (-not (Test-Path $txn6.quarantinePath)) 'recovery: first-rename quarantine consumed'
    Assert-File (Join-Path $cand6 'package.json') '{"v":"cand6"}' 'recovery: first-rename keeps candidate'

    # ------------------------------------------------------------ stale quarantine is never moved into live
    $live6s = Join-Path $tmp 'home6s\profiles\demo6s'
    $cand6s = Join-Path $data 'shadow\demo6s-1\profiles\demo6s'
    New-Item -ItemType Directory -Force -Path $live6s, $cand6s | Out-Null
    Set-Content -Path (Join-Path $live6s 'package.json') -Value '{"v":"orig6s"}' -Encoding utf8
    Set-Content -Path (Join-Path $cand6s 'package.json') -Value '{"v":"cand6s"}' -Encoding utf8
    $txn6s = New-AutoUpgradeTransaction -DataDir $data -Profile 'demo6s' -LivePath $live6s -CandidatePath $cand6s -Now '2026-10-18T23:27:00+08:00'
    $txn6s = Set-VerifiedFixture -Record $txn6s
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $txn6s.quarantinePath) | Out-Null
    [System.IO.Directory]::Move($live6s, $txn6s.quarantinePath)
    Set-Content -Path (Join-Path $txn6s.quarantinePath 'package.json') -Value '{"v":"tampered6s"}' -Encoding utf8
    $txn6s.phase = 'rolling-back'
    Write-TextAtomic -Path $txn6s.recordPath -Text ((ConvertTo-CanonicalJson -Value $txn6s) + "`n")
    $staleQuarantinePlan = Get-AutoUpgradeRecoveryPlan -Record $txn6s
    Assert-Equal 'manual' $staleQuarantinePlan.action 'recovery: stale quarantine is manual'
    $staleQuarantineError = $null
    try { Invoke-RollbackTransaction -Record $txn6s -JournalPath $journal } catch { $staleQuarantineError = $_.Exception.Message }
    Assert-True ($null -ne $staleQuarantineError) 'recovery: stale quarantine restore is refused'
    Assert-True (-not (Test-Path -LiteralPath $live6s)) 'recovery: stale quarantine performs zero live move'
    Assert-True (Test-Path -LiteralPath $txn6s.quarantinePath) 'recovery: stale quarantine evidence is retained'

    $legacy6s = [ordered]@{}
    foreach ($key in $txn6s.Keys) { $legacy6s[$key] = $txn6s[$key] }
    foreach ($field in @('baseOwnershipFingerprint', 'candidateOwnershipFingerprint')) {
        if ($legacy6s.Contains($field)) { $legacy6s.Remove($field) }
    }
    $legacyPlan = Get-AutoUpgradeRecoveryPlan -Record $legacy6s
    Assert-Equal 'manual' $legacyPlan.action 'recovery: legacy fingerprints never auto-restore'

    # ------------------------------------------------------------ interrupted after second rename
    $live7 = Join-Path $tmp 'home7\profiles\demo7'
    $cand7 = Join-Path $data 'shadow\demo7-1\profiles\demo7'
    New-Item -ItemType Directory -Force -Path $live7, $cand7 | Out-Null
    Set-Content -Path (Join-Path $live7 'package.json') -Value '{"v":"live7"}' -Encoding utf8
    Set-Content -Path (Join-Path $cand7 'package.json') -Value '{"v":"cand7"}' -Encoding utf8
    $txn7 = New-AutoUpgradeTransaction -DataDir $data -Profile 'demo7' -LivePath $live7 -CandidatePath $cand7 -Now '2026-10-18T23:30:00+08:00'
    $txn7 = Set-VerifiedFixture -Record $txn7
    $txn7.phase = 'promoting'
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $txn7.quarantinePath) | Out-Null
    [System.IO.Directory]::Move($live7, $txn7.quarantinePath)
    [System.IO.Directory]::Move($cand7, $live7)
    $secondRenameError = $null
    try { Invoke-RollbackTransaction -Record $txn7 -JournalPath $journal } catch { $secondRenameError = $_.Exception.Message }
    Assert-Equal $null $secondRenameError 'recovery: interrupted after second rename is recoverable'
    Assert-Equal 'rolled-back' $txn7.phase 'recovery: second-rename phase'
    Assert-File (Join-Path $live7 'package.json') '{"v":"live7"}' 'recovery: second-rename restores original'
    Assert-True (-not (Test-Path $txn7.quarantinePath)) 'recovery: second-rename quarantine consumed'
    Assert-True (Test-Path -LiteralPath (Join-Path (Split-Path -Parent $txn7.quarantinePath) 'discarded') -PathType Container) 'recovery: activated candidate kept as stable discarded evidence'

    # ------------------------------------------------------------ interrupted rollback after the first rename
    $live9 = Join-Path $tmp 'home9\profiles\demo9'
    $cand9 = Join-Path $data 'shadow\demo9-1\profiles\demo9'
    New-Item -ItemType Directory -Force -Path $live9, $cand9 | Out-Null
    Set-Content -Path (Join-Path $live9 'package.json') -Value '{"v":"orig9"}' -Encoding utf8
    Set-Content -Path (Join-Path $cand9 'package.json') -Value '{"v":"cand9"}' -Encoding utf8
    $txn9 = New-AutoUpgradeTransaction -DataDir $data -Profile 'demo9' -LivePath $live9 -CandidatePath $cand9 -Now '2026-10-18T23:40:00+08:00'
    $txn9 = Set-VerifiedFixture -Record $txn9
    Invoke-Promote -Record $txn9 -JournalPath $journal
    $discarded9 = $txn9.discardedPath
    [System.IO.Directory]::Move($live9, $discarded9)
    $txn9.phase = 'rolling-back'
    Write-TextAtomic -Path $txn9.recordPath -Text ((ConvertTo-CanonicalJson -Value $txn9) + "`n")
    $rollbackCrash1 = $null
    try { Invoke-RollbackTransaction -Record $txn9 -JournalPath $journal } catch { $rollbackCrash1 = $_.Exception.Message }
    Assert-Equal $null $rollbackCrash1 'rollback-crash: first-rename interruption recovers'
    Assert-Equal 'rolled-back' $txn9.phase 'rollback-crash: first-rename interruption converges'
    Assert-File (Join-Path $live9 'package.json') '{"v":"orig9"}' 'rollback-crash: original is back at live'
    Assert-File (Join-Path $discarded9 'package.json') '{"v":"cand9"}' 'rollback-crash: candidate remains as stable discarded evidence'

    # ------------------------------------------------------------ interrupted rollback after the last rename
    $live10 = Join-Path $tmp 'home10\profiles\demo10'
    $cand10 = Join-Path $data 'shadow\demo10-1\profiles\demo10'
    New-Item -ItemType Directory -Force -Path $live10, $cand10 | Out-Null
    Set-Content -Path (Join-Path $live10 'package.json') -Value '{"v":"orig10"}' -Encoding utf8
    Set-Content -Path (Join-Path $cand10 'package.json') -Value '{"v":"cand10"}' -Encoding utf8
    $txn10 = New-AutoUpgradeTransaction -DataDir $data -Profile 'demo10' -LivePath $live10 -CandidatePath $cand10 -Now '2026-10-18T23:45:00+08:00'
    $txn10 = Set-VerifiedFixture -Record $txn10
    Invoke-Promote -Record $txn10 -JournalPath $journal
    $discarded10 = $txn10.discardedPath
    [System.IO.Directory]::Move($live10, $discarded10)
    [System.IO.Directory]::Move($txn10.quarantinePath, $live10)
    $txn10.phase = 'rolling-back'
    Write-TextAtomic -Path $txn10.recordPath -Text ((ConvertTo-CanonicalJson -Value $txn10) + "`n")
    $reloaded10 = Read-TransactionRecord -Path $txn10.recordPath
    $rollbackCrash2 = $null
    try { Invoke-RollbackTransaction -Record $reloaded10 -JournalPath $journal } catch { $rollbackCrash2 = $_.Exception.Message }
    Assert-Equal $null $rollbackCrash2 'rollback-crash: last-rename interruption converges from disk'
    Assert-Equal 'rolled-back' $reloaded10.phase 'rollback-crash: last-rename interruption is not manual'
    Assert-File (Join-Path $live10 'package.json') '{"v":"orig10"}' 'rollback-crash: original remains live'
    Assert-File (Join-Path $discarded10 'package.json') '{"v":"cand10"}' 'rollback-crash: candidate evidence retained'

    # ------------------------------------------------------------ activation persisted after a transient write failure
    $live8 = Join-Path $tmp 'home8\profiles\demo8'
    $cand8 = Join-Path $data 'shadow\demo8-1\profiles\demo8'
    New-Item -ItemType Directory -Force -Path $live8, $cand8 | Out-Null
    Set-Content -Path (Join-Path $live8 'package.json') -Value '{"v":"live8"}' -Encoding utf8
    Set-Content -Path (Join-Path $cand8 'package.json') -Value '{"v":"cand8"}' -Encoding utf8
    $txn8 = New-AutoUpgradeTransaction -DataDir $data -Profile 'demo8' -LivePath $live8 -CandidatePath $cand8 -Now '2026-10-18T23:35:00+08:00'
    $txn8 = Set-VerifiedFixture -Record $txn8
    & $txnModule {
        $script:OriginalSaveRecord = (Get-Command Save-Record).ScriptBlock
        $script:FailPromotedOnce = $true
        function script:Save-Record {
            param($Record)
            if ($Record.phase -eq 'promoted' -and $script:FailPromotedOnce) {
                $script:FailPromotedOnce = $false
                throw 'injected promoted-save failure'
            }
            & $script:OriginalSaveRecord $Record
        }
    }
    $activationError = $null
    try { Invoke-Promote -Record $txn8 -JournalPath $journal } catch { $activationError = $_.Exception.Message }
    & $txnModule { Set-Item function:Save-Record -Value $script:OriginalSaveRecord }
    Assert-True ($null -ne $activationError) 'activation: persistence failure is reported'
    Assert-True ($txn8.phase -ne 'rolled-back') 'activation: a live candidate is never labelled rolled-back'
    Assert-File (Join-Path $live8 'package.json') '{"v":"cand8"}' 'activation: candidate remains live after persistence failure'
    $persisted8 = Get-Content -LiteralPath $txn8.recordPath -Raw | ConvertFrom-Json
    Assert-Equal 'promoted' $persisted8.phase 'activation: durable state converges to promoted'

    # ------------------------------------------------------------ rollback persistence never widens the live gap
    foreach ($failureKind in @('save', 'journal')) {
        $live11 = Join-Path $tmp "home11-$failureKind\profiles\demo11"
        $cand11 = Join-Path $data "shadow\demo11-$failureKind\profiles\demo11"
        New-Item -ItemType Directory -Force -Path $live11, $cand11 | Out-Null
        Set-Content -Path (Join-Path $live11 'package.json') -Value '{"v":"orig11"}' -Encoding utf8
        Set-Content -Path (Join-Path $cand11 'package.json') -Value ('{"v":"cand11-' + $failureKind + '"}') -Encoding utf8
        $txn11 = New-AutoUpgradeTransaction -DataDir $data -Profile 'demo11' -LivePath $live11 -CandidatePath $cand11 -Now '2026-10-18T23:50:00+08:00'
        $txn11 = Set-VerifiedFixture -Record $txn11
        Invoke-Promote -Record $txn11 -JournalPath $journal
        $persistenceRollbackError = $null
        Invoke-WithPersistenceFailure -Kind $failureKind -Action {
            try { Invoke-RollbackTransaction -Record $txn11 -JournalPath $journal } catch { $script:rollbackPersistenceError = $_.Exception.Message }
        }
        $persistenceRollbackError = $script:rollbackPersistenceError
        Assert-True ($null -ne $persistenceRollbackError) "rollback-persist-${failureKind}: failure is reported"
        Assert-Match $persistenceRollbackError 'persistence failed' "rollback-persist-${failureKind}: error names persistence"
        Assert-File (Join-Path $live11 'package.json') '{"v":"orig11"}' "rollback-persist-${failureKind}: live is restored before failing"
        Assert-True (-not (Test-Path -LiteralPath $txn11.quarantinePath)) "rollback-persist-${failureKind}: quarantine is consumed"
        Assert-File (Join-Path $txn11.discardedPath 'package.json') ('{"v":"cand11-' + $failureKind + '"}') "rollback-persist-${failureKind}: candidate evidence retained"
        Remove-Variable rollbackPersistenceError -Scope Script -ErrorAction SilentlyContinue
    }

    # ------------------------------------------------------------ journal
    $read = Read-Journal -Path $journal
    Assert-True ($read.entries.Count -ge 10) "journal: entries recorded ($($read.entries.Count))"
    Assert-Equal 0 $read.corrupted 'journal: no corruption'
    $ops = $read.entries | ForEach-Object { $_.op }
    Assert-True ($ops -contains 'promote.quarantine') 'journal: quarantine step'
    Assert-True ($ops -contains 'promote.activate') 'journal: activate step'
    Assert-True ($ops -contains 'rollback.restore') 'journal: rollback step'
} finally {
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL transaction: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS transaction: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
