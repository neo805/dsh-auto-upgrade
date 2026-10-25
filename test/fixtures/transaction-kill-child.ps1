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
$report = [ordered]@{
    schemaVersion = 3; txnId = 'KILL'; profile = 'demo'
    gatePassed = $true; finalized = $true; evidenceComplete = $true
    readyToPromote = $true; verificationLevel = 'verified'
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

if ($Mode -eq 'rollback-after-first') {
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
        if ($script:KillMode -eq 'after-intent' -and $script:KillMoveCount -eq 1) {
            [System.Diagnostics.Process]::GetCurrentProcess().Kill()
        }
        & $script:OriginalKillMove -From $From -To $To
        if ($script:KillMode -eq 'after-first' -and $script:KillMoveCount -eq 1) {
            [System.Diagnostics.Process]::GetCurrentProcess().Kill()
        }
        if (($script:KillMode -eq 'after-second' -or $script:KillMode -eq 'rollback-after-first') -and
            $script:KillMoveCount -eq $(if ($script:KillMode -eq 'after-second') { 2 } else { 1 })) {
            [System.Diagnostics.Process]::GetCurrentProcess().Kill()
        }
    }
} $Mode

if ($Mode -eq 'rollback-after-first') {
    Invoke-RollbackTransaction -Record $txn -JournalPath $journal
} else {
    Invoke-Promote -Record $txn -JournalPath $journal
}
exit 0