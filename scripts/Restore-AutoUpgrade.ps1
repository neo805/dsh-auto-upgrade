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
    [switch]$CloseFailed,
    [string]$DshCommand,
    [ValidateRange(100, 600000)][int]$HealthTimeoutMs = 20000,
    [ValidateRange(1, 120)][int]$HealthProbeTimeoutSeconds = 10,
    [ValidateRange(0, 120)][int]$HealthSettleSeconds = 0,
    [ValidateRange(0, 120000)][int]$HealthCleanupBudgetMs = 2000
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib\AutoUpgrade.Core.psm1')
Import-Module (Join-Path $PSScriptRoot 'lib\AutoUpgrade.Artifacts.psm1')
Import-Module (Join-Path $PSScriptRoot 'lib\AutoUpgrade.Transaction.psm1')
Import-Module (Join-Path $PSScriptRoot 'lib\AutoUpgrade.Evidence.psm1')
Import-Module (Join-Path $PSScriptRoot 'lib\AutoUpgrade.Gates.psm1')
Import-Module (Join-Path $PSScriptRoot 'lib\AutoUpgrade.Health.psm1')

$homeResolution = Resolve-AutoUpgradeCliHome -Override $DshHome -Explicit:$PSBoundParameters.ContainsKey('DshHome')
if (-not $homeResolution.ok) {
    $failed = Write-AutoUpgradeCliJson -Value ([ordered]@{
            ok = $false; phase = 'RESTORE'; status = 'invalid-home'; error = $homeResolution.error
        }) -Code 1
    Write-Output $failed.Json
    exit $failed.Code
}
$resolvedHome = $homeResolution.path
$dataDir = Join-Path $resolvedHome 'auto-upgrade'
$journalPath = Join-Path $dataDir 'journal.jsonl'
$txDir = Join-Path $dataDir 'tx'
$record = $null
$lock = $null
$stateChanged = $false
$actionStartPhase = $null
$recordHashAtStart = $null
$terminalPhases = @('committed', 'rolled-back', 'aborted')
$expectedFailureCode = 1

function Write-Result {
    param([Parameter(Mandatory = $true)]$Value, [int]$Code = 0)
    $result = Write-AutoUpgradeCliJson -Value $Value -DshHome $resolvedHome -Code $Code
    Write-Output $result.Json
    exit $result.Code
}

function Resolve-RestoreHostDescriptor {
    <#
    .SYNOPSIS  Current host identity for evidence validity, with explicit-command fail-closed.
    #>
    if (-not [string]::IsNullOrWhiteSpace($DshCommand)) {
        return (Resolve-AutoUpgradeHostDescriptor -DshHome $resolvedHome -DshCommand $DshCommand)
    }
    try { return (Resolve-AutoUpgradeHostDescriptor -DshHome $resolvedHome) } catch { return $null }
}

function Complete-RestoreOutcome {
    <#
    .SYNOPSIS  Finish a restore only after a live-base health decision when production moved.
    #>
    param(
        [Parameter(Mandatory = $true)]$Record,
        [Parameter(Mandatory = $true)][int]$PhysicalMs,
        [Parameter(Mandatory = $true)][string]$Context,
        [AllowNull()]$HostDescriptor,
        [switch]$ClosedFailed
    )
    $healthStatus = 'not-run'
    $healthMs = 0
    $healthError = $null
    $healthRef = $null
    $probed = $false
    $healthWatch = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        if ([string]$Record.phase -eq 'rolled-back') {
            $existing = Test-AutoUpgradeLiveBaseHealth -Record $Record -HostDescriptor $HostDescriptor
            if ($existing.ok) {
                $healthStatus = 'passed'
                $healthRef = $existing.reference
            } else {
                try {
                    $probed = $true
                    $health = Invoke-AutoUpgradeLiveBaseHealth -Record $Record -DshHome $resolvedHome `
                        -JournalPath $journalPath -DshCommand $DshCommand -TimeoutMs $HealthTimeoutMs `
                        -ProbeTimeoutSeconds $HealthProbeTimeoutSeconds -SettleSeconds $HealthSettleSeconds `
                        -CleanupBudgetMs $HealthCleanupBudgetMs
                    $Record = $health.Record
                    $healthStatus = [string]$health.Status
                    $healthRef = $health.Reference
                } catch {
                    $healthStatus = 'unknown'
                    $healthError = $_.Exception.Message
                }
            }
        }
    } finally {
        $healthWatch.Stop()
        if ($probed) { $healthMs = [int]$healthWatch.ElapsedMilliseconds }
    }
    $isAbort = [string]$Record.phase -eq 'aborted'
    if ($ClosedFailed) {
        # CloseFailed is an administrative close, not a health or rollback proof. It must
        # never reuse the routine candidate-abort wording for an unverified foreign live.
        $phase = "ATTENTION（已关闭失败事务，live 未验证 $TxnId）"
        $summary = "$Context；事务已按人工 -CloseFailed 关闭，live 未验证且未修改。"
        $production = '现役目录未验证：没有证明它可用或等于原版。先人工/模型核验 live，再决定后续动作。'
    } elseif ($healthStatus -eq 'failed' -or $healthStatus -eq 'unknown') {
        $phase = "ATTENTION（已物理回滚，健康复验失败 $TxnId）"
        $summary = "$Context；原版本目录已恢复，但恢复后健康复验未通过。"
        $production = '已物理恢复；生产健康未知。不要再次自动提升候选，先读 attestation 与 journal。'
    } elseif ($healthStatus -eq 'passed') {
        $phase = "IDLE（已回滚并复验 $TxnId）"
        $summary = "$Context；原版本已恢复，并通过 live-base 健康复验。"
        $production = '已恢复：现役目录为原版本，且恢复后健康探针通过。'
    } else {
        $phase = "IDLE（$(if ($isAbort) { '已终止' } else { '已恢复' }) $TxnId）"
        $summary = "$Context；$(if ($isAbort) { '候选已丢弃，生产未动' } else { '生产已恢复为切换前版本' })。"
        $production = '生产面可用；如需再次升级，重新跑 verify 生成新候选。'
    }
    $entry = Complete-AutoUpgradeTerminalState -DshHome $resolvedHome -TxnId $TxnId `
        -Phase $phase -Summary $summary -ProductionState $production `
        -RecoveryCommand $recoveryScan `
        -Evidence ($txEvidence + "`n- 日志：`$DSH_HOME/auto-upgrade/journal.jsonl") `
        -Now (Get-Date).ToString('o')
    if (-not $entry.written) { throw "restore entry ownership moved to '$($entry.skippedFor)'" }
    if ($ClosedFailed) {
        # Complete-AutoUpgradeTerminalState clears the active pointer by writing IDLE.
        # Publish ATTENTION afterwards so the global cache cannot contradict the entry.
        $null = Set-AutoUpgradeStateValues -DshHome $resolvedHome -Values ([ordered]@{
                phase     = 'ATTENTION'
                attention = 'close-failed-unverified'
            })
    }
    $rollback = $null
    if ([string]$Record.phase -eq 'rolled-back') {
        $rollback = [ordered]@{
            physicalMs   = $PhysicalMs
            healthMs     = $healthMs
            totalMs      = $PhysicalMs + $healthMs
            healthStatus = $healthStatus
            attestation  = if ($healthRef) { [ordered]@{ status = $healthRef.status; sha256 = $healthRef.sha256 } } else { $null }
        }
        if ($healthError) { $rollback['healthError'] = $healthError }
    }
    return [pscustomobject]@{
        Record       = $Record
        Entry        = $entry
        HealthStatus = $healthStatus
        HealthError  = $healthError
        Rollback     = $rollback
        Success      = ($healthStatus -ne 'failed' -and $healthStatus -ne 'unknown')
        ClosedFailed = [bool]$ClosedFailed
    }
}

if (-not [string]::IsNullOrWhiteSpace($TxnId) -and ($TxnId -match '[\\/]' -or $TxnId -in @('.', '..'))) {
    Write-Result ([ordered]@{ ok = $false; phase = 'RESTORE'; error = 'invalid transaction id' }) 1
}
if ($DryRun -and $CloseFailed) {
    # CloseFailed has its own terminal guards and is not represented by the ordinary
    # recovery-preview action. Refuse the undefined combination before any lock or write.
    Write-Result ([ordered]@{
            ok = $false; phase = 'RESTORE'; status = 'conflicting-actions'
            error = '-DryRun and -CloseFailed cannot be combined; preview the normal recovery plan or run CloseFailed explicitly'
        }) 3
}

$hostDescriptor = $null
try {
    $hostDescriptor = Resolve-RestoreHostDescriptor
} catch {
    Write-Result ([ordered]@{
            ok = $false; phase = 'RESTORE'; status = 'host-descriptor-invalid'
            reasonCode = 'HOST_BINDING_INVALID'; error = $_.Exception.Message
        }) 2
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
        $allActive = @($inventory.records | Where-Object { [string]$_.phase -notin $terminalPhases })
        if ($allActive.Count -gt 1) {
            Write-Result ([ordered]@{
                    ok = $false; changed = $false; phase = 'RESTORE'; status = 'transaction-authority'
                    activeTransactions = @($allActive | ForEach-Object { [string]$_.txnId })
                    error = "multiple non-terminal transactions exist; pass an explicit TxnId after review"
                }) 3
        }
        $TxnId = [string]$candidate[0].txnId
    }

    $recordPath = Join-Path $txDir "$TxnId.json"
    if (-not (Test-Path -LiteralPath $recordPath -PathType Leaf)) {
        Write-Result ([ordered]@{ ok = $false; phase = 'RESTORE'; error = "transaction '$TxnId' not found" }) 1
    }
    $record = Read-TransactionRecord -Path $recordPath
    $actionStartPhase = [string]$record.phase
    try { $recordHashAtStart = Get-FileHashHex -Path $recordPath } catch { }
    $null = Assert-AutoUpgradeProfileName -Profile ([string]$record.profile)
    $expectedFailureCode = 2
    $contextProblems = @(Get-AutoUpgradeTransactionContextProblems -Record $record -DshHome $resolvedHome -DataDir $dataDir)
    if ($contextProblems.Count -gt 0) {
        throw "transaction path context is invalid: $($contextProblems -join '; ')"
    }
    $expectedFailureCode = 1
    $plan = Get-AutoUpgradeRecoveryPlan -Record $record
    $closeIntent = Test-AutoUpgradeClosedUnverified -Record $record
    if ($CloseFailed) {
        # Domain refusals are decided here, before persistence work. Any later failure in
        # Invoke-RollbackTransaction is an unexpected I/O failure and must exit 1.
        $closeProblems = @(Get-AutoUpgradeCloseFailedProblems -Record $record)
        if ($closeProblems.Count -gt 0) {
            Write-Result ([ordered]@{
                    ok = $false; changed = $false; phase = [string]$record.phase; txnId = $TxnId
                    status = 'close-failed-not-applicable'; reasonCode = 'CLOSE_FAILED_NOT_APPLICABLE'
                    error = ($closeProblems -join '; ')
                }) 2
        }
    }
    $recoveryScan = Format-AutoUpgradeCommand -Script 'Invoke-AutoUpgradeScan.ps1' -Arguments @('-Profiles', $record.profile)
    $txEvidence = "- 事务记录：`$DSH_HOME/auto-upgrade/tx/$TxnId.json"

    # A terminal noop is read-only unless it would repair this transaction's entry/state or
    # republish a durable close outcome. Those are real effects: decide the newest owner
    # before the preview or any write. A genuinely foreign-owned noop stays successful.
    if ($plan.action -eq 'noop') {
        $previewState = Get-AutoUpgradeState -DshHome $resolvedHome
        $previewOwner = if ($previewState.Contains('activeTransaction')) { [string]$previewState['activeTransaction'] } else { $null }
        if ([string]::IsNullOrWhiteSpace($previewOwner)) { $previewOwner = $null }
        if ($closeIntent -or $previewOwner -eq $TxnId) {
            $terminalOwner = Get-AutoUpgradeRepairOwnerDecision -DshHome $resolvedHome -TxnId $TxnId
            if (-not $terminalOwner.ok) {
                Write-Result ([ordered]@{
                        ok = $false; changed = $false; phase = [string]$record.phase; txnId = $TxnId
                        status = 'transaction-authority'; reasonCode = [string]$terminalOwner.reasonCode
                        error = [string]$terminalOwner.reason
                    }) 3
            }
        }
    }

    if ($plan.action -notin @('noop', 'committed')) {
        $authorityState = Get-AutoUpgradeState -DshHome $resolvedHome
        $authorityOwner = if ($authorityState.Contains('activeTransaction')) { [string]$authorityState['activeTransaction'] } else { $null }
        $lifecycle = Get-AutoUpgradeLifecycleProblems -DataDir $dataDir -TxnId $TxnId -StateOwner $authorityOwner
        if (@($lifecycle.problems).Count -gt 0) {
            Write-Result ([ordered]@{
                    ok = $false; changed = $false; phase = $record.phase; txnId = $TxnId
                    status = 'transaction-authority'; activeTransaction = $lifecycle.activeOwner
                    activeTransactions = @($lifecycle.activeTxnIds)
                    error = ($lifecycle.problems -join '; ')
                }) 3
        }
    }

    if ($DryRun) {
        # Preview must answer the same question as execution: can this planner action run?
        # committed/manual are terminal or human-decision outcomes, not successful previews.
        $executableActions = @('noop', 'abort', 'close-aborted', 'restore-original', 'rollback-activated', 'close-rolled-back')
        $canExecute = [string]$plan.action -in $executableActions
        $dryRunResult = [ordered]@{
            ok = $canExecute; dryRun = $true; changed = $false; canExecute = $canExecute
            txnId = $TxnId; phase = $record.phase; action = $plan.action; reason = $plan.reason
        }
        if (-not $canExecute) { $dryRunResult['status'] = 'not-executable' }
        if ($plan.action -eq 'committed') {
            $dryRunResult['next'] = Format-AutoUpgradeCommand -Script 'Invoke-AutoUpgradeRevert.ps1' -Arguments @('-TxnId', $TxnId, '-DryRun')
        }
        Write-Result $dryRunResult $(if ($canExecute) { 0 } else { 2 })
    }

    if ($plan.action -eq 'committed') {
        Write-Result ([ordered]@{
                ok = $false; changed = $false; phase = $record.phase; txnId = $TxnId
                error = 'transaction is committed; use Invoke-AutoUpgradeRevert.ps1 to create an independent revert transaction'
                next = (Format-AutoUpgradeCommand -Script 'Invoke-AutoUpgradeRevert.ps1' -Arguments @('-TxnId', $TxnId, '-DryRun'))
            }) 2
    }

    # A durable close decision can outlive a failed entry/state publication. Both the explicit
    # CloseFailed retry and an ordinary Restore converge it; neither probes live or claims health.
    if ($closeIntent -and $plan.action -eq 'noop') {
        $expectedFailureCode = 1
        Invoke-RollbackTransaction -Record $record -JournalPath $journalPath -CloseFailed
        $outcome = Complete-RestoreOutcome -Record $record -PhysicalMs 0 -Context "事务 $TxnId 已按人工关闭决定收敛终态" `
            -HostDescriptor $hostDescriptor -ClosedFailed
        $stateChanged = $true
        Write-Result ([ordered]@{
                ok = [bool]$outcome.Success; changed = $stateChanged; phase = [string]$outcome.Record.phase; txnId = $TxnId
                status = 'closed-unverified'; liveHealth = 'unknown'; rollback = $outcome.Rollback
            }) $(if ($outcome.Success) { 0 } else { 2 })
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

    $mutatingPlan = $plan.action -in @('abort', 'close-aborted', 'restore-original', 'rollback-activated', 'close-rolled-back')
    $physicalWatch = [System.Diagnostics.Stopwatch]::StartNew()
    if ($CloseFailed) {
        $expectedFailureCode = 1
        Invoke-RollbackTransaction -Record $record -JournalPath $journalPath -CloseFailed
        $stateChanged = $true
    } else {
        # Domain refusals (manual/committed/authority) were decided above. Everything
        # Invoke-RollbackTransaction can throw here is an unexpected execution or
        # persistence failure, so the process must use the infrastructure exit code.
        $expectedFailureCode = 1
        Invoke-RollbackTransaction -Record $record -JournalPath $journalPath
        $expectedFailureCode = 1
        if ($mutatingPlan) { $stateChanged = $true }
    }
    $physicalMs = [int]$physicalWatch.ElapsedMilliseconds

    if ($plan.action -eq 'noop') {
        # A previous rollback may have restored the profile but failed to persist its
        # entry/active cleanup. Repair only when this transaction still owns the pointer;
        # an older terminal transaction must never overwrite a newer owner.
        $state = Get-AutoUpgradeState -DshHome $resolvedHome
        $owner = if ($state.Contains('activeTransaction')) { [string]$state['activeTransaction'] } else { $null }
        if ([string]::IsNullOrWhiteSpace($owner)) { $owner = $null }
        $healthNeedsRepair = $false
        if ([string]$record.phase -eq 'rolled-back') {
            # A recorded "passed" status is not enough: the evidence must still describe this
            # live profile and the host asking to recover. Otherwise this is a false noop.
            $existingHealth = Test-AutoUpgradeLiveBaseHealth -Record $record -HostDescriptor $hostDescriptor
            $healthNeedsRepair = -not [bool]$existingHealth.ok
        }
        if ($healthNeedsRepair) {
            # This is the only terminal noop branch that starts a probe or appends evidence.
            # Decide the newest owner before either side effect. A plain old-terminal no-op
            # with no health work remains a successful read-only no-op.
            $repairOwner = Get-AutoUpgradeRepairOwnerDecision -DshHome $resolvedHome -TxnId $TxnId
            if (-not $repairOwner.ok) {
                Write-Result ([ordered]@{
                        ok = $false; changed = $false; phase = [string]$record.phase; txnId = $TxnId
                        status = 'transaction-authority'; reasonCode = [string]$repairOwner.reasonCode
                        error = [string]$repairOwner.reason
                    }) 3
            }
        }
        # A rolled-back site without current live-base evidence is not a successful noop:
        # re-probe it even after the active pointer was naturally cleared. Never do this
        # when a different transaction owns the current entry.
        if ($owner -eq $TxnId -or (($null -eq $owner -or $owner -eq $TxnId) -and $healthNeedsRepair)) {
            $context = if ($healthNeedsRepair -and $owner -ne $TxnId) { "事务 $TxnId 已回滚，补做 live-base 健康复验" } else { "事务 $TxnId 已处于终态" }
            $outcome = Complete-RestoreOutcome -Record $record -PhysicalMs 0 -Context $context -HostDescriptor $hostDescriptor
            $stateChanged = [bool]$outcome.Entry.changed
            Write-Result ([ordered]@{
                    ok = [bool]$outcome.Success; changed = [bool]$stateChanged; phase = [string]$outcome.Record.phase; txnId = $TxnId
                    message = 'terminal transaction entry, active owner and live-base health repaired'
                    rollback = $outcome.Rollback
                }) $(if ($outcome.Success) { 0 } else { 2 })
        }
        Write-Result ([ordered]@{
                ok = $true; changed = $false; phase = $record.phase; txnId = $TxnId
                message = 'transaction was already terminal; entry file left untouched'
            }) 0
    }

    $outcome = Complete-RestoreOutcome -Record $record -PhysicalMs $physicalMs -Context "事务 $TxnId 已执行恢复" `
        -HostDescriptor $hostDescriptor -ClosedFailed:$CloseFailed
    $stateChanged = $stateChanged -or [bool]$outcome.Entry.changed
    $final = [ordered]@{
        ok = [bool]$outcome.Success; changed = [bool]$stateChanged; phase = [string]$outcome.Record.phase; txnId = $TxnId
        rollback = $outcome.Rollback
    }
    if ($CloseFailed) {
        $final['status'] = 'closed-unverified'
        $final['liveHealth'] = 'unknown'
    }
    Write-Result $final $(if ($outcome.Success) { 0 } else { 2 })
} catch {
    $message = $_.Exception.Message
    $reasonCode = $null
    try {
        if ($null -ne $_.Exception.Data -and $null -ne $_.Exception.Data['reasonCode']) {
            $reasonCode = [string]$_.Exception.Data['reasonCode']
        }
    } catch { }
    if (-not [string]::IsNullOrWhiteSpace($reasonCode)) { $expectedFailureCode = 1 }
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
    $recordChanged = $false
    if (-not [string]::IsNullOrWhiteSpace([string]$recordHashAtStart)) {
        try { $recordChanged = (Get-FileHashHex -Path $recordPath) -cne [string]$recordHashAtStart } catch { }
    }
    $failure = [ordered]@{
        ok = $false; changed = [bool]($stateChanged -or $failureEntryWritten -or $phaseChanged -or $recordChanged)
        phase = $actualPhase; txnId = $TxnId; error = $message
    }
    if (-not [string]::IsNullOrWhiteSpace($reasonCode)) { $failure['reasonCode'] = $reasonCode }
    if ($entryError) { $failure.entryError = $entryError }
    Write-Result $failure $expectedFailureCode
} finally {
    Exit-AutoUpgradeLock -Lock $lock
}
