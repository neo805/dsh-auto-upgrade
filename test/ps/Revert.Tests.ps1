# Committed-revert as an independent reverse transaction.
# Run: pwsh -File test/ps/Revert.Tests.ps1

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

$root = Join-Path $PSScriptRoot '..\..'
$coreModule = Join-Path $root 'scripts\lib\AutoUpgrade.Core.psm1'
$artifactModule = Join-Path $root 'scripts\lib\AutoUpgrade.Artifacts.psm1'
$transactionModule = Join-Path $root 'scripts\lib\AutoUpgrade.Transaction.psm1'
$verifyScript = Join-Path $root 'scripts\Invoke-AutoUpgradeVerify.ps1'
$switchScript = Join-Path $root 'scripts\Invoke-AutoUpgradeSwitch.ps1'
$restoreScript = Join-Path $root 'scripts\Restore-AutoUpgrade.ps1'
$revertScript = Join-Path $root 'scripts\Invoke-AutoUpgradeRevert.ps1'
$stub = Join-Path $PSScriptRoot '..\fixtures\fake-host\bin\dsh.cmd'

Import-Module $coreModule -Force
Import-Module $artifactModule -Force
Import-Module $transactionModule -Force
. (Join-Path $PSScriptRoot 'ToolEvidenceFixture.ps1')

function New-RevertScenario {
    param([string]$Name)
    $base = Join-Path $tmp $Name
    $homeDir = Join-Path $base 'home'
    $live = Join-Path $homeDir 'profiles\demo'
    $candidate = Join-Path $base 'candidate'
    New-Item -ItemType Directory -Force -Path $live, (Join-Path $candidate 'node_modules\demo-plugin') | Out-Null
    Set-Content -LiteralPath (Join-Path $live 'package.json') -Value '{"name":"demo","dependencies":{"demo-plugin":"1.0.0"}}' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $live 'cordis.patch.yml') -Value '- insert: []' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $candidate 'package.json') -Value '{"name":"demo","dependencies":{"demo-plugin":"1.1.0"}}' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $candidate 'node_modules\demo-plugin\package.json') -Value '{"name":"demo-plugin","version":"1.1.0"}' -Encoding utf8
    $toolEvidence = New-TestToolAbEvidence -DshHome $homeDir -LivePath $live -CandidatePath $candidate -Name "revert-$Name"
    return [pscustomobject]@{
        base = $base; home = $homeDir; live = $live; candidate = $candidate; toolEvidence = $toolEvidence
    }
}

function Complete-CommittedUpgrade {
    param($Scenario)
    $v = Invoke-ToolEvidenceScript -ToolEvidence $Scenario.toolEvidence -Name "revert-$(Split-Path -Leaf $Scenario.base)-source-verify" `
        -Arguments @($verifyScript, '-DshHome', $Scenario.home, '-Profile', 'demo', '-Plugin', 'demo-plugin', '-Spec', '1.1.0', '-SkipInstall', '-CandidatePath', $Scenario.candidate, '-DshCommand', $stub, '-BootSettleSeconds', '0', '-BootTimeoutMs', '20000')
    $vj = $v.json | ConvertFrom-Json
    if ($v.code -ne 0) { throw "verify failed: $($v.text)" }
    $c = Invoke-ToolEvidenceScript -ToolEvidence $Scenario.toolEvidence -Name "revert-$(Split-Path -Leaf $Scenario.base)-source-postcheck" `
        -Arguments @($switchScript, '-DshHome', $Scenario.home, '-TxnId', $vj.txnId, '-Confirm', '-Postcheck', '-DshCommand', $stub)
    if ($c.code -ne 0) { throw "confirm/postcheck failed: $($c.text)" }
    $m = Invoke-Script @($switchScript, '-DshHome', $Scenario.home, '-TxnId', $vj.txnId, '-Commit', '-DshCommand', $stub)
    if ($m.code -ne 0) { throw "commit failed: $($m.text)" }
    $record = Read-TransactionRecord -Path (Join-Path $Scenario.home "auto-upgrade\tx\$($vj.txnId).json")
    return [pscustomobject]@{ TxnId = $vj.txnId; Record = $record }
}

function Get-RecordFor {
    param($Scenario, [string]$TxnId)
    return Read-TransactionRecord -Path (Join-Path $Scenario.home "auto-upgrade\tx\$TxnId.json")
}

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-revert-' + [guid]::NewGuid().ToString('n'))
$savedNoMarker = $env:FAKE_BOOT_NO_MARKER
try {
    # ------------------------------------------------------------ dry-run validates without creating T2
    $main = New-RevertScenario -Name 'main'
    $upgrade = Complete-CommittedUpgrade -Scenario $main
    Assert-Equal 'committed' $upgrade.Record.phase 'revert: source upgrade is committed'
    $restoreCommitted = Invoke-Script @($restoreScript, '-DshHome', $main.home, '-TxnId', $upgrade.TxnId)
    Assert-Equal 2 $restoreCommitted.code 'revert-guidance: Restore still refuses a committed source'
    $restoreCommittedJson = $restoreCommitted.json | ConvertFrom-Json
    Assert-Match $restoreCommittedJson.error 'Invoke-AutoUpgradeRevert\.ps1' 'revert-guidance: committed restore points to the independent Revert entry'
    Assert-True ($restoreCommittedJson.error -notmatch 'snapshot') 'revert-guidance: unsupported snapshot replay is not recommended'
    $sourceRecordPath = $upgrade.Record.recordPath
    $sourceHash = (Get-FileHash -LiteralPath $sourceRecordPath -Algorithm SHA256).Hash
    $txDir = Join-Path $main.home 'auto-upgrade\tx'
    $txCount = @(Get-ChildItem -LiteralPath $txDir -File -Filter '*.json').Count
    $dry = Invoke-Script @($revertScript, '-DshHome', $main.home, '-TxnId', $upgrade.TxnId, '-DryRun')
    Assert-Equal 0 $dry.code 'revert: source dry-run succeeds'
    $dryj = $dry.json | ConvertFrom-Json
    Assert-True ([bool]$dryj.canExecute) 'revert: source is executable'
    Assert-Equal $upgrade.TxnId $dryj.sourceTxnId 'revert: dry-run names the source transaction'
    Assert-Equal $txCount @(Get-ChildItem -LiteralPath $txDir -File -Filter '*.json').Count 'revert: dry-run creates no T2'
    Assert-Equal $sourceHash (Get-FileHash -LiteralPath $sourceRecordPath -Algorithm SHA256).Hash 'revert: dry-run leaves T1 unchanged'
    Assert-Match (Get-Content -LiteralPath (Join-Path $main.live 'package.json') -Raw) '1\.1\.0' 'revert: dry-run leaves live on the new version'

    # ------------------------------------------------------------ confirm creates an independent verified T2
    $revertToolEvidence = New-TestToolAbEvidence -DshHome $main.home -LivePath $main.live `
        -CandidatePath $upgrade.Record.quarantinePath -Name 'revert-t2-pre-change'
    $create = Invoke-ToolEvidenceScript -ToolEvidence $revertToolEvidence -Name 'revert-t2-verify' `
        -Arguments @($revertScript, '-DshHome', $main.home, '-TxnId', $upgrade.TxnId, '-Confirm')
    Assert-Equal 0 $create.code ("revert: T2 creation succeeds ()")
    $created = $create.json | ConvertFrom-Json
    Assert-True (-not [string]::IsNullOrWhiteSpace([string]$created.txnId)) 'revert: T2 id is returned'
    Assert-Equal 'verified' $created.phase 'revert: T2 is verified for promotion'
    Assert-True ($created.txnId -ne $upgrade.TxnId) 'revert: T2 has an independent id'
    Assert-Equal $sourceHash (Get-FileHash -LiteralPath $sourceRecordPath -Algorithm SHA256).Hash 'revert: T1 record remains byte-identical'
    $t2 = Get-RecordFor -Scenario $main -TxnId $created.txnId
    Assert-Equal 'revert' $t2.kind 'revert: T2 kind is revert'
    Assert-Equal $upgrade.TxnId $t2.revertOf 'revert: T2 links to T1'
    Assert-Equal $upgrade.Record.quarantinePath $t2.candidatePath 'revert: T1 original is the T2 candidate source'
    Assert-Equal $upgrade.TxnId ([string]$t2.revertSource.sourceTxnId) 'revert: T2 records the source transaction'
    Assert-Match ([string]$t2.revertSource.sourceContentFingerprint) '^[0-9a-f]{64}$' 'revert: T2 freezes the old content'
    Assert-Equal $created.txnId (Get-AutoUpgradeState -DshHome $main.home).activeTransaction 'revert: T2 owns the active pointer'
    Assert-Match (Get-Content -LiteralPath (Join-Path $main.live 'package.json') -Raw) '1\.1\.0' 'revert: T2 creation does not touch live'

    # ------------------------------------------------------------ revert provenance is part of the report contract
    $createdRecord = Get-RecordFor -Scenario $main -TxnId $created.txnId
    $createdReport = Get-JsonFile -Path (Join-Path $main.home ("auto-upgrade\reports\" + (Split-Path -Leaf ([string]$created.reportJson))))
    $validProblems = @(Get-AutoUpgradeVerificationEvidenceProblems -Record $createdRecord -Report $createdReport)
    Assert-Equal 0 $validProblems.Count 'revert-provenance: valid report matches T2'
    $wrongMode = [ordered]@{}
    foreach ($key in $createdReport.Keys) { $wrongMode[$key] = $createdReport[$key] }
    $wrongMode['mode'] = 'verify'
    $wrongModeProblems = @(Get-AutoUpgradeVerificationEvidenceProblems -Record $createdRecord -Report $wrongMode)
    Assert-True ($wrongModeProblems.Count -gt 0) 'revert-provenance: verify-mode report is refused for T2'
    Assert-Match ($wrongModeProblems -join ';') 'mode' 'revert-provenance: wrong mode is named'
    $wrongSource = [ordered]@{}
    foreach ($key in $createdReport.Keys) { $wrongSource[$key] = $createdReport[$key] }
    $wrongSource['sourceTxnId'] = 'some-other-source'
    $wrongSourceProblems = @(Get-AutoUpgradeVerificationEvidenceProblems -Record $createdRecord -Report $wrongSource)
    Assert-True ($wrongSourceProblems.Count -gt 0) 'revert-provenance: wrong source is refused'
    Assert-Match ($wrongSourceProblems -join ';') 'source' 'revert-provenance: wrong source is named'
    $wrongRecord = [ordered]@{}
    foreach ($key in $createdRecord.Keys) { $wrongRecord[$key] = $createdRecord[$key] }
    $wrongRevertSource = [ordered]@{}
    foreach ($key in $createdRecord.revertSource.Keys) { $wrongRevertSource[$key] = $createdRecord.revertSource[$key] }
    $wrongRevertSource['sourceTxnId'] = 'some-other-source'
    $wrongRecord['revertSource'] = $wrongRevertSource
    $wrongRecordProblems = @(Get-AutoUpgradeVerificationEvidenceProblems -Record $wrongRecord -Report $createdReport)
    Assert-True ($wrongRecordProblems.Count -gt 0) 'revert-provenance: manifest source mismatch is refused'
    Assert-Match ($wrongRecordProblems -join ';') 'revertSource|revertOf|source' 'revert-provenance: manifest mismatch is named'

    $t2Dry = Invoke-Script @($switchScript, '-DshHome', $main.home, '-TxnId', $created.txnId, '-DryRun')
    Assert-Equal 0 $t2Dry.code 'revert: T2 promotion preview succeeds'
    $t2Confirm = Invoke-ToolEvidenceScript -ToolEvidence $revertToolEvidence -Name 'revert-t2-promote' `
        -Arguments @($switchScript, '-DshHome', $main.home, '-TxnId', $created.txnId, '-Confirm', '-DshCommand', $stub)
    Assert-Equal 0 $t2Confirm.code 'revert: T2 promotion succeeds'
    Assert-Match (Get-Content -LiteralPath (Join-Path $main.live 'package.json') -Raw) '1\.0\.0' 'revert: live returns to the old version'
    Assert-True (-not (Test-Path -LiteralPath $upgrade.Record.quarantinePath)) 'revert: T1 original is consumed by T2'
    $t2AfterPromote = Get-RecordFor -Scenario $main -TxnId $created.txnId
    Assert-True (Test-Path -LiteralPath $t2AfterPromote.quarantinePath) 'revert: T2 quarantines the previous new version'
    Assert-Match (Get-Content -LiteralPath (Join-Path $t2AfterPromote.quarantinePath 'package.json') -Raw) '1\.1\.0' 'revert: T2 quarantine holds the redo source'
    $t2Post = Invoke-ToolEvidenceScript -ToolEvidence $revertToolEvidence -Name 'revert-t2-postcheck' `
        -Arguments @($switchScript, '-DshHome', $main.home, '-TxnId', $created.txnId, '-Postcheck', '-DshCommand', $stub)
    Assert-Equal 0 $t2Post.code 'revert: reverted live passes Postcheck'
    $t2Commit = Invoke-Script @($switchScript, '-DshHome', $main.home, '-TxnId', $created.txnId, '-Commit', '-DshCommand', $stub)
    Assert-Equal 0 $t2Commit.code 'revert: T2 commits after health evidence'
    Assert-Equal 'committed' (Get-RecordFor -Scenario $main -TxnId $created.txnId).phase 'revert: T2 is committed'
    Assert-Equal 'committed' (Get-RecordFor -Scenario $main -TxnId $upgrade.TxnId).phase 'revert: T1 remains committed history'

    # ------------------------------------------------------------ failed T2 health restores the new version
    $failure = New-RevertScenario -Name 'failure'
    $fUpgrade = Complete-CommittedUpgrade -Scenario $failure
    $fToolEvidence = New-TestToolAbEvidence -DshHome $failure.home -LivePath $failure.live `
        -CandidatePath $fUpgrade.Record.quarantinePath -Name 'revert-failed-health-t2'
    $fCreate = Invoke-ToolEvidenceScript -ToolEvidence $fToolEvidence -Name 'revert-failed-health-t2-verify' `
        -Arguments @($revertScript, '-DshHome', $failure.home, '-TxnId', $fUpgrade.TxnId, '-Confirm')
    $fCreated = $fCreate.json | ConvertFrom-Json
    Assert-Equal 0 $fCreate.code 'revert-fail: T2 creation succeeds'
    $env:FAKE_BOOT_NO_MARKER = '1'
    $fPromote = Invoke-ToolEvidenceScript -ToolEvidence $fToolEvidence -Name 'revert-failed-health-postcheck' `
        -Arguments @($switchScript, '-DshHome', $failure.home, '-TxnId', $fCreated.txnId, '-Confirm', '-Postcheck', '-DshCommand', $stub)
    Remove-Item Env:FAKE_BOOT_NO_MARKER -ErrorAction SilentlyContinue
    Assert-Equal 2 $fPromote.code 'revert-fail: failed revert Postcheck returns failure'
    Assert-Equal 'rolled-back' (Get-RecordFor -Scenario $failure -TxnId $fCreated.txnId).phase 'revert-fail: T2 rolls back'
    Assert-Match (Get-Content -LiteralPath (Join-Path $failure.live 'package.json') -Raw) '1\.1\.0' 'revert-fail: live is restored to the new version'
    Assert-Equal 2 @((Get-RecordFor -Scenario $failure -TxnId $fCreated.txnId).attestations).Count 'revert-fail: candidate and restored-base health evidence are retained'

    # ------------------------------------------------------------ source proof and T2 freeze are one decision
    # Inject only into a copied executor: mutate the filesystem after source proof and before
    # the corresponding T2 fingerprint is frozen. Production code must remain hook-free.
    $injectedRoot = Join-Path $tmp 'revert-window-scripts'
    Copy-Item -LiteralPath (Join-Path $root 'scripts') -Destination $injectedRoot -Recurse
    $injectedTransaction = Join-Path $injectedRoot 'lib\AutoUpgrade.Transaction.psm1'
    $transactionText = [System.IO.File]::ReadAllText($injectedTransaction)
    $liveProofAnchor = @'
    if ($problems.Count -gt 0) {
        throw "revert source is not valid: $($problems -join '; ')"
    }
    $targetKind = Get-AutoUpgradeRecordTargetKind -Record $SourceRecord
'@
    $candidateFreezeAnchor = @'
        $record = Set-AutoUpgradeCandidateFingerprint -Record $record
'@
    if (-not $transactionText.Contains($liveProofAnchor) -or -not $transactionText.Contains($candidateFreezeAnchor)) {
        throw 'revert-window injection could not find a construction anchor'
    }
    $liveHook = @'
    if ($problems.Count -gt 0) {
        throw "revert source is not valid: $($problems -join '; ')"
    }
    if ($env:AU_TEST_REVERT_MUTATE_LIVE) {
        Set-Content -LiteralPath (Join-Path ([string]$SourceRecord.livePath) 'package.json') -Value $env:AU_TEST_REVERT_MUTATE_LIVE -Encoding utf8
        Remove-Item Env:AU_TEST_REVERT_MUTATE_LIVE -ErrorAction SilentlyContinue
    }
    $targetKind = Get-AutoUpgradeRecordTargetKind -Record $SourceRecord
'@
    $candidateHook = @'
        if ($env:AU_TEST_REVERT_MUTATE_CANDIDATE) {
            Set-Content -LiteralPath (Join-Path ([string]$SourceRecord.quarantinePath) 'package.json') -Value $env:AU_TEST_REVERT_MUTATE_CANDIDATE -Encoding utf8
            Remove-Item Env:AU_TEST_REVERT_MUTATE_CANDIDATE -ErrorAction SilentlyContinue
        }
        $record = Set-AutoUpgradeCandidateFingerprint -Record $record
'@
    $transactionText = $transactionText.Replace($liveProofAnchor, $liveHook).Replace($candidateFreezeAnchor, $candidateHook)
    [System.IO.File]::WriteAllText($injectedTransaction, $transactionText)
    $injectedRevert = Join-Path $injectedRoot 'Invoke-AutoUpgradeRevert.ps1'

    $liveWindow = New-RevertScenario -Name 'live-window'
    $liveSource = Complete-CommittedUpgrade -Scenario $liveWindow
    $liveSourceBytes = Get-Content -LiteralPath $liveSource.Record.recordPath -Raw
    $env:AU_TEST_REVERT_MUTATE_LIVE = '{"name":"demo","dependencies":{"demo-plugin":"9.9.9"}}'
    $liveWindowRun = Invoke-Script @($injectedRevert, '-DshHome', $liveWindow.home, '-TxnId', $liveSource.TxnId, '-Confirm')
    Remove-Item Env:AU_TEST_REVERT_MUTATE_LIVE -ErrorAction SilentlyContinue
    $liveWindowJson = $liveWindowRun.json | ConvertFrom-Json
    Assert-Equal 2 $liveWindowRun.code 'revert-window/live: drift after source proof is refused'
    Assert-Equal 'aborted' ([string]$liveWindowJson.phase) 'revert-window/live: T2 draft converges to aborted'
    Assert-True (Test-Path -LiteralPath (Join-Path $liveWindow.home 'profiles\demo')) 'revert-window/live: constructor performs no directory move'
    Assert-Equal $liveSourceBytes (Get-Content -LiteralPath $liveSource.Record.recordPath -Raw) 'revert-window/live: T1 record bytes remain unchanged'

    $candidateWindow = New-RevertScenario -Name 'candidate-window'
    $candidateSource = Complete-CommittedUpgrade -Scenario $candidateWindow
    $candidateSourceBytes = Get-Content -LiteralPath $candidateSource.Record.recordPath -Raw
    $env:AU_TEST_REVERT_MUTATE_CANDIDATE = '{"name":"demo","dependencies":{"demo-plugin":"8.8.8"}}'
    $candidateWindowRun = Invoke-Script @($injectedRevert, '-DshHome', $candidateWindow.home, '-TxnId', $candidateSource.TxnId, '-Confirm')
    Remove-Item Env:AU_TEST_REVERT_MUTATE_CANDIDATE -ErrorAction SilentlyContinue
    $candidateWindowJson = $candidateWindowRun.json | ConvertFrom-Json
    Assert-Equal 2 $candidateWindowRun.code 'revert-window/candidate: quarantine drift is refused'
    Assert-Equal 'aborted' ([string]$candidateWindowJson.phase) 'revert-window/candidate: T2 draft converges to aborted'
    Assert-True (Test-Path -LiteralPath $candidateSource.Record.quarantinePath) 'revert-window/candidate: original quarantine is preserved'
    Assert-Equal $candidateSourceBytes (Get-Content -LiteralPath $candidateSource.Record.recordPath -Raw) 'revert-window/candidate: T1 record bytes remain unchanged'

    # ------------------------------------------------------------ post-finalization failure keeps a recoverable T2
    $finalize = New-RevertScenario -Name 'finalize'
    $zUpgrade = Complete-CommittedUpgrade -Scenario $finalize
    $finalizeEntry = Join-Path $finalize.home 'AUTO-UPGRADE-START-HERE.md'
    New-Item -ItemType Directory -Force -Path "$finalizeEntry.tmp" | Out-Null
    $zToolEvidence = New-TestToolAbEvidence -DshHome $finalize.home -LivePath $finalize.live `
        -CandidatePath $zUpgrade.Record.quarantinePath -Name 'revert-finalize-t2'
    $fFinalize = Invoke-ToolEvidenceScript -ToolEvidence $zToolEvidence -Name 'revert-finalize-t2-verify' `
        -Arguments @($revertScript, '-DshHome', $finalize.home, '-TxnId', $zUpgrade.TxnId, '-Confirm')
    Assert-Equal 1 $fFinalize.code 'revert-finalize: entry write failure is reported'
    $finalizeJson = $fFinalize.json | ConvertFrom-Json
    Assert-True (-not [string]::IsNullOrWhiteSpace([string]$finalizeJson.txnId)) 'revert-finalize: failed T2 id is still returned'
    $finalizeRecord = Get-RecordFor -Scenario $finalize -TxnId $finalizeJson.txnId
    Assert-Equal 'verified' $finalizeRecord.phase 'revert-finalize: verified T2 is preserved for recovery'
    Assert-Equal $finalizeJson.txnId (Get-AutoUpgradeState -DshHome $finalize.home).activeTransaction 'revert-finalize: active owner points at the preserved T2'
    Assert-True ([bool]$finalizeJson.changed) 'revert-finalize: changed reflects the persisted T2'
    Assert-True (-not [string]::IsNullOrWhiteSpace([string]$finalizeJson.next)) 'revert-finalize: recovery next command is provided'
    Assert-Match $finalizeJson.next 'Switch|Restore' 'revert-finalize: next points to a recovery entry'

    # ------------------------------------------------------------ construction failure keeps the aborted T2 discoverable
    $construction = New-RevertScenario -Name 'construction'
    $cUpgrade = Complete-CommittedUpgrade -Scenario $construction
    $t1Bytes = Get-Content -LiteralPath $cUpgrade.Record.recordPath -Raw
    $blockedCandidateFile = Join-Path $cUpgrade.Record.quarantinePath 'payload.bin'
    Set-Content -LiteralPath $blockedCandidateFile -Value 'locked candidate content' -Encoding utf8
    $candidateLock = [System.IO.File]::Open($blockedCandidateFile, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
    try {
        $constructionRun = Invoke-Script @($revertScript, '-DshHome', $construction.home, '-TxnId', $cUpgrade.TxnId, '-Confirm')
    } finally {
        $candidateLock.Dispose()
    }
    $constructionJson = $constructionRun.json | ConvertFrom-Json
    Assert-Equal 2 $constructionRun.code 'revert-construction: candidate fingerprint failure is reported'
    Assert-True (-not [string]::IsNullOrWhiteSpace([string]$constructionJson.txnId)) 'revert-construction: the aborted T2 id is returned'
    Assert-True ([bool]$constructionJson.changed) 'revert-construction: changed reflects the persisted draft'
    $constructionRecord = Get-RecordFor -Scenario $construction -TxnId $constructionJson.txnId
    Assert-Equal 'aborted' ([string]$constructionRecord.phase) 'revert-construction: draft converges to aborted'
    Assert-Equal $t1Bytes (Get-Content -LiteralPath $cUpgrade.Record.recordPath -Raw) 'revert-construction: T1 record bytes are unchanged'
    Assert-Match (Get-Content -LiteralPath (Join-Path $construction.live 'package.json') -Raw) '1\.1\.0' 'revert-construction: live is untouched'

    # ------------------------------------------------------------ stale source is refused without creating T2
    $stale = New-RevertScenario -Name 'stale'
    $sUpgrade = Complete-CommittedUpgrade -Scenario $stale
    $staleOriginal = $sUpgrade.Record.quarantinePath
    Set-Content -LiteralPath (Join-Path $staleOriginal 'package.json') -Value '{"name":"demo","dependencies":{"demo-plugin":"9.9.9"}}' -Encoding utf8
    $beforeCount = @(Get-ChildItem -LiteralPath (Join-Path $stale.home 'auto-upgrade\tx') -File -Filter '*.json').Count
    $staleRun = Invoke-Script @($revertScript, '-DshHome', $stale.home, '-TxnId', $sUpgrade.TxnId, '-Confirm')
    Assert-Equal 2 $staleRun.code 'revert-stale: changed source is refused'
    Assert-Equal $beforeCount @(Get-ChildItem -LiteralPath (Join-Path $stale.home 'auto-upgrade\tx') -File -Filter '*.json').Count 'revert-stale: no T2 is created'
    Assert-Match (Get-Content -LiteralPath (Join-Path $stale.live 'package.json') -Raw) '1\.1\.0' 'revert-stale: live is untouched'
    Assert-Equal $null (Get-AutoUpgradeState -DshHome $stale.home).activeTransaction 'revert-stale: no stale owner is installed'
} finally {
    Remove-Item Env:AU_TEST_REVERT_MUTATE_LIVE -ErrorAction SilentlyContinue
    Remove-Item Env:AU_TEST_REVERT_MUTATE_CANDIDATE -ErrorAction SilentlyContinue
    if ($null -eq $savedNoMarker) { Remove-Item Env:FAKE_BOOT_NO_MARKER -ErrorAction SilentlyContinue } else { $env:FAKE_BOOT_NO_MARKER = $savedNoMarker }
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL revert: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS revert: $($script:Assertions) assertions" -ForegroundColor Green
exit 0