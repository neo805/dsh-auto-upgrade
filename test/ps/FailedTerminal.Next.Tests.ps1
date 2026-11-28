#requires -Version 7.0
<#
.SYNOPSIS
    A failed transaction must converge: visible, actionable, and not mistaken for a live owner.

.DESCRIPTION
    In the rc.5 exercise the core verification ended `failed` after one plugin refused the
    new runtime. The scan then treated that finished transaction as an active transaction,
    which reads as "something is still running" and hides the actual decision. `failed` is
    a verdict, and the operator needs the convergent options spelled out.
#>

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

$scanScript = Join-Path $root 'scripts\Invoke-AutoUpgradeScan.ps1'
$stub = Join-Path $root 'test\fixtures\fake-host\bin\dsh.cmd'
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('au-failed-' + [guid]::NewGuid().ToString('n'))
$fixtureHome = Join-Path $tmp 'home'

function Initialize-FixtureHome {
    param([string]$HomeRoot)
    $profileDir = Join-Path $HomeRoot 'profiles\demo'
    New-Item -ItemType Directory -Force -Path $profileDir | Out-Null
    Set-Content -Path (Join-Path $profileDir 'package.json') -Value '{"name":"demo","dependencies":{}}' -Encoding utf8
    Set-Content -Path (Join-Path $profileDir 'cordis.patch.yml') -Value '- insert: []' -Encoding utf8
}

function New-TxRecord {
    param([string]$HomeRoot, [string]$TxnId, [string]$Phase, [string]$ErrorText = 'boot gate: fatal activation log: did not activate')
    $txDir = Join-Path $HomeRoot 'auto-upgrade\tx'
    New-Item -ItemType Directory -Force -Path $txDir | Out-Null
    $record = [ordered]@{
        txnId     = $TxnId
        phase     = $Phase
        createdAt = '2026-11-28T23:31:17Z'
        error     = $ErrorText
        profile   = 'web'
    }
    Set-Content -Path (Join-Path $txDir "$TxnId.json") -Value ($record | ConvertTo-Json -Compress) -Encoding utf8
}

function Invoke-ScanOnce {
    param([string]$HomeRoot, [string]$Name)
    $output = & pwsh -NoProfile -File $scanScript -DshHome $HomeRoot -Profiles 'demo' -NoSnapshot -DshCommand $stub -DumpTimeoutMs 5000 -OutputPath (Join-Path $tmp "$Name.json") 2>&1 | Out-String
    $code = $LASTEXITCODE
    $summary = ($output.Trim() -split "`n" | Select-Object -Last 1) | ConvertFrom-Json
    $leaf = [System.IO.Path]::GetFileName([string]$summary.report)
    $reportPath = Join-Path $HomeRoot (Join-Path 'auto-upgrade\reports' ([System.IO.Path]::ChangeExtension($leaf, '.json')))
    return [pscustomobject]@{ code = $code; summary = $summary; report = (Get-Content -LiteralPath $reportPath -Raw | ConvertFrom-Json) }
}

try {
    Initialize-FixtureHome -HomeRoot $fixtureHome
    New-TxRecord -HomeRoot $fixtureHome -TxnId 'core-20261128233117-a417fb' -Phase 'failed'

    $run = Invoke-ScanOnce -HomeRoot $fixtureHome -Name 'failed'
    Assert-Equal 0 $run.code 'scan completes with a failed transaction on disk'
    $failureItems = @($run.report.pending | Where-Object { $_.reasonKind -eq 'failed-transaction-unconverged' })
    Assert-Equal 1 $failureItems.Count 'the failed transaction is reported as a decision item'
    Assert-Match $failureItems[0].item 'core-20261128233117-a417fb' 'the item names the transaction'
    Assert-Match $failureItems[0].why 'did not activate' 'the item keeps the recorded cause'
    Assert-Equal 3 @($failureItems[0].options).Count 'the item offers the convergent options'
    Assert-Match (@($failureItems[0].options)[0]) 'verify' 'retrying verification is the first option'
    Assert-Match (@($failureItems[0].options)[1]) 'Restore' 'closing the transaction is a documented option'

    $ambiguous = @($run.report.pending | Where-Object { $_.reasonKind -eq 'multiple-active-transactions' })
    Assert-Equal 0 $ambiguous.Count 'a finished failure is not reported as an ambiguous active owner'

    # a genuinely unfinished transaction is still an active owner
    Initialize-FixtureHome -HomeRoot (Join-Path $tmp 'active-home')
    $activeHome = Join-Path $tmp 'active-home'
    New-TxRecord -HomeRoot $activeHome -TxnId 'A1' -Phase 'verified'
    New-TxRecord -HomeRoot $activeHome -TxnId 'A2' -Phase 'staged'
    $activeRun = Invoke-ScanOnce -HomeRoot $activeHome -Name 'active'
    Assert-Equal 1 @($activeRun.report.pending | Where-Object { $_.reasonKind -eq 'multiple-active-transactions' }).Count 'two unfinished transactions remain ambiguous'
    Assert-Equal 0 @($activeRun.report.pending | Where-Object { $_.reasonKind -eq 'failed-transaction-unconverged' }).Count 'unfinished transactions are not reported as failures'

    # failed plus unfinished: both facts survive
    New-TxRecord -HomeRoot $activeHome -TxnId 'A0' -Phase 'failed'
    $mixedRun = Invoke-ScanOnce -HomeRoot $activeHome -Name 'mixed'
    $mixedFailures = @($mixedRun.report.pending | Where-Object { $_.reasonKind -eq 'failed-transaction-unconverged' })
    Assert-Equal 1 $mixedFailures.Count 'the failure is still reported next to active work'
    $mixedAmbiguous = @($mixedRun.report.pending | Where-Object { $_.reasonKind -eq 'multiple-active-transactions' })
    Assert-Equal 1 $mixedAmbiguous.Count 'the two unfinished transactions still warn'
    Assert-True ([string]$mixedAmbiguous[0].why -notmatch 'A0') 'the finished failure is not counted as an active owner'
} finally {
    if (Test-Path -LiteralPath $tmp) {
        Get-ChildItem -LiteralPath $tmp -Recurse -File -Force | ForEach-Object { [System.IO.File]::Delete($_.FullName) }
        Get-ChildItem -LiteralPath $tmp -Recurse -Directory -Force | Sort-Object FullName -Descending | ForEach-Object { [System.IO.Directory]::Delete($_.FullName, $false) }
        [System.IO.Directory]::Delete($tmp, $false)
    }
}

if ($script:Failures.Count -gt 0) {
    foreach ($failure in $script:Failures) { Write-Host "✗ $failure" }
    Write-Host "FAIL failed terminal: $($script:Failures.Count) of $($script:Assertions) assertions failed"
    exit 1
}
Write-Host "PASS failed terminal: $($script:Assertions) assertions"
exit 0