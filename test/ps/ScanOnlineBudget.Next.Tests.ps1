# N9 scan efficiency: prove a global logical deadline without real network or elapsed-time thresholds.

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')
$modulePath = Join-Path $PSScriptRoot '..\..\scripts\lib\AutoUpgrade.Registry.psm1'
$scanPath = Join-Path $PSScriptRoot '..\..\scripts\Invoke-AutoUpgradeScan.ps1'
if (-not (Test-Path -LiteralPath $modulePath)) {
    Write-Host 'FAIL scan-online-budget-next: AutoUpgrade.Registry.psm1 does not exist (expected N9 red)' -ForegroundColor Red
    exit 1
}
Import-Module $modulePath -Force
$origin = [DateTimeOffset]::Parse('2026-11-17T00:00:00Z')

$successCalls = [System.Collections.Generic.List[object]]::new()
$success = @(Invoke-AutoUpgradeRegistryScan -Packages @('@scope/demo') -BudgetMs 5000 -NowUtc { $origin } -RegistryQuerier {
    param($Registry, $Uri, $TimeoutMs)
    $successCalls.Add([pscustomobject]@{ registry = $Registry; uri = $Uri; timeoutMs = $TimeoutMs })
    [pscustomobject]@{ latest = '1.2.3' }
})
Assert-Equal 1 $success.Count 'registry-success: one result per package'
Assert-Equal '@scope/demo' ([string]$success[0].package) 'registry-success: package identity'
Assert-Equal 'npmjs' ([string]$success[0].selectedRegistry) 'registry-success: first working registry wins'
Assert-Equal '1.2.3' ([string]$success[0].tags.latest) 'registry-success: tags preserved'
Assert-Equal 1 $successCalls.Count 'registry-success: no redundant mirror request'
Assert-Match ([string]$successCalls[0].uri) '@scope%2Fdemo' 'registry-success: scoped package URL is encoded without embedding credentials'

$fallbackCalls = [System.Collections.Generic.List[object]]::new()
$fallback = @(Invoke-AutoUpgradeRegistryScan -Packages @('demo') -BudgetMs 5000 -NowUtc { $origin } -RegistryQuerier {
    param($Registry, $Uri, $TimeoutMs)
    $fallbackCalls.Add([pscustomobject]@{ registry = $Registry })
    if ($Registry -eq 'npmjs') { throw 'fake primary unavailable' }
    [pscustomobject]@{ latest = '2.0.0' }
})
Assert-Equal 'npmmirror' ([string]$fallback[0].selectedRegistry) 'registry-fallback: mirror remains available'
Assert-Equal 2 $fallbackCalls.Count 'registry-fallback: exactly two attempts'
Assert-True (-not [bool]$fallback[0].registryUnavailable) 'registry-fallback: successful mirror is not unavailable'

$clockState = @{ now = $origin }
$budgetCalls = [System.Collections.Generic.List[object]]::new()
$budgetClock = { $clockState.now }.GetNewClosure()
$budgetQuerier = {
    param($Registry, $Uri, $TimeoutMs)
    $budgetCalls.Add([pscustomobject]@{ registry = $Registry; uri = $Uri })
    $clockState.now = $clockState.now.AddMilliseconds(600)
    [pscustomobject]@{ latest = '1.0.0' }
}.GetNewClosure()
$budgeted = @(Invoke-AutoUpgradeRegistryScan -Packages @('a', 'b', 'c', 'd') -BudgetMs 1000 -NowUtc $budgetClock -RegistryQuerier $budgetQuerier)
Assert-Equal 2 $budgetCalls.Count 'registry-budget: global deadline stops later package I/O'
Assert-Equal 4 $budgeted.Count 'registry-budget: every input still has deterministic evidence'
Assert-Equal 'a,b,c,d' (@($budgeted.package) -join ',') 'registry-budget: input order is stable'
Assert-True ([bool]$budgeted[2].registryUnavailable) 'registry-budget: unqueried package is pending/unavailable, never a fake success'
Assert-Equal 'REGISTRY_BUDGET_EXHAUSTED' ([string]$budgeted[2].reasonCode) 'registry-budget: stable budget reason'
Assert-True ([bool]$budgeted[3].registryUnavailable) 'registry-budget: all remaining packages are bounded'

$duplicateCalls = [System.Collections.Generic.List[object]]::new()
$duplicates = @(Invoke-AutoUpgradeRegistryScan -Packages @('same', 'same') -BudgetMs 5000 -NowUtc { $origin } -RegistryQuerier {
    param($Registry, $Uri, $TimeoutMs)
    $duplicateCalls.Add([pscustomobject]@{ uri = $Uri })
    [pscustomobject]@{ latest = '1.0.0' }
})
Assert-Equal 1 $duplicateCalls.Count 'registry-cache: duplicate package is queried once'
Assert-Equal 2 $duplicates.Count 'registry-cache: duplicate positions retain report alignment'
Assert-True ([bool]$duplicates[1].cacheHit) 'registry-cache: repeat is explicit cache evidence'

$scanSource = Get-Content -LiteralPath $scanPath -Raw
Assert-Match $scanSource 'AutoUpgrade\.Registry\.psm1' 'scan-integration: production scan uses the bounded registry adapter'
Assert-Match $scanSource 'OnlineBudgetMs' 'scan-integration: caller can set an overall online budget'
Assert-Match $scanSource 'Invoke-AutoUpgradeRegistryScan' 'scan-integration: no unbounded per-dependency loop remains the production route'

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL scan-online-budget-next: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS scan-online-budget-next: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
