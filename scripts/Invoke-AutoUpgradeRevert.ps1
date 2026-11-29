#requires -Version 7.0
<#
.SYNOPSIS
    Create an independent revert transaction from a committed upgrade.

.DESCRIPTION
    A committed source transaction T1 remains immutable. Revert creates T2 of kind
    `revert`, proves current live still matches T1's candidate and T1's quarantine still
    matches T1's base, then registers that original as T2's candidate source. This command
    only creates and verifies T2; promotion, Postcheck and Commit reuse Switch.

    This is a user-invoked apply action. It never promotes production and never rewrites T1.
#>
[CmdletBinding()]
param(
    [string]$DshHome,
    [Parameter(Mandatory = $true)][string]$TxnId,
    [switch]$DryRun,
    [switch]$Confirm,
    [string]$ToolProbePath
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib\AutoUpgrade.Core.psm1')
Import-Module (Join-Path $PSScriptRoot 'lib\AutoUpgrade.Artifacts.psm1')
Import-Module (Join-Path $PSScriptRoot 'lib\AutoUpgrade.Transaction.psm1')
Import-Module (Join-Path $PSScriptRoot 'lib\AutoUpgrade.Evidence.psm1')

$homeResolution = Resolve-AutoUpgradeCliHome -Override $DshHome -Explicit:$PSBoundParameters.ContainsKey('DshHome')
if (-not $homeResolution.ok) {
    $failed = Write-AutoUpgradeCliJson -Value ([ordered]@{
            ok = $false; phase = 'REVERT'; status = 'invalid-home'; error = $homeResolution.error
        }) -Code 1
    Write-Output $failed.Json
    exit $failed.Code
}
$resolvedHome = $homeResolution.path
$dataDir = Join-Path $resolvedHome 'auto-upgrade'
$journalPath = Join-Path $dataDir 'journal.jsonl'
$reportsDir = Join-Path $dataDir 'reports'
$txn = $null
$revertTxnId = $null
$lock = $null
$finalized = $false
$stateChanged = $false
$expectedFailureCode = 1

function Write-Result {
    param([Parameter(Mandatory = $true)]$Value, [int]$Code = 0)
    $result = Write-AutoUpgradeCliJson -Value $Value -DshHome $resolvedHome -Code $Code
    Write-Output $result.Json
    exit $result.Code
}

if ([string]::IsNullOrWhiteSpace($TxnId) -or $TxnId -match '[\\/]' -or $TxnId -in @('.', '..')) {
    Write-Result ([ordered]@{ ok = $false; phase = 'REVERT'; error = 'invalid source transaction id' }) 1
}
if ($DryRun -and $Confirm) {
    Write-Result ([ordered]@{ ok = $false; phase = 'REVERT'; status = 'conflicting-actions'; error = 'choose -DryRun or -Confirm, not both' }) 3
}
if (-not $DryRun -and -not $Confirm) {
    Write-Result ([ordered]@{ ok = $false; phase = 'REVERT'; status = 'confirmation-required'; error = 'choose -DryRun or -Confirm' }) 3
}

try {
    $lock = Enter-AutoUpgradeLock -Path (Join-Path $dataDir 'locks\upgrade.lock')
    if ($null -eq $lock) {
        Write-Result ([ordered]@{ ok = $false; phase = 'REVERT'; status = 'locked'; hint = 'another transaction holds locks/upgrade.lock' }) 3
    }
    $sourcePath = Join-Path $dataDir "tx\$TxnId.json"
    if (-not (Test-Path -LiteralPath $sourcePath -PathType Leaf)) {
        Write-Result ([ordered]@{ ok = $false; phase = 'REVERT'; sourceTxnId = $TxnId; error = "source transaction '$TxnId' not found" }) 1
    }
    $source = Read-TransactionRecord -Path $sourcePath
    $null = Assert-AutoUpgradeProfileName -Profile ([string]$source.profile)
    $state = Get-AutoUpgradeState -DshHome $resolvedHome
    $stateOwner = if ($state.Contains('activeTransaction')) { [string]$state['activeTransaction'] } else { $null }

    if ($DryRun) {
        $problems = @(Get-AutoUpgradeRevertSourceProblems -SourceRecord $source -DshHome $resolvedHome -DataDir $dataDir -StateOwner $stateOwner)
        if ($problems.Count -gt 0) {
            Write-Result ([ordered]@{
                    ok = $false; phase = 'REVERT'; sourceTxnId = $TxnId
                    status = 'revert-source-invalid'; canExecute = $false
                    error = ($problems -join '; ')
                }) 2
        }
        Write-Result ([ordered]@{
                ok = $true; dryRun = $true; changed = $false; canExecute = $true
                phase = 'REVERT'; sourceTxnId = $TxnId; profile = [string]$source.profile
                sourceLive = [string]$source.livePath; sourceOriginal = [string]$source.quarantinePath
                sourceContentFingerprint = [string]$source.candidateContentFingerprint
            }) 0
    }

    $started = Get-Date
    $now = $started.ToString('o')
    $revertTxnId = New-AutoUpgradeTransactionId -Profile ([string]$source.profile) -LivePath ([string]$source.livePath) -Now $now
    New-Item -ItemType Directory -Force -Path $reportsDir | Out-Null
    $stamp = New-AutoUpgradeArtifactId -Now $now -PathTemplates @(
        (Join-Path $reportsDir '{id}-revert.json')
        (Join-Path $reportsDir '{id}-revert.md')
    )
    $expectedFailureCode = 2
    $txn = New-AutoUpgradeRevertTransaction -DataDir $dataDir -DshHome $resolvedHome -SourceRecord $source -Now $now -StateOwner $stateOwner -TxnId $revertTxnId
    $expectedFailureCode = 1
    $stateChanged = $true
    $txn = Set-AutoUpgradePhase -Record $txn -Phase 'staged' -JournalPath $journalPath

    # Pre-change tool A/B evidence: a revert restores the base artifact, so scene A is the
    # current (new) live profile and scene B is the restored candidate. When the caller
    # supplies evidence, bind it here; when not, the report stays matrix-less until the
    # operator attaches the A/B run before Promote (Promote/Postcheck/Commit stay strict).
    $toolProbeEvidence = $null
    $toolProbeHash = $null
    $deferToolMatrix = $true
    if (-not [string]::IsNullOrWhiteSpace($ToolProbePath)) {
        if (-not (Test-Path -LiteralPath $ToolProbePath -PathType Leaf)) {
            throw "pre-change tool A/B evidence '$ToolProbePath' was not found"
        }
        $expectedFailureCode = 2
        $toolProbeReport = Get-JsonFile -Path $ToolProbePath
        if ($null -eq $toolProbeReport) { throw "pre-change tool A/B evidence '$ToolProbePath' is empty" }
        $toolProbeEvidence = ConvertTo-ToolProbeEvidence -Report $toolProbeReport
        $liveGraph = Get-ProfileInstallGraphFingerprint -ProfilePath ([string]$txn.livePath)
        if ([string]$toolProbeEvidence.sceneA.candidateHash -cne [string]$liveGraph.hash) {
            throw 'pre-change tool A/B scene A candidateHash does not match the live install graph'
        }
        if ([string]$toolProbeEvidence.sceneB.candidateHash -cne [string]$txn.candidateContentFingerprint) {
            throw 'pre-change tool A/B scene B candidateHash does not match the restored candidate'
        }
        $toolProbeHash = Get-FileHashHex -Path $ToolProbePath
        $deferToolMatrix = $false
        $expectedFailureCode = 1
    }

    $plugin = if ($source.target -and $source.target.Contains('plugin')) { [string]$source.target['plugin'] } else { $null }
    $jsonPath = Join-Path $reportsDir "$stamp-revert.json"
    $pendingReport = [ordered]@{
        schemaVersion = 3; generatedAt = $now; mode = 'revert'
        txnId = [string]$txn.txnId; profile = [string]$txn.profile
        targetKind = [string]$txn.targetKind
        targetPackageRoot = if ([string]$txn.targetKind -eq 'core') { [string]$txn.targetPackageRoot } else { $null }
        sourceTxnId = $TxnId; revertOf = $TxnId; plugin = $plugin
        gatePassed = $true; finalized = $false; evidenceComplete = $false
        readyToPromote = $false; verificationLevel = 'pending'
    }
    if ($null -ne $toolProbeEvidence) {
        $pendingReport['toolProbe'] = $toolProbeEvidence
        $pendingReport['toolProbeHash'] = $toolProbeHash
    }
    Write-TextAtomic -Path $jsonPath -Text ((ConvertTo-CanonicalJson -Value $pendingReport) + "`n")
    $pendingHash = Get-FileHashHex -Path $jsonPath
    $txn = Complete-AutoUpgradeVerification -Record $txn -JournalPath $journalPath -ReadyToPromote $true `
        -ReportPath $jsonPath -ReportHash $pendingHash -VerificationLevel 'verified'
    $pendingReport['finalized'] = $true
    $pendingReport['evidenceComplete'] = $true
    $pendingReport['readyToPromote'] = $true
    $pendingReport['verificationLevel'] = 'verified'
    Write-TextAtomic -Path $jsonPath -Text ((ConvertTo-CanonicalJson -Value $pendingReport) + "`n")
    $finalHash = Get-FileHashHex -Path $jsonPath
    $txn = Update-AutoUpgradeVerificationEvidence -Record $txn -JournalPath $journalPath -ReportPath $jsonPath -ReportHash $finalHash -DeferToolMatrix:$deferToolMatrix
    $finalized = $true

    $mdPath = Join-Path $reportsDir "$stamp-revert.md"
    $md = @"
# 独立回退事务 · $($txn.profile)

- 源事务：``$TxnId``（保持 committed，不改写）
- 新事务：``$($txn.txnId)``，kind=revert
- 回退源：``$($source.quarantinePath)``
- 结论：源现场已验证，T2 已生成但尚未提升生产
- 下一步：先 DryRun，再 Confirm/Postcheck，通过后 Commit
"@
    Write-TextAtomic -Path $mdPath -Text (ConvertTo-AutoUpgradeSafeText -Text $md -DshHome $resolvedHome)
    $null = Set-AutoUpgradeActiveTransaction -DshHome $resolvedHome -TxnId $txn.txnId
    $entry = Set-AutoUpgradeEntryFile -DshHome $resolvedHome -TxnId $txn.txnId -Phase "VERIFIED（$($txn.txnId) · revert）" `
        -Summary "已从 committed 源 $TxnId 生成独立回退事务；生产尚未提升。" `
        -ProductionState '未动。当前 live 仍是新版；旧版作为 T2 candidate 源保留。' `
        -RecoveryCommand (Format-AutoUpgradeCommand -Script 'Restore-AutoUpgrade.ps1' -Arguments @('-TxnId', $txn.txnId)) `
        -Evidence ("- 报告：`$DSH_HOME/auto-upgrade/reports/$stamp-revert.md`n- 事务记录：`$DSH_HOME/auto-upgrade/tx/$($txn.txnId).json") `
        -Now $now
    if (-not $entry.written) { throw "revert entry ownership moved to '$($entry.skippedFor)'" }

    Write-Result ([ordered]@{
            ok = $true; changed = $true; phase = [string]$txn.phase
            txnId = [string]$txn.txnId; sourceTxnId = $TxnId; kind = 'revert'
            readyToPromote = [bool]$txn.readyToPromote
            report = $mdPath; reportJson = $jsonPath; reportHash = $finalHash
            next = (Format-AutoUpgradeCommand -Script 'Invoke-AutoUpgradeSwitch.ps1' -Arguments @('-TxnId', $txn.txnId, '-DryRun'))
        }) 0
} catch {
    $message = ConvertTo-AutoUpgradeSafeText -Text $_.Exception.Message -DshHome $resolvedHome
    $entryError = $null
    $nextCommand = $null
    if ($null -eq $txn -and -not [string]::IsNullOrWhiteSpace($revertTxnId)) {
        # The constructor persists a created draft before fingerprinting it. If that later
        # step throws, the CLI still owns the draft id and must report the aborted record.
        $draftPath = Join-Path $dataDir "tx\$revertTxnId.json"
        if (Test-Path -LiteralPath $draftPath -PathType Leaf) {
            try {
                $txn = Read-TransactionRecord -Path $draftPath
                $stateChanged = $true
            } catch { }
        }
    }
    if ($null -ne $txn) {
        try {
            $persisted = Read-TransactionRecord -Path ([string]$txn.recordPath)
            $txn = $persisted
        } catch { }
        if (-not $finalized) {
            $finalized = Test-AutoUpgradeDurableFinalization -Record $txn
        }
        try {
            if (-not $finalized) {
                if ([string]$txn.phase -notin @('committed', 'rolled-back', 'aborted', 'promoted')) {
                    $txn = Set-AutoUpgradePhase -Record $txn -Phase 'aborted' -JournalPath $journalPath
                }
                $null = Clear-AutoUpgradeActiveTransaction -DshHome $resolvedHome -TxnId ([string]$txn.txnId)
                $nextCommand = Format-AutoUpgradeCommand -Script 'Invoke-AutoUpgradeScan.ps1' -Arguments @('-Profiles', [string]$txn.profile)
                $null = Set-AutoUpgradeEntryFile -DshHome $resolvedHome -TxnId ([string]$txn.txnId) -Phase "FAILED（$($txn.txnId) · revert）" `
                    -Summary "独立回退事务创建失败：$message" `
                    -ProductionState '生产未提升；源 committed 事务与 quarantine 保持不变。' `
                    -RecoveryCommand $nextCommand `
                    -Evidence ("- 事务记录：`$DSH_HOME/auto-upgrade/tx/$($txn.txnId).json") `
                    -Now (Get-Date).ToString('o')
            } else {
                # A finalized T2 is valuable evidence, not an aborted draft. Keep it, make
                # its owner explicit, and repair the entry without ever aborting the record.
                $null = Set-AutoUpgradeActiveTransaction -DshHome $resolvedHome -TxnId ([string]$txn.txnId)
                $nextCommand = Format-AutoUpgradeCommand -Script 'Invoke-AutoUpgradeSwitch.ps1' -Arguments @('-TxnId', [string]$txn.txnId, '-DryRun')
                $null = Set-AutoUpgradeEntryFile -DshHome $resolvedHome -TxnId ([string]$txn.txnId) -Phase "FAILED（$($txn.txnId) · $($txn.phase)）" `
                    -Summary "独立回退事务已最终化，但收尾失败：$message" `
                    -ProductionState '生产未提升；T2 已 verified，源 committed 事务和 quarantine 保持不变。' `
                    -RecoveryCommand $nextCommand `
                    -Evidence ("- 事务记录：`$DSH_HOME/auto-upgrade/tx/$($txn.txnId).json") `
                    -Now (Get-Date).ToString('o')
            }
        } catch { $entryError = $_.Exception.Message }
    }
    $failure = [ordered]@{
        ok = $false; changed = [bool]$stateChanged; phase = if ($null -ne $txn) { [string]$txn.phase } else { 'REVERT' }
        sourceTxnId = $TxnId; txnId = if ($null -ne $txn) { [string]$txn.txnId } else { $null }
        error = $message
    }
    if ($nextCommand) { $failure.next = $nextCommand }
    if ($entryError) { $failure.entryError = $entryError }
    if ($null -ne $txn -and [string]$txn.phase -eq 'aborted') { $expectedFailureCode = 2 }
    Write-Result $failure $expectedFailureCode
} finally {
    Exit-AutoUpgradeLock -Lock $lock
}