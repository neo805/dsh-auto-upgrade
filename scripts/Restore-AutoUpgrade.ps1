#requires -Version 7.0
<#
.SYNOPSIS
    Roll back a promoted transaction, or abort one that never went live.

.DESCRIPTION
    Finds the named transaction, or the most recent one that still needs recovery, and
    decides from the on-disk paths whether to abort a candidate, restore the original,
    or roll back an activated candidate. Every invocation, including -DryRun, holds the
    same lock as verify/switch so the preview cannot race a real mutation.

    A transaction that is already rolled-back or aborted is a no-op and does not rewrite
    the global entry file, so restoring an old transaction cannot hide a newer active one.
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
$record = $null
$lock = $null

function Write-Result {
    param([Parameter(Mandatory = $true)]$Value, [int]$Code = 0)
    Write-Output (ConvertTo-Json -InputObject $Value -Compress -Depth 8)
    exit $Code
}

if (-not [string]::IsNullOrWhiteSpace($TxnId) -and ($TxnId -match '[\\/]' -or $TxnId -in @('.', '..'))) {
    Write-Result ([ordered]@{ ok = $false; phase = 'RESTORE'; error = 'invalid transaction id' }) 1
}

$lock = Enter-AutoUpgradeLock -Path (Join-Path $dataDir 'locks\upgrade.lock')
if ($null -eq $lock) {
    Write-Result ([ordered]@{
            ok = $false; phase = 'RESTORE'; status = 'locked'
            hint = 'another transaction holds locks/upgrade.lock'
        }) 3
}

try {
    if ([string]::IsNullOrWhiteSpace($TxnId)) {
        if (-not (Test-Path -LiteralPath $txDir -PathType Container)) {
            Write-Result ([ordered]@{ ok = $false; phase = 'RESTORE'; error = 'no transactions recorded' }) 1
        }
        $candidate = Get-ChildItem -LiteralPath $txDir -Filter '*.json' |
            ForEach-Object { Read-TransactionRecord -Path $_.FullName } |
            Where-Object { $_.phase -in @('promoted', 'promoting', 'rolling-back', 'rehearsed', 'failed', 'verified', 'staged', 'created') } |
            Sort-Object createdAt -Descending |
            Select-Object -First 1
        if ($null -eq $candidate) {
            Write-Result ([ordered]@{ ok = $true; changed = $false; phase = 'RESTORE'; message = 'nothing to roll back' }) 0
        }
        $TxnId = $candidate.txnId
    }

    $recordPath = Join-Path $txDir "$TxnId.json"
    if (-not (Test-Path -LiteralPath $recordPath -PathType Leaf)) {
        Write-Result ([ordered]@{ ok = $false; phase = 'RESTORE'; error = "transaction '$TxnId' not found" }) 1
    }
    $record = Read-TransactionRecord -Path $recordPath
    $plan = Get-AutoUpgradeRecoveryPlan -Record $record
    $recoveryScan = Format-AutoUpgradeCommand -Script 'Invoke-AutoUpgradeScan.ps1' -Arguments @('-Profiles', $record.profile)
    $txEvidence = "- 事务记录：`$DSH_HOME/auto-upgrade/tx/$TxnId.json"

    if ($DryRun) {
        Write-Result ([ordered]@{
                ok = $true; dryRun = $true; changed = $false; txnId = $TxnId
                phase = $record.phase; action = $plan.action; reason = $plan.reason
            }) 0
    }

    if ($plan.action -eq 'committed') {
        Write-Result ([ordered]@{
                ok = $false; changed = $false; phase = $record.phase; txnId = $TxnId
                error = 'transaction is committed; restore from the snapshot instead'
            }) 2
    }

    Invoke-RollbackTransaction -Record $record -JournalPath $journalPath

    if ($plan.action -eq 'noop') {
        # Do not let an old terminal transaction overwrite the entry of a newer one.
        Write-Result ([ordered]@{
                ok = $true; changed = $false; phase = $record.phase; txnId = $TxnId
                message = 'transaction was already terminal; entry file left untouched'
            }) 0
    }

    $restored = $record.phase -eq 'rolled-back'
    Set-AutoUpgradeEntryFile -DshHome $resolvedHome -Phase "IDLE（已恢复 $TxnId）" `
        -Summary "事务 $TxnId 已处理：$(if ($restored) { '已回滚到切换前版本' } else { '候选已丢弃，生产未动' })。" `
        -ProductionState '生产面可用；如需再次升级，重新跑 verify 生成新候选。' `
        -RecoveryCommand $recoveryScan `
        -Evidence ($txEvidence + "`n- 日志：`$DSH_HOME/auto-upgrade/journal.jsonl") `
        -Now (Get-Date).ToString('o')

    Write-Result ([ordered]@{ ok = $true; changed = $true; phase = $record.phase; txnId = $TxnId }) 0
} catch {
    $message = $_.Exception.Message
    $actualPhase = if ($null -ne $record) { [string]$record.phase } else { 'RESTORE' }
    if ($null -ne $record) {
        try {
            $persisted = Read-TransactionRecord -Path (Join-Path $txDir "$TxnId.json")
            $record = $persisted
            $actualPhase = [string]$persisted.phase
        } catch { }
    }
    $entryError = $null
    if ($null -ne $record) {
        try {
            Set-AutoUpgradeEntryFile -DshHome $resolvedHome -Phase "FAILED（$TxnId · $actualPhase）" `
                -Summary "恢复操作失败：$message" `
                -ProductionState "事务实际阶段为 $actualPhase；先读 tx/journal 判断现场，不要手工删除目录。" `
                -RecoveryCommand (Format-AutoUpgradeCommand -Script 'Restore-AutoUpgrade.ps1' -Arguments @('-TxnId', $TxnId, '-DryRun')) `
                -Evidence ("- 事务记录：`$DSH_HOME/auto-upgrade/tx/$TxnId.json`n- 日志：`$DSH_HOME/auto-upgrade/journal.jsonl") `
                -Now (Get-Date).ToString('o')
        } catch { $entryError = $_.Exception.Message }
    }
    $failure = [ordered]@{
        ok = $false; changed = $false; phase = $actualPhase; txnId = $TxnId; error = $message
    }
    if ($entryError) { $failure.entryError = $entryError }
    Write-Result $failure 2
} finally {
    Exit-AutoUpgradeLock -Lock $lock
}
