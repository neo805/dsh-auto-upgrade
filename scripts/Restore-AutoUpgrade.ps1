#requires -Version 7.0
<#
.SYNOPSIS
    Roll back a promoted transaction, or abort one that never went live.

.DESCRIPTION
    Finds the named transaction, or the most recent one that still holds the live
    profile, and performs the reverse renames. If the transaction never promoted, the
    candidate is moved aside and production is untouched.

    Safe to run repeatedly: a transaction already rolled back or aborted is a no-op.
#>
[CmdletBinding()]
param(
    [string]$DshHome,
    [string]$TxnId,
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib\AutoUpgrade.Core.psm1')
Import-Module (Join-Path $PSScriptRoot 'lib\AutoUpgrade.Artifacts.psm1')
Import-Module (Join-Path $PSScriptRoot 'lib\AutoUpgrade.Transaction.psm1')

$resolvedHome = Resolve-DshHome -Override $DshHome
$dataDir = Join-Path $resolvedHome 'auto-upgrade'
$journalPath = Join-Path $dataDir 'journal.jsonl'
$txDir = Join-Path $dataDir 'tx'

if ([string]::IsNullOrWhiteSpace($TxnId)) {
    if (-not (Test-Path -LiteralPath $txDir)) {
        Write-Output (ConvertTo-Json -Compress -InputObject ([ordered]@{ ok = $false; phase = 'RESTORE'; error = 'no transactions recorded' }) -Depth 4)
        exit 1
    }
    $candidate = Get-ChildItem -LiteralPath $txDir -Filter '*.json' |
        ForEach-Object { Read-TransactionRecord -Path $_.FullName } |
        Where-Object { $_.phase -in @('promoted', 'promoting', 'failed', 'verified', 'staged', 'created') } |
        Sort-Object createdAt -Descending |
        Select-Object -First 1
    if ($null -eq $candidate) {
        Write-Output (ConvertTo-Json -Compress -InputObject ([ordered]@{ ok = $true; phase = 'RESTORE'; message = 'nothing to roll back' }) -Depth 4)
        exit 0
    }
    $TxnId = $candidate.txnId
}

$recordPath = Join-Path $txDir "$TxnId.json"
if (-not (Test-Path -LiteralPath $recordPath)) {
    Write-Output (ConvertTo-Json -Compress -InputObject ([ordered]@{ ok = $false; phase = 'RESTORE'; error = "transaction '$TxnId' not found" }) -Depth 4)
    exit 1
}
$record = Read-TransactionRecord -Path $recordPath

if ($DryRun) {
    Write-Output (ConvertTo-Json -Compress -InputObject ([ordered]@{
                ok     = $true
                dryRun = $true
                txnId  = $TxnId
                phase  = $record.phase
                action = if ($record.phase -eq 'promoted') { 'reverse rename: live -> discarded, quarantine -> live' } else { 'abort: candidate moved aside; live untouched' }
            }) -Depth 4)
    exit 0
}

try {
    Invoke-RollbackTransaction -Record $record -JournalPath $journalPath
} catch {
    Write-Output (ConvertTo-Json -Compress -InputObject ([ordered]@{ ok = $false; phase = $record.phase; txnId = $TxnId; error = $_.Exception.Message }) -Depth 4)
    exit 2
}

Set-AutoUpgradeEntryFile -DshHome $resolvedHome -Phase "IDLE（已恢复 $TxnId）" `
    -Summary "事务 $TxnId 已处理：$(if ($record.phase -eq 'rolled-back') { '已回滚到切换前版本' } else { '候选已丢弃，生产未动' })。" `
    -ProductionState '生产面可用；如需再次升级，重新跑 verify 生成新候选。' `
    -RecoveryCommand "pwsh -File `$DSH_HOME\auto-upgrade\scripts\Invoke-AutoUpgradeScan.ps1 -Profiles $($record.profile)" `
    -Evidence ('- 事务记录：$DSH_HOME/auto-upgrade/tx/' + $TxnId + '.json' + "`n" + '- 日志：$DSH_HOME/auto-upgrade/journal.jsonl') `
    -Now (Get-Date).ToString('o')

Write-Output (ConvertTo-Json -Compress -InputObject ([ordered]@{ ok = $true; phase = $record.phase; txnId = $TxnId }) -Depth 4)
exit 0
