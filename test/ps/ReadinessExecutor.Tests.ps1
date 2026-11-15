# R13 readiness/executor parity tests. Readiness must reuse the executor's context,
# lifecycle, preview authorization and recovery-planner decisions.
# Run: pwsh -File test/ps/ReadinessExecutor.Tests.ps1

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

$root = Join-Path $PSScriptRoot '..\..'
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Core.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Artifacts.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Evidence.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Transaction.psm1') -Force
Import-Module (Join-Path $root 'scripts\lib\AutoUpgrade.Readiness.psm1') -Force
$switchScript = Join-Path $root 'scripts\Invoke-AutoUpgradeSwitch.ps1'
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-readiness-executor-' + [guid]::NewGuid().ToString('n'))
$hostDescriptor = [pscustomobject]@{
    executable = 'C:\fixture\dsh.cmd'; version = '0.2.1-rc.2'; source = 'fixture'
    packageJson = 'C:\fixture\dsh\package.json'; packageRoot = 'C:\fixture\dsh'
    nodeModulesRoot = 'C:\fixture'; node = 'C:\fixture\node.exe'; pnpm = 'C:\fixture\pnpm.mjs'
}

function Save-ReadyRecord {
    param($Record)
    Write-TextAtomic -Path $Record.recordPath -Text ((ConvertTo-CanonicalJson -Value $Record) + "`n")
}

function New-VerifiedReadyRecord {
    param(
        [Parameter(Mandatory = $true)][string]$DshHome,
        [Parameter(Mandatory = $true)][string]$TxnId,
        [string]$Profile = 'demo'
    )
    $data = Join-Path $DshHome 'auto-upgrade'
    $live = Join-Path $DshHome "profiles\$Profile"
    $candidate = Join-Path $data "shadow\$TxnId\home\profiles\$Profile"
    New-Item -ItemType Directory -Force -Path $live, $candidate | Out-Null
    if (-not (Test-Path -LiteralPath (Join-Path $live 'package.json'))) {
        Set-Content -LiteralPath (Join-Path $live 'package.json') -Value '{"name":"demo","version":"1.0.0"}' -Encoding utf8
        Set-Content -LiteralPath (Join-Path $live 'cordis.patch.yml') -Value '- insert: []' -Encoding utf8
    }
    Set-Content -LiteralPath (Join-Path $candidate 'package.json') -Value '{"name":"demo","version":"1.1.0"}' -Encoding utf8
    Set-Content -LiteralPath (Join-Path $candidate 'cordis.patch.yml') -Value '- insert: []' -Encoding utf8
    $journal = Join-Path $data 'journal.jsonl'
    $record = New-AutoUpgradeTransaction -DataDir $data -Profile $Profile -LivePath $live -CandidatePath $candidate `
        -Now '2026-10-30T00:00:00.000+00:00' -TxnId $TxnId
    $record = Set-AutoUpgradePhase -Record $record -Phase 'staged' -JournalPath $journal
    $record = Set-AutoUpgradeCandidateFingerprint -Record $record
    $report = [ordered]@{
        schemaVersion = 3; txnId = $TxnId; profile = $Profile
        gatePassed = $true; finalized = $true; evidenceComplete = $true
        readyToPromote = $true; verificationLevel = 'verified'
        toolProbe = New-TestToolProbeMatrix -Record $record -LivePath $live
    }
    $reportPath = Join-Path $data "reports\$TxnId-verification.json"
    Write-TextAtomic -Path $reportPath -Text ((ConvertTo-CanonicalJson -Value $report) + "`n")
    return Complete-AutoUpgradeVerification -Record $record -JournalPath $journal -ReadyToPromote $true `
        -ReportPath $reportPath -ReportHash (Get-FileHashHex -Path $reportPath)
}

function New-CommittedReadyRecord {
    param([Parameter(Mandatory = $true)][string]$DshHome, [string]$TxnId = 'T1')
    $record = New-VerifiedReadyRecord -DshHome $DshHome -TxnId $TxnId
    Invoke-Promote -Record $record -JournalPath (Join-Path $DshHome 'auto-upgrade\journal.jsonl')
    $record.phase = 'committed'
    Save-ReadyRecord -Record $record
    return $record
}

function Get-Ready {
    param(
        [Parameter(Mandatory = $true)][string]$Action,
        [Parameter(Mandatory = $true)][string]$DshHome,
        $Record,
        [bool]$Preview = $false,
        [bool]$Apply = $false
    )
    $parameters = @{
        Action = $Action; DshHome = $DshHome; Preview = $Preview
        HostDescriptor = $hostDescriptor; ApplyAuthorized = $Apply
    }
    if ($null -ne $Record) { $parameters.Record = $Record }
    return Get-AutoUpgradeReadiness @parameters
}

function Assert-ReadyDecision {
    param($Result, [string]$Decision, [string]$Reason, [string]$Name)
    Assert-Equal $Decision ([string]$Result.decision) "$Name`: decision"
    Assert-Equal $Reason ([string]$Result.reasonCode) "$Name`: reasonCode"
}

try {
    # A committed T1 is a valid revert source. Preview needs no apply; execute needs apply,
    # and both authorized paths must call the source planner with its full Home/DataDir context.
    $revertHome = Join-Path $tmp 'revert-home'
    $revert = New-CommittedReadyRecord -DshHome $revertHome
    $sourceProblems = @(Get-AutoUpgradeRevertSourceProblems -SourceRecord $revert -DshHome $revertHome -DataDir (Join-Path $revertHome 'auto-upgrade'))
    Assert-Equal 0 $sourceProblems.Count 'revert-source: fixture is a valid committed T1'
    $revertPreview = Get-Ready -Action REVERT_CREATE -DshHome $revertHome -Record $revert -Preview $true
    Assert-ReadyDecision $revertPreview ready OK 'revert-source/preview'
    $revertExecute = Get-Ready -Action REVERT_CREATE -DshHome $revertHome -Record $revert -Apply $true
    Assert-ReadyDecision $revertExecute ready OK 'revert-source/execute-authorized'
    $revertDenied = Get-Ready -Action REVERT_CREATE -DshHome $revertHome -Record $revert
    Assert-ReadyDecision $revertDenied deny APPLY_AUTHORIZATION_MISSING 'revert-source/execute-unauthorized'
    Assert-True (@($revertDenied.missingEvidence) -contains 'APPLY_AUTHORIZATION') 'revert-source: missing apply is explicit'

    Set-Content -LiteralPath (Join-Path $revert.quarantinePath 'package.json') -Value '{"name":"demo","version":"9.9.9"}' -Encoding utf8
    $revertDrift = Get-Ready -Action REVERT_CREATE -DshHome $revertHome -Record $revert -Preview $true
    Assert-ReadyDecision $revertDrift deny EVIDENCE_INVALID 'revert-source/stale-quarantine'

    # Verify has no resume CLI: an existing non-terminal record is an owner conflict, even
    # when a caller also supplies that record to readiness.
    $verifyHome = Join-Path $tmp 'verify-home'
    $verifyRecord = New-VerifiedReadyRecord -DshHome $verifyHome -TxnId 'VERIFY-ACTIVE'
    $verifyRecord.phase = 'failed'
    Save-ReadyRecord -Record $verifyRecord
    $verifyWithoutRecord = Get-Ready -Action VERIFY -DshHome $verifyHome
    Assert-ReadyDecision $verifyWithoutRecord deny OWNER_CONFLICT 'verify/active-without-record'
    $verifyWithRecord = Get-Ready -Action VERIFY -DshHome $verifyHome -Record $verifyRecord
    Assert-ReadyDecision $verifyWithRecord deny OWNER_CONFLICT 'verify/active-with-record'

    # Two independently valid verified records are still not two independent execution rights.
    $dualHome = Join-Path $tmp 'dual-home'
    $dualA = New-VerifiedReadyRecord -DshHome $dualHome -TxnId 'T-DRY-A'
    $null = New-VerifiedReadyRecord -DshHome $dualHome -TxnId 'T-DRY-B'
    $null = Set-AutoUpgradeActiveTransaction -DshHome $dualHome -TxnId 'T-DRY-B'
    $dualReady = Get-Ready -Action PROMOTE -DshHome $dualHome -Record $dualA -Preview $true
    Assert-ReadyDecision $dualReady deny OWNER_CONFLICT 'promote/dual-active'
    Assert-Equal 0 @($dualReady.missingEvidence).Count 'promote/dual-active: owner refusal has no fake missing evidence'
    $dualCli = Invoke-Script @($switchScript, '-DshHome', $dualHome, '-TxnId', 'T-DRY-A', '-DryRun')
    Assert-Equal 3 $dualCli.code 'promote/dual-active: Switch DryRun refuses the same site'
    Assert-Equal 'transaction-authority' (($dualCli.json | ConvertFrom-Json).status) 'promote/dual-active: CLI reason is lifecycle authority'

    # Copying a Home does not rewrite absolute transaction paths. The original directories
    # deliberately remain present so only the explicit context check can reject this site.
    $contextSource = Join-Path $tmp 'context-source'
    $contextRecord = New-VerifiedReadyRecord -DshHome $contextSource -TxnId 'T-CONTEXT'
    $contextCopy = Join-Path $tmp 'context-copy'
    Copy-Item -LiteralPath $contextSource -Destination $contextCopy -Recurse
    $copiedRecord = Read-TransactionRecord -Path (Join-Path $contextCopy 'auto-upgrade\tx\T-CONTEXT.json')
    $contextReady = Get-Ready -Action PROMOTE -DshHome $contextCopy -Record $copiedRecord -Preview $true
    Assert-ReadyDecision $contextReady deny INVALID_CONTEXT 'promote/copied-home'
    $contextCli = Invoke-Script @($switchScript, '-DshHome', $contextCopy, '-TxnId', 'T-CONTEXT', '-DryRun')
    Assert-True ($contextCli.code -ne 0) 'promote/copied-home: executor rejects foreign paths'

    # The same owner preflight applies before Postcheck, Commit evidence evaluation and recovery.
    $promotedHome = Join-Path $tmp 'promoted-home'
    $promoted = New-VerifiedReadyRecord -DshHome $promotedHome -TxnId 'T-OLD'
    $null = New-VerifiedReadyRecord -DshHome $promotedHome -TxnId 'T-NEW'
    Invoke-Promote -Record $promoted -JournalPath (Join-Path $promotedHome 'auto-upgrade\journal.jsonl')
    $null = Set-AutoUpgradeActiveTransaction -DshHome $promotedHome -TxnId 'T-NEW'
    foreach ($action in @('POSTCHECK_LIVE_CANDIDATE', 'COMMIT', 'RECOVER')) {
        $result = Get-Ready -Action $action -DshHome $promotedHome -Record $promoted -Apply $true
        Assert-ReadyDecision $result deny OWNER_CONFLICT "promoted-owner/$action"
    }

    # CloseFailed is only for planner=manual. A clean failed record with live=base and no
    # candidate is close-aborted, so the special foreign-live escape hatch is not applicable.
    $closeHome = Join-Path $tmp 'close-home'
    $close = New-VerifiedReadyRecord -DshHome $closeHome -TxnId 'T-CLOSE'
    Remove-Item -LiteralPath $close.candidatePath -Recurse -Force
    $close.phase = 'failed'
    Save-ReadyRecord -Record $close
    $closePlan = Get-AutoUpgradeRecoveryPlan -Record $close
    Assert-Equal 'close-aborted' ([string]$closePlan.action) 'close-failed: fixture takes the normal close-aborted path'
    $closeReady = Get-Ready -Action CLOSE_FAILED -DshHome $closeHome -Record $close -Apply $true
    Assert-ReadyDecision $closeReady deny CLOSE_FAILED_NOT_APPLICABLE 'close-failed/non-manual'
} finally {
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL readiness-executor: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS readiness-executor: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
