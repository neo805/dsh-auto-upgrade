# Single-active lifecycle and compatibility tests.
# Run: pwsh -File test/ps/Lifecycle.Tests.ps1

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

$root = Join-Path $PSScriptRoot '..\..'
$coreModule = Join-Path $root 'scripts\lib\AutoUpgrade.Core.psm1'
$artifactModule = Join-Path $root 'scripts\lib\AutoUpgrade.Artifacts.psm1'
$transactionModule = Join-Path $root 'scripts\lib\AutoUpgrade.Transaction.psm1'
$verifyScript = Join-Path $root 'scripts\Invoke-AutoUpgradeVerify.ps1'
$switchScript = Join-Path $root 'scripts\Invoke-AutoUpgradeSwitch.ps1'
$scanScript = Join-Path $root 'scripts\Invoke-AutoUpgradeScan.ps1'
$stub = Join-Path $PSScriptRoot '..\fixtures\fake-dsh.cmd'

Import-Module $coreModule -Force
Import-Module $artifactModule -Force
Import-Module $transactionModule -Force

function New-ProfileFixture {
    param([string]$Path, [string]$Version)
    New-Item -ItemType Directory -Force -Path $Path | Out-Null
    Set-Content -LiteralPath (Join-Path $Path 'package.json') -Value ('{"name":"demo","dependencies":{"demo-plugin":"' + $Version + '"}}') -Encoding utf8
    Set-Content -LiteralPath (Join-Path $Path 'cordis.patch.yml') -Value '- insert: []' -Encoding utf8
}

function Complete-TestVerification {
    param(
        [Parameter(Mandatory = $true)]$Record,
        [Parameter(Mandatory = $true)][string]$JournalPath
    )
    $Record = Set-AutoUpgradePhase -Record $Record -Phase 'staged' -JournalPath $JournalPath
    $Record = Set-AutoUpgradeCandidateFingerprint -Record $Record
    $report = [ordered]@{
        schemaVersion = 3; txnId = $Record.txnId; profile = $Record.profile
        gatePassed = $true; finalized = $true; evidenceComplete = $true
        readyToPromote = $true; verificationLevel = 'verified'
    }
    $dataRoot = Split-Path -Parent (Split-Path -Parent $Record.recordPath)
    $path = Join-Path $dataRoot "reports\$($Record.txnId)-evidence.json"
    Write-TextAtomic -Path $path -Text ((ConvertTo-CanonicalJson -Value $report) + "`n")
    return Complete-AutoUpgradeVerification -Record $Record -JournalPath $JournalPath `
        -ReadyToPromote $true -ReportPath $path -ReportHash (Get-FileHashHex -Path $path)
}

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-life-' + [guid]::NewGuid().ToString('n'))
try {
    # ------------------------------------------------------------ verify refuses an existing active transaction
    $home1 = Join-Path $tmp 'home1'
    $data1 = Join-Path $home1 'auto-upgrade'
    $live1 = Join-Path $home1 'profiles\demo'
    $candidate1 = Join-Path $data1 'shadow\EXISTING\home\profiles\demo'
    New-ProfileFixture -Path $live1 -Version '1.0.0'
    New-ProfileFixture -Path $candidate1 -Version '1.1.0'
    $journal1 = Join-Path $data1 'journal.jsonl'
    $existing = New-AutoUpgradeTransaction -DataDir $data1 -Profile 'demo' -LivePath $live1 `
        -CandidatePath $candidate1 -Now '2026-10-26T02:00:00+08:00' -TxnId 'EXISTING'
    $existing = Set-AutoUpgradePhase -Record $existing -Phase 'staged' -JournalPath $journal1
    $null = Set-AutoUpgradeActiveTransaction -DshHome $home1 -TxnId 'EXISTING'
    $entry1 = Set-AutoUpgradeEntryFile -DshHome $home1 -TxnId 'EXISTING' -Phase 'CANDIDATE（EXISTING）' `
        -Summary 'existing active transaction' -ProductionState '未动' -RecoveryCommand 'restore EXISTING' `
        -Evidence 'evidence' -Now '2026-10-26T02:00:01+08:00'
    Assert-True $entry1.written 'lifecycle: existing entry can be written'
    $entryHash = (Get-FileHash -LiteralPath (Join-Path $home1 'AUTO-UPGRADE-START-HERE.md') -Algorithm SHA256).Hash
    $journalHash = (Get-FileHash -LiteralPath $journal1 -Algorithm SHA256).Hash
    $txCountBefore = @(Get-ChildItem -LiteralPath (Join-Path $data1 'tx') -Filter '*.json').Count

    $blockedVerify = Invoke-Script @($verifyScript, '-DshHome', $home1, '-Profile', 'demo', '-Plugin', 'demo-plugin', '-Spec', '1.1.0', '-SkipInstall', '-CandidatePath', $candidate1, '-NoBoot', '-DshCommand', $stub)
    $bv = $blockedVerify.json | ConvertFrom-Json
    Assert-Equal 3 $blockedVerify.code 'lifecycle: verify refuses an existing non-terminal transaction'
    Assert-Equal 'transaction-active' $bv.status 'lifecycle: refusal has a structured status'
    Assert-Equal 'EXISTING' $bv.activeTransaction 'lifecycle: refusal names the current owner'
    Assert-Equal $txCountBefore @(Get-ChildItem -LiteralPath (Join-Path $data1 'tx') -Filter '*.json').Count 'lifecycle: refusal creates no transaction'
    Assert-Equal $entryHash (Get-FileHash -LiteralPath (Join-Path $home1 'AUTO-UPGRADE-START-HERE.md') -Algorithm SHA256).Hash 'lifecycle: refusal preserves entry'
    Assert-Equal $journalHash (Get-FileHash -LiteralPath $journal1 -Algorithm SHA256).Hash 'lifecycle: refusal writes no journal'
    Assert-Equal 'EXISTING' (Get-AutoUpgradeState -DshHome $home1).activeTransaction 'lifecycle: refusal preserves active owner'

    # ------------------------------------------------------------ old promoted transaction cannot mutate under a newer owner
    $home2 = Join-Path $tmp 'home2'
    $data2 = Join-Path $home2 'auto-upgrade'
    $live2 = Join-Path $home2 'profiles\demo'
    $candidateOld = Join-Path $data2 'shadow\T-OLD\home\profiles\demo'
    $candidateNew = Join-Path $data2 'shadow\T-NEW\home\profiles\demo'
    New-ProfileFixture -Path $live2 -Version '1.0.0'
    New-ProfileFixture -Path $candidateOld -Version '1.1.0'
    New-ProfileFixture -Path $candidateNew -Version '1.2.0'
    $journal2 = Join-Path $data2 'journal.jsonl'

    $old = New-AutoUpgradeTransaction -DataDir $data2 -Profile 'demo' -LivePath $live2 `
        -CandidatePath $candidateOld -Now '2026-10-26T02:10:00+08:00' -TxnId 'T-OLD'
    $old = Complete-TestVerification -Record $old -JournalPath $journal2
    Invoke-Promote -Record $old -JournalPath $journal2
    Assert-Equal 'promoted' $old.phase 'lifecycle: old transaction reaches promoted'

    $new = New-AutoUpgradeTransaction -DataDir $data2 -Profile 'demo' -LivePath $live2 `
        -CandidatePath $candidateNew -Now '2026-10-26T02:11:00+08:00' -TxnId 'T-NEW'
    $new = Set-AutoUpgradePhase -Record $new -Phase 'staged' -JournalPath $journal2
    $new = Set-AutoUpgradeCandidateFingerprint -Record $new
    $newReport = Join-Path $data2 "reports\T-NEW-evidence.json"
    $newEvidence = [ordered]@{
        schemaVersion = 3; txnId = 'T-NEW'; profile = 'demo'; gatePassed = $true
        finalized = $true; evidenceComplete = $true; readyToPromote = $true; verificationLevel = 'verified'
    }
    Write-TextAtomic -Path $newReport -Text ((ConvertTo-CanonicalJson -Value $newEvidence) + "`n")
    $new = Complete-AutoUpgradeVerification -Record $new -JournalPath $journal2 -ReadyToPromote $true `
        -ReportPath $newReport -ReportHash (Get-FileHashHex -Path $newReport)
    $null = Set-AutoUpgradeActiveTransaction -DshHome $home2 -TxnId 'T-NEW'
    $entry2 = Set-AutoUpgradeEntryFile -DshHome $home2 -TxnId 'T-NEW' -Phase 'VERIFIED（T-NEW）' `
        -Summary 'new owner' -ProductionState '未动' -RecoveryCommand 'restore T-NEW' `
        -Evidence 'evidence' -Now '2026-10-26T02:11:01+08:00'
    Assert-True $entry2.written 'lifecycle: new owner entry is written'

    $oldRecordPath = Join-Path $data2 'tx\T-OLD.json'
    $liveFile = Join-Path $live2 'package.json'
    $entry2Path = Join-Path $home2 'AUTO-UPGRADE-START-HERE.md'
    $oldRecordHash = (Get-FileHash -LiteralPath $oldRecordPath -Algorithm SHA256).Hash
    $liveHash = (Get-FileHash -LiteralPath $liveFile -Algorithm SHA256).Hash
    $entry2Hash = (Get-FileHash -LiteralPath $entry2Path -Algorithm SHA256).Hash
    $journal2Hash = (Get-FileHash -LiteralPath $journal2 -Algorithm SHA256).Hash

    $staleCommit = Invoke-Script @($switchScript, '-DshHome', $home2, '-TxnId', 'T-OLD', '-Commit')
    Assert-Equal 3 $staleCommit.code 'lifecycle: old Commit is refused while a newer owner exists'
    Assert-Equal $oldRecordHash (Get-FileHash -LiteralPath $oldRecordPath -Algorithm SHA256).Hash 'lifecycle: refused Commit does not rewrite old record'
    Assert-Equal $liveHash (Get-FileHash -LiteralPath $liveFile -Algorithm SHA256).Hash 'lifecycle: refused Commit does not touch live'
    Assert-Equal $entry2Hash (Get-FileHash -LiteralPath $entry2Path -Algorithm SHA256).Hash 'lifecycle: refused Commit preserves newer entry'
    Assert-Equal $journal2Hash (Get-FileHash -LiteralPath $journal2 -Algorithm SHA256).Hash 'lifecycle: refused Commit writes no journal'

    $staleRollback = Invoke-Script @($switchScript, '-DshHome', $home2, '-TxnId', 'T-OLD', '-Rollback')
    Assert-Equal 3 $staleRollback.code 'lifecycle: old Rollback is refused while a newer owner exists'
    Assert-Equal $oldRecordHash (Get-FileHash -LiteralPath $oldRecordPath -Algorithm SHA256).Hash 'lifecycle: refused Rollback does not rewrite old record'
    Assert-Equal $liveHash (Get-FileHash -LiteralPath $liveFile -Algorithm SHA256).Hash 'lifecycle: refused Rollback performs zero rename'
    Assert-Equal $entry2Hash (Get-FileHash -LiteralPath $entry2Path -Algorithm SHA256).Hash 'lifecycle: refused Rollback preserves newer entry'
    Assert-Equal $journal2Hash (Get-FileHash -LiteralPath $journal2 -Algorithm SHA256).Hash 'lifecycle: refused Rollback writes no journal'
    Assert-Equal 'T-NEW' (Get-AutoUpgradeState -DshHome $home2).activeTransaction 'lifecycle: newer owner remains active'

    # ------------------------------------------------------------ scan reports ambiguous active records without erasing the entry
    $scan = Invoke-Script @($scanScript, '-DshHome', $home2, '-Profiles', 'demo', '-NoSnapshot', '-DshCommand', $stub)
    $sj = $scan.json | ConvertFrom-Json
    Assert-Equal 0 $scan.code 'lifecycle: scan still completes in attention mode'
    Assert-Equal 'multiple-active-transactions' $sj.attention 'lifecycle: scan names ambiguous active records'
    Assert-Equal 'ATTENTION' $sj.phase 'lifecycle: scan phase is attention'
    Assert-Equal 'multiple-active-transactions' (Get-AutoUpgradeState -DshHome $home2).attention 'lifecycle: state records the ambiguity'
    Assert-Match (Get-Content -LiteralPath $entry2Path -Raw) 'T-NEW' 'lifecycle: scan preserves the existing owner entry'

    # ------------------------------------------------------------ v4 records remain readable and normalize to upgrade defaults
    $legacyPath = Join-Path $data2 'tx\LEGACY-V4.json'
    $legacy = [ordered]@{
        schemaVersion = 4; txnId = 'LEGACY-V4'; profile = 'demo'; phase = 'promoted'
        livePath = $live2; candidatePath = $candidateOld
        quarantinePath = (Join-Path $data2 'quarantine\LEGACY-V4\original')
        discardedPath = (Join-Path $data2 'quarantine\LEGACY-V4\discarded')
        recordPath = $legacyPath
    }
    Write-TextAtomic -Path $legacyPath -Text ((ConvertTo-CanonicalJson -Value $legacy) + "`n")
    $readLegacy = Read-TransactionRecord -Path $legacyPath
    Assert-Equal 4 $readLegacy.schemaVersion 'lifecycle: v4 schema is not silently rewritten'
    Assert-Equal 'upgrade' $readLegacy.kind 'lifecycle: v4 defaults kind=upgrade'
    Assert-Equal 0 @($readLegacy.attestations).Count 'lifecycle: v4 defaults to no attestations'
} finally {
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL lifecycle: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS lifecycle: $($script:Assertions) assertions" -ForegroundColor Green
exit 0