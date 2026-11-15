param(
    [Parameter(Mandatory = $true)][string]$DshHome,
    [Parameter(Mandatory = $true)][string]$Mode
)

$ErrorActionPreference = 'Stop'
$root = Join-Path $PSScriptRoot '..\..'
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Core.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Artifacts.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Evidence.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Transaction.psm1') -Force

$dataDir = Join-Path $DshHome 'auto-upgrade'
$live = Join-Path $DshHome 'profiles\demo'
$candidate = Join-Path $dataDir 'shadow\KILL\home\profiles\demo'
$journal = Join-Path $dataDir 'journal.jsonl'
$txn = New-AutoUpgradeTransaction -DataDir $dataDir -Profile 'demo' -LivePath $live `
    -CandidatePath $candidate -Now (Get-Date).ToString('o') -TxnId 'KILL'
$txn = Set-AutoUpgradePhase -Record $txn -Phase 'staged' -JournalPath $journal
$txn = Set-AutoUpgradeCandidateFingerprint -Record $txn
$killSceneA = [ordered]@{ hostIdentity = 'kill-host-a'; candidateHash = (Get-ProfileContentFingerprint -ProfilePath $live).hash }
$killSceneB = [ordered]@{ hostIdentity = 'kill-host-b'; candidateHash = [string]$txn.candidateContentFingerprint }
$killProbe = [ordered]@{
    id = 'kill-smoke'; tool = 'markitdown'; classification = 'pass'; veto = $false
    warningReasons = @(); fixture = 'safe.txt'; arguments = [ordered]@{ fixture = 'safe.txt' }
    sceneA = $killSceneA; sceneB = $killSceneB; durationMsA = 1; durationMsB = 1
}
$report = [ordered]@{
    schemaVersion = 3; txnId = 'KILL'; profile = 'demo'
    gatePassed = $true; finalized = $true; evidenceComplete = $true
    readyToPromote = $true; verificationLevel = 'verified'
    toolProbe = [ordered]@{
        schemaVersion = 1; kind = 'tool-ab-v1'; sceneA = $killSceneA; sceneB = $killSceneB
        summary = [ordered]@{ total = 1; passed = $true; veto = $false; regressions = 0; warnings = 0; preExisting = 0; officialAbsorptions = 0; invalidEvidence = 0 }
        probes = @($killProbe)
    }
}
$reportPath = Join-Path $dataDir 'reports\kill-evidence.json'
Write-TextAtomic -Path $reportPath -Text ((ConvertTo-CanonicalJson -Value $report) + "`n")
$txn = Complete-AutoUpgradeVerification -Record $txn -JournalPath $journal -ReadyToPromote $true `
    -ReportPath $reportPath -ReportHash (Get-FileHashHex -Path $reportPath)
$null = Set-AutoUpgradeActiveTransaction -DshHome $DshHome -TxnId 'KILL'
$null = Set-AutoUpgradeEntryFile -DshHome $DshHome -TxnId 'KILL' -Phase 'SWITCHING（KILL）' `
    -Summary 'real child kill harness' -ProductionState '切换可能停在 rename 之间' `
    -RecoveryCommand 'pwsh -File $DSH_HOME/auto-upgrade/scripts/Restore-AutoUpgrade.ps1 -TxnId KILL' `
    -Evidence 'journal' -Now (Get-Date).ToString('o')

if ($Mode -like 'revert-*') {
    Invoke-Promote -Record $txn -JournalPath $journal
    $txn.phase = 'committed'
    # A revert binds its post-switch identity to the base host that the source verified.
    $baseDescriptor = [ordered]@{
        executable      = Join-Path $DshHome 'bin\dsh.cmd'
        version         = '1.1.0'
        source          = 'kill-fixture'
        packageJson     = Join-Path $live 'package.json'
        packageRoot     = $live
        nodeModulesRoot = (Split-Path -Parent $live)
        node            = 'node'
        pnpm            = 'pnpm'
    }
    $txn.verificationHostIdentity = Get-AutoUpgradeHostIdentity -HostDescriptor $baseDescriptor
    $txn.verificationHostIdentityDigest = Get-AutoUpgradeHostIdentityDigest -HostDescriptor $baseDescriptor
    Write-TextAtomic -Path $txn.recordPath -Text ((ConvertTo-CanonicalJson -Value $txn) + "`n")
    $source = Read-TransactionRecord -Path $txn.recordPath
    $revertNow = (Get-Date).ToString('o')
    $t2Id = New-AutoUpgradeTransactionId -Profile 'demo' -LivePath $live -Now $revertNow
    $t2 = New-AutoUpgradeRevertTransaction -DataDir $dataDir -DshHome $DshHome -SourceRecord $source `
        -Now $revertNow -StateOwner 'KILL' -TxnId $t2Id
    $t2 = Set-AutoUpgradePhase -Record $t2 -Phase 'staged' -JournalPath $journal
    $t2 = Set-AutoUpgradeCandidateFingerprint -Record $t2
    $t2SceneA = [ordered]@{ hostIdentity = 'kill-revert-a'; candidateHash = (Get-ProfileContentFingerprint -ProfilePath $live).hash }
    $t2SceneB = [ordered]@{ hostIdentity = 'kill-revert-b'; candidateHash = [string]$t2.candidateContentFingerprint }
    $t2Probe = [ordered]@{
        id = 'kill-revert-smoke'; tool = 'markitdown'; classification = 'pass'; veto = $false
        warningReasons = @(); fixture = 'safe.txt'; arguments = [ordered]@{ fixture = 'safe.txt' }
        sceneA = $t2SceneA; sceneB = $t2SceneB; durationMsA = 1; durationMsB = 1
    }
    $t2Report = [ordered]@{
        schemaVersion = 3; txnId = $t2Id; profile = 'demo'
        mode = 'revert'; sourceTxnId = 'KILL'; revertOf = 'KILL'
        gatePassed = $true; finalized = $true; evidenceComplete = $true
        readyToPromote = $true; verificationLevel = 'verified'
        toolProbe = [ordered]@{
            schemaVersion = 1; kind = 'tool-ab-v1'; sceneA = $t2SceneA; sceneB = $t2SceneB
            summary = [ordered]@{ total = 1; passed = $true; veto = $false; regressions = 0; warnings = 0; preExisting = 0; officialAbsorptions = 0; invalidEvidence = 0 }
            probes = @($t2Probe)
        }
    }
    $t2ReportPath = Join-Path $dataDir 'reports\revert-kill-evidence.json'
    Write-TextAtomic -Path $t2ReportPath -Text ((ConvertTo-CanonicalJson -Value $t2Report) + "`n")
    $t2 = Complete-AutoUpgradeVerification -Record $t2 -JournalPath $journal -ReadyToPromote $true `
        -ReportPath $t2ReportPath -ReportHash (Get-FileHashHex -Path $t2ReportPath)
    $null = Set-AutoUpgradeActiveTransaction -DshHome $DshHome -TxnId $t2Id
    $null = Set-AutoUpgradeEntryFile -DshHome $DshHome -TxnId $t2Id -Phase 'SWITCHING（revert）' `
        -Summary 'real T2 kill harness' -ProductionState '回退可能停在 rename 之间' `
        -RecoveryCommand 'pwsh -File $DSH_HOME/auto-upgrade/scripts/Restore-AutoUpgrade.ps1' `
        -Evidence 'journal' -Now (Get-Date).ToString('o')
    $txn = $t2
}

$isRollbackKill = $Mode -in @('rollback-after-first', 'revert-rollback-after-first', 'revert-rollback-after-second')
if ($isRollbackKill) {
    Invoke-Promote -Record $txn -JournalPath $journal
}

$module = Get-Module AutoUpgrade.Transaction
& $module {
    param([string]$KillMode)
    $script:OriginalKillMove = (Get-Command Move-Directory).ScriptBlock
    $script:KillMoveCount = 0
    $script:KillMode = $KillMode
    function script:Move-Directory {
        param([string]$From, [string]$To)
        $script:KillMoveCount++
        if ($script:KillMode -in @('after-intent', 'revert-promote-after-intent') -and $script:KillMoveCount -eq 1) {
            [System.Diagnostics.Process]::GetCurrentProcess().Kill()
        }
        & $script:OriginalKillMove -From $From -To $To
        if ($script:KillMode -in @('after-first', 'rollback-after-first', 'revert-promote-after-first', 'revert-rollback-after-first') -and $script:KillMoveCount -eq 1) {
            [System.Diagnostics.Process]::GetCurrentProcess().Kill()
        }
        if ($script:KillMode -in @('after-second', 'revert-rollback-after-second') -and $script:KillMoveCount -eq 2) {
            [System.Diagnostics.Process]::GetCurrentProcess().Kill()
        }
    }
} $Mode

if ($isRollbackKill) {
    Invoke-RollbackTransaction -Record $txn -JournalPath $journal
} else {
    Invoke-Promote -Record $txn -JournalPath $journal
}
exit 0