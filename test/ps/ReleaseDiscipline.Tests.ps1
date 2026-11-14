# T6-R0/T7-R: planning and release gates are testable, not just prose.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')
$root = Resolve-Path (Join-Path $PSScriptRoot '..\..')
$requirements = Get-Content -Raw (Join-Path $root 'docs\REQUIREMENTS.html')
$plan = Get-Content -Raw (Join-Path $root 'docs\DEVELOPMENT-PLAN.md')
$package = Get-Content -Raw (Join-Path $root 'package.json') | ConvertFrom-Json

Assert-Match $requirements '需求规格说明书 v0\.3' 'T6-R0: requirements version is v0.3'
Assert-Match $requirements 'committed-degraded' 'T6-R3: degraded terminal state is specified'
Assert-Match $requirements 'CONCURRENT_HOST_DETECTED' 'T6-R3: foreign-host intervention is specified'
Assert-Match $requirements 'policy\.yml' 'T6-R0: policy.yml is the single user configuration source'
Assert-Match $requirements 'queue/&lt;txnId&gt;/job\.json|queue/<txnId>/job\.json' 'T6-R1: durable queue path is specified'
Assert-Match $plan 'T6-R0' 'T6-R0: plan contains the baseline task'
Assert-Match $plan 'T6-R1' 'T6-R1: plan contains the supervisor task'
Assert-Match $plan 'T6-R2' 'T6-R2: plan contains live activation'
Assert-Match $plan 'T6-R3' 'T6-R3: plan contains failure policy'
Assert-Match $plan 'T6-R4' 'T6-R4: plan contains real Web acceptance'
Assert-Match $plan 'WebLive\.Acceptance\.ps1' 'T6-R4: real Web acceptance is an explicit opt-in script'
Assert-True ($plan -notmatch 'CoreRolloutAcceptance\.Tests\.ps1') 'T6-R4: real host mutation is not hidden in the default test suite'
Assert-Match $plan '0\.1\.3-rc\.4' 'T7-R: next feature release uses a new version identity'
Assert-Equal '0.1.3-rc.4' $package.version 'T7-R: package version is bumped before packing new feature content'
Assert-Match $plan '同一版本不得换内容重复 pack|同一版本不得换内容' 'T7-R: immutable release identity is explicit'
Assert-Match $plan 'M1.*部分完成|部分完成.*M1' 'T6-R0: M1 is not prematurely marked complete'
Assert-Match $plan 'M2.*部分完成|M2.*未完成|未完成.*M2' 'T6-R0: M2 is not prematurely marked complete'

$requiredTests = @(
    'CoreImpact.Tests.ps1', 'ReleaseDiscipline.Tests.ps1',
    'SupervisorQueue.Tests.ps1', 'SupervisorCli.Tests.ps1', 'SupervisorProcess.Tests.ps1',
    'LiveActivation.Tests.ps1', 'FailurePolicy.Tests.ps1',
    'ToolProbe.Tests.ps1', 'ToolEvidence.Tests.ps1', 'WebLive.Acceptance.ps1'
)
foreach ($testFile in $requiredTests) {
    Assert-True (Test-Path (Join-Path $root "test\ps\$testFile")) "handoff: planned test exists: $testFile"
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL release-discipline: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS release-discipline: $($script:Assertions) assertions"
