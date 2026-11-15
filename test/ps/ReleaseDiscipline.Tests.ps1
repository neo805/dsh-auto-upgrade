# NEXT-STAGE: planning and release gates are testable, not just prose.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')
$root = Resolve-Path (Join-Path $PSScriptRoot '..\..')
$requirements = Get-Content -Raw (Join-Path $root 'docs\REQUIREMENTS.html')
$plan = Get-Content -Raw (Join-Path $root 'docs\DEVELOPMENT-PLAN.md')
$package = Get-Content -Raw (Join-Path $root 'package.json') | ConvertFrom-Json

Assert-Match $requirements '需求规格说明书 v0\.3' 'NEXT-STAGE: requirements version is v0.3'
Assert-Match $requirements 'committed-degraded' 'NEXT-STAGE: degraded terminal state is specified'
Assert-Match $requirements 'CONCURRENT_HOST_DETECTED' 'NEXT-STAGE: foreign-host intervention is specified'
Assert-Match $requirements 'policy\.yml' 'NEXT-STAGE: policy.yml is the single user configuration source'
Assert-Match $requirements 'queue/&lt;txnId&gt;/job\.json|queue/<txnId>/job\.json' 'NEXT-STAGE: durable queue path is specified'
foreach ($taskId in @('N1', 'N2', 'N3', 'N4', 'N5', 'N6', 'N7')) {
    Assert-Match $plan "### $taskId " "NEXT-STAGE: plan contains $taskId"
}
Assert-Match $plan 'WebLive\.Acceptance\.ps1' 'NEXT-STAGE: real Web acceptance is an explicit opt-in script'
Assert-True ($plan -notmatch 'CoreRolloutAcceptance\.Tests\.ps1') 'NEXT-STAGE: real host mutation is not hidden in the default test suite'
Assert-Match $plan '0\.1\.3-rc\.5' 'NEXT-STAGE: the previous packed version is explicitly non-reusable'
Assert-Equal '0.1.3-rc.5' $package.version 'NEXT-STAGE: package remains at the previous release identity until N7'
Assert-Match $plan '同一版本不得换内容重复 pack|同一版本不得换内容' 'NEXT-STAGE: immutable release identity is explicit'
Assert-Match $plan '当前版本不可进入生产升级验收' 'NEXT-STAGE: current code is not marked production-ready'
Assert-True ($plan -notmatch 'M1.{0,12}(已|全部)完成|M2.{0,12}(已|全部)完成') 'NEXT-STAGE: neither M1 nor M2 is prematurely marked complete'
Assert-Match $plan '人工过目 Web 会话记录' 'NEXT-STAGE: human review of Web sessions gates Desktop'
Assert-Match $plan 'Desktop 只由用户手动发起' 'NEXT-STAGE: Desktop remains a user-initiated production action'
Assert-Match $plan 'push/tag 仍需用户当次明确批准' 'NEXT-STAGE: push and tag require explicit approval'

$requiredTests = @(
    'CoreImpact.Tests.ps1', 'ReleaseDiscipline.Tests.ps1',
    'SupervisorQueue.Tests.ps1', 'SupervisorCli.Tests.ps1', 'SupervisorProcess.Tests.ps1',
    'LiveActivation.Tests.ps1', 'FailurePolicy.Tests.ps1',
    'ToolProbe.Tests.ps1', 'ToolEvidence.Tests.ps1', 'WebLive.Acceptance.ps1',
    'M1EvidenceClosure.Tests.ps1', 'CoreIdentityClosure.Tests.ps1',
    'SupervisorRecoveryClosure.Tests.ps1', 'LiveActivationClosure.Tests.ps1',
    'WebHostLifecycle.Tests.ps1', 'WebSession.Acceptance.ps1'
)
foreach ($testFile in $requiredTests) {
    Assert-True (Test-Path (Join-Path $root "test\ps\$testFile")) "NEXT-STAGE: planned test exists: $testFile"
}

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL release-discipline: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS release-discipline: $($script:Assertions) assertions"
