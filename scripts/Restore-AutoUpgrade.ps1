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
$mutationStarted = $false

function Write-Result {
    param([Parameter(Mandatory = $true)]$Value, [int]$Code = 0)
    $safe = ConvertTo-AutoUpgradeSafeValue -Value $Value -DshHome $resolvedHome
    Write-Output (ConvertTo-Json -InputObject $safe -Compress -Depth 8)
    exit $Code
}

if (-not [string]::IsNullOrWhiteSpace($TxnId) -and ($TxnId -match '[\\/]' -or $TxnId -in @('.', '..'))) {
    Write-Result ([ordered]@{ ok = $false; phase = 'RESTORE'; error = 'invalid transaction id' }) 1
}

try {
    $lock = Enter-AutoUpgradeLock -Path (Join-Path $dataDir 'locks\upgrade.lock')
    if ($null -eq $lock) {
        Write-Result ([ordered]@{
                ok = $false; phase = 'RESTORE'; status = 'locked'
                hint = 'another transaction holds locks/upgrade.lock'
            }) 3
    }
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
    $null = Assert-AutoUpgradeProfileName -Profile ([string]$record.profile)
    $contextProblems = @(Get-AutoUpgradeTransactionContextProblems -Record $record -DshHome $resolvedHome -DataDir $dataDir)
    if ($contextProblems.Count -gt 0) {
        throw "transaction path context is invalid: $($contextProblems -join '; ')"
    }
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

    if ($plan.action -notin @('noop', 'committed')) {
        $authorityState = Get-AutoUpgradeState -DshHome $resolvedHome
        $authorityOwner = if ($authorityState.Contains('activeTransaction')) { [string]$authorityState['activeTransaction'] } else { $null }
        $lifecycle = Get-AutoUpgradeLifecycleProblems -DataDir $dataDir -TxnId $TxnId -StateOwner $authorityOwner
        if (@($lifecycle.problems).Count -gt 0) {
            Write-Result ([ordered]@{
                    ok = $false; changed = $false; phase = $record.phase; txnId = $TxnId
                    status = 'transaction-authority'; activeTransaction = $lifecycle.activeOwner
                    error = ($lifecycle.problems -join '; ')
                }) 3
        }
    }

    if ($plan.action -in @('abort', 'close-aborted', 'restore-original', 'rollback-activated', 'close-rolled-back')) {
        $mutationStarted = $true
    }
    Invoke-RollbackTransaction -Record $record -JournalPath $journalPath

    if ($plan.action -eq 'noop') {
        # A previous rollback may have restored the profile but failed to persist its
        # entry/active cleanup. Repair only when this transaction still owns the pointer;
        # an older terminal transaction must never overwrite a newer owner.
        $state = Get-AutoUpgradeState -DshHome $resolvedHome
        $owner = if ($state.Contains('activeTransaction')) { [string]$state['activeTransaction'] } else { $null }
        if ($owner -eq $TxnId) {
            $restored = $record.phase -eq 'rolled-back'
            $repairEntry = Complete-AutoUpgradeTerminalState -DshHome $resolvedHome -TxnId $TxnId -Phase "IDLE（已恢复 $TxnId）" `
                -Summary "事务 $TxnId 已处理：$(if ($restored) { '已回滚到切换前版本' } else { '候选已丢弃，生产未动' })。" `
                -ProductionState '生产面可用；入口在失败后已由幂等恢复补齐。' `
                -RecoveryCommand $recoveryScan `
                -Evidence ($txEvidence + "`n- 日志：`$DSH_HOME/auto-upgrade/journal.jsonl") `
                -Now (Get-Date).ToString('o')
            if (-not $repairEntry.written) { throw "restore entry repair was skipped for '$($repairEntry.skippedFor)'" }
            Write-Result ([ordered]@{
                    ok = $true; changed = [bool]$repairEntry.changed; phase = $record.phase; txnId = $TxnId
                    message = 'terminal transaction entry and active owner repaired'
                }) 0
        }
        Write-Result ([ordered]@{
                ok = $true; changed = $false; phase = $record.phase; txnId = $TxnId
                message = 'transaction was already terminal; entry file left untouched'
            }) 0
    }

    $restored = $record.phase -eq 'rolled-back'
    $entryResult = Complete-AutoUpgradeTerminalState -DshHome $resolvedHome -TxnId $TxnId -Phase "IDLE（已恢复 $TxnId）" `
        -Summary "事务 $TxnId 已处理：$(if ($restored) { '已回滚到切换前版本' } else { '候选已丢弃，生产未动' })。" `
        -ProductionState '生产面可用；如需再次升级，重新跑 verify 生成新候选。' `
        -RecoveryCommand $recoveryScan `
        -Evidence ($txEvidence + "`n- 日志：`$DSH_HOME/auto-upgrade/journal.jsonl") `
        -Now (Get-Date).ToString('o')
    if (-not $entryResult.written) { throw "restore entry ownership moved to '$($entryResult.skippedFor)'" }

    Write-Result ([ordered]@{ ok = $true; changed = [bool]$entryResult.changed; phase = $record.phase; txnId = $TxnId }) 0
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
            $null = Set-AutoUpgradeEntryFile -DshHome $resolvedHome -TxnId $TxnId -Phase "FAILED（$TxnId · $actualPhase）" `
                -Summary "恢复操作失败：$message" `
                -ProductionState "事务实际阶段为 $actualPhase；先读 tx/journal 判断现场，不要手工删除目录。" `
                -RecoveryCommand (Format-AutoUpgradeCommand -Script 'Restore-AutoUpgrade.ps1' -Arguments @('-TxnId', $TxnId, '-DryRun')) `
                -Evidence ("- 事务记录：`$DSH_HOME/auto-upgrade/tx/$TxnId.json`n- 日志：`$DSH_HOME/auto-upgrade/journal.jsonl") `
                -Now (Get-Date).ToString('o')
        } catch { $entryError = $_.Exception.Message }
    }
    $failure = [ordered]@{
        ok = $false; changed = [bool]$mutationStarted; phase = $actualPhase; txnId = $TxnId; error = $message
    }
    if ($entryError) { $failure.entryError = $entryError }
    Write-Result $failure 2
} finally {
    Exit-AutoUpgradeLock -Lock $lock
}
