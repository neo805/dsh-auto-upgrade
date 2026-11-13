# Runbook claims must match the shipped gates. A stale claim is a safety defect:
# operators act on these documents during a production switch.
# Run: pwsh -File test/ps/RunbookContract.Tests.ps1

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TestHarness.ps1')

$root = Join-Path $PSScriptRoot '..\..'
$skillDir = Join-Path $root 'skills\dsh-auto-upgrade'
$applyDir = Join-Path $root 'skills\dsh-auto-upgrade-apply'
$skill = Get-Content -LiteralPath (Join-Path $skillDir 'SKILL.md') -Raw
$apply = Get-Content -LiteralPath (Join-Path $applyDir 'SKILL.md') -Raw
$decision = Get-Content -LiteralPath (Join-Path $skillDir 'references\decision-table.md') -Raw
$report = Get-Content -LiteralPath (Join-Path $skillDir 'references\report-format.md') -Raw

Assert-Match $skill '构造候选并真实 Verify' 'runbook: scan hands off to Verify'
Assert-Match $skill 'Invoke-AutoUpgradeVerify\.ps1' 'runbook: Verify command is documented'
Assert-Match $skill '同一宿主身份' 'runbook: host binding is documented'
Assert-True (-not $skill.Contains('唯一生产入口')) 'runbook: the read-only skill does not claim a production entry'
Assert-Match $apply 'shadow/<txnId>/core/packageRoot' 'runbook: core target path is target-aware'
Assert-Match $apply '共享 Desktop Home 的兼容证据' 'runbook: shared-home core risk is not overclaimed'
Assert-Match $skill '-TargetType Core' 'runbook: core Verify entry is documented'
Assert-Match $skill 'coreImpact\.skipProfiles' 'runbook: core impact skips are explicit'
Assert-Match $skill '-IsolateBundles' 'runbook: candidate bundle isolation is documented'
$verifyScript = Get-Content -LiteralPath (Join-Path $root 'scripts\Invoke-AutoUpgradeVerify.ps1') -Raw
Assert-Match $verifyScript "'--global', '--prefix'" 'core Verify installs into an isolated global prefix'
Assert-True (-not $verifyScript.Contains("'--install-strategy=nested'")) 'core Verify does not force a nested tree'
Assert-Match $verifyScript '-RequireNoSkippedBundles' 'core Verify requires the no-skip gate'
$gatesScript = Get-Content -LiteralPath (Join-Path $root 'scripts\lib\AutoUpgrade.Gates.psm1') -Raw
Assert-Match $gatesScript 'CORE_BUNDLE_SKIPPED' 'core dump gate hard-fails skipped bundles'

Assert-True (-not $decision.Contains('可开「版本豁免」')) 'decision: unsupported version exemption is removed'
Assert-True (-not $decision.Contains('静态 import 的官方导出是否还在')) 'decision: export/API diff is not overclaimed'
Assert-Match $decision '当前未实现导出符号 API diff' 'decision: G1 states its real limit'
Assert-True (-not $decision.Contains('## G5 候选 A/B')) 'decision: G5 is not presented as tool-level A/B'
Assert-Match $decision '工具级 A/B 属 M1 范围' 'decision: paused A/B scope is explicit'

Assert-True (-not $report.Contains('probeSuite.version=2')) 'report-format: suite version is current'
Assert-Match $report 'probeSuite.version=4' 'report-format: candidate suite v4 is documented'
Assert-Match $report 'live-base 为 3' 'report-format: live-base suite v3 is documented'
Assert-Match $report 'hostIdentityDigest' 'report-format: verification host binding is documented'

if ($script:Failures.Count -gt 0) {
    Write-Host "FAIL runbook-contract: $($script:Failures.Count)/$($script:Assertions) assertions failed" -ForegroundColor Red
    $script:Failures | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
    exit 1
}
Write-Host "PASS runbook-contract: $($script:Assertions) assertions" -ForegroundColor Green
exit 0
