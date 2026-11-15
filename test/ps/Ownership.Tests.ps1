# Ownership, profile-boundary and fail-closed transaction tests.
# Run: pwsh -File test/ps/Ownership.Tests.ps1

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

$root = Join-Path $PSScriptRoot '..\..'
$coreModule = Join-Path $root 'scripts\lib\AutoUpgrade.Core.psm1'
$artifactModule = Join-Path $root 'scripts\lib\AutoUpgrade.Artifacts.psm1'
$txnModule = Join-Path $root 'scripts\lib\AutoUpgrade.Transaction.psm1'
Import-Module $coreModule -Force
Import-Module $artifactModule -Force
Import-Module $txnModule -Force

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-owner-' + [guid]::NewGuid().ToString('n'))
$data = Join-Path $tmp 'home\auto-upgrade'
$journal = Join-Path $data 'journal.jsonl'

function New-ProfileFixture {
    param([string]$Path, [string]$Version)
    New-Item -ItemType Directory -Force -Path $Path | Out-Null
    Set-Content -LiteralPath (Join-Path $Path 'package.json') -Value ('{"name":"demo","dependencies":{"demo-plugin":"' + $Version + '"}}') -Encoding utf8
}

function Save-RecordFixture {
    param($Record)
    Write-TextAtomic -Path $Record.recordPath -Text ((ConvertTo-CanonicalJson -Value $Record) + "`n")
}

try {
    # ------------------------------------------------------------ fingerprints
    $fpProfile = Join-Path $tmp 'fingerprint\profiles\demo'
    New-ProfileFixture -Path $fpProfile -Version '1.0.0'
    $fp1 = Get-ProfileManifestFingerprint -ProfilePath $fpProfile
    $fp2 = Get-ProfileManifestFingerprint -ProfilePath $fpProfile
    Assert-Match $fp1 '^[0-9a-f]{64}$' 'fingerprint: full sha256'
    Assert-Equal $fp1 $fp2 'fingerprint: stable for unchanged manifests'
    Set-Content -LiteralPath (Join-Path $fpProfile 'package.json') -Value '{"name":"demo","dependencies":{"demo-plugin":"1.1.0"}}' -Encoding utf8
    $fp3 = Get-ProfileManifestFingerprint -ProfilePath $fpProfile
    Assert-True ($fp1 -ne $fp3) 'fingerprint: content change changes the digest'
    $own1 = Get-ProfileOwnershipFingerprint -ProfilePath $fpProfile
    Assert-Match $own1 '^[0-9a-f]{64}$' 'ownership: full sha256'
    Set-Content -LiteralPath (Join-Path $fpProfile 'settings.yaml') -Value 'runtime: changed' -Encoding utf8
    $own2 = Get-ProfileOwnershipFingerprint -ProfilePath $fpProfile
    Assert-Equal $own1 $own2 'ownership: runtime settings do not change install identity'
    Set-Content -LiteralPath (Join-Path $fpProfile 'package.json') -Value '{"name":"demo","dependencies":{"demo-plugin":"2.0.0"}}' -Encoding utf8
    $own3 = Get-ProfileOwnershipFingerprint -ProfilePath $fpProfile
    Assert-True ($own2 -ne $own3) 'ownership: package change changes install identity'
    Remove-Item -LiteralPath (Join-Path $fpProfile 'package.json')
    $fp4 = Get-ProfileManifestFingerprint -ProfilePath $fpProfile
    Assert-True ($fp3 -ne $fp4) 'fingerprint: missing file is encoded, not ignored'

    # ------------------------------------------------------------ profile boundary
    foreach ($bad in @('..\outside', '../outside', 'C:\outside', '\\server\share', '.', '..', 'bad/name')) {
        $threw = $false
        try { Assert-AutoUpgradeProfileName -Profile $bad } catch { $threw = $true }
        Assert-True $threw "profile-name: rejects '$bad'"
    }
    $goodThrew = $false
    try { $null = Assert-AutoUpgradeProfileName -Profile 'web-01' } catch { $goodThrew = $true }
    Assert-True (-not $goodThrew) 'profile-name: accepts a normal single segment'

    # ------------------------------------------------------------ state + entry ownership
    $stateHome = Join-Path $tmp 'state-home'
    New-Item -ItemType Directory -Force -Path (Join-Path $stateHome 'auto-upgrade') | Out-Null
    $null = Set-AutoUpgradeActiveTransaction -DshHome $stateHome -TxnId 'T2'
    $state = Get-AutoUpgradeState -DshHome $stateHome
    Assert-Equal 'T2' $state.activeTransaction 'state: active transaction persists'

    $entryPath = Join-Path $stateHome 'AUTO-UPGRADE-START-HERE.md'
    Set-Content -LiteralPath $entryPath -Value 'placeholder-T2' -Encoding utf8
    $oldWrite = Set-AutoUpgradeEntryFile -DshHome $stateHome -TxnId 'T1' -Phase 'OLD' -Summary 'old' `
        -ProductionState 'old' -RecoveryCommand 'restore old' -Evidence 'old' -Now '2026-10-25T00:00:00+08:00'
    Assert-True (-not $oldWrite.written) 'entry: stale transaction cannot overwrite active entry'
    Assert-Equal 'placeholder-T2' (Get-Content -LiteralPath $entryPath -Raw).Trim() 'entry: stale write leaves bytes untouched'

    $newWrite = Set-AutoUpgradeEntryFile -DshHome $stateHome -TxnId 'T2' -Phase 'ACTIVE' -Summary 'active' `
        -ProductionState 'active' -RecoveryCommand 'restore t2' -Evidence 'evidence' -Now '2026-10-25T00:00:01+08:00'
    Assert-True $newWrite.written 'entry: owning transaction can write'
    Assert-Match (Get-Content -LiteralPath $entryPath -Raw) 'restore t2' 'entry: owning transaction content present'

    $null = Clear-AutoUpgradeActiveTransaction -DshHome $stateHome -TxnId 'T1'
    Assert-Equal 'T2' (Get-AutoUpgradeState -DshHome $stateHome).activeTransaction 'state: wrong txn cannot clear active'
    $null = Clear-AutoUpgradeActiveTransaction -DshHome $stateHome -TxnId 'T2'
    Assert-Equal $null (Get-AutoUpgradeState -DshHome $stateHome).activeTransaction 'state: owning txn clears active'

    $fallbackHome = Join-Path $tmp 'fallback-home'
    $fallbackTx = Join-Path $fallbackHome 'auto-upgrade\tx'
    New-Item -ItemType Directory -Force -Path $fallbackTx | Out-Null
    Set-Content -LiteralPath (Join-Path $fallbackTx 'T2.json') -Value '{"txnId":"T2","phase":"promoted","createdAt":"2026-10-25T03:00:00+08:00"}' -Encoding utf8
    $fallbackWrite = Set-AutoUpgradeEntryFile -DshHome $fallbackHome -TxnId 'T1' -Phase 'OLD' -Summary 'old' `
        -ProductionState 'old' -RecoveryCommand 'restore' -Evidence 'evidence' -Now '2026-10-25T03:01:00+08:00'
    Assert-True (-not $fallbackWrite.written) 'entry: tx records recover ownership when state is missing'
    Assert-Equal 'T2' $fallbackWrite.skippedFor 'entry: recovered owner is named'

    Set-Content -LiteralPath (Join-Path $fallbackTx 'T2.json') -Value '{"txnId":"T2","phase":"committed","createdAt":"2026-10-25T03:00:00+08:00"}' -Encoding utf8
    $oldTerminalWrite = Set-AutoUpgradeEntryFile -DshHome $fallbackHome -TxnId 'T1' -Phase 'OLD' -Summary 'old' `
        -ProductionState 'old' -RecoveryCommand 'restore' -Evidence 'evidence' -Now '2026-10-25T03:02:00+08:00'
    Assert-True (-not $oldTerminalWrite.written) 'entry: an older retry cannot overwrite a newer terminal entry'
    $newTerminalWrite = Set-AutoUpgradeEntryFile -DshHome $fallbackHome -TxnId 'T2' -Phase 'NEW' -Summary 'new' `
        -ProductionState 'new' -RecoveryCommand 'restore' -Evidence 'evidence' -Now '2026-10-25T03:03:00+08:00'
    Assert-True $newTerminalWrite.written 'entry: the latest terminal transaction can still repair its entry'

    $dstFallbackHome = Join-Path $tmp 'dst-fallback-home'
    $dstFallbackTx = Join-Path $dstFallbackHome 'auto-upgrade\tx'
    New-Item -ItemType Directory -Force -Path $dstFallbackTx | Out-Null
    Set-Content -LiteralPath (Join-Path $dstFallbackTx 'T-OLDER.json') -Value '{"txnId":"T-OLDER","phase":"committed","createdAt":"2026-11-01T01:30:00-07:00"}' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $dstFallbackTx 'T-NEWER.json') -Value '{"txnId":"T-NEWER","phase":"committed","createdAt":"2026-11-01T01:15:00-08:00"}' -Encoding utf8
    $dstFallbackWrite = Set-AutoUpgradeEntryFile -DshHome $dstFallbackHome -TxnId 'T-REQUEST' -Phase 'OLD' -Summary 'old' `
        -ProductionState 'old' -RecoveryCommand 'restore' -Evidence 'evidence' -Now '2026-11-01T02:00:00-08:00'
    Assert-True (-not $dstFallbackWrite.written) 'entry-dst: a non-owner cannot rewrite the entry'
    Assert-Equal 'T-NEWER' $dstFallbackWrite.skippedFor 'entry-dst: ownership fallback uses the later UTC instant'

    $corruptHome = Join-Path $tmp 'corrupt-home'
    $corruptTx = Join-Path $corruptHome 'auto-upgrade\tx'
    New-Item -ItemType Directory -Force -Path $corruptTx | Out-Null
    Set-Content -LiteralPath (Join-Path $corruptTx 'T-corrupt.json') -Value '{bad-json' -Encoding utf8
    $corruptEntry = Join-Path $corruptHome 'AUTO-UPGRADE-START-HERE.md'
    Set-Content -LiteralPath $corruptEntry -Value 'preserve-corrupt-entry' -Encoding utf8
    $corruptWrite = Set-AutoUpgradeEntryFile -DshHome $corruptHome -TxnId 'T1' -Phase 'OLD' -Summary 'old' `
        -ProductionState 'old' -RecoveryCommand 'restore' -Evidence 'evidence' -Now '2026-10-25T03:04:00+08:00'
    Assert-True (-not $corruptWrite.written) 'entry: corrupt tx records block an unowned write'
    Assert-Equal 1 @($corruptWrite.corruptPaths).Count 'entry: corrupt tx path is reported'
    Assert-Equal 'preserve-corrupt-entry' (Get-Content -LiteralPath $corruptEntry -Raw).Trim() 'entry: corrupt record leaves existing entry untouched'

    # ------------------------------------------------------------ schema + explicit evidence
    $live = Join-Path $tmp 'home\profiles\demo'
    $candidate = Join-Path $data 'shadow\T1\home\profiles\demo'
    New-ProfileFixture -Path $live -Version '1.0.0'
    New-ProfileFixture -Path $candidate -Version '1.1.0'
    New-Item -ItemType Directory -Force -Path (Join-Path $candidate 'node_modules\demo-plugin') | Out-Null
    Set-Content -LiteralPath (Join-Path $candidate 'node_modules\demo-plugin\index.js') -Value 'module.exports = 1' -Encoding utf8
    $txn = New-AutoUpgradeTransaction -DataDir $data -Profile 'demo' -LivePath $live -CandidatePath $candidate -Now '2026-10-25T01:00:00+08:00' -TxnId 'T1'
    Assert-Equal 5 $txn.schemaVersion 'txn: schema v5'
    Assert-Equal 'manifest-v1+ownership-v1+candidate-content-v2' $txn.fingerprintVersion 'txn: candidate content algorithm is v2'
    $contextHome = Join-Path $tmp 'home'
    $contextProblems = @(Get-AutoUpgradeTransactionContextProblems -Record $txn -DshHome $contextHome -DataDir $data)
    Assert-Equal 0 $contextProblems.Count 'context: paths belong to the current home'
    $copiedHome = Join-Path $tmp 'copied-home'
    $copiedData = Join-Path $copiedHome 'auto-upgrade'
    $copiedProblems = @(Get-AutoUpgradeTransactionContextProblems -Record $txn -DshHome $copiedHome -DataDir $copiedData)
    Assert-True ($copiedProblems.Count -gt 0) 'context: a copied home cannot reuse old absolute paths'
    Assert-Match ($copiedProblems -join ';') 'another home' 'context: foreign-home paths are named'
    Assert-Match $txn.baseManifestFingerprint '^[0-9a-f]{64}$' 'txn: base fingerprint recorded'
    Assert-Match $txn.baseOwnershipFingerprint '^[0-9a-f]{64}$' 'txn: base ownership fingerprint recorded'
    Assert-Equal $false $txn.evidenceComplete 'txn: evidence starts false'
    Assert-Equal $false $txn.readyToPromote 'txn: ready starts false'
    $txn = Set-AutoUpgradePhase -Record $txn -Phase 'staged' -JournalPath $journal
    $txn = Set-AutoUpgradeCandidateFingerprint -Record $txn
    Assert-Match $txn.candidateManifestFingerprint '^[0-9a-f]{64}$' 'txn: candidate fingerprint recorded'
    Assert-Match $txn.candidateOwnershipFingerprint '^[0-9a-f]{64}$' 'txn: candidate ownership fingerprint recorded'
    Assert-Match $txn.candidateContentFingerprint '^[0-9a-f]{64}$' 'txn: candidate content fingerprint recorded'
    Assert-True ([int]$txn.candidateContentFileCount -ge 2) 'txn: candidate content includes node_modules files'
    Assert-True ($txn.baseManifestFingerprint -ne $txn.candidateManifestFingerprint) 'txn: distinct fingerprints'
    $evidencePath = Join-Path $tmp 'evidence.json'
    $evidenceFixture = [ordered]@{
        schemaVersion = 3; txnId = 'T1'; profile = 'demo'
        gatePassed = $true; finalized = $true; evidenceComplete = $true
        readyToPromote = $true; verificationLevel = 'verified'
        toolProbe = New-TestToolProbeMatrix -Record $txn -LivePath $live
    }
    Write-TextAtomic -Path $evidencePath -Text ((ConvertTo-CanonicalJson -Value $evidenceFixture) + "`n")
    $evidenceHash = Get-FileHashHex -Path $evidencePath

    $txn = Complete-AutoUpgradeVerification -Record $txn -JournalPath $journal -ReadyToPromote $true `
        -ReportPath $evidencePath -ReportHash $evidenceHash
    Assert-Equal 'verified' $txn.phase 'finalizer: phase verified'
    Assert-Equal $true $txn.evidenceComplete 'finalizer: evidence complete'
    Assert-Equal $true $txn.readyToPromote 'finalizer: ready true'
    $plan = Get-AutoUpgradePromotePlan -Record $txn
    Assert-True $plan.canExecute 'planner: finalized matching txn is promotable'

    $identityDir = Join-Path $tmp 'identity-vector'
    New-Item -ItemType Directory -Force -Path $identityDir | Out-Null
    Set-Content -LiteralPath (Join-Path $identityDir 'package.json') -Value '{"name":"demo","dependencies":{"demo-plugin":"1.0.0"}}' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $identityDir 'cordis.patch.yml') -Value '- insert: []' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $identityDir 'settings.yaml') -Value 'runtime: vector' -Encoding utf8
    $identity = Get-ProfileIdentitySnapshot -ProfilePath $identityDir
    Assert-Equal '4dfe4ee93b77e34cc75548977356470d9b0eaed15168e0ed0fb4abe6221b15d8' $identity.manifest 'identity-snapshot: manifest-v1 known vector is unchanged'
    Assert-Equal '36cad8fe5d1d9c9f978ece9dd43b5e5f85c54496e390a403eacd60eabb8ec262' $identity.ownership 'identity-snapshot: ownership-v1 known vector is unchanged'
    Assert-Equal 3 ([int]$identity.hashedFileCount) 'identity-snapshot: each allowlisted file is hashed once'
    Assert-Equal $identity.manifest (Get-ProfileManifestFingerprint -ProfilePath $identityDir) 'identity-snapshot: manifest public wrapper remains compatible'
    Assert-Equal $identity.ownership (Get-ProfileOwnershipFingerprint -ProfilePath $identityDir) 'identity-snapshot: ownership public wrapper remains compatible'

    $ownershipMismatch = [ordered]@{}
    foreach ($key in $txn.Keys) { $ownershipMismatch[$key] = $txn[$key] }
    $ownershipMismatch['baseOwnershipFingerprint'] = $txn.candidateOwnershipFingerprint
    $ownershipMismatchPlan = Get-AutoUpgradePromotePlan -Record $ownershipMismatch
    Assert-True (-not $ownershipMismatchPlan.canExecute) 'planner: live manifest match is insufficient when live ownership differs'
    Assert-Match ($ownershipMismatchPlan.errors -join ';') 'live ownership|base ownership' 'planner: live ownership mismatch is named'

    $candidateCode = Join-Path $candidate 'node_modules\demo-plugin\index.js'
    Set-Content -LiteralPath $candidateCode -Value 'module.exports = 2' -Encoding utf8
    $contentPlan = Get-AutoUpgradePromotePlan -Record $txn
    Assert-True (-not $contentPlan.canExecute) 'planner: changed candidate code is refused'
    Assert-Match ($contentPlan.errors -join ';') 'content changed' 'planner: code change is named'
    Set-Content -LiteralPath $candidateCode -Value 'module.exports = 1' -Encoding utf8

    $foreignPath = Join-Path $tmp 'evidence-foreign.json'
    $foreign = [ordered]@{}
    foreach ($key in $evidenceFixture.Keys) { $foreign[$key] = $evidenceFixture[$key] }
    $foreign['txnId'] = 'T-other'
    Write-TextAtomic -Path $foreignPath -Text ((ConvertTo-CanonicalJson -Value $foreign) + "`n")
    $foreignRecord = [ordered]@{}
    foreach ($key in $txn.Keys) { $foreignRecord[$key] = $txn[$key] }
    $foreignRecord['reportPath'] = $foreignPath
    $foreignRecord['reportHash'] = Get-FileHashHex -Path $foreignPath
    $foreignPlan = Get-AutoUpgradePromotePlan -Record $foreignRecord
    Assert-True (-not $foreignPlan.canExecute) 'planner: evidence from another transaction is refused'
    Assert-Match ($foreignPlan.errors -join ';') "txnId 'T-other'" 'planner: foreign report identity is named'

    $pendingPath = Join-Path $tmp 'evidence-pending.json'
    $pendingFixture = [ordered]@{
        schemaVersion = 3; txnId = 'T1'; profile = 'demo'
        gatePassed = $true; finalized = $false; evidenceComplete = $false
        readyToPromote = $false; verificationLevel = 'pending'
    }
    Write-TextAtomic -Path $pendingPath -Text ((ConvertTo-CanonicalJson -Value $pendingFixture) + "`n")
    $pendingRecord = [ordered]@{}
    foreach ($key in $txn.Keys) { $pendingRecord[$key] = $txn[$key] }
    $pendingRecord['reportPath'] = $pendingPath
    $pendingRecord['reportHash'] = Get-FileHashHex -Path $pendingPath
    $pendingPlan = Get-AutoUpgradePromotePlan -Record $pendingRecord
    Assert-True (-not $pendingPlan.canExecute) 'planner: matching-hash pending report is still refused'
    Assert-Match ($pendingPlan.errors -join ';') 'finalized is not true' 'planner: pending evidence is named'

    $evidenceBackup = Join-Path $tmp 'evidence-backup.json'
    Copy-Item -LiteralPath $evidencePath -Destination $evidenceBackup -Force
    Remove-Item -LiteralPath $evidencePath -Force
    $missingReportPlan = Get-AutoUpgradePromotePlan -Record $txn
    Assert-True (-not $missingReportPlan.canExecute) 'planner: deleted evidence report is refused'
    Assert-Match ($missingReportPlan.errors -join ';') 'report' 'planner: missing report is named'
    Copy-Item -LiteralPath $evidenceBackup -Destination $evidencePath -Force
    Add-Content -LiteralPath $evidencePath -Value 'tampered' -Encoding utf8
    $tamperedReportPlan = Get-AutoUpgradePromotePlan -Record $txn
    Assert-True (-not $tamperedReportPlan.canExecute) 'planner: tampered evidence report is refused'
    Assert-Match ($tamperedReportPlan.errors -join ';') 'hash does not match' 'planner: report hash mismatch is named'
    Copy-Item -LiteralPath $evidenceBackup -Destination $evidencePath -Force

    $badEvidenceLive = Join-Path $tmp 'bad-evidence\profiles\demo'
    $badEvidenceCandidate = Join-Path $data 'shadow\bad-evidence\profiles\demo'
    New-ProfileFixture -Path $badEvidenceLive -Version '3.0.0'
    New-ProfileFixture -Path $badEvidenceCandidate -Version '3.1.0'
    $badEvidence = New-AutoUpgradeTransaction -DataDir $data -Profile 'demo' -LivePath $badEvidenceLive -CandidatePath $badEvidenceCandidate -Now '2026-10-25T01:30:00+08:00' -TxnId 'T-bad-evidence'
    $badEvidence = Set-AutoUpgradePhase -Record $badEvidence -Phase 'staged' -JournalPath $journal
    $badEvidence = Set-AutoUpgradeCandidateFingerprint -Record $badEvidence
    $hashError = $null
    try {
        $null = Complete-AutoUpgradeVerification -Record $badEvidence -JournalPath $journal -ReadyToPromote $true `
            -ReportPath $evidencePath -ReportHash ('a' * 64)
    } catch { $hashError = $_.Exception.Message }
    Assert-Match $hashError 'report hash' 'finalizer: mismatched evidence hash is refused'
    Assert-Equal 'staged' $badEvidence.phase 'finalizer: refusal leaves the transaction staged'

    $missing = [ordered]@{}
    foreach ($key in $txn.Keys) { $missing[$key] = $txn[$key] }
    $missing.Remove('evidenceComplete')
    $missing.Remove('readyToPromote')
    $missingPlan = Get-AutoUpgradePromotePlan -Record $missing
    Assert-True (-not $missingPlan.canExecute) 'planner: missing evidence fields fail closed'
    Assert-Match ($missingPlan.errors -join ';') 'evidenceComplete' 'planner: missing evidence is named'

    $booleanCases = @(
        @{ Field = 'gatePassed'; Value = 'false' }
        @{ Field = 'gatePassed'; Value = 1 }
        @{ Field = 'finalized'; Value = 'false' }
        @{ Field = 'evidenceComplete'; Value = 'false' }
        @{ Field = 'readyToPromote'; Value = 'false' }
        @{ Field = 'readyToPromote'; Value = 0 }
    )
    foreach ($case in $booleanCases) {
        $booleanPath = Join-Path $tmp ("evidence-bool-$($case.Field)-$($case.Value).json")
        $booleanFixture = [ordered]@{}
        foreach ($key in $evidenceFixture.Keys) { $booleanFixture[$key] = $evidenceFixture[$key] }
        $booleanFixture[$case.Field] = $case.Value
        Write-TextAtomic -Path $booleanPath -Text ((ConvertTo-CanonicalJson -Value $booleanFixture) + "`n")
        $booleanRecord = [ordered]@{}
        foreach ($key in $txn.Keys) { $booleanRecord[$key] = $txn[$key] }
        $booleanRecord['reportPath'] = $booleanPath
        $booleanRecord['reportHash'] = Get-FileHashHex -Path $booleanPath
        $booleanPlan = Get-AutoUpgradePromotePlan -Record $booleanRecord
        Assert-True (-not $booleanPlan.canExecute) "planner: non-boolean $($case.Field)=$($case.Value) is refused"
        Assert-Match ($booleanPlan.errors -join ';') 'Boolean|bool' "planner: non-boolean $($case.Field) is named"
    }

    $stringRecord = [ordered]@{}
    foreach ($key in $txn.Keys) { $stringRecord[$key] = $txn[$key] }
    $stringRecord['evidenceComplete'] = 'false'
    $stringPlan = Get-AutoUpgradePromotePlan -Record $stringRecord
    Assert-True (-not $stringPlan.canExecute) 'planner: string record evidenceComplete is refused'
    Assert-Match ($stringPlan.errors -join ';') 'Boolean|bool' 'planner: string record evidenceComplete is named'

    $same = [ordered]@{}
    foreach ($key in $txn.Keys) { $same[$key] = $txn[$key] }
    $same['candidateManifestFingerprint'] = $same['baseManifestFingerprint']
    $samePlan = Get-AutoUpgradePromotePlan -Record $same
    Assert-True (-not $samePlan.canExecute) 'planner: identical fingerprints are ambiguous'

    Set-Content -LiteralPath (Join-Path $live 'package.json') -Value '{"name":"demo","dependencies":{"demo-plugin":"9.9.9"}}' -Encoding utf8
    $stalePlan = Get-AutoUpgradePromotePlan -Record $txn
    Assert-True (-not $stalePlan.canExecute) 'planner: changed live is stale'
    Assert-Match ($stalePlan.errors -join ';') 'stale' 'planner: stale error is explicit'

    # Restore the matching live before testing quarantine preflight.
    Set-Content -LiteralPath (Join-Path $live 'package.json') -Value '{"name":"demo","dependencies":{"demo-plugin":"1.0.0"}}' -Encoding utf8
    New-Item -ItemType Directory -Force -Path $txn.quarantinePath | Out-Null
    $quarantinePlan = Get-AutoUpgradePromotePlan -Record $txn
    Assert-True (-not $quarantinePlan.canExecute) 'planner: existing quarantine target is refused'
    Remove-Item -Recurse -Force $txn.quarantinePath

    # ------------------------------------------------------------ stale recovery ownership
    $staleLive = Join-Path $tmp 'stale\profiles\demo'
    $staleCandidate = Join-Path $tmp 'stale-candidate'
    New-ProfileFixture -Path $staleLive -Version '1.0.0'
    New-ProfileFixture -Path $staleCandidate -Version '1.1.0'
    $stale = New-AutoUpgradeTransaction -DataDir (Join-Path $tmp 'stale-data') -Profile 'demo' -LivePath $staleLive -CandidatePath $staleCandidate -Now '2026-10-25T02:00:00+08:00' -TxnId 'S1'
    $stale = Set-AutoUpgradePhase -Record $stale -Phase 'staged' -JournalPath (Join-Path $tmp 'stale-data\journal.jsonl')
    $stale = Set-AutoUpgradeCandidateFingerprint -Record $stale
    $staleEvidencePath = Join-Path $tmp 'stale-evidence.json'
    $staleEvidence = [ordered]@{
        schemaVersion = 3; txnId = 'S1'; profile = 'demo'; gatePassed = $true
        finalized = $true; evidenceComplete = $true; readyToPromote = $true; verificationLevel = 'verified'
    }
    Write-TextAtomic -Path $staleEvidencePath -Text ((ConvertTo-CanonicalJson -Value $staleEvidence) + "`n")
    $stale = Complete-AutoUpgradeVerification -Record $stale -JournalPath (Join-Path $tmp 'stale-data\journal.jsonl') -ReadyToPromote $true -ReportPath $staleEvidencePath -ReportHash (Get-FileHashHex -Path $staleEvidencePath)
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $stale.quarantinePath) | Out-Null
    Move-Item -LiteralPath $staleLive -Destination $stale.quarantinePath
    Move-Item -LiteralPath $staleCandidate -Destination $staleLive
    $stale.phase = 'promoted'
    $stale.error = $null
    Save-RecordFixture -Record $stale
    # A newer transaction has replaced the live manifest after S1 was promoted.
    Set-Content -LiteralPath (Join-Path $staleLive 'package.json') -Value '{"name":"demo","dependencies":{"demo-plugin":"2.0.0"}}' -Encoding utf8
    $stalePlan = Get-AutoUpgradeRecoveryPlan -Record $stale
    Assert-Equal 'manual' $stalePlan.action 'recovery: stale live is not treated as this transaction'
    Assert-Match $stalePlan.reason 'stale|belong|fingerprint' 'recovery: stale reason is explicit'

    $active = @(Get-AutoUpgradeActiveTransactions -DataDir $data)
    Assert-True ($active.Count -ge 1) 'active: non-terminal transactions are discoverable'
    Assert-True ($active[0].phase -ne 'committed') 'active: terminal phases are excluded'
} finally {
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL ownership: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS ownership: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
