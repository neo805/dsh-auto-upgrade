#requires -Version 7.0
<#
.SYNOPSIS
    Roll back a promoted transaction, or abort one that never went live.

.DESCRIPTION
    Finds the named transaction, or the most recent one that still needs recovery, and
    decides from the on-disk paths whether to abort a candidate, restore the original,
    or roll back an activated candidate. Every invocation, including -DryRun, holds the
    same lock as verify/switch so the preview cannot race a real mutation.

    -CloseFailed is the deliberate human escape for a `failed` transaction whose live
    directory cannot be proven to be the base: it records aborted and never modifies live.

    A transaction that is already rolled-back or aborted is a no-op and does not rewrite
    the global entry file, so restoring an old transaction cannot hide a newer active one.
#>
[CmdletBinding()]
param(
    [string]$DshHome,
    [string]$TxnId,
    [switch]$DryRun,
    [switch]$CloseFailed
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
$stateChanged = $false
$actionStartPhase = $null
$terminalPhases = @('committed', 'rolled-back', 'aborted')

function Write-Result {
    param([Parameter(Mandatory = $true)]$Value, [int]$Code = 0)
    $result = Write-AutoUpgradeCliJson -Value $Value -DshHome $resolvedHome -Code $Code
    Write-Output $result.Json
    exit $result.Code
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
        $inventory = Get-AutoUpgradeTransactionInventory -DataDir $dataDir
        $corruptPaths = @($inventory.corruptPaths)
        if ($corruptPaths.Count -gt 0) {
            Write-Result ([ordered]@{
                    ok = $false; phase = 'RESTORE'; status = 'transaction-inventory-attention'
                    corruptTransactions = @($corruptPaths | ForEach-Object { Split-Path -Leaf $_ })
                    error = 'corrupt transaction records prevent auto-selection; inspect tx/journal and pass an explicit TxnId after review'
                }) 3
        }
        $candidate = @($inventory.records |
                Where-Object { [string]$_.phase -notin $terminalPhases } |
                Sort-Object -Property @{ Expression = { Get-AutoUpgradeUtcSortTicks -Value $_.createdAt } } -Descending |
                Select-Object -First 1)
        if ($candidate.Count -eq 0) {
            Write-Result ([ordered]@{ ok = $true; changed = $false; phase = 'RESTORE'; message = 'nothing to roll back' }) 0
        }
        $TxnId = [string]$candidate[0].txnId
    }

    $recordPath = Join-Path $txDir "$TxnId.json"
    if (-not (Test-Path -LiteralPath $recordPath -PathType Leaf)) {
        Write-Result ([ordered]@{ ok = $false; phase = 'RESTORE'; error = "transaction '$TxnId' not found" }) 1
    }
    $record = Read-TransactionRecord -Path $recordPath
    $actionStartPhase = [string]$record.phase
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
                error = 'transaction is committed; use Invoke-AutoUpgradeRevert.ps1 to create an independent revert transaction'
                next = (Format-AutoUpgradeCommand -Script 'Invoke-AutoUpgradeRevert.ps1' -Arguments @('-TxnId', $TxnId, '-DryRun'))
            }) 2
    }

    # A manual plan is a decision, not an execution failure. Do not touch the authoritative
    # record or even repair the entry until a human has chosen the action.
    if (-not $CloseFailed -and $plan.action -eq 'manual') {
        Write-Result ([ordered]@{
                ok = $false; changed = $false; status = 'manual-recovery'
                phase = $record.phase; txnId = $TxnId; action = $plan.action; reason = $plan.reason
                error = "manual recovery required: $($plan.reason)"
                next = (Format-AutoUpgradeCommand -Script 'Restore-AutoUpgrade.ps1' -Arguments @('-TxnId', $TxnId, '-DryRun'))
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

    $mutatingPlan = $plan.action -in @('abort', 'close-aborted', 'restore-original', 'rollback-activated', 'close-rolled-back')
    if ($CloseFailed) {
        Invoke-RollbackTransaction -Record $record -JournalPath $journalPath -CloseFailed
        $stateChanged = $true
    } else {
        Invoke-RollbackTransaction -Record $record -JournalPath $journalPath
        if ($mutatingPlan) { $stateChanged = $true }
    }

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
            $stateChanged = [bool]$repairEntry.changed
            Write-Result ([ordered]@{
                    ok = $true; changed = [bool]$stateChanged; phase = $record.phase; txnId = $TxnId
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
    $stateChanged = $stateChanged -or [bool]$entryResult.changed

    Write-Result ([ordered]@{ ok = $true; changed = [bool]$stateChanged; phase = $record.phase; txnId = $TxnId }) 0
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
    $failureEntryWritten = $false
    if (-not $DryRun -and $null -ne $record) {
        try {
            $entry = Set-AutoUpgradeEntryFile -DshHome $resolvedHome -TxnId $TxnId -Phase "FAILED（$TxnId · $actualPhase）" `
                -Summary "恢复操作失败：$message" `
                -ProductionState "事务实际阶段为 $actualPhase；先读 tx/journal 判断现场，不要手工删除目录。" `
                -RecoveryCommand (Format-AutoUpgradeCommand -Script 'Restore-AutoUpgrade.ps1' -Arguments @('-TxnId', $TxnId, '-DryRun')) `
                -Evidence ("- 事务记录：`$DSH_HOME/auto-upgrade/tx/$TxnId.json`n- 日志：`$DSH_HOME/auto-upgrade/journal.jsonl") `
                -Now (Get-Date).ToString('o')
            $failureEntryWritten = [bool]$entry.written
        } catch { $entryError = $_.Exception.Message }
    }
    $phaseChanged = $null -ne $actionStartPhase -and $actualPhase -ne $actionStartPhase
    $failure = [ordered]@{
        ok = $false; changed = [bool]($stateChanged -or $failureEntryWritten -or $phaseChanged)
        phase = $actualPhase; txnId = $TxnId; error = $message
    }
    if ($entryError) { $failure.entryError = $entryError }
    Write-Result $failure 2
} finally {
    Exit-AutoUpgradeLock -Lock $lock
}
