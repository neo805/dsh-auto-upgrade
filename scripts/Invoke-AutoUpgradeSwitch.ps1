#requires -Version 7.0
<#
.SYNOPSIS
    Promote a verified candidate, or roll back / commit an existing transaction.

.DESCRIPTION
    The switch is two directory renames and nothing else. The live profile is moved
    into `quarantine/<txnId>/original` before the candidate takes its place, so a
    failure always has somewhere to go back to.

    A running host keeps its files open; stop it first. `-DryRun` prints the renames
    without touching anything; `-Confirm` is required for the real switch.
#>
[CmdletBinding()]
param(
    [string]$DshHome,
    [Parameter(Mandatory = $true)][string]$TxnId,
    [switch]$DryRun,
    [switch]$Confirm,
    [switch]$Rollback,
    [switch]$Commit,
    [switch]$Postcheck,
    [string]$DshCommand
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib\AutoUpgrade.Core.psm1')
Import-Module (Join-Path $PSScriptRoot 'lib\AutoUpgrade.Artifacts.psm1')
Import-Module (Join-Path $PSScriptRoot 'lib\AutoUpgrade.Transaction.psm1')
Import-Module (Join-Path $PSScriptRoot 'lib\AutoUpgrade.Gates.psm1')

$resolvedHome = Resolve-DshHome -Override $DshHome
$dataDir = Join-Path $resolvedHome 'auto-upgrade'
$journalPath = Join-Path $dataDir 'journal.jsonl'
$recordPath = Join-Path $dataDir "tx\$TxnId.json"

if (-not (Test-Path -LiteralPath $recordPath)) {
    Write-Output (ConvertTo-Json -Compress -InputObject ([ordered]@{ ok = $false; phase = 'SWITCH'; error = "transaction '$TxnId' not found" }) -Depth 4)
    exit 1
}

$record = Read-TransactionRecord -Path $recordPath

if ($Rollback) {
    Invoke-RollbackTransaction -Record $record -JournalPath $journalPath
    Set-AutoUpgradeEntryFile -DshHome $resolvedHome -Phase "IDLE（已回滚 $TxnId）" `
        -Summary "事务 $TxnId 已回滚，生产面恢复为切换前状态。" `
        -ProductionState '已恢复：现役目录即为切换前版本。' `
        -RecoveryCommand "pwsh -File `$DSH_HOME\auto-upgrade\scripts\Invoke-AutoUpgradeVerify.ps1 -Profiles $($record.profile)" `
        -Evidence ('- 事务记录：$DSH_HOME/auto-upgrade/tx/' + $TxnId + '.json' + "`n" + '- 日志：$DSH_HOME/auto-upgrade/journal.jsonl') `
        -Now (Get-Date).ToString('o')
    Write-Output (ConvertTo-Json -Compress -InputObject ([ordered]@{ ok = $true; phase = $record.phase; txnId = $TxnId }) -Depth 4)
    exit 0
}

if ($Commit) {
    Complete-Transaction -Record $record -JournalPath $journalPath
    Write-Output (ConvertTo-Json -Compress -InputObject ([ordered]@{ ok = $true; phase = $record.phase; txnId = $TxnId }) -Depth 4)
    exit 0
}

if ($DryRun) {
    $plan = [ordered]@{
        ok        = $true
        dryRun    = $true
        txnId     = $TxnId
        phase     = $record.phase
        steps     = @(
            "rename $($record.livePath) -> $($record.quarantinePath)",
            "rename $($record.candidatePath) -> $($record.livePath)"
        )
    }
    Write-Output (ConvertTo-Json -Compress -InputObject $plan -Depth 5)
    exit 0
}

if (-not $Confirm) {
    Write-Output (ConvertTo-Json -Compress -InputObject ([ordered]@{ ok = $false; phase = 'SWITCH'; exit = 'confirmation-required'; hint = 'rerun with -Confirm (or -DryRun to preview)' }) -Depth 4)
    exit 3
}

try {
    Invoke-Promote -Record $record -JournalPath $journalPath
} catch {
    Write-Output (ConvertTo-Json -Compress -InputObject ([ordered]@{ ok = $false; phase = $record.phase; txnId = $TxnId; error = $_.Exception.Message }) -Depth 4)
    exit 2
}

$postcheck = $null
if ($Postcheck) {
    $postcheck = Invoke-BootGate -DshCommand $DshCommand -Profile $record.profile -DshHome $resolvedHome
    if (-not $postcheck.ok) {
        Invoke-RollbackTransaction -Record $record -JournalPath $journalPath
        Write-Output (ConvertTo-Json -Compress -InputObject ([ordered]@{ ok = $false; phase = $record.phase; txnId = $TxnId; postcheck = $postcheck; error = 'postcheck failed; rolled back' }) -Depth 6)
        exit 2
    }
}

Set-AutoUpgradeEntryFile -DshHome $resolvedHome -Phase "IDLE（已切换 $TxnId，待复验/提交）" `
    -Summary "事务 $TxnId 已提升；现役 profile 已是候选版本。确认可用后运行 -Commit 结束事务。" `
    -ProductionState '已动：现役目录已替换，原版在 quarantine/ 下保留。' `
    -RecoveryCommand "pwsh -File `$DSH_HOME\auto-upgrade\scripts\Invoke-AutoUpgradeSwitch.ps1 -TxnId $TxnId -Rollback" `
    -Evidence ('- 事务记录：$DSH_HOME/auto-upgrade/tx/' + $TxnId + '.json' + "`n" + '- 原版：$DSH_HOME/auto-upgrade/quarantine/' + $TxnId + '/original' + "`n" + '- 日志：$DSH_HOME/auto-upgrade/journal.jsonl') `
    -Now (Get-Date).ToString('o')

$summary = [ordered]@{
    ok        = $true
    phase     = $record.phase
    txnId     = $TxnId
    postcheck = if ($postcheck) { [ordered]@{ ok = $postcheck.ok; status = $postcheck.status } } else { $null }
    next      = "pwsh -File `$DSH_HOME\auto-upgrade\scripts\Invoke-AutoUpgradeSwitch.ps1 -TxnId $TxnId -Commit"
}
Write-Output (ConvertTo-Json -Compress -InputObject $summary -Depth 6)
exit 0
